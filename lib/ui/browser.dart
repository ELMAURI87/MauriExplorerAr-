// MauriExplorerAr — Fase 3: navegador interno.
// WebView con pestañas (webview_flutter), barra de URL/búsqueda,
// historial y favoritos persistidos en Store, y descargas guardadas
// en Descargas/MauriExplorerAr con progreso y cancelación.
// Pulsación larga sobre un enlace: abrir en pestaña nueva / descargar.
// Creado por Mauricio Flores.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../data/services.dart';
import '../domain/models.dart';
import 'archives.dart';
import 'explorer.dart';
import 'theme.dart';

const String _kStartUrl = 'about:mauri-inicio';
const String _kDesktopUa = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0 Safari/537.36';
const _downloadExts = {
  'apk',
  'zip',
  'rar',
  '7z',
  'tar',
  'gz',
  'bz2',
  'xz',
  'pdf',
  'mp3',
  'mp4',
  'mkv',
  'avi',
  'mov',
  'webm',
  'ogg',
  'opus',
  'm4a',
  'flac',
  'wav',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
  'epub',
  'iso',
  'bin',
  'exe',
  'msi',
  'dmg',
  'deb',
};

class _Tab {
  late final WebViewController controller;
  String url = _kStartUrl;
  String title = 'Inicio';
  int progress = 0;
}

class _Download {
  final String name;
  final String url;
  int done = 0;
  int total = 0;
  bool finished = false;
  bool ok = false;
  bool cancelled = false;
  String? error;
  String? savedPath;
  HttpClient? client;
  _Download(this.name, this.url);
  double get fraction => total <= 0 ? 0 : (done / total).clamp(0, 1);
}

/// Navegador interno de MauriExplorerAr.
class BrowserScreen extends StatefulWidget {
  final String? initialUrl;
  const BrowserScreen({super.key, this.initialUrl});
  @override
  State<BrowserScreen> createState() => _BrowserState();
}

class _BrowserState extends State<BrowserScreen> {
  final List<_Tab> tabs = [];
  int current = 0;
  final urlCtrl = TextEditingController();
  final urlFocus = FocusNode();
  bool desktopMode = false;
  List<Map<String, dynamic>> favs = [];
  List<Map<String, dynamic>> history = [];
  final List<_Download> downloads = [];

  _Tab get tab => tabs[current];
  bool get _isFav => favs.any((f) => f['url'] == tab.url);

  @override
  void initState() {
    super.initState();
    _loadStore();
    _newTab(url: widget.initialUrl, switchTo: true);
  }

  @override
  void dispose() {
    urlCtrl.dispose();
    urlFocus.dispose();
    super.dispose();
  }

  Future<void> _loadStore() async {
    final store = await Store.load();
    if (!mounted) return;
    setState(() {
      favs = ((store['browserFavs'] as List?) ?? [])
          .cast<Map<String, dynamic>>()
          .toList();
      history = ((store['browserHistory'] as List?) ?? [])
          .cast<Map<String, dynamic>>()
          .toList();
    });
  }

  Future<void> _saveStore() async {
    final store = await Store.load();
    store['browserFavs'] = favs;
    store['browserHistory'] = history.take(200).toList();
    await Store.save(store);
  }

  String _startPageHtml() {
    final favLinks = favs
        .map((f) =>
            '<a class="fav" href="${f['url']}">${f['title'] ?? f['url']}</a>')
        .join();
    return '''<!DOCTYPE html><html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
body{font-family:sans-serif;background:#04101F;color:#fff;padding:28px 20px;text-align:center}
h1{color:#19C2FF;margin-bottom:2px}.sub{color:#FFC94D;font-weight:600}
form{margin:26px auto;max-width:560px;display:flex;gap:8px}
input{flex:1;padding:14px;border-radius:14px;border:1px solid #19C2FF;background:#0B2A4A;color:#fff;font-size:16px}
button{padding:14px 20px;border:0;border-radius:14px;background:#19C2FF;font-size:16px;font-weight:700}
.favs{max-width:560px;margin:10px auto;text-align:left}
.fav{display:block;background:#0B2A4A;border:1px solid #19C2FF55;border-radius:14px;
padding:13px 16px;margin:8px 0;color:#fff;text-decoration:none}
</style></head><body>
<h1>MauriExplorerAr</h1><div class="sub">Creado por Mauricio Flores</div>
<form action="https://duckduckgo.com/" method="get">
<input name="q" placeholder="Buscar en internet…" autofocus>
<button type="submit">Buscar</button></form>
<div class="favs">${favs.isEmpty ? '' : '<h3>Favoritos</h3>$favLinks'}</div>
</body></html>''';
  }

  _Tab _makeTab() {
    final t = _Tab();
    t.controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(kBg)
      ..addJavaScriptChannel('MauriCtx',
          onMessageReceived: (msg) => _onLinkLongPress(msg.message))
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (p) {
          t.progress = p;
          if (mounted && tabs.contains(t) && tab == t) setState(() {});
        },
        onPageStarted: (url) {
          t.url = url;
          if (mounted && tab == t && !urlFocus.hasFocus) {
            urlCtrl.text = url == _kStartUrl ? '' : url;
            setState(() {});
          }
        },
        onPageFinished: (url) async {
          t.url = url;
          t.progress = 100;
          final title = await t.controller.getTitle();
          if (title != null && title.isNotEmpty) t.title = title;
          _injectLongPress(t);
          _recordHistory(url, t.title);
          if (mounted) setState(() {});
        },
        onNavigationRequest: (request) {
          final url = request.url;
          final uri = Uri.tryParse(url);
          if (uri == null) return NavigationDecision.prevent;
          if (uri.scheme != 'http' && uri.scheme != 'https') {
            if (url != _kStartUrl && !url.startsWith('about:')) {
              _msg('Enlace no web: $url');
            }
            return url.startsWith('about:')
                ? NavigationDecision.navigate
                : NavigationDecision.prevent;
          }
          final ext = uri.path.contains('.')
              ? uri.path.split('.').last.toLowerCase()
              : '';
          if (_downloadExts.contains(ext)) {
            _startDownload(url);
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == true && mounted) {
            _msg('Error cargando la página: ${error.description}');
          }
        },
      ));
    return t;
  }

  Future<void> _injectLongPress(_Tab t) async {
    try {
      await t.controller.runJavaScript('''
        if (!window.__mauriCtx) {
          window.__mauriCtx = true;
          document.addEventListener('contextmenu', function(e) {
            var a = e.target.closest ? e.target.closest('a') : null;
            if (a && a.href) { e.preventDefault(); MauriCtx.postMessage(a.href); }
          }, true);
        }
      ''');
    } catch (_) {}
  }

  void _onLinkLongPress(String url) {
    if (!mounted || url.isEmpty) return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: kCard2,
      builder: (c) => SafeArea(
        child: Wrap(children: [
          ListTile(
            title: Text(url, maxLines: 2, overflow: TextOverflow.ellipsis),
          ),
          ListTile(
            leading: const Icon(Icons.tab, color: kCyan),
            title: const Text('Abrir en pestaña nueva'),
            onTap: () {
              Navigator.pop(c);
              _newTab(url: url, switchTo: true);
            },
          ),
          ListTile(
            leading: const Icon(Icons.download, color: kGold),
            title: const Text('Descargar enlace'),
            onTap: () {
              Navigator.pop(c);
              _startDownload(url);
            },
          ),
          ListTile(
            leading: const Icon(Icons.share, color: kGreen),
            title: const Text('Compartir enlace'),
            onTap: () {
              Navigator.pop(c);
              Share.share(url);
            },
          ),
        ]),
      ),
    );
  }

  void _recordHistory(String url, String title) {
    if (!url.startsWith('http')) return;
    history.removeWhere((h) => h['url'] == url);
    history.insert(0, {
      'url': url,
      'title': title,
      'when': DateTime.now().toIso8601String(),
    });
    history = history.take(200).toList();
    _saveStore();
  }

  void _newTab({String? url, bool switchTo = false}) {
    final t = _makeTab();
    setState(() {
      tabs.add(t);
      if (switchTo) current = tabs.length - 1;
    });
    if (url != null && url.isNotEmpty) {
      t.url = url;
      t.controller.loadRequest(Uri.parse(_normalize(url)));
    } else {
      t.controller.loadHtmlString(_startPageHtml());
    }
    if (switchTo) _syncUrlBar();
  }

  void _closeTab(int index) {
    if (tabs.length == 1) {
      tabs[0].controller.loadHtmlString(_startPageHtml());
      setState(() {
        tabs[0].url = _kStartUrl;
        tabs[0].title = 'Inicio';
      });
      _syncUrlBar();
      return;
    }
    setState(() {
      tabs.removeAt(index);
      if (current >= tabs.length) current = tabs.length - 1;
    });
    _syncUrlBar();
  }

  void _syncUrlBar() {
    urlCtrl.text = tab.url == _kStartUrl ? '' : tab.url;
  }

  String _normalize(String input) {
    final text = input.trim();
    if (text.startsWith('http://') || text.startsWith('https://')) return text;
    final looksLikeDomain = !text.contains(' ') &&
        text.contains('.') &&
        RegExp(r'^[\w-]+(\.[\w-]+)+([/?#].*)?$').hasMatch(text);
    if (looksLikeDomain) return 'https://$text';
    return 'https://duckduckgo.com/?q=${Uri.encodeQueryComponent(text)}';
  }

  void _go(String input) {
    if (input.trim().isEmpty) return;
    final url = _normalize(input);
    tab.controller.loadRequest(Uri.parse(url));
    urlFocus.unfocus();
  }

  void _msg(String m) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
    }
  }

  String _downloadName(String url, HttpHeaders? headers) {
    final disposition = headers?.value('content-disposition');
    if (disposition != null) {
      final m = RegExp(r'filename\*?=(?:UTF-8..)?"?([^";]+)"?')
          .firstMatch(disposition);
      if (m != null && m.group(1)!.trim().isNotEmpty) {
        return Uri.decodeComponent(m.group(1)!.trim());
      }
    }
    final uri = Uri.parse(url);
    final last = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : '';
    return last.isEmpty
        ? 'descarga-${DateTime.now().millisecondsSinceEpoch}'
        : Uri.decodeComponent(last);
  }

  Future<void> _startDownload(String url) async {
    final d = _Download(_downloadName(url, null), url);
    setState(() => downloads.insert(0, d));
    _msg('Descargando ${d.name}…');
    final client = HttpClient();
    d.client = client;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(
          HttpHeaders.userAgentHeader,
          desktopMode
              ? _kDesktopUa
              : 'Mozilla/5.0 (Linux; Android) MauriExplorerAr');
      final resp = await req.close();
      if (resp.statusCode != HttpStatus.ok) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      d.total = resp.contentLength;
      final name = _downloadName(url, resp.headers);
      await Directory(kDownloadsDir).create(recursive: true);
      var dest = '$kDownloadsDir/$name';
      var i = 1;
      while (
          await FileSystemEntity.type(dest) != FileSystemEntityType.notFound) {
        final dot = name.lastIndexOf('.');
        dest = dot > 0
            ? '$kDownloadsDir/${name.substring(0, dot)} ($i)${name.substring(dot)}'
            : '$kDownloadsDir/$name ($i)';
        i++;
      }
      d.savedPath = dest;
      final sink = File(dest).openWrite();
      await for (final chunk in resp) {
        if (d.cancelled) {
          await sink.close();
          try {
            await File(dest).delete();
          } catch (_) {}
          throw Exception('cancelado');
        }
        sink.add(chunk);
        d.done += chunk.length;
        if (mounted) setState(() {});
      }
      await sink.close();
      d.finished = true;
      d.ok = true;
      _msg('Descargado: ${dest.split('/').last} '
          '(Descargas/MauriExplorerAr)');
      final store = await Store.load();
      final list = ((store['browserDownloads'] as List?) ?? [])
          .cast<Map<String, dynamic>>()
          .toList();
      list.insert(0, {
        'name': dest.split('/').last,
        'url': url,
        'path': dest,
        'when': DateTime.now().toIso8601String(),
      });
      store['browserDownloads'] = list.take(100).toList();
      await Store.save(store);
    } catch (e) {
      d.finished = true;
      if (!d.cancelled) {
        d.error = '$e';
        _msg('Error descargando ${d.name}: $e');
      }
    } finally {
      client.close(force: true);
      if (mounted) setState(() {});
    }
  }

  Future<void> _toggleFav() async {
    if (tab.url == _kStartUrl || !tab.url.startsWith('http')) {
      _msg('Abre una página web para guardarla en favoritos');
      return;
    }
    setState(() {
      if (_isFav) {
        favs.removeWhere((f) => f['url'] == tab.url);
      } else {
        favs.insert(0, {'url': tab.url, 'title': tab.title});
      }
    });
    await _saveStore();
    _msg(_isFav ? 'Guardado en favoritos' : 'Quitado de favoritos');
  }

  Future<void> _showList({
    required String title,
    required List<Map<String, dynamic>> items,
    required bool isHistory,
  }) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: kCard2,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(c).size.height * 0.75,
          child: Column(children: [
            ListTile(
              title: Text(title,
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.bold)),
              trailing: items.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.delete_sweep, color: kGold),
                      tooltip: 'Borrar todo',
                      onPressed: () async {
                        setState(() {
                          if (isHistory) {
                            history = [];
                          } else {
                            favs = [];
                          }
                        });
                        await _saveStore();
                        if (c.mounted) Navigator.pop(c);
                      },
                    ),
            ),
            Expanded(
              child: items.isEmpty
                  ? const Center(child: Text('Nada por aquí todavía'))
                  : ListView.builder(
                      itemCount: items.length,
                      itemBuilder: (_, i) {
                        final item = items[i];
                        return ListTile(
                          leading: Icon(isHistory ? Icons.history : Icons.star,
                              color: isHistory ? kCyan : kGold),
                          title: Text('${item['title'] ?? item['url']}',
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text('${item['url']}',
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () async {
                              setState(() {
                                if (isHistory) {
                                  history.remove(item);
                                } else {
                                  favs.remove(item);
                                }
                              });
                              await _saveStore();
                              if (c.mounted) Navigator.pop(c);
                            },
                          ),
                          onTap: () {
                            Navigator.pop(c);
                            tab.controller
                                .loadRequest(Uri.parse(item['url'] as String));
                          },
                        );
                      },
                    ),
            ),
          ]),
        ),
      ),
    );
  }

  void _showDownloads() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: kCard2,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(c).size.height * 0.7,
          child: Column(children: [
            ListTile(
              title: const Text('Descargas',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
              trailing: TextButton(
                onPressed: () {
                  Navigator.pop(c);
                  Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const ExplorerScreen(
                              title: 'Descargas/MauriExplorerAr',
                              path: kDownloadsDir)));
                },
                child: const Text('Abrir carpeta'),
              ),
            ),
            Expanded(
              child: downloads.isEmpty
                  ? const Center(
                      child: Text(
                          'Sin descargas en esta sesión.\n'
                          'Las anteriores están en Descargas/MauriExplorerAr.',
                          textAlign: TextAlign.center))
                  : StatefulBuilder(
                      builder: (c2, setSheet) => ListView.builder(
                        itemCount: downloads.length,
                        itemBuilder: (_, i) {
                          final d = downloads[i];
                          return ListTile(
                            leading: Icon(
                                d.finished
                                    ? (d.ok ? Icons.check_circle : Icons.error)
                                    : Icons.downloading,
                                color: d.ok ? kGreen : kCyan),
                            title: Text(d.name,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (!d.finished)
                                    LinearProgressIndicator(
                                        value: d.total > 0 ? d.fraction : null,
                                        color: kCyan),
                                  Text(d.cancelled
                                      ? 'Cancelada'
                                      : d.error != null
                                          ? 'Error: ${d.error}'
                                          : d.finished
                                              ? 'Guardada en Descargas/MauriExplorerAr'
                                              : '${fmtSize(d.done)} de ${fmtSize(d.total)}'),
                                ]),
                            trailing: d.finished
                                ? null
                                : IconButton(
                                    icon:
                                        const Icon(Icons.cancel, color: kGold),
                                    onPressed: () {
                                      d.cancelled = true;
                                      d.client?.close(force: true);
                                      setSheet(() {});
                                    },
                                  ),
                          );
                        },
                      ),
                    ),
            ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeDownloads = downloads.where((d) => !d.finished).length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Navegador'),
        actions: [
          IconButton(
            icon: Badge(
              isLabelVisible: activeDownloads > 0,
              label: Text('$activeDownloads'),
              child: const Icon(Icons.download),
            ),
            tooltip: 'Descargas',
            onPressed: _showDownloads,
          ),
          PopupMenuButton<String>(
            onSelected: (v) async {
              switch (v) {
                case 'newtab':
                  _newTab(switchTo: true);
                  break;
                case 'fav':
                  _toggleFav();
                  break;
                case 'favs':
                  _showList(title: 'Favoritos', items: favs, isHistory: false);
                  break;
                case 'history':
                  _showList(
                      title: 'Historial', items: history, isHistory: true);
                  break;
                case 'download':
                  if (tab.url.startsWith('http')) {
                    _startDownload(tab.url);
                  } else {
                    _msg('Abre primero una página web');
                  }
                  break;
                case 'share':
                  if (tab.url.startsWith('http')) Share.share(tab.url);
                  break;
                case 'desktop':
                  desktopMode = !desktopMode;
                  await tab.controller
                      .setUserAgent(desktopMode ? _kDesktopUa : null);
                  tab.controller.reload();
                  _msg(desktopMode
                      ? 'Modo escritorio activado'
                      : 'Modo móvil activado');
                  break;
                case 'home':
                  tab.controller.loadHtmlString(_startPageHtml());
                  setState(() {
                    tab.url = _kStartUrl;
                    tab.title = 'Inicio';
                  });
                  _syncUrlBar();
                  break;
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                  value: 'newtab', child: Text('Pestaña nueva')),
              PopupMenuItem(
                  value: 'fav',
                  child: Text(
                      _isFav ? 'Quitar de favoritos' : 'Añadir a favoritos')),
              const PopupMenuItem(value: 'favs', child: Text('Favoritos')),
              const PopupMenuItem(value: 'history', child: Text('Historial')),
              const PopupMenuItem(
                  value: 'download', child: Text('Descargar esta página')),
              const PopupMenuItem(
                  value: 'share', child: Text('Compartir enlace')),
              PopupMenuItem(
                  value: 'desktop',
                  child: Text(desktopMode ? 'Modo móvil' : 'Modo escritorio')),
              const PopupMenuItem(
                  value: 'home', child: Text('Página de inicio')),
            ],
          ),
        ],
      ),
      body: Column(children: [
        // Barra de pestañas
        SizedBox(
          height: 44,
          child: Row(children: [
            Expanded(
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: tabs.length,
                itemBuilder: (_, i) {
                  final t = tabs[i];
                  final selected = i == current;
                  return Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        setState(() => current = i);
                        _syncUrlBar();
                      },
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 190),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: selected ? kCard2 : kCard,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                              color: selected ? kGold : kCyan.withOpacity(.4),
                              width: selected ? 2 : 1),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Flexible(
                            child: Text(t.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontWeight: selected
                                        ? FontWeight.bold
                                        : FontWeight.normal)),
                          ),
                          const SizedBox(width: 6),
                          InkWell(
                            onTap: () => _closeTab(i),
                            child: const Icon(Icons.close, size: 18),
                          ),
                        ]),
                      ),
                    ),
                  );
                },
              ),
            ),
            IconButton(
              icon: const Icon(Icons.add, color: kCyan),
              tooltip: 'Pestaña nueva',
              onPressed: () => _newTab(switchTo: true),
            ),
          ]),
        ),
        // Barra de navegación
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(children: [
            IconButton(
              icon: const Icon(Icons.arrow_back),
              tooltip: 'Atrás',
              onPressed: () async {
                if (await tab.controller.canGoBack()) {
                  tab.controller.goBack();
                }
              },
            ),
            IconButton(
              icon: const Icon(Icons.arrow_forward),
              tooltip: 'Adelante',
              onPressed: () async {
                if (await tab.controller.canGoForward()) {
                  tab.controller.goForward();
                }
              },
            ),
            IconButton(
              icon: Icon(tab.progress < 100 ? Icons.close : Icons.refresh),
              tooltip: tab.progress < 100 ? 'Detener' : 'Recargar',
              onPressed: () {
                if (tab.progress < 100) {
                  tab.controller.runJavaScript('window.stop()');
                } else if (tab.url == _kStartUrl) {
                  tab.controller.loadHtmlString(_startPageHtml());
                } else {
                  tab.controller.reload();
                }
              },
            ),
            Expanded(
              child: TextField(
                controller: urlCtrl,
                focusNode: urlFocus,
                decoration: InputDecoration(
                  hintText: 'Buscar o escribir una dirección…',
                  prefixIcon: Icon(
                      tab.url.startsWith('https') ? Icons.lock : Icons.language,
                      color: kCyan,
                      size: 20),
                  suffixIcon: IconButton(
                    icon: Icon(_isFav ? Icons.star : Icons.star_border,
                        color: kGold),
                    tooltip: 'Favorito',
                    onPressed: _toggleFav,
                  ),
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14)),
                  isDense: true,
                ),
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.go,
                onSubmitted: _go,
                onTap: () => urlCtrl.selection = TextSelection(
                    baseOffset: 0, extentOffset: urlCtrl.text.length),
              ),
            ),
          ]),
        ),
        if (tab.progress < 100)
          LinearProgressIndicator(value: tab.progress / 100, color: kCyan),
        Expanded(
          child: IndexedStack(
            index: current,
            children: [
              for (final t in tabs) WebViewWidget(controller: t.controller),
            ],
          ),
        ),
      ]),
    );
  }
}
