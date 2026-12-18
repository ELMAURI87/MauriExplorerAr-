// MauriExplorerAr v2.0.26 — «Vigilar descargas de WhatsApp».
// Lógica pura del detector: firmas de archivo, registro de vistos,
// reglas por tipo e historial/deshacer. Sin E/S: el controlador
// (lib/data/whatsapp_watch.dart) hace los escaneos y las acciones.
// Creado por Mauricio Flores.

/// Firma de un archivo de las carpetas de WhatsApp: ruta + tamaño +
/// fecha. Un archivo es «nuevo» si su firma no está en el registro de
/// vistos; si WhatsApp vuelve a descargar el mismo nombre con otro
/// tamaño/fecha, la firma cambia y se detecta otra vez.
class WaFileSig {
  final String path;
  final int size;
  final int modifiedMs;
  const WaFileSig(this.path, this.size, this.modifiedMs);

  String get key => '$path|$size|$modifiedMs';
  String get name => path.split('/').where((e) => e.isNotEmpty).lastOrNull ?? path;
  String get ext {
    final n = name;
    final dot = n.lastIndexOf('.');
    return dot > 0 ? n.substring(dot + 1).toLowerCase() : '';
  }

  static WaFileSig? fromKey(String key) {
    final parts = key.split('|');
    if (parts.length < 3) return null;
    final size = int.tryParse(parts[parts.length - 2]);
    final ms = int.tryParse(parts[parts.length - 1]);
    if (size == null || ms == null) return null;
    return WaFileSig(parts.sublist(0, parts.length - 2).join('|'), size, ms);
  }
}

/// Registro de firmas ya tratadas (avisadas, guardadas o dejadas).
/// Garantiza que cada descarga se detecta una sola vez.
class SeenRegistry {
  final List<String> _keys;
  final Set<String> _set;
  SeenRegistry([Iterable<String> keys = const []])
      : _keys = List.of(keys),
        _set = Set.of(keys);

  bool isSeen(WaFileSig sig) => _set.contains(sig.key);
  int get length => _keys.length;
  List<String> toJson() => List.of(_keys);

  /// Marca una firma como vista. El registro se poda a [cap]
  /// entradas (las más antiguas salen) para no crecer sin límite.
  void markSeen(WaFileSig sig, {int cap = 4000}) {
    if (_set.add(sig.key)) _keys.add(sig.key);
    while (_keys.length > cap) {
      _set.remove(_keys.removeAt(0));
    }
  }

  /// Quita las firmas cuyo archivo ya no existe (poda opcional).
  void pruneMissing(bool Function(String path) exists) {
    _keys.removeWhere((k) {
      final sig = WaFileSig.fromKey(k);
      final gone = sig == null || !exists(sig.path);
      if (gone) _set.remove(k);
      return gone;
    });
  }
}

/// Archivos de [current] cuya firma no está en [seen]: las
/// descargas nuevas. Un archivo aún descargándose cambia de tamaño
/// entre escaneos; el controlador espera a que el tamaño se
/// estabilice antes de llamar aquí con la firma final.
List<WaFileSig> detectNewFiles(
    Iterable<WaFileSig> current, SeenRegistry seen) {
  final out = <WaFileSig>[];
  for (final sig in current) {
    if (!seen.isSeen(sig)) out.add(sig);
  }
  return out;
}

/// Regla por extensión: preguntar siempre, o guardar sola en una
/// carpeta (moviendo o copiando) con aviso discreto.
class WaRule {
  final bool save; // false = preguntar siempre
  final String destDir;
  final bool move;
  const WaRule({required this.save, this.destDir = '', this.move = true});

  static const ask = WaRule(save: false);

  Map<String, dynamic> toJson() =>
      {'save': save, 'dest': destDir, 'move': move};
  factory WaRule.fromJson(Map<String, dynamic> m) => WaRule(
        save: m['save'] == true,
        destDir: m['dest'] as String? ?? '',
        move: m['move'] != false,
      );
}

/// Regla aplicable a una extensión; sin regla guardada, preguntar.
WaRule resolveRule(Map<String, WaRule> rules, String ext) {
  final r = rules[ext.toLowerCase()];
  if (r == null || !r.save || r.destDir.isEmpty) return WaRule.ask;
  return r;
}

/// Entrada del historial: qué se hizo con una descarga.
class WaHistoryEntry {
  final String origin; // ruta en la carpeta de WhatsApp
  final String dest; // ruta final (o la misma si se dejó)
  final bool move; // true movido, false copiado
  final bool left; // true = «Dejar donde está»
  final int atMs;
  final bool undone;
  const WaHistoryEntry({
    required this.origin,
    required this.dest,
    required this.move,
    this.left = false,
    required this.atMs,
    this.undone = false,
  });

  String get name => origin.split('/').where((e) => e.isNotEmpty).lastOrNull ?? origin;

  WaHistoryEntry markUndone() => WaHistoryEntry(
      origin: origin, dest: dest, move: move, left: left, atMs: atMs, undone: true);

  Map<String, dynamic> toJson() => {
        'origin': origin,
        'dest': dest,
        'move': move,
        'left': left,
        'at': atMs,
        'undone': undone,
      };
  factory WaHistoryEntry.fromJson(Map<String, dynamic> m) => WaHistoryEntry(
        origin: m['origin'] as String? ?? '',
        dest: m['dest'] as String? ?? '',
        move: m['move'] == true,
        left: m['left'] == true,
        atMs: (m['at'] as num?)?.toInt() ?? 0,
        undone: m['undone'] == true,
      );
}

/// Petición de apertura llegada al tocar la notificación de una
/// descarga (v2.0.27). [seq] crece con cada toque para consumir
/// cada petición una sola vez; [path] es el archivo pendiente que
/// la notificación señala (null = abrir la lista de pendientes).
class WaOpenRequest {
  final int seq;
  final String? path;
  const WaOpenRequest(this.seq, this.path);
}

/// Qué tratar al abrir desde la notificación: con [WaOpenRequest]
/// que señala un archivo aún pendiente, el diálogo de guardar para
/// ese archivo primero y el resto detrás; sin archivo señalado (o
/// ya tratado), la lista de pendientes sin diálogo automático.
/// Devuelve las rutas del diálogo en orden, o null para la lista.
List<String>? resolveWaOpenPaths(WaOpenRequest req, List<String> pending) {
  final p = req.path;
  if (p == null || !pending.contains(p)) return null;
  return [p, ...pending.where((e) => e != p)];
}

/// ¿Se puede deshacer esta entrada? Solo movimientos no deshechos
/// cuyo archivo sigue en su destino.
bool canUndo(WaHistoryEntry e, bool destExists) =>
    e.move && !e.left && !e.undone && destExists && e.dest != e.origin;

/// Última entrada deshacible del historial, o null.
WaHistoryEntry? lastUndoable(
    List<WaHistoryEntry> history, bool Function(String path) exists) {
  for (final e in history.reversed) {
    if (canUndo(e, exists(e.dest))) return e;
  }
  return null;
}

/// Carpetas de medios de WhatsApp candidatas bajo [root]
/// (almacenamiento primario). Incluye WhatsApp Business (w4b) y la
/// ubicación antigua (WhatsApp/Media en la raíz) por si el teléfono
/// la conserva. El controlador usa las que existan.
List<String> waMediaDirs(String root) {
  final bases = <String>[
    '$root/Android/media/com.whatsapp/WhatsApp/Media',
    '$root/Android/media/com.whatsapp.w4b/WhatsApp Business/Media',
    '$root/WhatsApp/Media',
  ];
  const subs = [
    'WhatsApp Documents',
    'WhatsApp Images',
    'WhatsApp Video',
    'WhatsApp Audio',
    'WhatsApp Voice Notes',
    'WhatsApp Animated Gifs',
    'WhatsApp Stickers',
  ];
  final out = <String>[];
  for (final b in bases) {
    out.add(b);
    for (final s in subs) {
      out.add('$b/$s');
    }
  }
  return out;
}

/// ¿Es un archivo de medios tratable? Fuera: .nomedia, miniaturas,
/// temporales de descarga y archivos ocultos.
bool isWaMediaFile(String path) {
  final lower = path.toLowerCase();
  if (lower.contains('/.thumbnails/')) return false;
  final name = path.split('/').last;
  if (name.startsWith('.')) return false;
  if (name == '.nomedia') return false;
  for (final tmp in ['.tmp', '.part', '.crdownload', '.download']) {
    if (lower.endsWith(tmp)) return false;
  }
  return true;
}

/// Etiqueta en español del tipo de archivo, para el diálogo.
String waTypeLabel(String ext) {
  const docs = {
    'pdf', 'txt', 'md', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx',
    'json', 'xml', 'csv', 'rtf', 'odt', 'ods', 'odp', 'log', 'epub'
  };
  const imgs = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'svg'};
  const vids = {'mp4', 'mkv', 'avi', 'mov', 'webm', '3gp', 'ts', 'm4v'};
  const auds = {'mp3', 'wav', 'ogg', 'opus', 'm4a', 'flac', 'aac'};
  const zips = {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'iso'};
  final e = ext.toLowerCase();
  if (e == 'pdf') return 'Documento PDF';
  if (docs.contains(e)) return 'Documento';
  if (imgs.contains(e)) return 'Imagen';
  if (vids.contains(e)) return 'Vídeo';
  if (auds.contains(e)) return 'Audio';
  if (zips.contains(e)) return 'Comprimido';
  if (e == 'apk') return 'Aplicación APK';
  if (e.isEmpty) return 'Archivo';
  return 'Archivo .$e';
}
