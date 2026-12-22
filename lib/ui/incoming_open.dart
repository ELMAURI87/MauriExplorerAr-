import 'dart:io';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../data/incoming_open.dart';
import '../domain/incoming_open.dart';
import '../domain/models.dart';
import 'archives.dart';
import 'explorer.dart';
import 'theme.dart';
import 'viewers.dart';

/// Apertura desde otra app (v2.0.28): enruta lo que llega al
/// visor que corresponde (el PDF al visor PDF) con la opción
/// «Guardar en…», ofrece guardar los tipos sin visor y avisa de
/// los compartidos que quedan en Recibidos.

FileItem _asItem(IncomingItem it) => FileItem.raw(File(it.path),
    size: it.size, modified: DateTime.now());

/// Botón «Guardar en…» para la barra de los visores cuando el
/// archivo viene de otra app; desde dentro actúa como «Guardar
/// una copia en…».
class SaveCopyAction extends StatelessWidget {
  final FileItem item;
  final bool external;
  const SaveCopyAction({super.key, required this.item, this.external = false});

  @override
  Widget build(BuildContext context) => IconButton(
        icon: const Icon(Icons.save_alt),
        tooltip: external ? 'Guardar en…' : 'Guardar una copia en…',
        onPressed: () => saveCopyFlow(context, item),
      );
}

class ShareAction extends StatelessWidget {
  final FileItem item;
  const ShareAction({super.key, required this.item});

  @override
  Widget build(BuildContext context) => IconButton(
        icon: const Icon(Icons.share),
        tooltip: 'Compartir',
        onPressed: () => Share.shareXFiles([XFile(item.path)]),
      );
}

/// Flujo completo de guardar una copia: selector de carpeta,
/// copia por streaming con progreso y confirmación con la ruta
/// y «Abrir carpeta». Nunca sobrescribe: si el nombre ya existe
/// en destino se guarda con sufijo y se dice en la confirmación.
/// El archivo de origen (p. ej. el de WhatsApp) no se toca.
Future<void> saveCopyFlow(BuildContext context, FileItem item) async {
  final destDir = await pickFolder(context, title: 'Guardar en…');
  if (destDir == null || !context.mounted) return;
  final src = File(item.path);
  if (!await src.exists()) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('El archivo ya no está disponible para guardarlo.')));
    }
    return;
  }
  final destPath = planSaveCopy(
    destDir: destDir,
    desiredName: sanitizeIncomingName(item.name),
    exists: (c) => File('$destDir/$c').existsSync(),
  );
  final renamed = destPath.split('/').last != item.name;
  final progress = ValueNotifier<double?>(null);
  var cancelled = false;
  if (!context.mounted) return;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (c) => AlertDialog(
      title: const Text('Guardando…'),
      content: ValueListenableBuilder<double?>(
        valueListenable: progress,
        builder: (_, v, __) => Column(mainAxisSize: MainAxisSize.min, children: [
          LinearProgressIndicator(value: v),
          const SizedBox(height: 12),
          Text(item.name, maxLines: 2, overflow: TextOverflow.ellipsis),
          if (v != null) Text('${(v * 100).round()} %'),
        ]),
      ),
      actions: [
        TextButton(
            onPressed: () => cancelled = true,
            child: const Text('Cancelar')),
      ],
    ),
  );
  String? error;
  try {
    final total = await src.length();
    final dst = File(destPath);
    final sink = dst.openWrite();
    var copied = 0;
    try {
      await for (final chunk in src.openRead()) {
        if (cancelled) break;
        sink.add(chunk);
        copied += chunk.length;
        progress.value = total > 0 ? copied / total : null;
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (cancelled) {
      try {
        await dst.delete();
      } catch (_) {}
    }
  } catch (e) {
    error = '$e';
    try {
      await File(destPath).delete();
    } catch (_) {}
  }
  if (!context.mounted) return;
  Navigator.pop(context); // cierra el progreso
  if (cancelled) {
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Guardado cancelado.')));
    return;
  }
  if (error != null) {
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo guardar: $error')));
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('Guardado'),
      content: Text(renamed
          ? 'Ya había un archivo con ese nombre, así que se guardó como:\n$destPath'
          : 'El archivo se guardó en:\n$destPath'),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(c), child: const Text('Cerrar')),
        FilledButton.icon(
          icon: const Icon(Icons.folder_open),
          label: const Text('Abrir carpeta'),
          autofocus: true,
          onPressed: () {
            Navigator.pop(c);
            Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => ExplorerScreen(
                        title: destDir.split('/').last, path: destDir)));
          },
        ),
      ],
    ),
  );
}

/// Diálogo para un archivo sin visor abierto desde otra app:
/// no se puede mostrar, pero sí guardarse donde Mauricio quiera.
Future<void> _saveOnlyDialog(BuildContext context, IncomingItem it) async {
  final item = _asItem(it);
  await showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('Archivo recibido'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.insert_drive_file, size: 48, color: kCyan),
        const SizedBox(height: 10),
        Text(it.name,
            textAlign: TextAlign.center,
            style: const TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text(fmtSize(it.size), style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 8),
        const Text(
            'Este tipo de archivo no tiene visor en la app, pero puedes guardarlo donde quieras.',
            textAlign: TextAlign.center),
      ]),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancelar')),
        FilledButton.icon(
          icon: const Icon(Icons.save_alt),
          label: const Text('Guardar en…'),
          autofocus: true,
          onPressed: () {
            Navigator.pop(c);
            saveCopyFlow(context, item);
          },
        ),
      ],
    ),
  );
}

Widget _viewerFor(IncomingItem it) {
  final item = _asItem(it);
  return switch (it.kind) {
    IncomingKind.pdf => PdfViewer(item: item, external: true),
    IncomingKind.image => ImageViewer(items: [item], index: 0, external: true),
    IncomingKind.video => VideoViewer(item: item, external: true),
    IncomingKind.audio => AudioViewer(items: [item], index: 0, external: true),
    IncomingKind.text => TextViewer(item: item, external: true),
    IncomingKind.archive => ArchiveScreen(path: it.path),
    IncomingKind.apk => ApkViewer(item: item, external: true),
    IncomingKind.other => const SizedBox.shrink(),
  };
}

/// Ruta entrante ya abierta (kind:ruta). Repetir la apertura
/// del mismo archivo desde una tercera app no apila otro visor
/// encima (eso dejaba superficies blancas al volver, v2.0.30):
/// el que ya está abierto es el que se ve.
String? _openIncomingKey;
int _lastHandledSeq = 0;

/// Atiende una petición de apertura desde otra app. Lo llama el
/// manejador global de MauriApp con el Navigator raíz. Devuelve
/// false si aún no hay Navigator listo y hay que reintentarlo en
/// el siguiente frame/reanudación sin perder la petición.
bool handleIncomingRequest(BuildContext context, IncomingRequest req) {
  if (req.seq <= _lastHandledSeq) return true;
  _lastHandledSeq = req.seq;
  if (req.error != null && req.error!.isNotEmpty) {
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const OrbIcon3D(
            icon: Icons.error_outline, color: kRed, size: 56),
        title: const Text('No se pudo abrir el archivo'),
        content: Text(req.error!),
        actions: [
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(c),
            child: const Text('Volver'),
          ),
        ],
      ),
    );
    return true;
  }
  if (req.items.isEmpty) return true;
  final route = routeIncoming(action: req.action, items: req.items);
  switch (route) {
    case IncomingRoute.viewer:
      final first = req.items.first;
      final key = '${first.kind.name}:${first.path}';
      if (_openIncomingKey == key) return true;
      _openIncomingKey = key;
      Navigator.push(
        context,
        MaterialPageRoute(
          settings: RouteSettings(name: 'incoming:$key'),
          builder: (_) => _viewerFor(first),
        ),
      ).whenComplete(() {
        if (_openIncomingKey == key) _openIncomingKey = null;
      });
    case IncomingRoute.saveDialog:
      _saveOnlyDialog(context, req.items.first);
    case IncomingRoute.receivedNotice:
      final n = req.items.length;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            '$n archivo(s) recibido(s) en Descargas/MauriExplorerAr/Recibidos'),
        action: SnackBarAction(
          label: 'Ver',
          onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => const ExplorerScreen(
                      title: 'Recibidos',
                      path:
                          '/storage/emulated/0/Download/MauriExplorerAr/Recibidos'))),
        ),
      ));
  }
  return true;
}
