// MauriExplorerAr — Fase 2: archivos comprimidos.
// Explorar ZIP/TAR/GZ/BZ2/XZ por dentro como si fuera una carpeta,
// extraer (aquí / carpeta nueva / ruta elegida) con progreso y
// cancelación, contraseña en ZIP cifrado y comprimir selección a ZIP.
// RAR y 7z: el paquete `archive` no los soporta; se avisa con claridad
// y se ofrece abrir con otra app. Creado por Mauricio Flores.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter/material.dart';

import '../data/services.dart';
import '../data/usb_direct.dart';
import '../domain/models.dart';
import 'theme.dart';
import 'viewers.dart';

String get kStorageRoot => primaryRoot;
const String kAppDataDir = '/storage/emulated/0/.MauriExplorerAr';
String get kDownloadsDir => '$primaryRoot/Download/MauriExplorerAr';

/// ¿Es un formato que esta pantalla sabe abrir por dentro?
bool isBrowsableArchive(String path) {
  final n = path.toLowerCase();
  return n.endsWith('.zip') ||
      n.endsWith('.jar') ||
      n.endsWith('.tar') ||
      n.endsWith('.tar.gz') ||
      n.endsWith('.tgz') ||
      n.endsWith('.tar.bz2') ||
      n.endsWith('.tbz2') ||
      n.endsWith('.tar.xz') ||
      n.endsWith('.txz') ||
      n.endsWith('.gz') ||
      n.endsWith('.bz2') ||
      n.endsWith('.xz');
}

bool isUnsupportedArchive(String path) {
  final n = path.toLowerCase();
  return n.endsWith('.rar') || n.endsWith('.7z');
}

String _base(String p) =>
    p.split('/').where((e) => e.isNotEmpty).lastOrNull ?? p;

String _stem(String name) {
  final n = name.toLowerCase();
  for (final suf in ['.tar.gz', '.tar.bz2', '.tar.xz']) {
    if (n.endsWith(suf)) return name.substring(0, name.length - suf.length);
  }
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

/// Entrada ya normalizada de un comprimido (ruta con '/').
class _Entry {
  final String path; // ruta interna completa, sin '/' inicial
  final bool isFile;
  final int size;
  final ArchiveFile? file; // null en carpetas implícitas
  const _Entry(this.path, this.isFile, this.size, this.file);
  String get name => path.split('/').last;
}

/// Decodifica el comprimido. Lanza si está cifrado con contraseña
/// incorrecta/ausente o si el formato no se reconoce.
List<_Entry> _decode(String path, String? password) {
  final n = path.toLowerCase();
  Archive archive;
  if (n.endsWith('.zip') || n.endsWith('.jar')) {
    // Streaming desde disco: no cargar el ZIP entero en memoria.
    archive = ZipDecoder()
        .decodeBuffer(InputFileStream(path), password: password);
  } else if (n.endsWith('.tar.gz') || n.endsWith('.tgz')) {
    archive = TarDecoder().decodeBytes(
        GZipDecoder().decodeBuffer(InputFileStream(path)));
  } else if (n.endsWith('.tar.bz2') || n.endsWith('.tbz2')) {
    archive = TarDecoder().decodeBytes(
        BZip2Decoder().decodeBuffer(InputFileStream(path)));
  } else if (n.endsWith('.tar.xz') || n.endsWith('.txz')) {
    archive = TarDecoder().decodeBytes(
        XZDecoder().decodeBuffer(InputFileStream(path)));
  } else if (n.endsWith('.tar')) {
    archive = TarDecoder().decodeBuffer(InputFileStream(path));
  } else if (n.endsWith('.gz') || n.endsWith('.bz2') || n.endsWith('.xz')) {
    final bytes = File(path).readAsBytesSync();
    // Un solo archivo comprimido: se presenta como carpeta con 1 archivo.
    final data = n.endsWith('.gz')
        ? GZipDecoder().decodeBytes(bytes)
        : n.endsWith('.bz2')
            ? BZip2Decoder().decodeBytes(bytes)
            : XZDecoder().decodeBytes(bytes);
    final inner = _stem(_base(path));
    final f = ArchiveFile(inner, data.length, data);
    return [_Entry(inner, true, data.length, f)];
  } else {
    throw const FormatException('Formato no soportado');
  }
  final out = <_Entry>[];
  final seenDirs = <String>{};
  for (final f in archive.files) {
    var name = f.name.replaceAll('\\', '/');
    while (name.startsWith('/')) {
      name = name.substring(1);
    }
    // Normalizar segmentos '.' y vacíos (a/./b, a//b invisibles antes).
    name = name
        .split('/')
        .where((seg) => seg.isNotEmpty && seg != '.')
        .join('/');
    if (name.isEmpty) continue;
    final isDir = !f.isFile || f.name.endsWith('/');
    final clean = name;
    // Carpetas implícitas de la ruta.
    final parts = clean.split('/');
    for (var i = 1; i < parts.length; i++) {
      final dir = parts.take(i).join('/');
      if (seenDirs.add(dir)) out.add(_Entry(dir, false, 0, null));
    }
    if (isDir) {
      if (seenDirs.add(clean)) out.add(_Entry(clean, false, 0, null));
    } else {
      out.add(_Entry(clean, true, f.size, f));
    }
  }
  out.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
  return out;
}

/// Ruta destino segura dentro de [destDir] (anti zip-slip).
String? _safeJoin(String destDir, String innerPath) {
  final parts = <String>[];
  for (final p in innerPath.split('/')) {
    if (p.isEmpty || p == '.') continue;
    if (p == '..') {
      if (parts.isEmpty) return null;
      parts.removeLast();
    } else {
      parts.add(p);
    }
  }
  if (parts.isEmpty) return null;
  return '$destDir/${parts.join('/')}';
}

Future<String> _uniquePath(String path) async {
  if (await FileSystemEntity.type(path) == FileSystemEntityType.notFound) {
    return path;
  }
  final dir = File(path).parent.path;
  final name = _base(path);
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  var i = 1;
  while (true) {
    final candidate = '$dir/$stem ($i)$ext';
    if (await FileSystemEntity.type(candidate) ==
        FileSystemEntityType.notFound) {
      return candidate;
    }
    i++;
  }
}

/// Diálogo de progreso con cancelación, reutilizable en esta fase.
/// [task] recibe un callback de progreso (0..1, texto) y una función
/// para saber si el usuario canceló. Devuelve true si terminó bien.
Future<bool> runWithProgress(
  BuildContext context, {
  required String title,
  required Future<void> Function(
          void Function(double fraction, String label) onProgress,
          bool Function() isCancelled)
      task,
}) async {
  var cancelled = false;
  var fraction = 0.0;
  var label = 'Preparando…';
  StateSetter? setDialogState;
  var finished = false;
  var ok = false;
  var started = false;

  Future<void> run(BuildContext dialogContext) async {
    if (started) return;
    started = true;
    try {
      await task((f, l) {
        fraction = f.clamp(0, 1);
        label = l;
        setDialogState?.call(() {});
      }, () => cancelled);
      ok = !cancelled;
    } catch (e) {
      label = 'Error: $e';
      setDialogState?.call(() {});
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    finished = true;
    if (dialogContext.mounted) Navigator.of(dialogContext).pop();
  }

  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (c) => StatefulBuilder(
      builder: (c, setState) {
        setDialogState = setState;
        // Arrancar la tarea solo cuando el diálogo ya existe: antes
        // una tarea muy rápida hacía pop sobre la pantalla equivocada.
        WidgetsBinding.instance.addPostFrameCallback((_) => run(c));
        // PopScope: el atrás no cierra el diálogo (antes lo cerraba y
        // el pop final cerraba la pantalla del explorador).
        return PopScope(
          canPop: false,
          child: AlertDialog(
          title: Text(title),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            LinearProgressIndicator(
                value: fraction > 0 ? fraction : null, color: kCyan),
            const SizedBox(height: 12),
            Text('$label\n${(fraction * 100).toStringAsFixed(0)} %',
                style: const TextStyle(color: Colors.white70)),
          ]),
          actions: [
            TextButton(
              onPressed: finished
                  ? null
                  : () {
                      cancelled = true;
                      label = 'Cancelando…';
                      setState(() {});
                    },
              child: const Text('Cancelar'),
            ),
          ],
          ),
        );
      },
    ),
  );
  return ok;
}

/// Fila de raíces navegables (Interno, SD/USB, Descargas) compartida
/// por los selectores de carpeta y de archivos.
class RootsChips extends StatefulWidget {
  final String current;
  final void Function(String path) onPick;
  const RootsChips({super.key, required this.current, required this.onPick});
  @override
  State<RootsChips> createState() => _RootsChipsState();
}

class _RootsChipsState extends State<RootsChips> {
  // Raíces vivas (v2.0.30): se refrescan al conectar/desconectar
  // una USB con el selector abierto; antes el futuro se creaba
  // una vez y la raíz USB muerta se quedaba en el selector.
  late Future<List<(String,String)>> _rootsFuture;
  StreamSubscription<StorageSnapshot>? _volSub;
  @override
  void initState() {
    super.initState();
    _rootsFuture = storageRoots();
    _volSub = Native.volumeEvents.listen((_) {
      if (mounted) setState(() => _rootsFuture = storageRoots());
    }, onError: (_) {});
  }
  @override
  void dispose() {
    _volSub?.cancel();
    super.dispose();
  }
  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<(String,String)>>(
      future: _rootsFuture,
      builder: (_, snap) {
        final roots = snap.data ?? const [('/storage/emulated/0','Interno')];
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(children: [
            for (final (path, label) in roots)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  avatar: Icon(
                      label.startsWith('USB directa')
                          ? Icons.usb
                          : label.startsWith('SD')
                              ? Icons.sd_storage
                              : label == 'Descargas'
                                  ? Icons.download
                                  : Icons.phone_android,
                      size: 18),
                  label: Text(label),
                  selected: widget.current == path,
                  onSelected: (_) => widget.onPick(path),
                ),
              ),
          ]),
        );
      },
    );
  }
}

/// Migas de pan navegables: cada segmento salta a esa carpeta.
/// La raíz conocida se muestra con su etiqueta (Interno, SD/USB…).
class PathCrumbs extends StatefulWidget {
  final String path;
  final void Function(String path) onPick;
  /// No mostrar migas por encima de esta ruta (papelera: no salir de ella).
  final String? minPath;
  const PathCrumbs({super.key, required this.path, required this.onPick, this.minPath});
  @override
  State<PathCrumbs> createState() => _PathCrumbsState();
}

class _PathCrumbsState extends State<PathCrumbs> {
  late Future<List<(String,String)>> _rootsFuture;
  StreamSubscription<StorageSnapshot>? _volSub;
  @override
  void initState() {
    super.initState();
    _rootsFuture = storageRoots();
    _volSub = Native.volumeEvents.listen((_) {
      if (mounted) setState(() => _rootsFuture = storageRoots());
    }, onError: (_) {});
  }
  @override
  void dispose() {
    _volSub?.cancel();
    super.dispose();
  }
  @override
  Widget build(BuildContext context) {
    final path = widget.path;
    final onPick = widget.onPick;
    return FutureBuilder<List<(String,String)>>(
      future: _rootsFuture,
      builder: (_, snap) {
        final roots = snap.data ?? const [('/storage/emulated/0','Interno')];
        (String,String)? root;
        for (final r in roots) {
          if (isInside(path, r.$1) && r.$2 != 'Descargas') {
            if (root == null || r.$1.length > root.$1.length) root = r;
          }
        }
        final crumbs = <(String,String)>[];
        if (widget.minPath != null && isInside(path, widget.minPath!)) {
          crumbs.add((widget.minPath!, widget.minPath!.split('/').last));
          var acc = widget.minPath!;
          for (final seg in path.substring(widget.minPath!.length).split('/').where((e) => e.isNotEmpty)) {
            acc = '$acc/$seg';
            crumbs.add((acc, seg));
          }
        } else if (root != null) {
          crumbs.add(root);
          var rest = path.substring(root.$1.length);
          var acc = root.$1;
          for (final seg in rest.split('/').where((e) => e.isNotEmpty)) {
            acc = '$acc/$seg';
            crumbs.add((acc, seg));
          }
        } else {
          var acc = '';
          for (final seg in path.split('/').where((e) => e.isNotEmpty)) {
            acc = '$acc/$seg';
            crumbs.add((acc, seg));
          }
        }
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(children: [
            for (var i = 0; i < crumbs.length; i++) ...[
              if (i > 0)
                const Icon(Icons.chevron_right, size: 16, color: Colors.white38),
              TextButton(
                onPressed: () => onPick(crumbs[i].$1),
                child: Text(crumbs[i].$2,
                    style: TextStyle(
                        color: i == crumbs.length - 1 ? kGold : kCyan,
                        fontWeight: i == crumbs.length - 1
                            ? FontWeight.w800
                            : FontWeight.w500)),
              ),
            ],
          ]),
        );
      },
    );
  }
}

/// ¿Se puede subir un nivel desde [path]? No en una raíz de unidad.
bool canGoUp(String path, List<(String,String)> roots) {
  if (path == '/storage' || path == '/') return false;
  if (isUsbDirectPath(path)) return usbInnerPath(path) != '/';
  for (final r in roots) {
    if (r.$2 != 'Descargas' && path == r.$1) return false;
  }
  return path.contains('/');
}

/// Selector de carpeta completo: raíces (interno, SD/USB, Descargas),
/// migas de pan, subir de nivel (botón y atrás), crear carpeta y
/// protección contra elegir una carpeta dentro de lo que se mueve.
/// Devuelve la ruta elegida o null si se cancela.
Future<String?> pickFolder(BuildContext context,
    {String? initial,
    String title = 'Elegir carpeta',
    List<String> exclude = const []}) {
  return Navigator.push<String>(
    context,
    MaterialPageRoute(
        builder: (_) => _FolderPickerScreen(
            initial: initial ?? kStorageRoot, title: title, exclude: exclude)),
  );
}

class _FolderPickerScreen extends StatefulWidget {
  final String initial;
  final String title;
  final List<String> exclude;
  const _FolderPickerScreen(
      {required this.initial, required this.title, this.exclude = const []});
  @override
  State<_FolderPickerScreen> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPickerScreen> {
  late String path;
  List<FileItem> dirs = [];
  List<(String,String)> roots = const [('/storage/emulated/0','Interno')];
  bool loading = true;
  String? error;

  StreamSubscription<StorageSnapshot>? _volSub;

  @override
  void initState() {
    super.initState();
    path = widget.initial;
    storageRoots().then((r) { if (mounted) setState(() => roots = r); });
    // USB/SD en vivo: conectar una memoria con el selector abierto la
    // hace aparecer como destino sin salir de Mover/Copiar.
    _volSub = Native.volumeEvents.listen((_) async {
      final r = await storageRoots();
      if (!mounted) return;
      setState(() => roots = r);
      // Si estabas en una USB que se desconectó, no conservar su
      // raíz muerta: volver al almacenamiento interno.
      final stillThere = r.any((root) => isInside(path, root.$1));
      if (!stillThere) {
        path = primaryRoot;
        _load();
      }
    }, onError: (_) {});
    _load();
  }

  @override
  void dispose() {
    _volSub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      if (isUsbDirectPath(path)) {
        // Destino USB directa (v2.0.31): carpetas de la memoria
        // aunque Android no la monte.
        final result = await UsbDirect.list(usbInnerPath(path));
        if (!result.ok) {
          throw StateError(result.message ??
              'No se pudo leer esta carpeta de la USB.');
        }
        dirs = result.entries
            .where((e) => e.dir)
            .map((e) => FileItem.raw(
                Directory(usbDirectPath(
                    usbInnerPath(path) == '/'
                        ? '/${e.name}'
                        : '${usbInnerPath(path)}/${e.name}')),
                size: 0,
                modified:
                    DateTime.fromMillisecondsSinceEpoch(e.modifiedMs)))
            .toList();
      } else {
        final all = await listDir(path);
        dirs = all.where((e) => e.isDir).toList();
      }
    } catch (e) {
      dirs = [];
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  void _go(String p) { path = p; _load(); }
  void _up() {
    if (!canGoUp(path, roots)) return;
    if (isUsbDirectPath(path)) {
      final inner = usbInnerPath(path);
      final parent = inner.substring(0, inner.lastIndexOf('/'));
      _go(usbDirectPath(parent.isEmpty ? '/' : parent));
    } else {
      _go(File(path).parent.path);
    }
  }

  bool get _invalid =>
      widget.exclude.any((x) => isInside(path, x));

  Future<void> _newFolder() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Nueva carpeta'),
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
    final folderName = ctrl.text.trim();
    if (ok == true && folderName.isNotEmpty) {
      if (folderName.contains('/') ||
          folderName.contains('\\') ||
          folderName == '.' ||
          folderName == '..') {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Nombre no válido: usa un solo nombre, sin /')));
        }
        return;
      }
      try {
        if (isUsbDirectPath(path)) {
          final inner = usbInnerPath(path);
          final result = await UsbDirect.mkdir(
              inner == '/' ? '/$folderName' : '$inner/$folderName');
          if (!result.ok) {
            throw StateError(
                result.message ?? 'No se pudo crear en la USB.');
          }
        } else {
          await Directory('$path/$folderName').create(recursive: true);
        }
        _load();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('No se pudo crear: $e')));
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final up = canGoUp(path, roots);
    return PopScope(
      canPop: !up,
      onPopInvokedWithResult: (didPop, _) { if (!didPop) _up(); },
      child: Scaffold(
        appBar: AppBar(title: Text(widget.title), actions: [
          IconButton(
            icon: const Icon(Icons.create_new_folder),
            tooltip: 'Nueva carpeta',
            onPressed: _newFolder,
          ),
        ]),
        body: Column(children: [
          RootsChips(current: path, onPick: _go),
          PathCrumbs(path: path, onPick: _go),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: Row(children: [
              FilledButton.tonalIcon(
                icon: const Icon(Icons.arrow_upward),
                label: const Text('Subir'),
                onPressed: up ? _up : null,
              ),
              const SizedBox(width: 10),
              Expanded(
                  child: Text(path,
                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                      overflow: TextOverflow.ellipsis)),
              FilledButton.icon(
                icon: const Icon(Icons.check),
                label: const Text('Usar esta carpeta'),
                onPressed:
                    _invalid ? null : () => Navigator.pop(context, path),
              ),
            ]),
          ),
          if (_invalid)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 14),
              child: Text(
                  'No puedes elegir una carpeta dentro de lo que estás moviendo o copiando.',
                  style: TextStyle(color: kRed, fontWeight: FontWeight.w600)),
            ),
          Expanded(
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : error != null
                    ? Center(
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.lock_outline, size: 48, color: kGold),
                        const SizedBox(height: 10),
                        const Text('No se puede leer esta carpeta'),
                        Text(error!,
                            style: const TextStyle(
                                color: Colors.white54, fontSize: 12)),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                            icon: const Icon(Icons.refresh),
                            label: const Text('Reintentar'),
                            onPressed: _load),
                      ]))
                    : dirs.isEmpty
                        ? const Center(child: Text('Sin subcarpetas'))
                        : ListView.builder(
                            itemCount: dirs.length,
                            itemBuilder: (_, i) => Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              child: FocusCard(
                                autofocus: i == 0,
                                onTap: () => _go(dirs[i].path),
                                child: Row(children: [
                                  const Icon(Icons.folder,
                                      color: kFolder, size: 36),
                                  const SizedBox(width: 12),
                                  Expanded(child: Text(dirs[i].name)),
                                  const Icon(Icons.chevron_right,
                                      color: Colors.white54),
                                ]),
                              ),
                            ),
                          ),
          ),
        ]),
      ),
    );
  }
}

/// Comprime [paths] (archivos y/o carpetas) en un ZIP dentro de
/// [destDir] (por defecto, la carpeta del primer elemento), pidiendo
/// el nombre. Con progreso y cancelación. Devuelve el ZIP creado.
Future<File?> compressToZip(BuildContext context, List<String> paths,
    {String? destDir}) async {
  if (paths.isEmpty) return null;
  var dir = destDir ?? File(paths.first).parent.path;
  final suggested = paths.length == 1
      ? '${_stem(_base(paths.first))}.zip'
      : 'MauriExplorerAr-${DateTime.now().millisecondsSinceEpoch}.zip';
  final ctrl = TextEditingController(text: suggested);
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, setSt) => AlertDialog(
        title: const Text('Comprimir a ZIP'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
              controller: ctrl,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'Nombre del ZIP')),
          const SizedBox(height: 8),
          Text('Se guardará en:\n$dir',
              style: const TextStyle(color: Colors.white70, fontSize: 12)),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            icon: const Icon(Icons.folder_open),
            label: const Text('Cambiar destino…'),
            onPressed: () async {
              final d = await pickFolder(c,
                  initial: dir, title: 'Guardar ZIP en…');
              if (d != null) setSt(() => dir = d);
            },
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Comprimir')),
        ],
      ),
    ),
  );
  if (ok != true || !context.mounted) return null;
  var name = ctrl.text.trim().replaceAll(RegExp(r'[/\\]'), '_');
  if (name.isEmpty || name == '.' || name == '..') name = suggested;
  if (!name.toLowerCase().endsWith('.zip')) name = '$name.zip';
  final outPath = await _uniquePath('$dir/$name');

  // Recoger archivos y carpetas vacías (con su ruta dentro del ZIP),
  // sin rutas duplicadas.
  final toAdd = <(String diskPath, String zipPath)>[];
  final emptyDirs = <String>[];
  final usedZipPaths = <String>{};
  String dedupe(String zipPath) {
    if (usedZipPaths.add(zipPath)) return zipPath;
    final dot = zipPath.lastIndexOf('.');
    final stem = dot > 0 ? zipPath.substring(0, dot) : zipPath;
    final ext = dot > 0 ? zipPath.substring(dot) : '';
    var i = 1;
    while (true) {
      final cand = '$stem ($i)$ext';
      if (usedZipPaths.add(cand)) return cand;
      i++;
    }
  }

  for (final p in paths) {
    if (await FileSystemEntity.isDirectory(p)) {
      final rootName = _base(p);
      final dirsWithFiles = <String>{};
      final allDirs = <String>[];
      await for (final e
          in Directory(p).list(recursive: true, followLinks: false)) {
        if (e is Directory) {
          allDirs.add('$rootName${e.path.substring(p.length)}');
        } else if (e is File) {
          final zp = '$rootName${e.path.substring(p.length)}';
          toAdd.add((e.path, dedupe(zp)));
          var parent = zp;
          while (parent.contains('/')) {
            parent = parent.substring(0, parent.lastIndexOf('/'));
            dirsWithFiles.add(parent);
          }
        }
      }
      for (final d in allDirs) {
        if (!dirsWithFiles.contains(d)) emptyDirs.add(d);
      }
      if (toAdd.isEmpty && allDirs.isEmpty) emptyDirs.add(rootName);
    } else if (await File(p).exists()) {
      toAdd.add((p, dedupe(_base(p))));
    }
  }
  if (toAdd.isEmpty && emptyDirs.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No hay archivos para comprimir')));
    }
    return null;
  }

  File? result;
  final done = await runWithProgress(context, title: 'Comprimiendo…',
      task: (onProgress, isCancelled) async {
    var totalBytes = 0;
    for (final (disk, _) in toAdd) {
      totalBytes += await File(disk).length();
    }
    var doneBytes = 0;
    await File(outPath).parent.create(recursive: true);
    // Streaming a disco: sin cargar archivos ni el ZIP en memoria.
    final encoder = ZipFileEncoder();
    encoder.create(outPath);
    try {
      for (final d in emptyDirs) {
        encoder.addArchiveFile(ArchiveFile('$d/', 0, const <int>[]));
      }
      for (final (disk, zipPath) in toAdd) {
        if (isCancelled()) {
          encoder.close();
          try {
            await File(outPath).delete();
          } catch (_) {}
          return;
        }
        onProgress(totalBytes == 0 ? 0 : doneBytes / totalBytes,
            'Añadiendo ${_base(disk)}');
        encoder.addFile(File(disk), zipPath);
        doneBytes += await File(disk).length();
        await Future<void>.delayed(Duration.zero);
      }
      encoder.close();
    } catch (e) {
      try {
        encoder.close();
      } catch (_) {}
      rethrow;
    }
    result = File(outPath);
    onProgress(1, 'Listo');
  });
  if (done && result != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('ZIP creado: ${_base(result!.path)} '
            '(${fmtSize(await result!.length())})')));
  }
  return done ? result : null;
}

/// Pantalla principal de la fase 2: explorar un comprimido por dentro.
/// Extracción directa de un comprimido completo desde el menú ⋮ del
/// explorador o de búsqueda (sin pasar por la pantalla del comprimido):
/// modo 'here' = junto al comprimido, 'new' = carpeta nueva con su
/// nombre, 'pick' = selector de destino. Con progreso, cancelación,
/// contraseña en ZIP cifrado y rutas seguras (anti zip-slip).
/// Devuelve true si extrajo al menos un archivo.
Future<bool> extractArchiveTo(
    BuildContext context, String archivePath, String mode) async {
  final here = File(archivePath).parent.path;
  String? dest;
  if (mode == 'here') dest = here;
  if (mode == 'new') {
    dest = await _uniquePath('$here/${_stem(_base(archivePath))}');
  }
  if (mode == 'pick') {
    dest = await pickFolder(context, initial: here, title: 'Extraer en…');
  }
  if (dest == null || !context.mounted) return false;
  final destDir = dest;

  List<_Entry>? entries;
  try {
    entries = _decode(archivePath, null);
    final f = entries.where((e) => e.isFile).firstOrNull;
    if (f?.file != null) {
      final _ = f!.file!.content;
    }
  } catch (_) {
    entries = null;
  }
  if (entries == null) {
    // ZIP cifrado: hasta 3 intentos de contraseña, igual que la pantalla.
    final isZip = archivePath.toLowerCase().endsWith('.zip') ||
        archivePath.toLowerCase().endsWith('.jar');
    if (isZip) {
      for (var attempt = 0; attempt < 3 && entries == null; attempt++) {
        if (!context.mounted) return false;
        final pwd = await _askArchivePassword(
            context,
            attempt == 0
                ? 'Este ZIP puede estar protegido con contraseña.'
                : 'Contraseña incorrecta o archivo dañado. Inténtalo de nuevo.');
        if (pwd == null) break;
        try {
          entries = _decode(archivePath, pwd);
          final f = entries.where((e) => e.isFile).firstOrNull;
          if (f?.file != null) {
            final _ = f!.file!.content;
          }
        } catch (_) {
          entries = null;
        }
      }
    }
  }
  if (entries == null) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('No se pudo abrir el comprimido para extraerlo')));
    }
    return false;
  }

  await Directory(destDir).create(recursive: true);
  final files = entries.where((e) => e.isFile).toList();
  final dirs = entries.where((e) => !e.isFile).toList();
  final total = files.fold<int>(0, (s, e) => s + e.size);
  var written = 0;
  var extracted = 0;
  var skipped = 0;
  var errors = 0;
  if (!context.mounted) return false;
  final ok = await runWithProgress(context, title: 'Extrayendo…',
      task: (onProgress, isCancelled) async {
    for (final d in dirs) {
      final target = _safeJoin(destDir, d.path);
      if (target == null) {
        skipped++;
        continue;
      }
      try {
        await Directory(target).create(recursive: true);
      } catch (_) {
        errors++;
      }
    }
    for (final e in files) {
      if (isCancelled()) return;
      final target = _safeJoin(destDir, e.path);
      if (target == null) {
        skipped++;
        continue;
      }
      onProgress(total == 0 ? 0 : written / total, e.name);
      try {
        final out = File(await _uniquePath(target));
        await out.parent.create(recursive: true);
        final stream = OutputFileStream(out.path);
        e.file!.writeContent(stream);
        await stream.close();
        written += e.size;
        extracted++;
        onProgress(total == 0 ? 1 : written / total, e.name);
        await Future<void>.delayed(Duration.zero);
      } catch (_) {
        errors++;
      }
    }
    onProgress(1, 'Listo');
  });
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      duration: const Duration(seconds: 8),
      content: Text(ok
          ? '$extracted archivo(s) extraído(s) en $destDir'
              '${skipped > 0 ? ' · $skipped omitido(s)' : ''}'
              '${errors > 0 ? ' · $errors con error' : ''}'
          : 'Extracción cancelada: quedan $extracted archivo(s) '
              'extraído(s) en $destDir'
              '${errors > 0 ? ' · $errors con error' : ''}'),
    ));
  }
  return extracted > 0;
}

Future<String?> _askArchivePassword(BuildContext context, String message) {
  final ctrl = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('Contraseña'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(message),
        const SizedBox(height: 10),
        TextField(
          controller: ctrl,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(
              labelText: 'Contraseña del ZIP', border: OutlineInputBorder()),
          onSubmitted: (v) => Navigator.pop(c, v),
        ),
      ]),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
        FilledButton(
            onPressed: () => Navigator.pop(c, ctrl.text),
            child: const Text('Abrir')),
      ],
    ),
  );
}

class ArchiveScreen extends StatefulWidget {
  final String path;
  const ArchiveScreen({super.key, required this.path});
  @override
  State<ArchiveScreen> createState() => _ArchiveState();
}

class _ArchiveState extends State<ArchiveScreen> {
  List<_Entry> entries = [];
  String prefix = ''; // carpeta interna actual ('' = raíz)
  bool loading = true;
  String? error;
  String? password;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool askPasswordOnError = true}) async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      entries = _decode(widget.path, password);
      // Forzar lectura del primer archivo: en ZIP cifrado sin
      // contraseña correcta, el fallo puede salir al leer contenido.
      final firstFile = entries.where((e) => e.isFile).firstOrNull;
      if (firstFile?.file != null) {
        final _ = firstFile!.file!.content;
      }
      if (mounted) setState(() => loading = false);
    } catch (e) {
      if (!mounted) return;
      final isZip = widget.path.toLowerCase().endsWith('.zip') ||
          widget.path.toLowerCase().endsWith('.jar');
      if (isZip && askPasswordOnError) {
        // Hasta 3 intentos de contraseña antes de dar el error final.
        for (var attempt = 0; attempt < 3; attempt++) {
          final pwd = await _askPassword(attempt == 0
              ? 'Este ZIP puede estar protegido con contraseña.'
              : 'Contraseña incorrecta o archivo dañado. Inténtalo de nuevo.');
          if (pwd == null || !mounted) break;
          password = pwd;
          try {
            entries = _decode(widget.path, password);
            final firstFile = entries.where((x) => x.isFile).firstOrNull;
            if (firstFile?.file != null) {
              final _ = firstFile!.file!.content;
            }
            if (mounted) setState(() => loading = false);
            return;
          } catch (_) {
            continue;
          }
        }
      }
      if (mounted) {
        setState(() {
          loading = false;
          error = 'No se pudo abrir el comprimido.\n$e';
        });
      }
    }
  }

  Future<String?> _askPassword(String message) async {
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Contraseña'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(message),
          const SizedBox(height: 10),
          TextField(
            controller: ctrl,
            obscureText: true,
            autofocus: true,
            decoration: const InputDecoration(
                labelText: 'Contraseña del ZIP', border: OutlineInputBorder()),
            onSubmitted: (v) => Navigator.pop(c, v),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, ctrl.text),
              child: const Text('Abrir')),
        ],
      ),
    );
  }

  /// Hijos inmediatos de la carpeta interna [prefix].
  List<_Entry> get _children {
    final out = <_Entry>[];
    for (final e in entries) {
      if (prefix.isEmpty) {
        if (!e.path.contains('/')) out.add(e);
      } else if (e.path.startsWith('$prefix/')) {
        final rest = e.path.substring(prefix.length + 1);
        if (rest.isNotEmpty && !rest.contains('/')) out.add(e);
      }
    }
    out.sort((a, b) {
      if (a.isFile != b.isFile) return a.isFile ? 1 : -1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return out;
  }

  int get _totalSize =>
      entries.where((e) => e.isFile).fold(0, (s, e) => s + e.size);

  Future<void> _extract(List<_Entry> toExtract, String destDir,
      {String stripBase = ''}) async {
    await Directory(destDir).create(recursive: true);
    final files = toExtract.where((e) => e.isFile).toList();
    final dirs = toExtract.where((e) => !e.isFile).toList();
    final total = files.fold<int>(0, (s, e) => s + e.size);
    var written = 0;
    var extracted = 0;
    var skipped = 0;
    var errors = 0;
    String innerOf(_Entry e) {
      if (stripBase.isEmpty) return e.path;
      if (e.path == stripBase) return e.name;
      if (e.path.startsWith('$stripBase/')) {
        return e.path.substring(stripBase.length + 1);
      }
      return e.path;
    }

    final ok = await runWithProgress(context, title: 'Extrayendo…',
        task: (onProgress, isCancelled) async {
      // Carpetas (también las vacías) primero.
      for (final d in dirs) {
        final target = _safeJoin(destDir, innerOf(d));
        if (target == null) {
          skipped++;
          continue;
        }
        try {
          await Directory(target).create(recursive: true);
        } catch (_) {
          errors++;
        }
      }
      for (final e in files) {
        if (isCancelled()) return;
        final target = _safeJoin(destDir, innerOf(e));
        if (target == null) {
          skipped++; // ruta peligrosa: se salta y se cuenta
          continue;
        }
        onProgress(total == 0 ? 0 : written / total, e.name);
        try {
          final out = File(await _uniquePath(target));
          await out.parent.create(recursive: true);
          // Streaming: descomprimir directo a disco sin cargar el
          // archivo entero en memoria.
          final stream = OutputFileStream(out.path);
          e.file!.writeContent(stream);
          await stream.close();
          written += e.size;
          extracted++;
          onProgress(total == 0 ? 1 : written / total, e.name);
          await Future<void>.delayed(Duration.zero);
        } catch (_) {
          errors++;
        }
      }
      onProgress(1, 'Listo');
    });
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(seconds: 8),
        content: Text(ok
            ? '$extracted archivo(s) extraído(s) en $destDir'
                '${skipped > 0 ? ' · $skipped omitido(s)' : ''}'
                '${errors > 0 ? ' · $errors con error' : ''}'
            : 'Extracción cancelada: quedan $extracted archivo(s) '
                'extraído(s) en $destDir'
                '${errors > 0 ? ' · $errors con error' : ''}'),
      ));
    }
  }

  Future<void> _extractMenu({List<_Entry>? only}) async {
    final here = File(widget.path).parent.path;
    final stem = _stem(_base(widget.path));
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: kCard2,
      builder: (c) => SafeArea(
        child: Wrap(children: [
          ListTile(
            leading: const Icon(Icons.folder_open, color: kCyan),
            title: const Text('Extraer aquí'),
            subtitle: Text(here),
            onTap: () => Navigator.pop(c, 'here'),
          ),
          ListTile(
            leading: const Icon(Icons.create_new_folder, color: kGold),
            title: const Text('Extraer en carpeta nueva'),
            subtitle: Text('$here/$stem'),
            onTap: () => Navigator.pop(c, 'new'),
          ),
          ListTile(
            leading: const Icon(Icons.drive_file_move, color: kGreen),
            title: const Text('Extraer en otra ruta…'),
            onTap: () => Navigator.pop(c, 'pick'),
          ),
        ]),
      ),
    );
    if (choice == null || !mounted) return;
    final toExtract = only ??
        (prefix.isEmpty
            ? entries
            : entries
                .where((e) => e.path == prefix || e.path.startsWith('$prefix/'))
                .toList());
    String? dest;
    if (choice == 'here') dest = here;
    if (choice == 'new') dest = await _uniquePath('$here/$stem');
    if (choice == 'pick') {
      dest = await pickFolder(context, initial: here, title: 'Extraer en…');
    }
    if (dest == null || !mounted) return;
    // Base a recortar: la carpeta elegida (o el padre del archivo
    // suelto), para no duplicar nombres al extraer una selección.
    var stripBase = prefix;
    if (only != null && only.isNotEmpty) {
      final first = only.first;
      stripBase = first.isFile
          ? (first.path.contains('/')
              ? first.path.substring(0, first.path.lastIndexOf('/'))
              : '')
          : first.path;
    }
    await _extract(toExtract, dest, stripBase: stripBase);
  }

  /// Extrae un archivo interno a temporal y lo abre con su visor.
  Future<void> _openEntry(_Entry e) async {
    if (!e.isFile) {
      setState(() => prefix = e.path);
      return;
    }
    File? tmp;
    try {
      final tmpDir = Directory('$kAppDataDir/tmp-archive');
      await tmpDir.create(recursive: true);
      // Temporal único por entrada y comprimido: sin colisiones.
      final stamp =
          '${widget.path.hashCode.abs()}-${e.path.hashCode.abs()}-${DateTime.now().millisecondsSinceEpoch}';
      tmp = File('${tmpDir.path}/$stamp-${e.name}');
      final stream = OutputFileStream(tmp.path);
      e.file!.writeContent(stream);
      await stream.close();
      if (!mounted) return;
      final item = FileItem(tmp, await tmp.stat());
      Widget? viewer;
      if (imageExts.contains(item.ext)) {
        viewer = ImageViewer(items: [item], index: 0);
      } else if (videoExts.contains(item.ext)) {
        viewer = VideoViewer(item: item);
      } else if (audioExts.contains(item.ext)) {
        viewer = AudioViewer(items: [item], index: 0);
      } else if (item.ext == 'pdf') {
        viewer = PdfViewer(item: item);
      } else if (item.ext == 'apk') {
        viewer = ApkViewer(item: item);
      } else if ({'txt', 'md', 'json', 'xml', 'csv', 'log'}
          .contains(item.ext)) {
        viewer = TextViewer(item: item);
      } else if (isBrowsableArchive(item.path)) {
        viewer = ArchiveScreen(path: item.path);
      }
      if (viewer != null) {
        await Navigator.push(
            context, MaterialPageRoute(builder: (_) => viewer!));
        try {
          await tmp.delete();
        } catch (_) {}
      } else {
        await Native.openWith(item.path, '*/*');
      }
    } catch (err) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('No se pudo abrir ${e.name}: $err')));
      }
    }
  }

  Future<void> _entryMenu(_Entry e) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: kCard2,
      builder: (c) => SafeArea(
        child: Wrap(children: [
          ListTile(
            leading: const Icon(Icons.open_in_new, color: kCyan),
            title: Text(e.isFile ? 'Abrir' : 'Entrar'),
            onTap: () {
              Navigator.pop(c);
              _openEntry(e);
            },
          ),
          ListTile(
            leading: const Icon(Icons.unarchive, color: kGold),
            title: Text(
                e.isFile ? 'Extraer este archivo…' : 'Extraer esta carpeta…'),
            onTap: () {
              Navigator.pop(c);
              final sel = e.isFile
                  ? [e]
                  : entries
                      .where((x) =>
                          x.path == e.path || x.path.startsWith('${e.path}/'))
                      .toList();
              _extractMenu(only: sel);
            },
          ),
          ListTile(
            leading: const Icon(Icons.info, color: kGreen),
            title: const Text('Propiedades'),
            onTap: () {
              Navigator.pop(c);
              showDialog<void>(
                context: context,
                builder: (c2) => AlertDialog(
                  title: Text(e.name),
                  content: Text('Ruta interna: ${e.path}\n'
                      'Tipo: ${e.isFile ? 'Archivo' : 'Carpeta'}\n'
                      'Tamaño sin comprimir: ${e.isFile ? fmtSize(e.size) : '-'}'),
                  actions: [
                    FilledButton(
                        onPressed: () => Navigator.pop(c2),
                        child: const Text('Cerrar'))
                  ],
                ),
              );
            },
          ),
        ]),
      ),
    );
  }

  IconData _icon(_Entry e) {
    if (!e.isFile) return Icons.folder;
    final ext =
        e.name.contains('.') ? e.name.split('.').last.toLowerCase() : '';
    if (imageExts.contains(ext)) return Icons.image;
    if (videoExts.contains(ext)) return Icons.movie;
    if (audioExts.contains(ext)) return Icons.music_note;
    if (ext == 'pdf') return Icons.picture_as_pdf;
    if (ext == 'apk') return Icons.android;
    if (archiveExts.contains(ext)) return Icons.archive;
    return Icons.insert_drive_file;
  }

  @override
  Widget build(BuildContext context) {
    final name = _base(widget.path);
    if (isUnsupportedArchive(widget.path)) {
      return Scaffold(
        appBar: AppBar(title: Text(name)),
        body: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Icon(Icons.archive, size: 80, color: kGold),
            const SizedBox(height: 16),
            Text(
              'El formato ${name.split('.').last.toUpperCase()} no se puede '
              'abrir dentro de MauriExplorerAr: el motor de descompresión '
              'incluido (paquete archive) no soporta RAR ni 7z.\n\n'
              'Puedes abrirlo con otra aplicación instalada en el '
              'dispositivo que sí los soporte.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              icon: const Icon(Icons.apps),
              label: const Text('Abrir con otra app'),
              onPressed: () => Native.openWith(widget.path, '*/*'),
            ),
          ]),
        ),
      );
    }
    final crumbs = prefix.isEmpty ? <String>[] : prefix.split('/');
    final isZip = name.toLowerCase().endsWith('.zip') ||
        name.toLowerCase().endsWith('.jar');
    final hasFiles = entries.any((e) => e.isFile);
    return PopScope(
      canPop: prefix.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && prefix.isNotEmpty) {
          setState(() {
            final parts = prefix.split('/')..removeLast();
            prefix = parts.join('/');
          });
        }
      },
      child: Scaffold(
      appBar: AppBar(
        title: Text(name, overflow: TextOverflow.ellipsis),
        actions: [
          if (isZip)
            IconButton(
            icon: const Icon(Icons.key),
            tooltip: 'Contraseña',
            onPressed: () async {
              final pwd = await _askPassword(
                  'Escribe la contraseña si el ZIP está protegido.');
              if (pwd != null) {
                password = pwd;
                _load();
              }
            },
          ),
          IconButton(
            icon: const Icon(Icons.unarchive),
            tooltip: 'Extraer',
            onPressed: loading || error != null || !hasFiles
                ? null
                : () => _extractMenu(),
          ),
        ],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : error != null
              ? Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.error_outline, size: 70, color: kGold),
                        const SizedBox(height: 14),
                        Text(error!, textAlign: TextAlign.center),
                        const SizedBox(height: 18),
                        Wrap(spacing: 10, children: [
                          FilledButton.icon(
                            icon: const Icon(Icons.refresh),
                            label: const Text('Reintentar'),
                            onPressed: () => _load(),
                          ),
                          FilledButton.icon(
                            icon: const Icon(Icons.apps),
                            label: const Text('Abrir con otra app'),
                            onPressed: () =>
                                Native.openWith(widget.path, '*/*'),
                          ),
                        ]),
                      ]),
                )
              : Column(children: [
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(children: [
                      const Icon(Icons.archive, color: kCyan, size: 18),
                      const SizedBox(width: 6),
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(children: [
                            TextButton(
                              onPressed: () => setState(() => prefix = ''),
                              child: Text(_stem(name),
                                  style: const TextStyle(color: kCyan)),
                            ),
                            for (var i = 0; i < crumbs.length; i++) ...[
                              const Text('/',
                                  style: TextStyle(color: Colors.white54)),
                              TextButton(
                                onPressed: () => setState(() =>
                                    prefix = crumbs.take(i + 1).join('/')),
                                child: Text(crumbs[i],
                                    style: const TextStyle(color: kCyan)),
                              ),
                            ],
                          ]),
                        ),
                      ),
                      Text(
                          '${entries.where((e) => e.isFile).length} archivos · '
                          '${fmtSize(_totalSize)}',
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 12)),
                    ]),
                  ),
                  if (prefix.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      child: FocusCard(
                        autofocus: true,
                        onTap: () => setState(() {
                          final parts = prefix.split('/')..removeLast();
                          prefix = parts.join('/');
                        }),
                        child: const Row(children: [
                          Icon(Icons.arrow_upward, color: kGold, size: 32),
                          SizedBox(width: 12),
                          Text('.. (subir)',
                              style: TextStyle(fontWeight: FontWeight.w700)),
                        ]),
                      ),
                    ),
                  Expanded(
                    child: _children.isEmpty
                        ? Center(
                            child: Text(hasFiles
                                ? 'Carpeta vacía'
                                : 'El comprimido está vacío'))
                        : ListView.builder(
                            itemCount: _children.length,
                            itemBuilder: (_, i) {
                              final e = _children[i];
                              return Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 4),
                                child: FocusCard(
                                  onTap: () => _openEntry(e),
                                  onLong: () => _entryMenu(e),
                                  child: Row(children: [
                                    Icon(_icon(e),
                                        color: e.isFile ? kCyan : kFolder,
                                        size: 40),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(e.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                    fontWeight:
                                                        FontWeight.w600)),
                                            Text(
                                                e.isFile
                                                    ? fmtSize(e.size)
                                                    : 'Carpeta',
                                                style: const TextStyle(
                                                    color: Colors.white70,
                                                    fontSize: 12)),
                                          ]),
                                    ),
                                    IconButton(
                                      icon: const Icon(Icons.more_vert),
                                      onPressed: () => _entryMenu(e),
                                    ),
                                  ]),
                                ),
                              );
                            },
                          ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: FilledButton.icon(
                      icon: const Icon(Icons.unarchive),
                      label: Text(prefix.isEmpty
                          ? 'Extraer todo…'
                          : 'Extraer esta carpeta…'),
                      onPressed: hasFiles ? () => _extractMenu() : null,
                    ),
                  ),
                ]),
      ),
    );
  }
}
