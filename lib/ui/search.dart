// MauriExplorerAr — Fase 2: búsqueda global en tiempo real.
// Índice en caché persistido en Store (se usa al instante y se
// reconstruye en segundo plano), filtros por tipo/tamaño/fecha/
// ubicación, ámbito carpeta actual o global, selección múltiple y
// menú completo idéntico al de Descargas/explorador: abrir, abrir
// con, copiar, mover, renombrar, eliminar, comprimir, propiedades,
// ir a su carpeta y compartir (hoja propia PasaArchivos/Android).
// En TV, mantener pulsado OK abre el mismo menú que la pulsación
// larga táctil. Creado por Mauricio Flores.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/services.dart';
import '../domain/models.dart';
import 'archives.dart';
import 'explorer.dart';
import 'network.dart';
import 'theme.dart';
import 'thumb.dart';
import 'viewers.dart';

class _Idx {
  final String path;
  final int size;
  final int modifiedMs;
  final bool isDir;
  const _Idx(this.path, this.size, this.modifiedMs, this.isDir);
  String get name =>
      path.split('/').where((e) => e.isNotEmpty).lastOrNull ?? path;
  String get ext =>
      name.contains('.') ? name.split('.').last.toLowerCase() : '';
  DateTime get modified => DateTime.fromMillisecondsSinceEpoch(modifiedMs);
}

enum _TypeFilter { all, images, videos, audio, docs, apk, archives, folders }

enum _SizeFilter { any, small, medium, large, huge }

enum _DateFilter { any, today, week, month, year }

/// Fila apta para TV: OK corto = tocar, OK mantenido = pulsación larga.
class TvRow extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLong;
  const TvRow({super.key, required this.child, this.onTap, this.onLong});
  @override
  State<TvRow> createState() => _TvRowState();
}

class _TvRowState extends State<TvRow> {
  bool _focused = false;
  DateTime? _downAt;
  bool _longFired = false;

  bool _isOk(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.select ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.gameButtonA;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.contextMenu &&
        event is KeyDownEvent) {
      widget.onLong?.call();
      return KeyEventResult.handled;
    }
    if (!_isOk(event.logicalKey)) return KeyEventResult.ignored;
    if (event is KeyDownEvent) {
      _downAt = DateTime.now();
      _longFired = false;
      return KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent) {
      if (!_longFired &&
          _downAt != null &&
          DateTime.now().difference(_downAt!).inMilliseconds > 550) {
        _longFired = true;
        widget.onLong?.call();
      }
      return KeyEventResult.handled;
    }
    if (event is KeyUpEvent) {
      if (!_longFired) widget.onTap?.call();
      _downAt = null;
      _longFired = false;
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      onFocusChange: (v) => setState(() => _focused = v),
      onKeyEvent: _onKey,
      child: GestureDetector(
        onTap: widget.onTap,
        onLongPress: widget.onLong,
        child: AnimatedScale(
          scale: _focused ? 1.03 : 1,
          duration: const Duration(milliseconds: 140),
          child: Container(
            decoration: card3d(focused: _focused),
            padding: const EdgeInsets.all(12),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// Búsqueda global / en carpeta actual.
class SearchScreen extends StatefulWidget {
  /// Carpeta actual desde la que se abrió (ámbito inicial si se pasa).
  final String? currentFolder;
  const SearchScreen({super.key, this.currentFolder});
  @override
  State<SearchScreen> createState() => _SearchState();
}

class _SearchState extends State<SearchScreen> {
  final queryCtrl = TextEditingController();
  Timer? _debounce;
  String query = '';
  late bool globalScope;
  String? folderScope;
  List<_Idx> index = [];
  List<_Idx> results = [];
  bool building = false;
  int scanned = 0;
  String indexInfo = '';
  int _buildGeneration = 0;
  final Set<String> selected = {};

  _TypeFilter typeFilter = _TypeFilter.all;
  _SizeFilter sizeFilter = _SizeFilter.any;
  _DateFilter dateFilter = _DateFilter.any;
  String locationFilter = ''; // prefijo de ruta, '' = todas

  String get _root =>
      folderScope ?? widget.currentFolder ?? kStorageRoot;

  /// Raíces del ámbito: global = todas las unidades (interno y SD/USB),
  /// no solo la memoria interna.
  Future<List<String>> _scopeRoots() async {
    if (!globalScope) return [_root];
    final roots = await storageRoots();
    final out = <String>[];
    for (final (path, label) in roots) {
      if (label == 'Descargas') continue;
      if (!out.contains(path)) out.add(path);
    }
    return out.isEmpty ? [kStorageRoot] : out;
  }

  String _cacheKey(List<String> roots) => roots.join('|');

  @override
  void initState() {
    super.initState();
    folderScope = widget.currentFolder;
    globalScope = widget.currentFolder == null;
    _loadCacheThenBuild();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    queryCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadCacheThenBuild() async {
    final roots = await _scopeRoots();
    final key = _cacheKey(roots);
    final store = await Store.load();
    final caches = (store['searchIndexes'] as Map?)?.cast<String, dynamic>();
    final cache = caches?[key] as Map<String, dynamic>?;
    if (cache != null) {
      final entries = (cache['entries'] as List?) ?? [];
      index = entries.map((e) {
        final l = (e as List).cast<dynamic>();
        return _Idx(l[0] as String, (l[1] as num).toInt(),
            (l[2] as num).toInt(), l[3] == 1);
      }).toList();
      final builtAt = (cache['builtAt'] as num?)?.toInt() ?? 0;
      final ageMin =
          (DateTime.now().millisecondsSinceEpoch - builtAt) ~/ 60000;
      indexInfo = 'Índice en caché (hace $ageMin min): ${index.length} '
          'elementos · actualizando…';
      _applyFilters();
      if (mounted) setState(() {});
    }
    // Reconstruir siempre en segundo plano: la caché da resultados al
    // instante y el escaneo los pone al día (antes una caché de menos
    // de 6 h ocultaba los archivos nuevos).
    _buildIndex();
  }

  Future<void> _buildIndex() async {
    final generation = ++_buildGeneration;
    final roots = await _scopeRoots();
    final root = _cacheKey(roots);
    if (!mounted) return;
    setState(() {
      building = true;
      scanned = 0;
    });
    final fresh = <_Idx>[];
    final stack = <String>[...roots];
    const cap = 60000;
    while (stack.isNotEmpty && fresh.length < cap) {
      if (generation != _buildGeneration || !mounted) return;
      final dir = stack.removeLast();
      List<FileSystemEntity> entities;
      try {
        entities = await Directory(dir).list(followLinks: false).toList();
      } catch (_) {
        continue;
      }
      for (final e in entities) {
        if (e.path == kAppDataDir) continue;
        try {
          final st = await e.stat();
          final isDir = e is Directory;
          fresh.add(_Idx(e.path, isDir ? 0 : st.size,
              st.modified.millisecondsSinceEpoch, isDir));
          if (isDir) stack.add(e.path);
        } catch (_) {}
        if (fresh.length >= cap) break;
      }
      scanned = fresh.length;
      // Actualización en tiempo real sin bloquear la interfaz.
      if (scanned % 2000 < 500) {
        index = List.of(fresh);
        _applyFilters();
        if (mounted) setState(() {});
        await Future<void>.delayed(Duration.zero);
      }
    }
    if (generation != _buildGeneration || !mounted) return;
    index = fresh;
    _applyFilters();
    setState(() {
      building = false;
      indexInfo = 'Índice: ${index.length} elementos'
          '${fresh.length >= cap ? ' (límite alcanzado)' : ''}';
    });
    // Guardar caché en Store por ámbito (compacta: [ruta, tamaño,
    // fecha, esCarpeta]); alternar Global/Carpeta no borra la otra.
    try {
      final store = await Store.load();
      final caches =
          (store['searchIndexes'] as Map?)?.cast<String, dynamic>() ?? {};
      caches[root] = {
        'root': root,
        'builtAt': DateTime.now().millisecondsSinceEpoch,
        'entries': fresh
            .map((e) => [e.path, e.size, e.modifiedMs, e.isDir ? 1 : 0])
            .toList(),
      };
      store['searchIndexes'] = caches;
      await Store.save(store);
    } catch (_) {}
  }

  Map<String, int> _dirSizes = {};

  bool _matches(_Idx e) {
    if (locationFilter.isNotEmpty &&
        e.path != locationFilter &&
        !e.path.startsWith('$locationFilter/')) {
      return false;
    }
    switch (typeFilter) {
      case _TypeFilter.all:
        break;
      case _TypeFilter.images:
        if (!imageExts.contains(e.ext)) return false;
        break;
      case _TypeFilter.videos:
        if (!videoExts.contains(e.ext)) return false;
        break;
      case _TypeFilter.audio:
        if (!audioExts.contains(e.ext)) return false;
        break;
      case _TypeFilter.docs:
        if (!docExts.contains(e.ext)) return false;
        break;
      case _TypeFilter.apk:
        if (e.ext != 'apk') return false;
        break;
      case _TypeFilter.archives:
        if (!archiveExts.contains(e.ext)) return false;
        break;
      case _TypeFilter.folders:
        if (!e.isDir) return false;
        break;
    }
    {
      // El filtro de tamaño también aplica a carpetas (tamaño según índice).
      final effSize = e.isDir ? (_dirSizes[e.path] ?? 0) : e.size;
      switch (sizeFilter) {
        case _SizeFilter.any:
          break;
        case _SizeFilter.small:
          if (effSize >= 1024 * 1024) return false;
          break;
        case _SizeFilter.medium:
          if (effSize < 1024 * 1024 || effSize >= 10 * 1024 * 1024) {
            return false;
          }
          break;
        case _SizeFilter.large:
          if (effSize < 10 * 1024 * 1024 || effSize >= 100 * 1024 * 1024) {
            return false;
          }
          break;
        case _SizeFilter.huge:
          if (effSize < 100 * 1024 * 1024) return false;
          break;
      }
    }
    if (dateFilter != _DateFilter.any) {
      final now = DateTime.now();
      final limit = switch (dateFilter) {
        _DateFilter.today => DateTime(now.year, now.month, now.day),
        _DateFilter.week => now.subtract(const Duration(days: 7)),
        _DateFilter.month => now.subtract(const Duration(days: 30)),
        _DateFilter.year => now.subtract(const Duration(days: 365)),
        _DateFilter.any => DateTime(1970),
      };
      if (e.modified.isBefore(limit)) return false;
    }
    if (query.isEmpty) return true;
    final name = e.name.toLowerCase();
    final path = e.path.toLowerCase();
    for (final token in query.toLowerCase().split(RegExp(r'\s+'))) {
      if (token.isEmpty) continue;
      if (!name.contains(token) && !path.contains(token)) return false;
    }
    return true;
  }

  void _applyFilters() {
    _dirSizes = {};
    for (final x in index) {
      if (x.isDir) continue;
      var parent = x.path;
      while (parent.contains('/')) {
        parent = parent.substring(0, parent.lastIndexOf('/'));
        _dirSizes[parent] = (_dirSizes[parent] ?? 0) + x.size;
      }
    }
    final q = query.toLowerCase();
    results = index.where(_matches).toList();
    results.sort((a, b) {
      if (q.isNotEmpty) {
        final aStarts = a.name.toLowerCase().startsWith(q) ? 0 : 1;
        final bStarts = b.name.toLowerCase().startsWith(q) ? 0 : 1;
        if (aStarts != bStarts) return aStarts - bStarts;
      }
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return b.modifiedMs.compareTo(a.modifiedMs);
    });
  }

  void _onQuery(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 150), () {
      query = value;
      _applyFilters();
      if (mounted) setState(() {});
    });
  }

  Future<FileItem?> _toItem(_Idx e) async {
    try {
      final entity = e.isDir ? Directory(e.path) : File(e.path);
      return FileItem(entity, await entity.stat());
    } catch (_) {
      return null;
    }
  }

  Future<void> _open(_Idx e) async {
    if (e.isDir) {
      await Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => ExplorerScreen(title: e.name, path: e.path)));
      return;
    }
    final item = await _toItem(e);
    if (item == null || !mounted) {
      _msg('Ya no existe: ${e.path}');
      return;
    }
    Widget? viewer;
    if (isBrowsableArchive(e.path) || isUnsupportedArchive(e.path)) {
      viewer = ArchiveScreen(path: e.path);
    } else if (imageExts.contains(e.ext)) {
      final parent = File(e.path).parent.path;
      final siblings = index
          .where((x) =>
              !x.isDir &&
              imageExts.contains(x.ext) &&
              File(x.path).parent.path == parent)
          .toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      final items = <FileItem>[];
      for (final x in siblings) {
        final it = await _toItem(x);
        if (it != null) items.add(it);
      }
      if (items.isEmpty) items.add(item);
      final at = items.indexWhere((x) => x.path == e.path);
      viewer = ImageViewer(items: items, index: at < 0 ? 0 : at);
    } else if (videoExts.contains(e.ext)) {
      viewer = VideoViewer(item: item);
    } else if (audioExts.contains(e.ext)) {
      viewer = AudioViewer(items: [item], index: 0);
    } else if (e.ext == 'pdf') {
      viewer = PdfViewer(item: item);
    } else if (e.ext == 'apk') {
      viewer = ApkViewer(item: item);
    } else if ({'txt', 'md', 'json', 'xml', 'csv', 'log'}.contains(e.ext)) {
      viewer = TextViewer(item: item);
    }
    if (viewer != null) {
      await Navigator.push(context, MaterialPageRoute(builder: (_) => viewer!));
    } else {
      await Native.openWith(e.path, '*/*');
    }
  }

  void _msg(String m) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
    }
  }

  List<String> _targets(_Idx e) =>
      selected.contains(e.path) ? selected.toList() : [e.path];

  /// Menú ⋮ de cada resultado: las opciones que corresponden según el
  /// tipo de elemento, igual que en el explorador (antes era genérico:
  /// «Abrir con…» en carpetas, comprimidos sin extraer, APK sin
  /// Instalar y sin aviso si «Abrir con…» fallaba).
  Future<void> _menu(_Idx e) async {
    _menuFirst = true;
    final targets = _targets(e);
    final multi = targets.length > 1;
    final inSel = selected.contains(e.path);
    final fav = Favorites.contains(e.path);
    final isArchive = !e.isDir && archiveExts.contains(e.ext);
    final canExtract = isArchive && isBrowsableArchive(e.path);
    final isApk = !e.isDir && e.ext == 'apk';
    final openLabel = e.isDir
        ? 'Abrir carpeta'
        : isArchive
            ? 'Explorar comprimido'
            : isApk
                ? 'Información y permisos'
                : imageExts.contains(e.ext)
                    ? 'Abrir imagen'
                    : videoExts.contains(e.ext)
                        ? 'Reproducir vídeo'
                        : audioExts.contains(e.ext)
                            ? 'Reproducir audio'
                            : e.ext == 'pdf'
                                ? 'Abrir PDF'
                                : 'Abrir';
    final openIcon = e.isDir
        ? Icons.folder_open
        : isArchive
            ? Icons.folder_zip
            : isApk
                ? Icons.android
                : imageExts.contains(e.ext)
                    ? Icons.image
                    : videoExts.contains(e.ext)
                        ? Icons.play_circle_fill
                        : audioExts.contains(e.ext)
                            ? Icons.music_note
                            : e.ext == 'pdf'
                                ? Icons.picture_as_pdf
                                : Icons.open_in_new;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (c) => ElectricMenuSheet(
        title: multi ? '${targets.length} elementos seleccionados' : e.name,
        subtitle: multi ? e.name : e.path,
        children: [
          _mi(c, openIcon, multi ? '$openLabel (solo este)' : openLabel,
              () => _open(e)),
          if (isApk && !multi)
            _mi(c, Icons.install_mobile, 'Instalar', () async {
              try {
                await Native.installApk(e.path);
              } catch (err) {
                _msg('No se pudo iniciar la instalación: $err');
              }
            }),
          if (canExtract && !multi) ...[
            _mi(c, Icons.unarchive, 'Extraer aquí', () async {
              if (await extractArchiveTo(context, e.path, 'here')) {
                _buildIndex();
              }
            }),
            _mi(c, Icons.create_new_folder, 'Extraer en carpeta nueva',
                () async {
              if (await extractArchiveTo(context, e.path, 'new')) {
                _buildIndex();
              }
            }),
            _mi(c, Icons.drive_file_move, 'Extraer en otra ruta…', () async {
              if (await extractArchiveTo(context, e.path, 'pick')) {
                _buildIndex();
              }
            }),
          ],
          if (!e.isDir && !multi)
            _mi(c, Icons.apps, 'Abrir con…', () async {
              if (!await Native.openWith(e.path, '*/*')) {
                _msg('Ninguna app puede abrir ${e.name}');
              }
            }),
          _mi(c, Icons.copy, multi ? 'Copiar ${targets.length} a…' : 'Copiar a…',
              () => _copyMove(targets, move: false)),
          _mi(c, Icons.content_cut,
              multi ? 'Mover ${targets.length} a…' : 'Mover a…',
              () => _copyMove(targets, move: true)),
          _mi(c, Icons.share, multi ? 'Compartir ${targets.length}' : 'Compartir',
              () => showShareSheet(context, targets)),
          _mi(c, Icons.archive,
              multi ? 'Comprimir ${targets.length} a ZIP' : 'Comprimir a ZIP',
              () async {
            final zip = await compressToZip(context, targets);
            if (zip != null) _buildIndex();
          }),
          if (!multi)
            _mi(c, Icons.drive_file_rename_outline, 'Renombrar',
                () => _rename(e)),
          _mi(
              c,
              fav ? Icons.star : Icons.star_border,
              multi
                  ? (targets.every((p) => Favorites.contains(p))
                      ? 'Quitar ${targets.length} de favoritos'
                      : 'Añadir ${targets.length} a favoritos')
                  : (fav ? 'Quitar de favoritos' : 'Añadir a favoritos'),
              () async {
            try {
              if (multi) {
                if (targets.every((p) => Favorites.contains(p))) {
                  await Favorites.removeAll(targets);
                  _msg('Quitados de favoritos');
                } else {
                  await Favorites.addAll(targets);
                  _msg('Añadidos a favoritos ⭐');
                }
              } else {
                final added = await Favorites.toggle(e.path);
                _msg(added ? 'Añadido a favoritos ⭐' : 'Quitado de favoritos');
              }
            } catch (_) {
              _msg('No se pudo guardar el favorito');
            }
            if (mounted) setState(() {});
          }),
          _mi(
              c,
              inSel ? Icons.check_circle : Icons.radio_button_unchecked,
              inSel ? 'Quitar de la selección' : 'Seleccionar', () {
            setState(() =>
                inSel ? selected.remove(e.path) : selected.add(e.path));
          }),
          _mi(c, Icons.folder_open, 'Ir a su carpeta', () {
            Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => ExplorerScreen(
                        title: 'Carpeta', path: File(e.path).parent.path)));
          }),
          _mi(c, Icons.info,
              multi ? 'Propiedades (solo este)' : 'Propiedades', () => _props(e)),
          _mi(
              c,
              Icons.delete,
              multi
                  ? 'Eliminar ${targets.length} (papelera)'
                  : 'Eliminar (papelera)',
              () => _delete(targets)),
        ],
      ),
    );
  }

  bool _menuFirst = true;
  Widget _mi(
      BuildContext c, IconData icon, String title, VoidCallback action) {
    // Primera opción con foco al abrir: en TV el D-pad empieza ahí
    // (antes el menú de búsqueda abría sin foco inicial).
    final first = _menuFirst;
    _menuFirst = false;
    return ElectricMenuItem(
        icon: icon,
        label: title,
        autofocus: first,
        color: title.startsWith('Eliminar')
            ? kRed
            : (title.startsWith('Compartir') ? kGold : kCyan),
        onTap: () async {
          Navigator.pop(c);
          await Future<void>.delayed(const Duration(milliseconds: 280));
          action();
        },
      );
  }

  Future<void> _copyMove(List<String> targets, {required bool move}) async {
    final dest = await pickFolder(context,
        initial: File(targets.first).parent.path,
        title: move ? 'Mover a…' : 'Copiar a…',
        exclude: targets);
    if (dest == null || !mounted) return;
    var done = 0;
    var errors = 0;
    final ok =
        await runWithProgress(context, title: move ? 'Moviendo…' : 'Copiando…',
            task: (onProgress, isCancelled) async {
      for (var i = 0; i < targets.length; i++) {
        if (isCancelled()) return;
        onProgress(i / targets.length, targets[i].split('/').last);
        try {
          if (move) {
            final real = await moveEntity(targets[i], dest);
            if (real != targets[i]) await Favorites.remap(targets[i], real);
          } else {
            await copyEntity(targets[i], dest);
          }
          done++;
        } catch (_) {
          errors++;
        }
      }
      onProgress(1, 'Listo');
    });
    if (done > 0) setState(() => selected.clear());
    _msg(ok
        ? '${move ? 'Movidos' : 'Copiados'} $done de ${targets.length} a $dest'
            '${errors > 0 ? ' · $errors con error' : ''}'
        : 'Cancelado: $done de ${targets.length} '
            '${move ? 'movidos' : 'copiados'}'
            '${errors > 0 ? ' · $errors con error' : ''}');
    _buildIndex();
  }

  Future<void> _delete(List<String> targets) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Eliminar'),
        content: Text('¿Mover ${targets.length} elemento(s) a la papelera de '
            'MauriExplorerAr?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Eliminar')),
        ],
      ),
    );
    if (ok != true) return;
    final removed = <String>[];
    var failed = 0;
    for (final p in targets) {
      try {
        final (dst, _) = await trashEntity(p);
        await Favorites.remap(p, dst);
        removed.add(p);
      } catch (_) {
        failed++;
      }
    }
    setState(() {
      selected.removeAll(removed);
      index.removeWhere((e) => removed.contains(e.path));
      _applyFilters();
    });
    _msg(failed == 0
        ? '${removed.length} elemento(s) movidos a la papelera'
        : '${removed.length} de ${targets.length} movidos a la papelera · '
            '$failed con error');
  }

  Future<void> _rename(_Idx e) async {
    final ctrl = TextEditingController(text: e.name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Renombrar'),
        content: TextField(controller: ctrl, autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Guardar')),
        ],
      ),
    );
    final name = ctrl.text.trim();
    if (ok != true || name.isEmpty || name == e.name) return;
    if (name.contains('/') || name.contains('\\') || name == '.' || name == '..') {
      _msg('Nombre no válido: usa un solo nombre, sin /');
      return;
    }
    final dest = '${File(e.path).parent.path}/$name';
    if (await FileSystemEntity.type(dest) != FileSystemEntityType.notFound) {
      _msg('Ya existe un elemento con ese nombre en la carpeta');
      return;
    }
    try {
      if (e.isDir) {
        await Directory(e.path).rename(dest);
      } else {
        await File(e.path).rename(dest);
      }
      if (selected.remove(e.path)) selected.add(dest);
      await Favorites.remap(e.path, dest);
      _buildIndex();
    } catch (err) {
      _msg('No se pudo renombrar: $err');
    }
  }

  Future<void> _props(_Idx e) async {
    var size = e.size;
    if (e.isDir) {
      size = index
          .where((x) => !x.isDir && x.path.startsWith('${e.path}/'))
          .fold(0, (s, x) => s + x.size);
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(e.name),
        content: Text('Ruta: ${e.path}\n'
            'Tipo: ${e.isDir ? 'Carpeta' : e.ext}\n'
            'Tamaño: ${fmtSize(size)}${e.isDir ? ' (según índice)' : ''}\n'
            'Modificado: ${e.modified}'),
        actions: [
          FilledButton(
              onPressed: () => Navigator.pop(c), child: const Text('Cerrar')),
        ],
      ),
    );
  }

  IconData _icon(_Idx e) {
    if (e.isDir) return Icons.folder;
    if (imageExts.contains(e.ext)) return Icons.image;
    if (videoExts.contains(e.ext)) return Icons.movie;
    if (audioExts.contains(e.ext)) return Icons.music_note;
    if (e.ext == 'pdf') return Icons.picture_as_pdf;
    if (e.ext == 'apk') return Icons.android;
    if (archiveExts.contains(e.ext)) return Icons.archive;
    if (docExts.contains(e.ext)) return Icons.description;
    return Icons.insert_drive_file;
  }

  Future<void> _filtersSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: kCard2,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(
        builder: (c, setSheet) {
          void update(VoidCallback f) {
            f();
            _applyFilters();
            setSheet(() {});
            setState(() {});
          }

          Widget chips<T>(String label, List<(T, String)> options, T value,
              void Function(T) onPick) {
            return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 14, bottom: 6),
                    child: Text(label,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final o in options)
                      ChoiceChip(
                        label: Text(o.$2),
                        selected: value == o.$1,
                        onSelected: (_) => update(() => onPick(o.$1)),
                      ),
                  ]),
                ]);
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: SingleChildScrollView(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Filtros',
                          style: TextStyle(
                              fontSize: 19, fontWeight: FontWeight.bold)),
                      chips<_TypeFilter>(
                          'Tipo',
                          const [
                            (_TypeFilter.all, 'Todo'),
                            (_TypeFilter.images, 'Imágenes'),
                            (_TypeFilter.videos, 'Vídeos'),
                            (_TypeFilter.audio, 'Audio'),
                            (_TypeFilter.docs, 'Documentos'),
                            (_TypeFilter.apk, 'APK'),
                            (_TypeFilter.archives, 'Comprimidos'),
                            (_TypeFilter.folders, 'Carpetas'),
                          ],
                          typeFilter,
                          (v) => typeFilter = v),
                      chips<_SizeFilter>(
                          'Tamaño',
                          const [
                            (_SizeFilter.any, 'Cualquiera'),
                            (_SizeFilter.small, 'Menos de 1 MB'),
                            (_SizeFilter.medium, '1 – 10 MB'),
                            (_SizeFilter.large, '10 – 100 MB'),
                            (_SizeFilter.huge, 'Más de 100 MB'),
                          ],
                          sizeFilter,
                          (v) => sizeFilter = v),
                      chips<_DateFilter>(
                          'Fecha',
                          const [
                            (_DateFilter.any, 'Cualquiera'),
                            (_DateFilter.today, 'Hoy'),
                            (_DateFilter.week, 'Última semana'),
                            (_DateFilter.month, 'Último mes'),
                            (_DateFilter.year, 'Último año'),
                          ],
                          dateFilter,
                          (v) => dateFilter = v),
                      chips<String>(
                          'Ubicación',
                          [
                            ('', 'Todas'),
                            ('$kStorageRoot/Download', 'Descargas'),
                            ('$kStorageRoot/DCIM', 'DCIM / Cámara'),
                            ('$kStorageRoot/Pictures', 'Imágenes'),
                            ('$kStorageRoot/Movies', 'Películas'),
                            ('$kStorageRoot/Music', 'Música'),
                            ('$kStorageRoot/Documents', 'Documentos'),
                            (
                              '$kStorageRoot/Android/media/com.whatsapp',
                              'WhatsApp'
                            ),
                          ],
                          locationFilter,
                          (v) => locationFilter = v),
                      const SizedBox(height: 18),
                      FilledButton(
                        onPressed: () => Navigator.pop(c),
                        child: Text('Ver ${results.length} resultado(s)'),
                      ),
                    ]),
              ),
            ),
          );
        },
      ),
    );
  }

  bool get _hasFilters =>
      typeFilter != _TypeFilter.all ||
      sizeFilter != _SizeFilter.any ||
      dateFilter != _DateFilter.any ||
      locationFilter.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final shown = results.take(500).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Buscar'),
        actions: [
          IconButton(
            icon: Badge(
              isLabelVisible: _hasFilters,
              child: const Icon(Icons.filter_list),
            ),
            tooltip: 'Filtros',
            onPressed: _filtersSheet,
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Reconstruir índice',
            onPressed: building ? null : _buildIndex,
          ),
        ],
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
          child: TextField(
            controller: queryCtrl,
            autofocus: MediaQuery.sizeOf(context).width < 900,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search, color: kCyan),
              hintText: 'Buscar archivos y carpetas…',
              suffixIcon: queryCtrl.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _debounce?.cancel();
                        queryCtrl.clear();
                        query = '';
                        _applyFilters();
                        setState(() {});
                      },
                    ),
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
            ),
            onChanged: (v) {
              setState(() {});
              _onQuery(v);
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Row(children: [
            ChoiceChip(
              label: const Text('Global'),
              selected: globalScope,
              onSelected: (_) {
                if (globalScope) return;
                setState(() => globalScope = true);
                _loadCacheThenBuild();
              },
            ),
            const SizedBox(width: 8),
            ChoiceChip(
              label: Text(folderScope == null
                  ? 'Carpeta actual'
                  : 'En ${folderScope!.split('/').last}'),
              selected: !globalScope,
              onSelected: (_) async {
                final picked = await pickFolder(context,
                    initial: folderScope ?? kStorageRoot,
                    title: 'Buscar en carpeta…');
                if (picked == null) return;
                folderScope = picked;
                setState(() => globalScope = false);
                _loadCacheThenBuild();
              },
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                building ? 'Indexando… $scanned elementos' : indexInfo,
                textAlign: TextAlign.right,
                style: const TextStyle(color: Colors.white54, fontSize: 12),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ]),
        ),
        if (building) const LinearProgressIndicator(color: kCyan),
        if (selected.isNotEmpty)
          SelectionActionBar(
            count: selected.length,
            onClear: () => setState(() => selected.clear()),
            actions: [
              SelAction(Icons.delete, 'Eliminar',
                  () => _delete(selected.toList()), color: kRed),
              SelAction(Icons.copy, 'Copiar',
                  () => _copyMove(selected.toList(), move: false)),
              SelAction(Icons.content_cut, 'Mover',
                  () => _copyMove(selected.toList(), move: true)),
              SelAction(Icons.share, 'Compartir',
                  () => showShareSheet(context, selected.toList()),
                  color: kGold),
              SelAction(Icons.archive, 'Comprimir', () async {
                final zip = await compressToZip(context, selected.toList());
                if (zip != null) _buildIndex();
              }),
              if (selected.length == 1)
                SelAction(Icons.drive_file_rename_outline, 'Renombrar', () {
                  final e = index.where((x) => x.path == selected.first).firstOrNull;
                  if (e != null) _rename(e);
                }),
              SelAction(Icons.info, 'Propiedades', () {
                final sel = index.where((x) => selected.contains(x.path)).toList();
                if (sel.length == 1) { _props(sel.first); return; }
                final total = sel.where((x) => !x.isDir)
                    .fold<int>(0, (a, x) => a + x.size);
                showDialog<void>(context: context, builder: (c) => AlertDialog(
                  title: Text('${sel.length} elementos'),
                  content: Text('Carpetas: ${sel.where((x) => x.isDir).length}\n'
                      'Archivos: ${sel.where((x) => !x.isDir).length}\n'
                      'Tamaño total: ${fmtSize(total)}'),
                  actions: [FilledButton(onPressed: () => Navigator.pop(c),
                      child: const Text('Cerrar'))],
                ));
              }),
              SelAction(Icons.select_all, 'Seleccionar mostrados',
                  () => setState(
                      () => selected.addAll(shown.map((e) => e.path))),
                  color: kGreen),
            ],
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              results.length > shown.length
                  ? '${results.length} resultados (mostrando ${shown.length})'
                  : '${results.length} resultado(s)',
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
        ),
        Expanded(
          child: shown.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(
                        building
                            ? 'Indexando y buscando…'
                            : index.isEmpty
                                ? 'El índice está vacío. Puede faltar el '
                                    'permiso de acceso a todos los archivos.'
                                : 'Sin resultados. Prueba otro texto o '
                                    'quita filtros.',
                        textAlign: TextAlign.center,
                      ),
                      if (!building && index.isEmpty) ...[
                        const SizedBox(height: 14),
                        FilledButton.icon(
                          icon: const Icon(Icons.refresh),
                          label: const Text('Reconstruir índice'),
                          onPressed: _buildIndex,
                        ),
                      ],
                    ]),
                  ))
              : ListView.builder(
                  cacheExtent: 900,
                  addAutomaticKeepAlives: false,
                  itemCount: shown.length,
                  itemBuilder: (_, i) {
                    final e = shown[i];
                    final sel = selected.contains(e.path);
                    return Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      child: TvRow(
                        onTap: () {
                          if (selected.isNotEmpty) {
                            setState(() => sel
                                ? selected.remove(e.path)
                                : selected.add(e.path));
                          } else {
                            _open(e);
                          }
                        },
                        onLong: () {
                          if (!sel) setState(() => selected.add(e.path));
                          _menu(e);
                        },
                        child: Row(children: [
                          FileThumb(
                              path: e.path,
                              name: e.name,
                              ext: e.ext,
                              isDir: e.isDir,
                              sizeBytes: e.size,
                              modifiedMs: e.modifiedMs,
                              size: 52),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(e.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w600)),
                                  Text(
                                    e.isDir
                                        ? 'Carpeta · ${e.path}'
                                        : '${fmtSize(e.size)} · '
                                            '${e.modified.toString().split(' ').first} · '
                                            '${File(e.path).parent.path}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        color: Colors.white70, fontSize: 12),
                                  ),
                                ]),
                          ),
                          if (Favorites.contains(e.path))
                            const Icon(Icons.star, color: kGold),
                          if (sel)
                            const Icon(Icons.check_circle, color: kGreen),
                          ExcludeFocus(
                            child: IconButton(
                              icon: const Icon(Icons.more_vert),
                              onPressed: () => _menu(e),
                            ),
                          ),
                        ]),
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}
