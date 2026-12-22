import 'dart:io'; import 'dart:async'; import 'dart:convert'; import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import '../domain/models.dart';
import '../domain/volumes.dart';
import '../domain/apk_install.dart';
import '../domain/usb_direct.dart';

export '../domain/volumes.dart'
    show VolumeInfo, UsbDeviceInfo, StorageSnapshot, mergeVolumes, mountedRoots;
export '../domain/apk_install.dart' show InstallResult;
class Native {
  static const _c = MethodChannel('mauriexplorer/native');
  static Future<bool> hasAllFiles() async => await _c.invokeMethod<bool>('hasAllFiles') ?? false;
  static Future<void> requestAllFiles() => _c.invokeMethod('requestAllFiles');
  static Future<List<String>> volumes() async => (await _c.invokeMethod<List>('volumes'))?.cast<String>() ?? ['/storage/emulated/0'];

  /// Foto completa del almacenamiento (v2.0.30): volúmenes
  /// fusionados (StorageManager + escaneo de /storage, montados
  /// o no) y dispositivos USB vistos en el puerto. Antes solo
  /// llegaban volúmenes con ruta y montados, y una USB en el
  /// puerto C podía no aparecer o decir «sin unidad» estando
  /// conectada.
  static Future<StorageSnapshot> storageSnapshot() async {
    try {
      final r = await _c.invokeMapMethod<String, dynamic>('storageVolumes');
      if (r != null) return StorageSnapshot.fromMap(r);
    } catch (_) {}
    return const StorageSnapshot(volumes: [
      VolumeInfo(path: '/storage/emulated/0', name: 'Interno',
          removable: false, primary: true, state: 'mounted'),
    ]);
  }

  static Future<List<VolumeInfo>> storageVolumes() async =>
      (await storageSnapshot()).volumes;

  /// Cambios de montaje/USB en vivo (conectar o quitar una USB
  /// con la app abierta refresca Local y los selectores sin
  /// reiniciar; incluye el aviso de detectada no montada).
  static const _volEvents = EventChannel('mauriexplorer/volumes');
  static Stream<StorageSnapshot> get volumeEvents => _volEvents
      .receiveBroadcastStream()
      .map((e) => StorageSnapshot.fromMap(
          Map<String, dynamic>.from(e as Map)));

  /// Pide la concesión SAF del sistema para un volumen sin acceso
  /// directo (o selector genérico si Android no lo expone como
  /// volumen); el permiso queda persistente en el teléfono.
  static Future<bool> requestVolumeAccess(String path) async =>
      await _c.invokeMethod<bool>('requestVolumeAccess', {'path': path}) ?? false;

  /// Instala con el instalador del sistema excluyendo la propia
  /// MauriExplorerAr (v2.0.30). Devuelve el resultado en español:
  /// lanzado, falta permiso de orígenes desconocidos, sin
  /// instalador o error. Nunca bucle a la propia app.
  static Future<InstallResult> installApk(String p) async {
    try {
      final r = await _c.invokeMapMethod<String, dynamic>(
          'installApk', {'path': p});
      return InstallResult.fromMap(r);
    } catch (_) {
      return const InstallResult(
        ok: false,
        code: 'error',
        message:
            'No se pudo iniciar la instalación. Guarda una copia en Descargas y ábrela con Archivos de Android.',
      );
    }
  }

  /// Abre los ajustes de «instalar aplicaciones desconocidas»
  /// para MauriExplorerAr; al volver, el visor se redibuja.
  static Future<bool> openInstallPermissionSettings() async {
    try {
      return await _c.invokeMethod<bool>('openInstallPermissionSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Información del APK con timeout: si el lado nativo tarda o
  /// no responde, el visor enseña error con Reintentar en vez de
  /// quedarse esperando en blanco.
  static Future<Map<String,dynamic>> apkInfo(String p) async {
    final r = await _c
        .invokeMapMethod<String, dynamic>('apkInfo', {'path': p})
        .timeout(const Duration(seconds: 10));
    return r ?? {'ok': false, 'message': 'Android no devolvió la información de este APK.'};
  }
  static Future<bool> openWith(String p, String mime) async =>
      await _c.invokeMethod<bool>('openWith', {'path': p, 'mime': mime}) ?? false;

  /// Abre un enlace no web (tel:, mailto:, sms:, geo:) con su app.
  static Future<bool> openUrl(String url) async {
    try {
      return await _c.invokeMethod<bool>('openUrl', {'url': url}) ?? false;
    } catch (_) {
      return false;
    }
  }
  /// BIBLIOTECA: rutas reales vía MediaStore nativo (kind: images, video,
  /// audio, documents, apk, compressed, recent), fecha descendente.
  static Future<List<Map<String,dynamic>>> mediaFiles(String kind, {int limit=800}) async {
    final r = await _c.invokeMethod<List>('mediaFiles', {'kind': kind, 'limit': limit});
    return (r ?? []).map((e)=>Map<String,dynamic>.from(e as Map)).toList();
  }
  static Future<void> requestMediaPermissions() => _c.invokeMethod('requestMediaPermissions');
  static Future<List<String>> sharedFiles() async => (await _c.invokeMethod<List>('sharedFiles'))?.cast<String>() ?? [];

  /// Petición de apertura desde otra app (v2.0.28): el lado
  /// nativo copia el archivo entrante (VIEW a la caché de
  /// abiertos, SEND a Recibidos) y guarda la petición; aquí se
  /// recoge una sola vez por secuencia. Null si no hay ninguna.
  static Future<Map<String, dynamic>?> takeIncomingOpen() async {
    try {
      return await _c.invokeMapMethod<String, dynamic>('takeIncomingOpen');
    } catch (_) {
      return null;
    }
  }
  /// Miniatura real (JPEG) de vídeo/PDF/documento/audio/APK, con caché
  /// en disco nativa. Null si no se puede generar.
  static Future<Uint8List?> thumbnail(String path) async =>
      await _c.invokeMethod<Uint8List>('thumbnail', {'path': path});
  /// Duración de vídeo/audio en ms (v2.0.20, galería del servidor
  /// explorable). -1 si no se conoce.
  static Future<int> mediaDuration(String path) async =>
      await _c.invokeMethod<int>('mediaDuration', {'path': path}) ?? -1;
}
/// ¿Se puede leer el volumen con acceso directo a archivos? Si no,
/// la UI ofrece conceder el acceso SAF del sistema.
Future<bool> volumeReadable(String path) async {
  try {
    await Directory(path).list(followLinks: false).take(1).toList();
    return true;
  } catch (_) {
    return false;
  }
}

/// Raíz del almacenamiento primario real (usuario 0 en casi todos,
/// pero en multiusuario/perfil de trabajo puede ser emulated/10).
/// Se fija al arrancar desde Native.volumes(); antes todo apuntaba
/// fijo a emulated/0 y favoritos/papelera caían en otro usuario.
String primaryRoot = '/storage/emulated/0';
Future<void> initPrimaryRoot() async {
  try {
    for (final v in await Native.volumes()) {
      if (v.startsWith('/storage/emulated/')) { primaryRoot = v; break; }
    }
  } catch (_) {}
}

class Store {
  static File get _f => File('$primaryRoot/.MauriExplorerAr/store.json');
  static Future<void> _chain = Future<void>.value();
  static Future<Map<String,dynamic>> load() async {
    try { final d=jsonDecode(await _f.readAsString());
      return d is Map ? d.cast<String,dynamic>() : <String,dynamic>{}; }
    catch(_) { return {}; }
  }
  static Future<void> _writeAtomic(Map<String,dynamic> m) async {
    await _f.parent.create(recursive:true);
    final tmp=File('${_f.path}.tmp');
    await tmp.writeAsString(jsonEncode(m), flush:true);
    await tmp.rename(_f.path);
  }
  /// Guardado atómico y serializado (temporal + renombrar). Antes era
  /// writeAsString directo: dos guardados a la vez (p. ej. la caché del
  /// índice de búsqueda y un favorito) podían truncar el archivo y
  /// perder claves enteras, favoritos incluidos.
  static Future<void> save(Map<String,dynamic> m) {
    final done=Completer<void>();
    _chain=_chain.then((_) async {
      try{ await _writeAtomic(m); done.complete(); }
      catch(e){ done.completeError(e); }
    }).catchError((_) {});
    return done.future;
  }
  /// Lee, modifica y guarda en una sola operación serializada: nadie
  /// pisa los cambios de otro entre la lectura y la escritura.
  static Future<void> update(void Function(Map<String,dynamic> store) fn) {
    final done=Completer<void>();
    _chain=_chain.then((_) async {
      try{ final s=await load(); fn(s); await _writeAtomic(s); done.complete(); }
      catch(e){ done.completeError(e); }
    }).catchError((_) {});
    return done.future;
  }
}

/// Ruta normalizada para comparar favoritos: sin barras dobles ni
/// barra final (MediaStore, listados y selectores no siempre dan la
/// misma forma de la misma ruta).
String normPath(String p){
  var s=p.trim().replaceAll('\\','/');
  while(s.contains('//')) s=s.replaceAll('//','/');
  if(s.length>1 && s.endsWith('/')) s=s.substring(0,s.length-1);
  return s;
}

/// Favoritos (estrella) con estado ÚNICO compartido por todas las
/// pantallas. Causa raíz del «Favoritos no muestra nada»: antes cada
/// ExplorerScreen guardaba su propia copia del conjunto leída al
/// abrirse y al marcar escribía esa copia entera en el store; marcar
/// en una carpeta borraba lo marcado en otra pantalla abierta debajo
/// (cada carpeta es una pantalla nueva apilada), así que los
/// favoritos se perdían unos a otros. Ahora toda operación relee el
/// estado guardado y aplica solo su cambio.
class Favorites {
  static final ValueNotifier<Set<String>> notifier =
      ValueNotifier<Set<String>>(<String>{});
  static bool _loaded=false;
  static Set<String> get current => notifier.value;
  static bool contains(String p)=> notifier.value.contains(normPath(p));
  static Set<String> _parse(Map<String,dynamic> s){
    final out=<String>{};
    for(final key in ['favs','favorites','favoritos']){
      final v=s[key];
      if(v is List){ for(final e in v){ final p=normPath('$e'); if(p.isNotEmpty) out.add(p); } }
    }
    return out;
  }
  static void _write(Map<String,dynamic> s, Set<String> set){
    s['favs']=set.toList()..sort();
    s.remove('favorites'); s.remove('favoritos');
  }
  static Future<void> ensureLoaded() async {
    if(_loaded) return; _loaded=true;
    await refresh();
  }
  static Future<void> refresh() async {
    try{ final fresh=_parse(await Store.load());
      final cur=notifier.value;
      if(fresh.length!=cur.length || !fresh.containsAll(cur)) notifier.value=fresh;
    }catch(_){}
  }
  /// Alterna un favorito releyendo el estado guardado. Devuelve true
  /// si quedó marcado.
  static Future<bool> toggle(String path) async {
    final p=normPath(path); var added=false;
    await Store.update((s){ final set=_parse(s);
      added=!set.contains(p);
      added?set.add(p):set.remove(p);
      _write(s,set); });
    await refresh();
    return added;
  }
  static Future<void> addAll(Iterable<String> paths) async {
    await Store.update((s){ final set=_parse(s);
      for(final p in paths){ final n=normPath(p); if(n.isNotEmpty) set.add(n); }
      _write(s,set); });
    await refresh();
  }
  /// Quita rutas (y lo que cuelgue de ellas, p. ej. una carpeta).
  static Future<void> removeAll(Iterable<String> paths) async {
    final rm=paths.map(normPath).toSet();
    await Store.update((s){ final set=_parse(s)
      ..removeWhere((f)=> rm.any((r)=> f==r || f.startsWith('$r/')));
      _write(s,set); });
    await refresh();
  }
  /// Actualiza rutas tras renombrar/mover (incluye descendientes).
  static Future<void> remap(String oldP, String newP) async {
    final o=normPath(oldP), n=normPath(newP);
    if(o==n || o.isEmpty) return;
    await Store.update((s){ final set=_parse(s)
      .map((f)=> f==o?n:(f.startsWith('$o/')?'$n${f.substring(o.length)}':f)).toSet();
      _write(s,set); });
    await refresh();
  }
  /// Quita favoritos cuya ruta ya no existe. Devuelve cuántos quitó.
  static Future<int> pruneMissing() async {
    final missing=<String>[];
    for(final p in current){
      if(await FileSystemEntity.type(p)==FileSystemEntityType.notFound) missing.add(p);
    }
    if(missing.isEmpty) return 0;
    await removeAll(missing);
    return missing.length;
  }
}
/// Orden por defecto: fecha descendente (más recientes primero),
/// carpetas primero. El explorador pasa el orden elegido por el
/// usuario; los selectores heredan este defecto.
Future<List<FileItem>> listDir(String path, {bool hidden=false, SortMode sort=SortMode.date, bool asc=false, String filter=''}) async {
  final dir = Directory(path); final out = <FileItem>[];
  await for (final e in dir.list(followLinks:false)) {
    final name = e.path.split('/').last;
    if (!hidden && name.startsWith('.')) continue;
    if (filter.isNotEmpty && !name.toLowerCase().contains(filter.toLowerCase())) continue;
    try { out.add(FileItem(e, await e.stat())); } catch(_) {}
  }
  out.sort((a,b){ if(a.isDir!=b.isDir) return a.isDir?-1:1; int r=0;
    switch(sort){ case SortMode.name: r=a.name.toLowerCase().compareTo(b.name.toLowerCase()); break;
      case SortMode.date: r=a.modified.compareTo(b.modified); break;
      case SortMode.size: r=a.size.compareTo(b.size); break;
      case SortMode.type: r=a.ext.compareTo(b.ext); break; }
    return asc?r:-r; });
  return out;
}
/// Raíces navegables: almacenamiento interno + SD/USB detectados.
/// Devuelve pares (ruta, etiqueta). Incluye Descargas como acceso.
/// v2.0.18: volúmenes vía StorageManager (USB OTG incluido) con su
/// nombre real; se re-consulta en cada llamada y las pantallas
/// escuchan Native.volumeEvents para refrescar al conectar/desconectar.
Future<List<(String,String)>> storageRoots() async {
  StorageSnapshot? snap;
  try { snap = await Native.storageSnapshot(); } catch (_) {}
  // USB abierta directamente (v2.0.31): destino válido en
  // Mover/Copiar/Guardar aunque Android no la monte.
  (String, String)? usbRoot;
  try {
    final st = await Native._c
        .invokeMapMethod<String, dynamic>('usbDirectState');
    if (st != null && st['open'] == true && st['writable'] == true) {
      final name = (st['deviceName'] as String? ?? 'Memoria USB');
      usbRoot = (usbDirectPath('/'), 'USB directa · $name');
    }
  } catch (_) {}
  if (snap != null && snap.mountedExternals.isNotEmpty) {
    final roots = mountedRoots(snap, primaryRoot: primaryRoot);
    if (usbRoot != null) roots.insert(roots.length - 1, usbRoot);
    return roots;
  }
  final out = mountedRoots(
      snap ?? const StorageSnapshot(), primaryRoot: primaryRoot);
  final seen = out.map((r) => r.$1).toSet();
  final unmountedPaths = <String>{
    for (final v in snap?.externalVolumes ?? const <VolumeInfo>[])
      if (!v.mounted && v.path.isNotEmpty) v.path,
  };
  // Respaldo de escaneo solo si el nativo no vio ninguna externa
  // montada y el directorio se puede leer de verdad; una unidad
  // desconectada o sin montar nunca se ofrece como raíz muerta.
  try {
    await for(final e in Directory('/storage').list(followLinks:false)){
      final name=e.path.split('/').last;
      if(e is Directory && name!='emulated' && name!='self' &&
          !unmountedPaths.contains(e.path) && seen.add(e.path) &&
          await volumeReadable(e.path)){
        out.insert(out.length - 1, (e.path, 'USB / SD'));
      }
    }
  } catch(_){}
  if (usbRoot != null) out.insert(out.length - 1, usbRoot);
  return out;
}
/// ¿[path] es [root] o está dentro de [root]?
bool isInside(String path, String root) =>
    path==root || path.startsWith('$root/');
/// Copia un archivo o carpeta del teléfono a la USB abierta
/// directamente (v2.0.31), recursivo para carpetas.
Future<String> _copyToUsbDirect(String src, String destDir,
    {bool Function()? isCancelled}) async {
  final name = src.split('/').last;
  final dest = destDir == '/' ? '/$name' : '$destDir/$name';
  if (await FileSystemEntity.isDirectory(src)) {
    final mk = await Native._c.invokeMapMethod<String, dynamic>(
        'usbDirectMkdir', {'path': dest});
    if (mk?['ok'] != true) {
      throw StateError(mk?['message'] as String? ??
          'No se pudo crear la carpeta en la USB.');
    }
    await for (final e in Directory(src).list()) {
      if (isCancelled?.call() == true) throw StateError('cancelado');
      await _copyToUsbDirect(e.path, dest, isCancelled: isCancelled);
    }
    return usbDirectPath(dest);
  }
  final r = await Native._c.invokeMapMethod<String, dynamic>(
      'usbDirectCopyIn', {'srcPath': src, 'destDir': destDir});
  if (r?['ok'] != true) {
    throw StateError(
        r?['message'] as String? ?? 'No se pudo copiar a la USB.');
  }
  return usbDirectPath(dest);
}
/// Copia por trozos (cancelable a mitad de un archivo grande) y
/// devuelve la ruta real creada (puede llevar sufijo si había choque).
Future<String> copyEntity(String src, String dstDir,
    {bool Function()? isCancelled}) async {
  if (isUsbDirectPath(dstDir)) {
    return _copyToUsbDirect(src, usbInnerPath(dstDir),
        isCancelled: isCancelled);
  }
  if (isInside(dstDir, src)) {
    throw ArgumentError('No se puede copiar una carpeta dentro de sí misma');
  }
  final name = src.split('/').last;
  final dst = await _uniquePath(dstDir, name);
  Future<void> copyFile(String from, String to) async {
    final sink = File(to).openWrite();
    try {
      await for (final chunk in File(from).openRead()) {
        if (isCancelled?.call() == true) {
          await sink.close();
          try { await File(to).delete(); } catch (_) {}
          throw StateError('cancelado');
        }
        sink.add(chunk);
      }
      await sink.close();
    } catch (e) {
      try { await sink.close(); } catch (_) {}
      rethrow;
    }
  }
  if (await FileSystemEntity.isDirectory(src)) {
    await Directory(dst).create(recursive:true);
    await for (final e in Directory(src).list(recursive:true)) {
      final rel = e.path.substring(src.length);
      if (e is Directory) await Directory('$dst$rel').create(recursive:true);
      else if (e is File) { await File('$dst$rel').parent.create(recursive:true); await copyFile(e.path, '$dst$rel'); }
    }
  } else { await copyFile(src, dst); }
  return dst;
}
/// Mueve y devuelve la ruta final real.
Future<String> moveEntity(String src, String dstDir,
    {bool Function()? isCancelled}) async {
  if (isUsbDirectPath(dstDir)) {
    final real = await _copyToUsbDirect(src, usbInnerPath(dstDir),
        isCancelled: isCancelled);
    await deleteEntity(src);
    return real;
  }
  if (isInside(dstDir, src)) {
    throw ArgumentError('No se puede mover una carpeta dentro de sí misma');
  }
  if (File(src).parent.path == dstDir) return src; // ya está ahí
  final dst = await _uniquePath(dstDir, src.split('/').last);
  try { await FileSystemEntity.isDirectory(src) ? await Directory(src).rename(dst) : await File(src).rename(dst); return dst; }
  catch(_) { final real = await copyEntity(src, dstDir, isCancelled: isCancelled); await deleteEntity(src); return real; }
}
Future<void> deleteEntity(String p) async { if (await FileSystemEntity.isDirectory(p)) await Directory(p).delete(recursive:true); else await File(p).delete(); }
String get kTrashDir => '$primaryRoot/.MauriExplorerAr/Papelera';
Future<String> _uniquePath(String dir, String name) async {
  var dst='$dir/$name'; var i=1;
  final dot=name.lastIndexOf('.');
  while(await FileSystemEntity.type(dst)!=FileSystemEntityType.notFound){
    dst=dot>0?'$dir/${name.substring(0,dot)} ($i)${name.substring(dot)}':'$dir/$name ($i)'; i++; }
  return dst;
}
/// Mueve a la Papelera guardando el origen para poder restaurar.
/// Devuelve (ruta en papelera, origenGuardado). Si el metadato no se
/// puede escribir, se intenta un sidecar junto al archivo; si tampoco,
/// origenGuardado=false y la UI avisa (antes caía en Descargas sin decir).
Future<(String,bool)> trashEntity(String p) async {
  final trash=Directory(kTrashDir); await trash.create(recursive:true);
  String dst;
  try {
    dst=await _uniquePath(trash.path,p.split('/').last);
    await FileSystemEntity.isDirectory(p) ? await Directory(p).rename(dst) : await File(p).rename(dst);
  } catch(_) { dst = await copyEntity(p, trash.path); await deleteEntity(p); }
  final metaJson=jsonEncode({'origin':p,'deleted':DateTime.now().toIso8601String()});
  var saved=false;
  try { final meta=Directory('$kTrashDir/.meta'); await meta.create(recursive:true);
    await File('${meta.path}/${dst.split('/').last}.json').writeAsString(metaJson); saved=true; } catch(_){}
  if(!saved){ try { await File('$dst.maurimeta.json').writeAsString(metaJson); saved=true; } catch(_){} }
  return (dst, saved);
}
/// Restaura un elemento de la Papelera a su carpeta de origen
/// (o a Descargas si no consta el origen). Devuelve la ruta final.
Future<String> restoreFromTrash(String p) async {
  String origin='$primaryRoot/Download/${p.split('/').last}';
  final meta=File('$kTrashDir/.meta/${p.split('/').last}.json');
  final sidecar=File('$p.maurimeta.json');
  var found=false;
  try { final m=jsonDecode(await meta.readAsString()); if(m['origin'] is String){ origin=m['origin']; found=true; } } catch(_){}
  if(!found){ try { final m=jsonDecode(await sidecar.readAsString()); if(m['origin'] is String) origin=m['origin']; } catch(_){} }
  final dir=File(origin).parent.path; await Directory(dir).create(recursive:true);
  String dst;
  try {
    dst=await _uniquePath(dir, origin.split('/').last);
    await FileSystemEntity.isDirectory(p) ? await Directory(p).rename(dst) : await File(p).rename(dst);
  } catch(_) { dst = await copyEntity(p, dir); await deleteEntity(p); }
  try { await meta.delete(); } catch(_){}
  try { await sidecar.delete(); } catch(_){}
  return dst;
}
Future<void> deleteFromTrash(String p) async {
  await deleteEntity(p);
  try { await File('$kTrashDir/.meta/${p.split('/').last}.json').delete(); } catch(_){}
  try { await File('$p.maurimeta.json').delete(); } catch(_){}
}
/// Vacía contando aciertos y errores (antes la UI siempre decía
/// «Papelera vaciada» aunque hubieran fallado elementos).
Future<(int,int)> emptyTrash() async {
  final d=Directory(kTrashDir); if(!await d.exists()) return (0,0);
  var done=0, errors=0;
  await for(final e in d.list()){ try{ await deleteEntity(e.path); done++; }catch(_){ errors++; } }
  return (done, errors);
}
