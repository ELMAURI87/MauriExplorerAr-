import 'models.dart';

/// Apertura de archivos desde fuera de la app (v2.0.28): cuando
/// Mauricio toca un PDF en WhatsApp, elige «Abrir» y escoge
/// MauriExplorerAr en el menú nativo de Android, la app debe
/// detectar que es un PDF, abrirlo en su visor y ofrecer
/// «Guardar en…». Este archivo concentra la lógica pura (sin
/// Flutter) para poder probarla: clasificación por tipo MIME o
/// extensión, nombre seguro, nombre único sin sobrescribir y
/// decisión de ruta (visor, diálogo de guardar o aviso de
/// recibidos).

enum IncomingKind { pdf, image, video, audio, text, archive, apk, other }

/// Un archivo que llega desde otra app (VIEW o SEND), ya copiado
/// por el lado nativo a una ruta legible por la app.
class IncomingItem {
  final String path;
  final String name;
  final String? mime;
  final int size;
  const IncomingItem({
    required this.path,
    required this.name,
    this.mime,
    this.size = 0,
  });

  IncomingKind get kind => classifyIncoming(mime: mime, name: name);

  factory IncomingItem.fromMap(Map<String, dynamic> m) => IncomingItem(
        path: m['path'] as String? ?? '',
        name: m['name'] as String? ?? 'archivo',
        mime: m['mime'] as String?,
        size: (m['size'] as num?)?.toInt() ?? 0,
      );
}

const _textExts = {
  'txt', 'md', 'json', 'xml', 'csv', 'log', 'dart', 'kt', 'java',
  'py', 'js', 'html', 'css',
};

String _extOf(String name) =>
    name.contains('.') ? name.split('.').last.toLowerCase() : '';

/// Clasifica el archivo entrante: primero por tipo MIME (lo que
/// declara la app que lo envía, p. ej. WhatsApp con
/// application/pdf) y, si el MIME es genérico o falta, por la
/// extensión del nombre.
IncomingKind classifyIncoming({String? mime, required String name}) {
  final m = (mime ?? '').toLowerCase().split(';').first.trim();
  if (m == 'application/pdf') return IncomingKind.pdf;
  if (m.startsWith('image/')) return IncomingKind.image;
  if (m.startsWith('video/')) return IncomingKind.video;
  if (m.startsWith('audio/')) return IncomingKind.audio;
  if (m == 'application/vnd.android.package-archive') {
    return IncomingKind.apk;
  }
  if (m == 'application/zip' ||
      m == 'application/x-zip-compressed' ||
      m == 'application/x-rar-compressed' ||
      m == 'application/x-7z-compressed' ||
      m == 'application/x-tar' ||
      m == 'application/gzip' ||
      m == 'application/x-gzip') {
    return IncomingKind.archive;
  }
  if (m.startsWith('text/') ||
      m == 'application/json' ||
      m == 'application/xml') {
    return IncomingKind.text;
  }
  final ext = _extOf(name);
  if (ext == 'pdf') return IncomingKind.pdf;
  if (imageExts.contains(ext)) return IncomingKind.image;
  if (videoExts.contains(ext)) return IncomingKind.video;
  if (audioExts.contains(ext)) return IncomingKind.audio;
  if (archiveExts.contains(ext)) return IncomingKind.archive;
  if (ext == 'apk') return IncomingKind.apk;
  if (_textExts.contains(ext)) return IncomingKind.text;
  return IncomingKind.other;
}

const _mimeExt = {
  'application/pdf': 'pdf',
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/gif': 'gif',
  'image/webp': 'webp',
  'video/mp4': 'mp4',
  'audio/mpeg': 'mp3',
  'audio/ogg': 'ogg',
  'text/plain': 'txt',
  'application/zip': 'zip',
  'application/vnd.android.package-archive': 'apk',
};

/// Nombre seguro para guardar: sin rutas ni separadores, y con
/// extensión si el nombre no la trae pero el MIME la declara
/// (algunas apps comparten «documento» sin .pdf).
String sanitizeIncomingName(String raw, {String? mime}) {
  var name = raw.replaceAll('\\', '/').split('/').last.trim();
  name = name.replaceAll(RegExp(r'[\x00-\x1f]'), '').trim();
  if (name.isEmpty || name == '.' || name == '..') name = 'archivo';
  if (_extOf(name).isEmpty) {
    final ext = _mimeExt[(mime ?? '').toLowerCase().split(';').first.trim()];
    if (ext != null) name = '$name.$ext';
  }
  return name;
}

/// Nombre único en destino: si ya existe, «nombre (1).ext»,
/// «nombre (2).ext»… Nunca sobrescribe en silencio.
String uniqueFileName(String name, bool Function(String candidate) exists) {
  if (!exists(name)) return name;
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  var n = 1;
  while (exists('$base ($n)$ext')) {
    n++;
  }
  return '$base ($n)$ext';
}

/// Ruta destino completa para guardar una copia en [destDir] sin
/// sobrescribir lo que ya haya.
String planSaveCopy({
  required String destDir,
  required String desiredName,
  required bool Function(String candidate) exists,
}) {
  final name = uniqueFileName(desiredName, exists);
  final dir = destDir.endsWith('/')
      ? destDir.substring(0, destDir.length - 1)
      : destDir;
  return '$dir/$name';
}

enum IncomingRoute { viewer, saveDialog, receivedNotice }

bool _viewable(IncomingKind k) => k != IncomingKind.other;

/// Qué hacer con lo que llega:
/// - Un solo archivo que la app sabe mostrar → su visor (el PDF
///   en el visor PDF con «Guardar en…»).
/// - Un solo archivo desconocido abierto con VIEW → diálogo de
///   guardar (no hay visor, pero sí puede guardarse donde quiera).
/// - Compartidos (SEND) múltiples o desconocidos → quedan en
///   Descargas/MauriExplorerAr/Recibidos con aviso, como antes.
IncomingRoute routeIncoming({
  required String action,
  required List<IncomingItem> items,
}) {
  if (items.length == 1) {
    final kind = items.first.kind;
    if (_viewable(kind)) return IncomingRoute.viewer;
    if (action == 'view') return IncomingRoute.saveDialog;
  }
  return IncomingRoute.receivedNotice;
}
