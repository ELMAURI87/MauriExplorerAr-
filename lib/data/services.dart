import 'dart:io'; import 'dart:convert'; import 'dart:typed_data';
import 'package:flutter/services.dart';
import '../domain/models.dart';
class Native {
  static const _c = MethodChannel('mauriexplorer/native');
  static Future<bool> hasAllFiles() async => await _c.invokeMethod<bool>('hasAllFiles') ?? false;
  static Future<void> requestAllFiles() => _c.invokeMethod('requestAllFiles');
  static Future<List<String>> volumes() async => (await _c.invokeMethod<List>('volumes'))?.cast<String>() ?? ['/storage/emulated/0'];
  static Future<void> installApk(String p) => _c.invokeMethod('installApk', {'path': p});
  static Future<Map<String,dynamic>> apkInfo(String p) async => Map<String,dynamic>.from(await _c.invokeMethod('apkInfo', {'path': p}) ?? {});
  static Future<void> openWith(String p, String mime) => _c.invokeMethod('openWith', {'path': p, 'mime': mime});
  /// BIBLIOTECA: rutas reales vía MediaStore nativo (kind: images, video,
  /// audio, documents, apk, compressed, recent), fecha descendente.
  static Future<List<Map<String,dynamic>>> mediaFiles(String kind, {int limit=800}) async {
    final r = await _c.invokeMethod<List>('mediaFiles', {'kind': kind, 'limit': limit});
    return (r ?? []).map((e)=>Map<String,dynamic>.from(e as Map)).toList();
  }
  static Future<void> requestMediaPermissions() => _c.invokeMethod('requestMediaPermissions');
  static Future<List<String>> sharedFiles() async => (await _c.invokeMethod<List>('sharedFiles'))?.cast<String>() ?? [];
  /// Miniatura real (JPEG) de vídeo/PDF/documento/audio/APK, con caché
  /// en disco nativa. Null si no se puede generar.
  static Future<Uint8List?> thumbnail(String path) async =>
      await _c.invokeMethod<Uint8List>('thumbnail', {'path': path});
}
class Store {
  static File get _f => File('/storage/emulated/0/.MauriExplorerAr/store.json');
  static Future<Map<String,dynamic>> load() async { try { return jsonDecode(await _f.readAsString()); } catch(_) { return {}; } }
  static Future<void> save(Map<String,dynamic> m) async { await _f.parent.create(recursive:true); await _f.writeAsString(jsonEncode(m)); }
}
Future<List<FileItem>> listDir(String path, {bool hidden=false, SortMode sort=SortMode.name, bool asc=true, String filter=''}) async {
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
Future<List<(String,String)>> storageRoots() async {
  final out=<(String,String)>[('/storage/emulated/0','Interno')];
  final seen={'/storage/emulated/0'};
  try {
    for(final v in await Native.volumes()){
      if(v.isEmpty || !seen.add(v)) continue;
      out.add((v, 'SD/USB ${v.split('/').last}'));
    }
  } catch(_){}
  try {
    await for(final e in Directory('/storage').list(followLinks:false)){
      final name=e.path.split('/').last;
      if(e is Directory && name!='emulated' && name!='self' && seen.add(e.path)){
        out.add((e.path, 'SD/USB $name'));
      }
    }
  } catch(_){}
  out.add(('/storage/emulated/0/Download','Descargas'));
  return out;
}
/// ¿[path] es [root] o está dentro de [root]?
bool isInside(String path, String root) =>
    path==root || path.startsWith('$root/');
Future<void> copyEntity(String src, String dstDir) async {
  if (isInside(dstDir, src)) {
    throw ArgumentError('No se puede copiar una carpeta dentro de sí misma');
  }
  final name = src.split('/').last;
  final dst = await _uniquePath(dstDir, name);
  if (await FileSystemEntity.isDirectory(src)) {
    await Directory(dst).create(recursive:true);
    await for (final e in Directory(src).list(recursive:true)) {
      final rel = e.path.substring(src.length);
      if (e is Directory) await Directory('$dst$rel').create(recursive:true);
      else if (e is File) { await File('$dst$rel').parent.create(recursive:true); await e.copy('$dst$rel'); }
    }
  } else { await File(src).copy(dst); }
}
Future<void> moveEntity(String src, String dstDir) async {
  if (isInside(dstDir, src)) {
    throw ArgumentError('No se puede mover una carpeta dentro de sí misma');
  }
  if (File(src).parent.path == dstDir) return; // ya está ahí
  final dst = await _uniquePath(dstDir, src.split('/').last);
  try { await FileSystemEntity.isDirectory(src) ? await Directory(src).rename(dst) : await File(src).rename(dst); }
  catch(_) { await copyEntity(src, dstDir); await deleteEntity(src); }
}
Future<void> deleteEntity(String p) async { if (await FileSystemEntity.isDirectory(p)) await Directory(p).delete(recursive:true); else await File(p).delete(); }
const kTrashDir = '/storage/emulated/0/.MauriExplorerAr/Papelera';
Future<String> _uniquePath(String dir, String name) async {
  var dst='$dir/$name'; var i=1;
  final dot=name.lastIndexOf('.');
  while(await FileSystemEntity.type(dst)!=FileSystemEntityType.notFound){
    dst=dot>0?'$dir/${name.substring(0,dot)} ($i)${name.substring(dot)}':'$dir/$name ($i)'; i++; }
  return dst;
}
/// Mueve a la Papelera guardando el origen para poder restaurar.
Future<void> trashEntity(String p) async {
  final trash=Directory(kTrashDir); await trash.create(recursive:true);
  final name=p.split('/').last;
  final dst=await _uniquePath(trash.path,name);
  try { await FileSystemEntity.isDirectory(p) ? await Directory(p).rename(dst) : await File(p).rename(dst); }
  catch(_) { await copyEntity(p, trash.path); await deleteEntity(p); }
  try { final meta=Directory('$kTrashDir/.meta'); await meta.create(recursive:true);
    await File('${meta.path}/${dst.split('/').last}.json').writeAsString(jsonEncode({'origin':p,'deleted':DateTime.now().toIso8601String()})); } catch(_){}
}
/// Restaura un elemento de la Papelera a su carpeta de origen
/// (o a Descargas si no consta el origen). Devuelve la ruta final.
Future<String> restoreFromTrash(String p) async {
  String origin='/storage/emulated/0/Download/${p.split('/').last}';
  final meta=File('$kTrashDir/.meta/${p.split('/').last}.json');
  try { final m=jsonDecode(await meta.readAsString()); if(m['origin'] is String) origin=m['origin']; } catch(_){}
  final dir=File(origin).parent.path; await Directory(dir).create(recursive:true);
  final dst=await _uniquePath(dir, origin.split('/').last);
  try { await FileSystemEntity.isDirectory(p) ? await Directory(p).rename(dst) : await File(p).rename(dst); }
  catch(_) { await copyEntity(p, dir); await deleteEntity(p); }
  try { await meta.delete(); } catch(_){}
  return dst;
}
Future<void> deleteFromTrash(String p) async {
  await deleteEntity(p);
  try { await File('$kTrashDir/.meta/${p.split('/').last}.json').delete(); } catch(_){}
}
Future<void> emptyTrash() async {
  final d=Directory(kTrashDir); if(!await d.exists()) return;
  await for(final e in d.list()){ try{ await deleteEntity(e.path); }catch(_){} }
}
