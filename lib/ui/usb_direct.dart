import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../data/services.dart';
import '../data/usb_direct.dart';
import '../domain/models.dart';
import 'archives.dart';
import 'network.dart' show pickFiles;
import 'theme.dart';
import 'viewers.dart';

/// USB directa (v2.0.31): abrir la memoria del puerto C sin que
/// Android la monte y sin formatear. FAT32, exFAT y NTFS con
/// lectura y escritura: ver, abrir, copiar al teléfono y
/// copiar/mover hacia la USB, crear carpeta, renombrar y borrar.
/// Creado por Mauricio Flores.

/// Flujo completo desde la tarjeta de LOCAL: permiso del
/// sistema, particiones si hay varias y explorador de la USB.
Future<void> openUsbDirectly(BuildContext context,
    {String? deviceId, String title = 'Memoria USB'}) async {
  final result = await _withProgress(
    context,
    'Abriendo la USB directamente…',
    () => UsbDirect.open(deviceId),
  );
  if (!context.mounted || result == null) return;
  if (result.needsPartition) {
    final chosen = await showDialog<UsbPartition>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const OrbIcon3D(icon: Icons.usb, color: kCyan, size: 56),
        title: const Text('Elige la partición'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
                'Esta memoria tiene varias particiones. '
                'FAT32, exFAT y NTFS se abren directamente.'),
            const SizedBox(height: 12),
            for (final p in result.partitions)
              ListTile(
                autofocus: p.supported,
                leading: Icon(
                    p.supported ? Icons.usb : Icons.usb_off,
                    color: p.supported ? kTeal : kGold),
                title: Text(
                    'Partición ${p.index + 1} · ${p.fs.label}'),
                subtitle: Text(
                    '${p.typeLabel} · ${fmtSize(p.sizeBytes)}'
                    '${p.supported ? ' · ${p.fs.accessLabel}' : ' · no se puede abrir'}'),
                enabled: p.supported,
                onTap: () => Navigator.pop(c, p),
              ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('Cancelar')),
        ],
      ),
    );
    if (chosen == null || !context.mounted) return;
    final selected = await _withProgress(
      context,
      'Abriendo la partición ${chosen.fs.label}…',
      () => UsbDirect.selectPartition(chosen.index),
    );
    if (!context.mounted || selected == null) return;
    if (!selected.ok) {
      await _showUsbError(context, selected);
      return;
    }
  } else if (!result.ok) {
    await _showUsbError(context, result);
    return;
  }
  if (!context.mounted) return;
  await Navigator.push(
    context,
    MaterialPageRoute(builder: (_) => UsbDirectScreen(title: title)),
  );
}

Future<void> _showUsbError(
    BuildContext context, UsbDirectResult result) async {
  final diagnostic = result.diagnostic;
  await showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const OrbIcon3D(icon: Icons.usb_off, color: kGold, size: 56),
      title: const Text('No se pudo abrir la USB'),
      content: Text(result.message ??
          'No se pudo abrir la USB directamente.'),
      actions: [
        if (diagnostic != null && diagnostic.isNotEmpty)
          TextButton.icon(
            icon: const Icon(Icons.copy),
            label: const Text('Copiar diagnóstico para Koki'),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: diagnostic));
              if (c.mounted) {
                ScaffoldMessenger.of(c).showSnackBar(const SnackBar(
                    content: Text(
                        'Diagnóstico copiado: pégamelo en el chat.')));
              }
            },
          ),
        FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(c),
            child: const Text('Entendido')),
      ],
    ),
  );
}

/// Diálogo de progreso con cancelación para copias USB.
Future<T?> _withProgress<T>(BuildContext context, String title,
    Future<T> Function() work,
    {bool cancellable = false}) async {
  var done = false;
  final progress = ValueNotifier<(int, int)>((0, 0));
  final sub = UsbDirect.events.listen((e) {
    if (e['type'] == 'usbProgress') {
      progress.value = (
        (e['done'] as num?)?.toInt() ?? 0,
        (e['total'] as num?)?.toInt() ?? 0
      );
    }
  });
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (c) => AlertDialog(
      title: Text(title),
      content: ValueListenableBuilder<(int, int)>(
        valueListenable: progress,
        builder: (_, v, __) {
          final fraction =
              v.$2 > 0 ? (v.$1 / v.$2).clamp(0.0, 1.0) : null;
          return Column(mainAxisSize: MainAxisSize.min, children: [
            LinearProgressIndicator(value: fraction),
            const SizedBox(height: 10),
            Text(
              v.$2 > 0
                  ? '${fmtSize(v.$1)} de ${fmtSize(v.$2)}'
                  : v.$1 > 0
                      ? fmtSize(v.$1)
                      : 'Un momento…',
              style: const TextStyle(color: Colors.white70),
            ),
          ]);
        },
      ),
      actions: [
        if (cancellable)
          TextButton(
            onPressed: () => UsbDirect.cancel(),
            child: const Text('Cancelar'),
          ),
      ],
    ),
  );
  try {
    final result = await work();
    done = true;
    return result;
  } finally {
    await sub.cancel();
    if (context.mounted && (done || true)) {
      Navigator.of(context, rootNavigator: true).pop();
    }
  }
}

class UsbDirectScreen extends StatefulWidget {
  final String title;
  const UsbDirectScreen({super.key, required this.title});

  @override
  State<UsbDirectScreen> createState() => _UsbDirectScreenState();
}

class _UsbDirectScreenState extends State<UsbDirectScreen> {
  String path = '/';
  List<UsbDirectEntry> entries = [];
  bool loading = true;
  String? error;
  StreamSubscription<Map<String, dynamic>>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = UsbDirect.events.listen((e) {
      if (e['type'] == 'usbDetached' && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text(
                'USB desconectada: se cerró sin guardar capacidad vieja.')));
        Navigator.of(context).popUntil((r) => r.isFirst);
      }
    });
    _load();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      loading = true;
      error = null;
    });
    final result = await UsbDirect.list(path);
    if (!mounted) return;
    setState(() {
      loading = false;
      if (result.ok) {
        entries = result.entries
          ..sort((a, b) {
            if (a.dir != b.dir) return a.dir ? -1 : 1;
            return a.name.toLowerCase().compareTo(b.name.toLowerCase());
          });
      } else {
        error = result.message ?? 'No se pudo leer esta carpeta de la USB.';
      }
    });
  }

  String _join(String name) => path == '/' ? '/$name' : '$path/$name';

  void _msg(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _openEntry(UsbDirectEntry entry) async {
    if (entry.dir) {
      setState(() => path = _join(entry.name));
      await _load();
      return;
    }
    final result = await _withProgress(
      context,
      'Copiando «${entry.name}» al teléfono para abrirlo…',
      () => UsbDirect.copyOutToCache(_join(entry.name)),
      cancellable: true,
    );
    if (!mounted || result == null) return;
    if (!result.ok || result.path == null) {
      if (result.message != 'cancelado') {
        _msg(result.message ?? 'No se pudo abrir el archivo.');
      }
      return;
    }
    final item = FileItem.raw(File(result.path!),
        size: result.size ?? entry.size,
        modified: DateTime.fromMillisecondsSinceEpoch(entry.modifiedMs));
    Widget? viewer;
    if (imageExts.contains(item.ext)) {
      viewer = ImageViewer(items: [item], index: 0);
    } else if (videoExts.contains(item.ext)) {
      viewer = VideoViewer(item: item);
    } else if (audioExts.contains(item.ext)) {
      viewer = AudioViewer(items: [item], index: 0);
    } else if (archiveExts.contains(item.ext)) {
      viewer = ArchiveScreen(path: item.path);
    } else if (item.ext == 'pdf') {
      viewer = PdfViewer(item: item);
    } else if (item.ext == 'apk') {
      viewer = ApkViewer(item: item);
    } else if ({
      'txt', 'md', 'json', 'xml', 'csv', 'log', 'dart', 'kt', 'java',
      'py', 'js', 'html', 'css'
    }.contains(item.ext)) {
      viewer = TextViewer(item: item);
    }
    if (viewer != null) {
      await Navigator.push(
          context, MaterialPageRoute(builder: (_) => viewer!));
    } else {
      final ok = await Native.openWith(item.path, '*/*');
      if (!ok) _msg('Ninguna app puede abrir ${entry.name}');
    }
  }

  Future<void> _copyToPhone(UsbDirectEntry entry) async {
    final destDir = await pickFolder(context,
        title: 'Copiar al teléfono en…');
    if (destDir == null || !mounted) return;
    if (isUsbDirectPath(destDir)) {
      _msg('Elige una carpeta del teléfono para copiar fuera de la USB.');
      return;
    }
    if (entry.dir) {
      _msg('Para copiar una carpeta entera, ábrela y copia sus archivos, '
          'o muévela desde Mover/Copiar del explorador.');
      return;
    }
    final result = await _withProgress(
      context,
      'Copiando «${entry.name}» al teléfono…',
      () => UsbDirect.copyOut(
          _join(entry.name), '$destDir/${entry.name}'),
      cancellable: true,
    );
    if (!mounted || result == null) return;
    _msg(result.ok
        ? 'Copiado a ${result.path}'
        : result.message == 'cancelado'
            ? 'Copia cancelada; no quedó archivo a medias.'
            : result.message ?? 'No se pudo copiar.');
  }

  Future<void> _share(UsbDirectEntry entry) async {
    final result = await _withProgress(
      context,
      'Preparando «${entry.name}» para compartir…',
      () => UsbDirect.copyOutToCache(_join(entry.name)),
      cancellable: true,
    );
    if (!mounted || result == null || !result.ok || result.path == null) {
      if (result?.message != null && result!.message != 'cancelado') {
        _msg(result.message!);
      }
      return;
    }
    await Share.shareXFiles([XFile(result.path!)]);
  }

  Future<void> _rename(UsbDirectEntry entry) async {
    final ctrl = TextEditingController(text: entry.name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Renombrar en la USB'),
        content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Nombre nuevo')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Renombrar')),
        ],
      ),
    );
    final name = ctrl.text.trim();
    if (ok != true || name.isEmpty || name == entry.name || !mounted) return;
    final result = await UsbDirect.rename(_join(entry.name), _join(name));
    if (!mounted) return;
    _msg(result.ok
        ? 'Renombrado a «$name»'
        : result.message ?? 'No se pudo renombrar.');
    if (result.ok) _load();
  }

  Future<void> _delete(UsbDirectEntry entry) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Borrar «${entry.name}»'),
        content: Text(entry.dir
            ? 'Se borrará la carpeta con todo su contenido de la USB. '
                'No va a la Papelera.'
            : 'Se borrará el archivo de la USB. No va a la Papelera.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              style: FilledButton.styleFrom(backgroundColor: kRed),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Borrar')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final result = await _withProgress(
      context,
      'Borrando «${entry.name}»…',
      () => UsbDirect.delete(_join(entry.name)),
    );
    if (!mounted || result == null) return;
    _msg(result.ok
        ? 'Borrado de la USB'
        : result.message ?? 'No se pudo borrar.');
    if (result.ok) _load();
  }

  Future<void> _menu(UsbDirectEntry entry) async {
    final writable = UsbDirect.state.value.writable;
    final option = await showItemMenuDialog(
      context,
      title: entry.name,
      subtitle: entry.dir
          ? 'Carpeta en la USB'
          : '${fmtSize(entry.size)} · en la USB',
      options: [
        MenuOption(Icons.open_in_new, entry.dir ? 'Abrir carpeta' : 'Abrir',
            () => _openEntry(entry)),
        if (!entry.dir)
          MenuOption(Icons.download, 'Copiar al teléfono…',
              () => _copyToPhone(entry)),
        if (!entry.dir)
          MenuOption(Icons.share, 'Compartir', () => _share(entry)),
        if (writable)
          MenuOption(Icons.drive_file_rename_outline, 'Renombrar',
              () => _rename(entry)),
        if (writable)
          MenuOption(Icons.delete_outline, 'Borrar', () => _delete(entry),
              color: kRed, destructive: true),
      ],
    );
    await option?.action();
  }

  Future<void> _newFolder() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Nueva carpeta en la USB'),
        content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Nombre')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Crear')),
        ],
      ),
    );
    final name = ctrl.text.trim();
    if (ok != true || name.isEmpty || !mounted) return;
    final result = await UsbDirect.mkdir(_join(name));
    if (!mounted) return;
    _msg(result.ok
        ? 'Carpeta «$name» creada en la USB'
        : result.message ?? 'No se pudo crear la carpeta.');
    if (result.ok) _load();
  }

  Future<void> _copyFromPhone() async {
    final files = await pickFiles(context);
    if (files.isEmpty || !mounted) return;
    for (final file in files) {
      final name = file.split('/').last;
      final result = await _withProgress(
        context,
        'Copiando «$name» a la USB…',
        () => UsbDirect.copyIn(file, path),
        cancellable: true,
      );
      if (!mounted || result == null) return;
      if (!result.ok) {
        _msg(result.message == 'cancelado'
            ? 'Copia cancelada.'
            : result.message ?? 'No se pudo copiar a la USB.');
        break;
      }
      _msg('«$name» copiado a la USB');
    }
    if (mounted) _load();
  }

  @override
  Widget build(BuildContext context) {
    final state = UsbDirect.state.value;
    final canUp = path != '/';
    return PopScope(
      canPop: !canUp,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && canUp) {
          setState(() => path = path.substring(0, path.lastIndexOf('/')));
          if (path.isEmpty) path = '/';
          _load();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(state.deviceName.isEmpty
              ? widget.title
              : '${state.deviceName} · ${state.fs.label}'),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Actualizar',
              onPressed: _load,
            ),
            if (state.writable)
              IconButton(
                icon: const Icon(Icons.create_new_folder),
                tooltip: 'Nueva carpeta',
                onPressed: _newFolder,
              ),
            if (state.writable)
              IconButton(
                icon: const Icon(Icons.upload_file),
                tooltip: 'Copiar desde el teléfono',
                onPressed: _copyFromPhone,
              ),
          ],
        ),
        body: ElectricBackground(
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
              child: Row(children: [
                const Icon(Icons.usb, color: kTeal),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${state.fs.label} · ${state.fs.accessLabel} · '
                    '${fmtSize(state.freeBytes)} libres de '
                    '${fmtSize(state.totalBytes)}\n$path',
                    style: const TextStyle(
                        color: Colors.white70, fontSize: 12.5),
                  ),
                ),
              ]),
            ),
            Expanded(
              child: loading
                  ? const Center(child: CircularProgressIndicator())
                  : error != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.usb_off,
                                      size: 52, color: kGold),
                                  const SizedBox(height: 12),
                                  Text(error!,
                                      textAlign: TextAlign.center),
                                  const SizedBox(height: 14),
                                  FilledButton.icon(
                                    icon: const Icon(Icons.refresh),
                                    label: const Text('Reintentar'),
                                    autofocus: true,
                                    onPressed: _load,
                                  ),
                                ]),
                          ),
                        )
                      : entries.isEmpty
                          ? const Center(
                              child: Text('Esta carpeta de la USB está vacía'))
                          : RefreshIndicator(
                              onRefresh: _load,
                              child: ListView.builder(
                                physics:
                                    const AlwaysScrollableScrollPhysics(),
                                itemCount: entries.length,
                                itemBuilder: (_, i) {
                                  final entry = entries[i];
                                  return Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 10, vertical: 4),
                                    child: FocusCard(
                                      autofocus: i == 0,
                                      onTap: () => _openEntry(entry),
                                      onLong: () => _menu(entry),
                                      child: Row(children: [
                                        Icon(
                                          entry.dir
                                              ? Icons.folder
                                              : Icons.insert_drive_file,
                                          color: entry.dir
                                              ? kFolder
                                              : kCyan,
                                          size: 36,
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(entry.name,
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis),
                                              Text(
                                                entry.dir
                                                    ? 'Carpeta'
                                                    : fmtSize(entry.size),
                                                style: const TextStyle(
                                                    color: Colors.white54,
                                                    fontSize: 12),
                                              ),
                                            ],
                                          ),
                                        ),
                                        IconButton(
                                          icon: const Icon(Icons.more_vert),
                                          tooltip: 'Opciones',
                                          onPressed: () => _menu(entry),
                                        ),
                                      ]),
                                    ),
                                  );
                                },
                              ),
                            ),
            ),
            const Padding(
              padding: EdgeInsets.only(bottom: 10),
              child: Text('⚡ By Mauricio Flores ⚡',
                  style: TextStyle(
                      color: kCyan, fontWeight: FontWeight.w700)),
            ),
          ]),
        ),
      ),
    );
  }
}
