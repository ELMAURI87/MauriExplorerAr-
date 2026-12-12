import 'dart:io';
enum SortMode { name, date, size, type }
class FileItem {
  final FileSystemEntity entity; final FileStat stat;
  FileItem(this.entity, this.stat);
  String get path => entity.path;
  String get name => path.split('/').where((e)=>e.isNotEmpty).lastOrNull ?? path;
  bool get isDir => entity is Directory;
  int get size => stat.size;
  DateTime get modified => stat.modified;
  String get ext => name.contains('.') ? name.split('.').last.toLowerCase() : '';
}
String fmtSize(int b){ if(b<1024) return '$b B'; if(b<1048576) return '${(b/1024).toStringAsFixed(1)} KB'; if(b<1073741824) return '${(b/1048576).toStringAsFixed(1)} MB'; return '${(b/1073741824).toStringAsFixed(2)} GB'; }
const imageExts={'jpg','jpeg','png','gif','webp','bmp','heic'};
const videoExts={'mp4','mkv','avi','mov','webm','3gp','ts'};
const audioExts={'mp3','wav','ogg','opus','m4a','flac','aac'};
const docExts={'pdf','txt','md','doc','docx','xls','xlsx','ppt','pptx','json','xml','csv'};
const archiveExts={'zip','rar','7z','tar','gz','bz2','xz'};
