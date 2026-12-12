import 'dart:io';
enum SortMode { name, date, size, type }
class FileItem {
  final FileSystemEntity entity; final FileStat? stat;
  final int? _size; final DateTime? _modified;
  FileItem(this.entity, this.stat) : _size=null, _modified=null;
  /// Sin FileStat (datos de MediaStore/isolate): tamaño y fecha directos.
  FileItem.raw(this.entity, {required int size, required DateTime modified})
      : stat=null, _size=size, _modified=modified;
  String get path => entity.path;
  String get name => path.split('/').where((e)=>e.isNotEmpty).lastOrNull ?? path;
  bool get isDir => entity is Directory;
  int get size => _size ?? stat?.size ?? 0;
  DateTime get modified => _modified ?? stat?.modified ?? DateTime.fromMillisecondsSinceEpoch(0);
  String get ext => name.contains('.') ? name.split('.').last.toLowerCase() : '';
}
String fmtSize(int b){ if(b<1024) return '$b B'; if(b<1048576) return '${(b/1024).toStringAsFixed(1)} KB'; if(b<1073741824) return '${(b/1048576).toStringAsFixed(1)} MB'; return '${(b/1073741824).toStringAsFixed(2)} GB'; }
const imageExts={'jpg','jpeg','png','gif','webp','bmp','heic','svg'};
const videoExts={'mp4','mkv','avi','mov','webm','3gp','ts','m4v'};
const audioExts={'mp3','wav','ogg','opus','m4a','flac','aac'};
const docExts={'pdf','txt','md','doc','docx','xls','xlsx','ppt','pptx','json','xml','csv','rtf','odt','ods','odp','log'};
const archiveExts={'zip','rar','7z','tar','gz','bz2','xz','iso'};
