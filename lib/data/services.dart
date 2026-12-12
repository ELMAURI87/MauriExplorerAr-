import 'dart:io'; import 'dart:convert';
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
Future<void> copyEntity(String src, String dstDir) async {
  final name = src.split('/').last; var dst = '$dstDir/$name'; var i=1;
  while (await FileSystemEntity.type(dst) != FileSystemEntityType.notFound) { dst = '$dstDir/${name.split('.').first} ($i).${name.split('.').length>1?name.split('.').last:''}'; i++; }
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
  try { await FileSystemEntity.isDirectory(src) ? await Directory(src).rename('$dstDir/${src.split('/').last}') : await File(src).rename('$dstDir/${src.split('/').last}'); }
  catch(_) { await copyEntity(src, dstDir); await deleteEntity(src); }
}
Future<void> deleteEntity(String p) async { if (await FileSystemEntity.isDirectory(p)) await Directory(p).delete(recursive:true); else await File(p).delete(); }
Future<void> trashEntity(String p) async {
  final trash = Directory('/storage/emulated/0/.MauriExplorerAr/Papelera'); await trash.create(recursive:true);
  await moveEntity(p, trash.path);
}
