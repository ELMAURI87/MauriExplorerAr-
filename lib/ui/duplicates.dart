// MauriExplorerAr — Buscador de duplicados (desde el botón LIMPIAR).
// Detección fiable: agrupar por tamaño -> hash rápido (cabecera+cola)
// -> SHA-256 completo del contenido. El escaneo corre en un isolate
// con progreso y cancelación para que la app siga fluida.
// Selección por fecha (conservar el más reciente o el más antiguo de
// cada grupo) o individual; borrado a la Papelera o definitivo, con
// confirmación y resumen del espacio a liberar.
// Creado por Mauricio Flores.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../data/services.dart';
import '../domain/models.dart';
import 'explorer.dart';
import 'theme.dart';
import 'thumb.dart';

class _DupFile {
  final String path;
  final int size;
  final DateTime modified;
  bool selected = false;
  _DupFile(this.path, this.size, this.modified);
  String get name => path.split('/').where((e) => e.isNotEmpty).lastOrNull ?? path;
  String get ext => name.contains('.') ? name.split('.').last.toLowerCase() : '';
  String get dir {
    final i = path.lastIndexOf('/');
    return i <= 0 ? '/' : path.substring(0, i);
  }
}

class _DupGroup {
  final String hash;
  final int size;
  final List<_DupFile> files;
  _DupGroup(this.hash, this.size, this.files);
  int get reclaimable => size * (files.length - 1);
}

/// Entrada del isolate de escaneo: (puerto, raíces, prefijos a saltar).
void _scanEntry((SendPort, List<String>, List<String>) args) async {
  final (port, roots, skips) = args;
  void send(Map<String, dynamic> m) => port.send(m);
  try {
    // Fase 1: recorrer y agrupar por tamaño.
    final bySize = <int, List<(String, int)>>{}; // tamaño -> (ruta, mtimeMs)
    var scanned = 0;
    var skipped = 0;
    var lastSent = DateTime.fromMillisecondsSinceEpoch(0);
    void progress(int phase, {String current = '', int hashed = 0, int hashTotal = 0}) {
      final now = DateTime.now();
      if (now.difference(lastSent).inMilliseconds < 150) return;
      lastSent = now;
      send({
        't': 'p',
        'phase': phase,
        'scanned': scanned,
        'skipped': skipped,
        'current': current,
        'hashed': hashed,
        'hashTotal': hashTotal,
      });
    }

    bool skipDir(String p) {
      for (final s in skips) {
        if (p == s || p.startsWith('$s/')) return true;
      }
      return false;
    }

    for (final root in roots) {
      final stack = <String>[root];
      while (stack.isNotEmpty) {
        final dirPath = stack.removeLast();
        List<FileSystemEntity> entries;
        try {
          entries = Directory(dirPath).listSync(followLinks: false);
        } catch (_) {
          skipped++;
          continue;
        }
        for (final e in entries) {
          if (e is Directory) {
            if (!skipDir(e.path)) stack.add(e.path);
          } else if (e is File) {
            try {
              final st = e.statSync();
              if (st.size <= 0) continue; // los vacíos no liberan nada
              bySize.putIfAbsent(st.size, () => []).add(
                  (e.path, st.modified.millisecondsSinceEpoch));
              scanned++;
              progress(1, current: e.path.split('/').last);
            } catch (_) {
              skipped++;
            }
          }
        }
      }
    }
    final sizeCandidates =
        bySize.entries.where((e) => e.value.length > 1).toList();
    final candidateFiles =
        sizeCandidates.fold<int>(0, (a, e) => a + e.value.length);

    // Fase 2: hash rápido (cabecera + cola + tamaño) para descartar
    // la mayoría sin leer archivos enteros.
    final byQuick = <String, List<(String, int, int)>>{}; // clave -> (ruta, tamaño, mtime)
    var hashTotal = 0;
    for (final e in sizeCandidates) {
      hashTotal += e.key * e.value.length;
    }
    var hashed = 0;
    for (final entry in sizeCandidates) {
      final size = entry.key;
      for (final (p, mtime) in entry.value) {
        try {
          final q = await _quickHash(File(p), size);
          byQuick.putIfAbsent('$size|$q', () => []).add((p, size, mtime));
        } catch (_) {
          skipped++;
        }
        hashed += size;
        progress(2, current: p.split('/').last, hashed: hashed, hashTotal: hashTotal);
      }
    }
    final quickCandidates = byQuick.values.where((l) => l.length > 1).toList();

    // Fase 3: SHA-256 completo solo donde el hash rápido coincide.
    final byFull = <String, List<(String, int, int)>>{};
    var fullTotal = 0;
    for (final l in quickCandidates) {
      for (final (_, size, _) in l) {
        fullTotal += size;
      }
    }
    var fullHashed = 0;
    for (final group in quickCandidates) {
      for (final (p, size, mtime) in group) {
        try {
          final digest = await sha256.bind(File(p).openRead()).first;
          byFull.putIfAbsent('$size|$digest', () => []).add((p, size, mtime));
        } catch (_) {
          skipped++;
        }
        fullHashed += size;
        progress(3, current: p.split('/').last, hashed: fullHashed, hashTotal: fullTotal);
      }
    }

    final groups = <Map<String, dynamic>>[];
    byFull.forEach((key, files) {
      if (files.length < 2) return;
      final size = files.first.$2;
      final sorted = [...files]..sort((a, b) => b.$3.compareTo(a.$3));
      groups.add({
        'hash': key.split('|').last,
        'size': size,
        'files': [
          for (final (p, _, mtime) in sorted) {'path': p, 'modified': mtime}
        ],
      });
    });
    groups.sort((a, b) {
      final ra = (a['size'] as int) * ((a['files'] as List).length - 1);
      final rb = (b['size'] as int) * ((b['files'] as List).length - 1);
      return rb.compareTo(ra);
    });
    send({
      't': 'done',
      'groups': groups,
      'scanned': scanned,
      'skipped': skipped,
      'candidates': candidateFiles,
    });
  } catch (e) {
    send({'t': 'error', 'msg': '$e'});
  }
}

Future<String> _quickHash(File f, int size) async {
  final raf = await f.open();
  try {
    final head = await raf.read(65536);
    var tail = const <int>[];
    if (size > 65536) {
      await raf.setPosition(size - 65536);
      tail = await raf.read(65536);
    }
    final sizeBytes = [
      size & 0xff,
      (size >> 8) & 0xff,
      (size >> 16) & 0xff,
      (size >> 24) & 0xff,
      (size >> 32) & 0xff,
      (size >> 40) & 0xff,
      (size >> 48) & 0xff,
      (size >> 56) & 0xff,
    ];
    return sha256.convert([...head, ...tail, ...sizeBytes]).toString();
  } finally {
    await raf.close();
  }
}

class DuplicatesScreen extends StatefulWidget {
  const DuplicatesScreen({super.key});
  @override
  State<DuplicatesScreen> createState() => _DuplicatesState();
}

class _DuplicatesState extends State<DuplicatesScreen> {
  bool _scanning = true;
  bool _cancelled = false;
  String? _error;
  int _phase = 1;
  int _scanned = 0;
  int _skipped = 0;
  int _candidates = 0;
  int _hashed = 0;
  int _hashTotal = 0;
  String _current = '';
  List<_DupGroup> _groups = [];
  Isolate? _iso;
  ReceivePort? _port;
  bool _deleting = false;

  int get _totalReclaimable => _groups.fold(0, (a, g) => a + g.reclaimable);
  int get _dupFiles => _groups.fold(0, (a, g) => a + g.files.length);
  List<_DupFile> get _selected => [
        for (final g in _groups)
          for (final f in g.files)
            if (f.selected) f
      ];
  int get _selectedBytes => _selected.fold(0, (a, f) => a + f.size);
  int get _allCopiesGroups =>
      _groups.where((g) => g.files.every((f) => f.selected)).length;

  @override
  void initState() {
    super.initState();
    _startScan();
  }

  @override
  void dispose() {
    _killScan();
    super.dispose();
  }

  void _killScan() {
    _iso?.kill(priority: Isolate.immediate);
    _iso = null;
    _port?.close();
    _port = null;
  }

  Future<void> _startScan() async {
    _killScan();
    setState(() {
      _scanning = true;
      _cancelled = false;
      _error = null;
      _phase = 1;
      _scanned = 0;
      _skipped = 0;
      _candidates = 0;
      _hashed = 0;
      _hashTotal = 0;
      _current = '';
      _groups = [];
    });
    // Raíces sin solapar (Descargas ya está dentro de Interno).
    final rootsAll = await storageRoots();
    final roots = <String>[];
    final sorted = rootsAll.map((r) => r.$1).toList()
      ..sort((a, b) => a.length.compareTo(b.length));
    for (final r in sorted) {
      if (!roots.any((k) => r == k || r.startsWith('$k/'))) roots.add(r);
    }
    final skips = <String>[
      kTrashDir,
      for (final r in roots) ...[
        '$r/Android/data',
        '$r/Android/obb',
        '$r/.MauriExplorerAr',
      ],
    ];
    final port = ReceivePort();
    _port = port;
    port.listen((msg) {
      if (!mounted || msg is! Map) return;
      final m = msg.cast<String, dynamic>();
      switch (m['t']) {
        case 'p':
          setState(() {
            _phase = m['phase'] as int? ?? 1;
            _scanned = m['scanned'] as int? ?? _scanned;
            _skipped = m['skipped'] as int? ?? _skipped;
            _current = '${m['current'] ?? ''}';
            _hashed = m['hashed'] as int? ?? 0;
            _hashTotal = m['hashTotal'] as int? ?? 0;
          });
          break;
        case 'done':
          // Los mapas que cruzan del isolate pierden su tipo genérico:
          // se convierten a Map<String, dynamic> de forma segura.
          Map<String, dynamic> asMap(Object? o) =>
              (o as Map).map((k, v) => MapEntry('$k', v));
          final raw = (m['groups'] as List).map(asMap).toList();
          setState(() {
            _scanning = false;
            _scanned = m['scanned'] as int? ?? _scanned;
            _skipped = m['skipped'] as int? ?? _skipped;
            _candidates = m['candidates'] as int? ?? 0;
            _groups = [
              for (final g in raw)
                _DupGroup(
                  '${g['hash']}',
                  g['size'] as int,
                  [
                    for (final f in (g['files'] as List).map(asMap))
                      _DupFile(
                        '${f['path']}',
                        g['size'] as int,
                        DateTime.fromMillisecondsSinceEpoch(
                            f['modified'] as int),
                      )
                  ],
                )
            ];
          });
          _killScan();
          break;
        case 'error':
          setState(() {
            _scanning = false;
            _error = '${m['msg']}';
          });
          _killScan();
          break;
      }
    });
    try {
      _iso = await Isolate.spawn(_scanEntry, (port.sendPort, roots, skips));
    } catch (e) {
      if (mounted) {
        setState(() {
          _scanning = false;
          _error = 'No se pudo iniciar el escaneo: $e';
        });
      }
    }
  }

  void _cancelScan() {
    _killScan();
    setState(() {
      _scanning = false;
      _cancelled = true;
    });
  }

  // ── Selección por fecha ─────────────────────────────────────────────
  void _keepNewest() {
    setState(() {
      for (final g in _groups) {
        final newest = g.files
            .reduce((a, b) => b.modified.isAfter(a.modified) ? b : a);
        for (final f in g.files) {
          f.selected = f != newest;
        }
      }
    });
  }

  void _keepOldest() {
    setState(() {
      for (final g in _groups) {
        final oldest = g.files
            .reduce((a, b) => b.modified.isBefore(a.modified) ? b : a);
        for (final f in g.files) {
          f.selected = f != oldest;
        }
      }
    });
  }

  void _clearSelection() {
    setState(() {
      for (final g in _groups) {
        for (final f in g.files) {
          f.selected = false;
        }
      }
    });
  }

  String _fmtDate(DateTime d) {
    String p(int v) => v.toString().padLeft(2, '0');
    return '${p(d.day)}/${p(d.month)}/${d.year} ${p(d.hour)}:${p(d.minute)}';
  }

  void _msg(String m) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
    }
  }

  // ── Borrado ─────────────────────────────────────────────────────────
  Future<void> _confirmDelete({required bool permanent}) async {
    final sel = _selected;
    if (sel.isEmpty || _deleting) return;
    final bytes = _selectedBytes;
    final allCopies = _allCopiesGroups;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        icon: Icon(permanent ? Icons.delete_forever : Icons.delete,
            color: permanent ? kRed : kGold, size: 44),
        title: Text(permanent ? 'Eliminar definitivamente' : 'Mover a la papelera'),
        content: Text(
          'Se ${permanent ? 'eliminarán' : 'moverán a la papelera'} '
          '${sel.length} archivo(s) duplicado(s).\n\n'
          'Espacio a liberar: ${fmtSize(bytes)}'
          '${permanent ? '' : ' (al vaciar la papelera)'}.\n'
          '${permanent ? 'Esta acción no se puede deshacer.' : 'Podrás restaurarlos desde la Papelera.'}'
          '${allCopies > 0 ? '\n\n⚠ En $allCopies grupo(s) se borrarán TODAS las copias: no quedará ninguna.' : ''}',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
            style: permanent
                ? FilledButton.styleFrom(backgroundColor: kRed)
                : null,
            onPressed: () => Navigator.pop(c, true),
            child: Text(permanent ? 'Eliminar' : 'A la papelera'),
          ),
        ],
      ),
    );
    if (ok == true) await _deleteSelected(permanent: permanent);
  }

  Future<void> _deleteSelected({required bool permanent}) async {
    final sel = _selected;
    final progress = ValueNotifier<int>(0);
    _deleting = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(permanent ? 'Eliminando…' : 'Moviendo a la papelera…'),
        content: ValueListenableBuilder<int>(
          valueListenable: progress,
          builder: (_, done, __) => Column(mainAxisSize: MainAxisSize.min, children: [
            LinearProgressIndicator(
                value: sel.isEmpty ? null : done / sel.length, color: kCyan),
            const SizedBox(height: 12),
            Text('$done de ${sel.length} archivo(s)'),
          ]),
        ),
      ),
    );
    var done = 0;
    var errors = 0;
    var freed = 0;
    final deletedPaths = <String>{};
    for (final f in sel) {
      try {
        if (permanent) {
          await deleteEntity(f.path);
        } else {
          final (dst, _) = await trashEntity(f.path);
          await Favorites.remap(f.path, dst);
        }
        done++;
        freed += f.size;
        deletedPaths.add(f.path);
      } catch (_) {
        errors++;
      }
      progress.value++;
    }
    if (permanent && deletedPaths.isNotEmpty) {
      await Favorites.removeAll(deletedPaths);
    }
    _deleting = false;
    if (!mounted) return;
    Navigator.pop(context); // cerrar progreso
    WidgetsBinding.instance.addPostFrameCallback((_) => progress.dispose());
    setState(() {
      for (final g in _groups) {
        g.files.removeWhere((f) => deletedPaths.contains(f.path));
      }
      _groups.removeWhere((g) => g.files.length < 2);
    });
    _msg(errors == 0
        ? (permanent
            ? '$done archivo(s) eliminado(s) · ${fmtSize(freed)} liberados ⚡'
            : '$done archivo(s) a la papelera · ${fmtSize(freed)} por liberar al vaciarla')
        : '$done hecho(s) · $errors con error · ${fmtSize(freed)}');
  }

  // ── UI ──────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Duplicados'),
        actions: [
          if (!_scanning)
            IconButton(
              icon: const Icon(Icons.refresh, color: kCyan),
              tooltip: 'Volver a buscar',
              onPressed: _startScan,
            ),
        ],
      ),
      body: _scanning
          ? _scanningView()
          : _error != null
              ? _errorView()
              : _cancelled
                  ? _cancelledView()
                  : _groups.isEmpty
                      ? _emptyView()
                      : _resultsView(),
      bottomNavigationBar: (!_scanning && _groups.isNotEmpty)
          ? _bottomBar()
          : null,
    );
  }

  Widget _scanningView() {
    final phaseText = switch (_phase) {
      1 => 'Revisando archivos…',
      2 => 'Comparando contenido (hash rápido)…',
      _ => 'Verificando duplicados (SHA-256)…',
    };
    final determinate = _phase > 1 && _hashTotal > 0;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.content_copy, size: 64, color: kCyan),
          const SizedBox(height: 16),
          Text(phaseText,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center),
          const SizedBox(height: 16),
          LinearProgressIndicator(
            value: determinate ? (_hashed / _hashTotal).clamp(0, 1) : null,
            color: kCyan,
          ),
          const SizedBox(height: 12),
          Text(
            _phase == 1
                ? '$_scanned archivo(s) revisado(s)'
                : '${fmtSize(_hashed)} de ${fmtSize(_hashTotal)} analizados',
            textAlign: TextAlign.center,
          ),
          if (_current.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_current,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.white.withOpacity(.6))),
            ),
          const SizedBox(height: 8),
          const Text(
            'Se revisan el almacenamiento interno y SD/USB\n'
            '(sin datos privados de apps ni la Papelera).',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5),
          ),
          const SizedBox(height: 20),
          OutlinedButton.icon(
            icon: const Icon(Icons.close),
            label: const Text('Cancelar búsqueda'),
            onPressed: _cancelScan,
          ),
        ]),
      ),
    );
  }

  Widget _errorView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.error_outline, size: 64, color: kRed),
            const SizedBox(height: 14),
            Text('No se pudo completar la búsqueda.\n$_error',
                textAlign: TextAlign.center),
            const SizedBox(height: 18),
            FilledButton.icon(
              icon: const Icon(Icons.refresh),
              label: const Text('Reintentar'),
              onPressed: _startScan,
            ),
          ]),
        ),
      );

  Widget _cancelledView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.search_off, size: 64, color: kGold),
            const SizedBox(height: 14),
            const Text('Búsqueda cancelada.', textAlign: TextAlign.center),
            const SizedBox(height: 18),
            FilledButton.icon(
              icon: const Icon(Icons.search),
              label: const Text('Buscar duplicados'),
              onPressed: _startScan,
            ),
          ]),
        ),
      );

  Widget _emptyView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.check_circle, size: 64, color: kGreen),
            const SizedBox(height: 14),
            const Text('No se encontraron duplicados 🎉',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(
              '$_scanned archivo(s) revisado(s)'
              '${_candidates > 0 ? ' · $_candidates con tamaño repetido, ninguno idéntico' : ''}'
              '${_skipped > 0 ? '\n$_skipped elemento(s) no se pudieron leer' : ''}',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              icon: const Icon(Icons.refresh),
              label: const Text('Volver a buscar'),
              onPressed: _startScan,
            ),
          ]),
        ),
      );

  Widget _resultsView() {
    return Column(children: [
      Container(
        margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        padding: const EdgeInsets.all(14),
        decoration: card3d(radius: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
            '${_groups.length} grupo(s) · $_dupFiles archivo(s) duplicado(s)',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          Text('Puedes liberar hasta ${fmtSize(_totalReclaimable)} '
              'conservando una copia de cada grupo.'),
          if (_skipped > 0)
            Text('$_skipped elemento(s) no se pudieron leer y se saltaron.',
                style: TextStyle(color: Colors.white.withOpacity(.65), fontSize: 12.5)),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.tonalIcon(
              icon: const Icon(Icons.schedule, size: 18),
              label: const Text('Conservar el más reciente'),
              onPressed: _keepNewest,
            ),
            FilledButton.tonalIcon(
              icon: const Icon(Icons.history, size: 18),
              label: const Text('Conservar el más antiguo'),
              onPressed: _keepOldest,
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.deselect, size: 18),
              label: const Text('Quitar selección'),
              onPressed: _clearSelection,
            ),
          ]),
          const SizedBox(height: 6),
          const Text(
            'O marca y desmarca cada archivo a mano con su casilla.',
            style: TextStyle(fontSize: 12.5),
          ),
        ]),
      ),
      Expanded(
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          itemCount: _groups.length,
          itemBuilder: (_, i) => _groupCard(_groups[i]),
        ),
      ),
    ]);
  }

  Widget _groupCard(_DupGroup g) {
    final newest = g.files.reduce((a, b) => b.modified.isAfter(a.modified) ? b : a);
    final oldest = g.files.reduce((a, b) => b.modified.isBefore(a.modified) ? b : a);
    final first = g.files.first;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
      decoration: card3d(radius: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          FileThumb(
            path: first.path,
            name: first.name,
            ext: first.ext,
            sizeBytes: first.size,
            modifiedMs: first.modified.millisecondsSinceEpoch,
            size: 44,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                '${g.files.length} copias · ${fmtSize(g.size)} cada una',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              Text(
                'Liberables: ${fmtSize(g.reclaimable)} · SHA-256 ${g.hash.substring(0, 10)}…',
                style: TextStyle(color: Colors.white.withOpacity(.65), fontSize: 12.5),
              ),
            ]),
          ),
        ]),
        const Divider(height: 14),
        for (final f in g.files) _fileRow(f, newest: f == newest, oldest: f == oldest),
      ]),
    );
  }

  Widget _fileRow(_DupFile f, {required bool newest, required bool oldest}) {
    return Row(children: [
      Checkbox(
        value: f.selected,
        onChanged: (v) => setState(() => f.selected = v ?? false),
      ),
      Expanded(
        child: InkWell(
          onTap: () => setState(() => f.selected = !f.selected),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Flexible(
                  child: Text(f.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: f.selected ? kRed : null,
                      )),
                ),
                if (newest) _chip('Más reciente', kGreen),
                if (oldest && !newest) _chip('Más antiguo', kGold),
              ]),
              Text(
                '${f.dir}\n${_fmtDate(f.modified)} · ${fmtSize(f.size)}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Colors.white.withOpacity(.65), fontSize: 12.5),
              ),
            ]),
          ),
        ),
      ),
      IconButton(
        icon: const Icon(Icons.folder_open, color: kCyan),
        tooltip: 'Abrir su carpeta',
        onPressed: () => Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => ExplorerScreen(
              title: f.dir.split('/').where((e) => e.isNotEmpty).lastOrNull ?? 'Carpeta',
              path: f.dir,
            ),
          ),
        ),
      ),
    ]);
  }

  Widget _chip(String text, Color color) => Container(
        margin: const EdgeInsets.only(left: 8),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: color.withOpacity(.18),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withOpacity(.6)),
        ),
        child: Text(text, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.bold)),
      );

  Widget _bottomBar() {
    final sel = _selected;
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        decoration: const BoxDecoration(
          color: kBg2,
          border: Border(top: BorderSide(color: kCyan, width: .6)),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              sel.isEmpty
                  ? 'Nada seleccionado todavía'
                  : 'Seleccionados: ${sel.length} · Liberarás ${fmtSize(_selectedBytes)}',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: FilledButton.tonalIcon(
                icon: const Icon(Icons.delete, size: 18),
                label: const Text('A la papelera'),
                onPressed: sel.isEmpty ? null : () => _confirmDelete(permanent: false),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: kRed),
                icon: const Icon(Icons.delete_forever, size: 18),
                label: const Text('Eliminar definitivo'),
                onPressed: sel.isEmpty ? null : () => _confirmDelete(permanent: true),
              ),
            ),
          ]),
        ]),
      ),
    );
  }
}
