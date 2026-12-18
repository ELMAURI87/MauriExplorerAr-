// MauriExplorerAr v2.0.26 — pantalla «Vigilar descargas de WhatsApp».
// Interruptor, pendientes con diálogo de guardar (selector de
// carpeta completo, mover/copiar, recordar por tipo), reglas e
// historial con deshacer. Diálogos siempre (nunca hojas eléctricas),
// navegable por D-pad. Creado por Mauricio Flores.
import 'dart:io';

import 'package:flutter/material.dart';

import '../data/services.dart';
import '../data/whatsapp_watch.dart';
import '../domain/models.dart';
import '../domain/whatsapp_watch.dart' as domain;
import 'archives.dart';
import 'theme.dart';

/// Diálogo «¿Dónde lo guardo?» para una o varias descargas nuevas.
/// Devuelve true si se trató al menos un archivo.
Future<bool> showWaSaveDialog(BuildContext context, List<String> paths) async {
  if (paths.isEmpty) return false;
  final wa = WhatsAppWatch.instance;
  var done = false;
  var remaining = List<String>.of(paths);
  while (remaining.isNotEmpty) {
    final path = remaining.first;
    if (!File(path).existsSync()) {
      remaining.removeAt(0);
      continue;
    }
    final result = await showDialog<_SaveChoice>(
      context: context,
      barrierDismissible: false,
      builder: (c) => _SaveDialog(path: path, total: remaining.length),
    );
    if (result == null) break; // «Ahora no»: queda pendiente
    switch (result.action) {
      case 'leave':
        await wa.leave(path);
        done = true;
        remaining.removeAt(0);
      case 'save':
        try {
          await wa.saveFromDialog(path, result.destDir!,
              move: result.move, remember: result.remember);
          done = true;
          remaining.removeAt(0);
          if (result.applyAll && remaining.isNotEmpty) {
            for (final p in List.of(remaining)) {
              try {
                await wa.saveFromDialog(p, result.destDir!,
                    move: result.move);
                remaining.remove(p);
              } catch (_) {}
            }
          }
        } catch (e) {
          if (!context.mounted) return done;
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text('No se pudo guardar: $e')));
          remaining.removeAt(0);
        }
    }
    if (!context.mounted) break;
  }
  return done;
}

class _SaveChoice {
  final String action; // save | leave
  final String? destDir;
  final bool move;
  final bool remember;
  final bool applyAll;
  const _SaveChoice(this.action,
      {this.destDir, this.move = true, this.remember = false, this.applyAll = false});
}

class _SaveDialog extends StatefulWidget {
  final String path;
  final int total;
  const _SaveDialog({required this.path, required this.total});
  @override
  State<_SaveDialog> createState() => _SaveDialogState();
}

class _SaveDialogState extends State<_SaveDialog> {
  String? _dest;
  bool _move = true;
  bool _remember = false;
  bool _applyAll = false;

  String get _name => widget.path.split('/').last;
  String get _ext =>
      _name.contains('.') ? _name.split('.').last.toLowerCase() : '';

  @override
  Widget build(BuildContext context) {
    var size = 0;
    try {
      size = File(widget.path).lengthSync();
    } catch (_) {}
    return AlertDialog(
      icon: const OrbIcon3D(icon: Icons.chat, color: kGreen, size: 56),
      title: const Text('Archivo nuevo de WhatsApp'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_name,
                style: const TextStyle(
                    fontWeight: FontWeight.w800, fontSize: 15)),
            const SizedBox(height: 4),
            Text(
                '${domain.waTypeLabel(_ext)} · ${fmtSize(size)}'
                '${widget.total > 1 ? ' · quedan ${widget.total} por tratar' : ''}',
                style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 14),
            const Text('¿Dónde quieres guardarlo?',
                style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            FilledButton.tonalIcon(
              icon: const Icon(Icons.folder_open),
              label: Text(_dest == null
                  ? 'Elegir carpeta…'
                  : 'Carpeta: ${_dest!.split('/').last}'),
              onPressed: () async {
                final picked = await pickFolder(context,
                    initial: _dest ?? '$primaryRoot/Download',
                    title: 'Guardar en…');
                if (picked != null && mounted) {
                  setState(() => _dest = picked);
                }
              },
            ),
            if (_dest != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(_dest!,
                    style:
                        const TextStyle(color: Colors.white54, fontSize: 12)),
              ),
            const SizedBox(height: 12),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(
                    value: true,
                    icon: Icon(Icons.drive_file_move),
                    label: Text('Mover')),
                ButtonSegment(
                    value: false,
                    icon: Icon(Icons.copy),
                    label: Text('Copiar')),
              ],
              selected: {_move},
              onSelectionChanged: (s) => setState(() => _move = s.first),
            ),
            const SizedBox(height: 6),
            Text(
                _move
                    ? 'El archivo sale de la carpeta de WhatsApp y queda solo en tu carpeta.'
                    : 'El archivo se queda también en WhatsApp y se crea una copia en tu carpeta.',
                style: const TextStyle(color: Colors.white54, fontSize: 12)),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _remember,
              onChanged: (v) => setState(() => _remember = v ?? false),
              title: Text('Recordar para este tipo (.$_ext)'),
              subtitle: const Text(
                  'Los próximos se guardarán solos en esa carpeta, con aviso discreto.'),
            ),
            if (widget.total > 1)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _applyAll,
                onChanged: (v) => setState(() => _applyAll = v ?? false),
                title: Text('Aplicar a los ${widget.total} archivos'),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Ahora no')),
        TextButton(
            onPressed: () =>
                Navigator.pop(context, const _SaveChoice('leave')),
            child: const Text('Dejar donde está')),
        FilledButton(
          onPressed: _dest == null
              ? null
              : () => Navigator.pop(
                  context,
                  _SaveChoice('save',
                      destDir: _dest,
                      move: _move,
                      remember: _remember,
                      applyAll: _applyAll)),
          child: const Text('Guardar'),
        ),
      ],
    );
  }
}

/// Pantalla de la sección: interruptor, permiso, pendientes,
/// reglas e historial.
class WhatsAppWatchScreen extends StatefulWidget {
  /// Al abrir desde la notificación: con [autoHandlePath] se abre
  /// directamente el diálogo de guardar de ese archivo; sin él se
  /// muestra la lista de pendientes (v2.0.27).
  final bool autoHandle;
  final String? autoHandlePath;
  const WhatsAppWatchScreen(
      {super.key, this.autoHandle = false, this.autoHandlePath});
  @override
  State<WhatsAppWatchScreen> createState() => _WhatsAppWatchScreenState();

  /// Hay una pantalla de la sección montada: el manejador global
  /// le deja a ella atender la petición de apertura.
  static bool isOpen = false;
}

class _WhatsAppWatchScreenState extends State<WhatsAppWatchScreen> {
  final _wa = WhatsAppWatch.instance;
  bool _granted = true;
  List<String> _dirs = const [];
  bool _handling = false;

  @override
  void initState() {
    super.initState();
    WhatsAppWatchScreen.isOpen = true;
    _wa.openRequest.addListener(_onOpenRequest);
    _refresh();
  }

  @override
  void dispose() {
    _wa.openRequest.removeListener(_onOpenRequest);
    WhatsAppWatchScreen.isOpen = false;
    super.dispose();
  }

  /// Toque en la notificación con la sección ya abierta: atender
  /// la petición aquí mismo, sin apilar otra pantalla.
  void _onOpenRequest() {
    final req = _wa.openRequest.value;
    if (req == null || _handling) return;
    _wa.consumeOpenRequest();
    _handlePaths(domain.resolveWaOpenPaths(req, _wa.pending));
  }

  Future<void> _refresh() async {
    // La petición de apertura se atiende primero: el diálogo no
    // debe esperar al listado de carpetas vigiladas.
    if (widget.autoHandle) {
      final req =
          domain.WaOpenRequest(0, widget.autoHandlePath);
      _handlePaths(domain.resolveWaOpenPaths(req, _wa.pending));
    }
    try {
      _granted = await Native.hasAllFiles();
    } catch (_) {}
    _dirs = await _wa.watchDirs();
    if (mounted) setState(() {});
  }

  /// Abre el diálogo de guardar para [paths] (null = solo lista).
  /// Si el diálogo se cierra sin elegir, los pendientes siguen
  /// esperando y el aviso se vuelve a publicar.
  Future<void> _handlePaths(List<String>? paths) async {
    if (paths == null || paths.isEmpty || _handling) return;
    _handling = true;
    // Post-frame + frame programado: sin scheduleFrame el
    // callback podría no ejecutarse nunca en una pantalla quieta.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) {
        _handling = false;
        return;
      }
      await showWaSaveDialog(context, paths);
      _handling = false;
      if (_wa.pending.isNotEmpty) {
        await _wa.repostPendingNotification();
      }
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Vigilar descargas de WhatsApp')),
      body: ValueListenableBuilder<int>(
        valueListenable: _wa.tick,
        builder: (_, __, ___) => ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
          children: [
            ElectricCard(
              accent: kGreen,
              child: Row(children: [
                const OrbIcon3D(icon: Icons.chat, color: kGreen, size: 52),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Vigilar descargas de WhatsApp',
                          style: TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 4),
                      Text(
                        _wa.on
                            ? 'Encendido: al descargar un archivo de un chat te preguntaré dónde guardarlo.'
                            : 'Al descargar un archivo de un chat, te preguntaré dónde guardarlo.',
                        style: const TextStyle(color: Colors.white70),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: _wa.on,
                  onChanged: (v) async {
                    await _wa.setOn(v);
                    await _refresh();
                  },
                ),
              ]),
            ),
            if (!_granted) ...[
              const SizedBox(height: 12),
              ElectricCard(
                accent: kGold,
                onTap: () async {
                  await Native.requestAllFiles();
                  await _refresh();
                },
                child: const Row(children: [
                  OrbIcon3D(icon: Icons.lock_open, color: kGold, size: 48),
                  SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      'Falta el permiso de acceso a todos los archivos: sin él no puedo ver las carpetas de WhatsApp. Toca para concederlo.',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                  Icon(Icons.chevron_right, color: kGold),
                ]),
              ),
            ],
            const SizedBox(height: 12),
            Text(
              _dirs.isEmpty
                  ? 'No se detectó ninguna carpeta de WhatsApp en este dispositivo. Si instalas WhatsApp, aparecerá aquí.'
                  : 'Carpetas vigiladas: ${_dirs.length} (documentos, imágenes, vídeos, audios y notas de voz).',
              style: const TextStyle(color: Colors.white54, fontSize: 12.5),
            ),
            // Los pendientes se muestran siempre que los haya,
            // aunque la vigilancia se haya apagado después.
            if (_wa.pending.isNotEmpty) ...[
              const SectionTitle('Esperando dónde guardarlos'),
              for (final p in List.of(_wa.pending)) _pendingCard(p),
              const SizedBox(height: 8),
              FilledButton.icon(
                icon: const Icon(Icons.folder_open),
                label: const Text('Guardar todos en…'),
                onPressed: () async {
                  final dest = await pickFolder(context,
                      initial: '$primaryRoot/Download',
                      title: 'Guardar todos en…');
                  if (dest == null || !mounted) return;
                  for (final p in List.of(_wa.pending)) {
                    try {
                      await _wa.saveFromDialog(p, dest, move: true);
                    } catch (_) {}
                  }
                  if (mounted) setState(() {});
                },
              ),
            ],
            const SectionTitle('Reglas por tipo de archivo'),
            if (_wa.rules.isEmpty)
              const Text(
                'Sin reglas: se te preguntará siempre. Al guardar un archivo puedes marcar «Recordar para este tipo» y los próximos de ese tipo se guardarán solos.',
                style: TextStyle(color: Colors.white70),
              ),
            for (final e in _wa.rules.entries) _ruleCard(e.key, e.value),
            const SectionTitle('Historial'),
            if (_wa.undoable != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: FilledButton.tonalIcon(
                  icon: const Icon(Icons.undo),
                  label: Text(
                      'Deshacer último movimiento («${_wa.undoable!.name}»)'),
                  onPressed: () async {
                    final ok = await _wa.undoLast();
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                        content: Text(ok
                            ? 'Movimiento deshecho: el archivo volvió a WhatsApp.'
                            : 'No se pudo deshacer: el archivo ya no está en su destino.')));
                    setState(() {});
                  },
                ),
              ),
            if (_wa.history.isEmpty)
              const Text('Aún no se ha tratado ninguna descarga.',
                  style: TextStyle(color: Colors.white70)),
            for (final h in _wa.history.reversed.take(30)) _historyCard(h),
            const SizedBox(height: 18),
            const Text(
              'Nunca se borra nada sin tu elección: «Dejar donde está» no toca el archivo, y los movimientos se pueden deshacer desde aquí. · Creado por Mauricio Flores',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pendingCard(String path) {
    var size = 0;
    try {
      size = File(path).lengthSync();
    } catch (_) {}
    final ext = path.contains('.') ? path.split('.').last.toLowerCase() : '';
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: ElectricCard(
        accent: kCyan,
        onTap: () async {
          await showWaSaveDialog(context, [path]);
          if (mounted) setState(() {});
        },
        child: Row(children: [
          const OrbIcon3D(icon: Icons.download, color: kCyan, size: 46),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(path.split('/').last,
                    style: const TextStyle(fontWeight: FontWeight.w800)),
                Text('${domain.waTypeLabel(ext)} · ${fmtSize(size)}',
                    style: const TextStyle(color: Colors.white70)),
              ],
            ),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.folder_open, size: 18),
            label: const Text('Guardar en…'),
            onPressed: () async {
              await showWaSaveDialog(context, [path]);
              if (mounted) setState(() {});
            },
          ),
        ]),
      ),
    );
  }

  Widget _ruleCard(String ext, domain.WaRule rule) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: ElectricCard(
        accent: kViolet,
        onTap: () => _editRule(ext, rule),
        child: Row(children: [
          const OrbIcon3D(icon: Icons.rule, color: kViolet, size: 46),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('.${ext.toUpperCase()} · ${domain.waTypeLabel(ext)}',
                    style: const TextStyle(fontWeight: FontWeight.w800)),
                Text(
                    'Guardar solo en ${rule.destDir.split('/').last} (${rule.move ? 'mover' : 'copiar'})',
                    style: const TextStyle(color: Colors.white70)),
                Text(rule.destDir,
                    style:
                        const TextStyle(color: Colors.white38, fontSize: 11.5)),
              ],
            ),
          ),
          const Icon(Icons.edit, color: Colors.white54),
        ]),
      ),
    );
  }

  Future<void> _editRule(String ext, domain.WaRule rule) async {
    var move = rule.move;
    final v = await showDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setSt) => AlertDialog(
          title: Text('Regla para .$ext'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('Guardar solo en: ${rule.destDir}',
                style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 10),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('Mover')),
                ButtonSegment(value: false, label: Text('Copiar')),
              ],
              selected: {move},
              onSelectionChanged: (s) => setSt(() => move = s.first),
            ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, 'ask'),
                child: const Text('Preguntar siempre')),
            TextButton(
                onPressed: () => Navigator.pop(c, 'folder'),
                child: const Text('Cambiar carpeta…')),
            FilledButton(
                onPressed: () => Navigator.pop(c, 'save'),
                child: const Text('Guardar')),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (v == 'ask') {
      await _wa.setRule(ext, domain.WaRule.ask);
    } else if (v == 'folder') {
      final dest = await pickFolder(context,
          initial: rule.destDir, title: 'Guardar .$ext en…');
      if (dest != null) {
        await _wa.setRule(
            ext, domain.WaRule(save: true, destDir: dest, move: move));
      }
    } else if (v == 'save') {
      await _wa.setRule(ext,
          domain.WaRule(save: true, destDir: rule.destDir, move: move));
    }
    if (mounted) setState(() {});
  }

  Widget _historyCard(domain.WaHistoryEntry h) {
    final d = DateTime.fromMillisecondsSinceEpoch(h.atMs);
    final when =
        '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    final what = h.undone
        ? 'Movimiento deshecho (volvió a WhatsApp)'
        : h.left
            ? 'Dejado donde estaba'
            : h.move
                ? 'Movido a ${h.dest.split('/').sublist(0, h.dest.split('/').length - 1).last}'
                : 'Copiado a ${h.dest.split('/').sublist(0, h.dest.split('/').length - 1).last}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        decoration: card3d(radius: 16),
        padding: const EdgeInsets.all(12),
        child: Row(children: [
          Icon(h.undone ? Icons.undo : (h.left ? Icons.chat : Icons.folder),
              color: h.undone ? kGold : kCyan),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(h.name,
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                Text('$what · $when',
                    style: const TextStyle(color: Colors.white54, fontSize: 12)),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
