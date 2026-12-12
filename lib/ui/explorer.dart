import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import '../domain/models.dart'; import '../data/services.dart'; import 'theme.dart'; import 'viewers.dart'; import 'archives.dart'; import 'network.dart'; import 'search.dart'; import 'thumb.dart';

class ExplorerScreen extends StatefulWidget { final String title; final String path; final Set<String>? onlyExts;
  /// Categoría de BIBLIOTECA (images/video/audio/documents/apk/compressed/recent):
  /// se carga vía MediaStore nativo, no escaneando todo el almacenamiento.
  final String? libraryKind;
  const ExplorerScreen({super.key, required this.title, required this.path, this.onlyExts, this.libraryKind});
  @override State<ExplorerScreen> createState()=>_ES(); }
class _ES extends State<ExplorerScreen> {
  late String path; List<FileItem> items=[]; bool grid=false, hidden=false, asc=true, loading=true;
  SortMode sort=SortMode.name; String filter=''; final selected=<String>{};
  List<String> clipboard=[]; bool cut=false; Set<String> favs={};
  String? error; String source='';
  bool get isLibrary => widget.libraryKind!=null;
  bool get isTrash => path==kTrashDir;
  @override void initState(){ super.initState(); path=widget.path;
    if(isLibrary){ sort=SortMode.date; asc=false; } _load(); }
  Future<void> _load() async { if(mounted) setState(()=>loading=true);
    error=null;
    try { final store=await Store.load(); favs=((store['favs'] as List?)??[]).cast<String>().toSet(); } catch(_){}
    try {
      if(isLibrary) { items=await _loadLibrary(widget.libraryKind!); }
      else if(widget.onlyExts!=null) { items=await _scanKnown(widget.onlyExts!, [path]); source='carpetas conocidas'; }
      else { items=await listDir(path, hidden:hidden, sort:sort, asc:asc); source=''; }
    } catch(e){ items=[]; error='$e'; }
    if(mounted) setState(()=>loading=false); }
  /// BIBLIOTECA de verdad: MediaStore nativo primero (rápido, rutas reales);
  /// si devuelve vacío (sin permiso o sin indexar), escaneo acotado de
  /// carpetas conocidas, saltando Android/ocultas y sin abortar por carpeta.
  Future<List<FileItem>> _loadLibrary(String kind) async {
    try {
      final rows=await Native.mediaFiles(kind, limit:800);
      // stat de hasta 800 archivos fuera del hilo principal (fluidez).
      final raw=await compute(_statRows,
          rows.map((r)=>'${r['path']??''}').toList());
      final out=raw.map((r)=>FileItem.raw(File(r[0] as String),
          size:r[1] as int,
          modified:DateTime.fromMillisecondsSinceEpoch(r[2] as int))).toList();
      if(out.isNotEmpty){ source='MediaStore de Android'; return out; }
    } catch(e){ error='MediaStore: $e'; }
    final out=await _scanKnown(_extsFor(kind), _foldersFor(kind));
    source='carpetas conocidas (MediaStore vacío)';
    return out;
  }
  Set<String>? _extsFor(String kind)=>switch(kind){
    'images'=>imageExts, 'video'=>videoExts, 'audio'=>audioExts,
    'documents'=>docExts, 'apk'=>{'apk'}, 'compressed'=>archiveExts, _=>null};
  List<String> _foldersFor(String kind){
    const r='/storage/emulated/0';
    const wa=['$r/Android/media/com.whatsapp/WhatsApp/Media','$r/WhatsApp/Media',
      '$r/Android/media/org.telegram.messenger/Telegram'];
    return switch(kind){
      'images'=>['$r/DCIM','$r/Pictures','$r/Download',...wa],
      'video'=>['$r/Movies','$r/DCIM','$r/Download','$r/Pictures',...wa],
      'audio'=>['$r/Music','$r/Download','$r/Recordings','$r/Documents',...wa],
      'documents'=>['$r/Documents','$r/Download','$r/MauriExplorerAr'],
      'apk'=>['$r/Download','$r/Documents','$r/MauriExplorerAr'],
      'compressed'=>['$r/Download','$r/Documents','$r/MauriExplorerAr'],
      _=>['$r/Download','$r/DCIM','$r/Pictures','$r/Movies','$r/Music','$r/Documents',...wa]};
  }
  Future<List<FileItem>> _scanKnown(Set<String>? exts, List<String> roots) async {
    final out=<FileItem>[]; final seen=<String>{};
    for(final rootPath in roots){
      final stack=<(String,int)>[(rootPath,0)];
      while(stack.isNotEmpty && out.length<1500){
        final (dir,depth)=stack.removeLast();
        try{
          await for(final e in Directory(dir).list(followLinks:false)){
            final name=e.path.split('/').last;
            if(e is Directory){
              if(depth>=6 || name.startsWith('.')) continue;
              // No bajar a Android/ salvo las rutas WhatsApp/Telegram ya
              // dadas como raíz explícita (esas entran por roots).
              if(name=='Android' && dir=='/storage/emulated/0') continue;
              if(e.path.contains('/Android/data')||e.path.contains('/Android/obb')) continue;
              stack.add((e.path,depth+1));
            } else if(e is File){
              if(name.startsWith('.')) continue;
              final ext=name.contains('.')?name.split('.').last.toLowerCase():'';
              if(exts!=null && !exts.contains(ext)) continue;
              if(!seen.add(e.path)) continue;
              try{ out.add(FileItem(e, e.statSync())); }catch(_){}
              if(out.length>=1500) break;
            }
          }
        }catch(_){ /* carpeta sin permiso: se salta, no aborta todo */ }
      }
    }
    out.sort((a,b)=>b.modified.compareTo(a.modified));
    return out.take(800).toList();
  }
  List<FileItem> get displayed {
    var out=items.where((e)=>filter.isEmpty||e.name.toLowerCase().contains(filter.toLowerCase())).toList();
    if(isLibrary){ out.sort((a,b){ int r=0;
      switch(sort){ case SortMode.name: r=a.name.toLowerCase().compareTo(b.name.toLowerCase()); break;
        case SortMode.date: r=a.modified.compareTo(b.modified); break;
        case SortMode.size: r=a.size.compareTo(b.size); break;
        case SortMode.type: r=a.ext.compareTo(b.ext); break; }
      return asc?r:-r; }); }
    return out;
  }
  Future<void> _grantAndRetry() async {
    try{ await Native.requestMediaPermissions(); }catch(_){}
    try{ await Native.requestAllFiles(); }catch(_){}
    await Future<void>.delayed(const Duration(milliseconds:600));
    _load();
  }
  void _open(FileItem it){ if(it.isDir){ Navigator.push(context, MaterialPageRoute(
      builder:(_)=>ExplorerScreen(title:it.name, path:it.path))); return; }
    final same=items.where((e)=>!e.isDir).toList(); final idx=same.indexWhere((e)=>e.path==it.path);
    Widget? v;
    if(imageExts.contains(it.ext)) v=ImageViewer(items:same.where((e)=>imageExts.contains(e.ext)).toList(),
        index:same.where((e)=>imageExts.contains(e.ext)).toList().indexWhere((e)=>e.path==it.path));
    else if(videoExts.contains(it.ext)) v=VideoViewer(item:it);
    else if(audioExts.contains(it.ext)) v=AudioViewer(items:same.where((e)=>audioExts.contains(e.ext)).toList(),
        index:same.where((e)=>audioExts.contains(e.ext)).toList().indexWhere((e)=>e.path==it.path));
    else if(archiveExts.contains(it.ext)) v=ArchiveScreen(path:it.path);
    else if(it.ext=='pdf') v=PdfViewer(item:it);
    else if(it.ext=='apk') v=ApkViewer(item:it);
    else if({'txt','md','json','xml','csv','log','dart','kt','java','py','js','html','css'}.contains(it.ext)) v=TextViewer(item:it);
    if(v!=null) Navigator.push(context, MaterialPageRoute(builder:(_)=>v!));
    else Native.openWith(it.path, '*/*'); }
  Future<void> _menu(FileItem it) async {
    final sel = selected.isNotEmpty ? selected.toList() : [it.path];
    if(isTrash){ await showModalBottomSheet(context:context, backgroundColor:Colors.transparent, isScrollControlled:true, builder:(c)=>ElectricMenuSheet(title:it.name, children:[
      _mi(c, Icons.restore_from_trash, 'Restaurar', () async { for(final p in sel){ final d=await restoreFromTrash(p); _msg('Restaurado en $d'); } selected.clear(); _load(); }),
      _mi(c, Icons.delete_forever, 'Eliminar definitivo', () async {
        final ok=await showDialog<bool>(context:context, builder:(c2)=>AlertDialog(title:const Text('Eliminar definitivo'),
          content:Text('Se borrarán ${sel.length} elemento(s) para siempre. No se puede deshacer.'),
          actions:[TextButton(onPressed:()=>Navigator.pop(c2,false), child:const Text('Cancelar')),
            FilledButton(onPressed:()=>Navigator.pop(c2,true), child:const Text('Eliminar'))]));
        if(ok==true){ for(final p in sel) await deleteFromTrash(p); selected.clear(); _msg('Eliminado definitivo'); _load(); } }),
      _mi(c, Icons.info, 'Propiedades', ()=>_props(it)),
    ])); return; }
    await showModalBottomSheet(context:context, backgroundColor:Colors.transparent, isScrollControlled:true, builder:(c)=>ElectricMenuSheet(title:it.name, children:[
      _mi(c, Icons.open_in_new, 'Abrir', ()=>_open(it)),
      _mi(c, Icons.apps, 'Abrir con…', ()=>Native.openWith(it.path,'*/*')),
      _mi(c, Icons.copy, 'Copiar', (){ clipboard=sel; cut=false; _msg('${sel.length} copiado(s)'); }),
      _mi(c, Icons.content_cut, 'Mover (cortar)', (){ clipboard=sel; cut=true; _msg('Pega en la carpeta destino'); }),
      _mi(c, Icons.drive_file_rename_outline, 'Renombrar', ()=>_rename(it)),
      _mi(c, Icons.delete, 'Eliminar (papelera)', () async { for(final p in sel) await trashEntity(p); selected.clear(); _msg('Movido a la Papelera'); _load(); }),
      _mi(c, Icons.star, favs.contains(it.path)?'Quitar de favoritos':'Favorito', () async {
        favs.contains(it.path)?favs.remove(it.path):favs.add(it.path);
        final s=await Store.load(); s['favs']=favs.toList(); await Store.save(s); setState((){}); }),
      _mi(c, Icons.share, 'Compartir', ()=>_share(sel)),
      _mi(c, Icons.archive, 'Comprimir a ZIP', () async { await compressToZip(context, sel, destDir: isLibrary?File(it.path).parent.path:path); _load(); }),
      if(archiveExts.contains(it.ext)) _mi(c, Icons.unarchive, 'Extraer…', ()=>Navigator.push(context, MaterialPageRoute(builder:(_)=>ArchiveScreen(path:it.path)))),
      _mi(c, Icons.folder_open, 'Ir a su carpeta', ()=>Navigator.push(context, MaterialPageRoute(
        builder:(_)=>ExplorerScreen(title:'Carpeta', path:File(it.path).parent.path)))),
      _mi(c, Icons.info, 'Propiedades', ()=>_props(it)),
    ])); }

  // ── Barra de selección múltiple completa y visible (explorador y
  // BIBLIOTECA comparten esta pantalla): eliminar, copiar, mover,
  // compartir, comprimir, renombrar (si uno), propiedades y todo.
  Future<void> _deleteSelected() async {
    final sel=selected.toList();
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      title:const Text('Eliminar'),
      content:Text('¿Mover ${sel.length} elemento(s) a la papelera de MauriExplorerAr?'),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Eliminar'))]));
    if(ok!=true) return;
    var done=0; for(final x in sel){ try{ await trashEntity(x); done++; }catch(_){} }
    selected.clear(); _msg('$done elemento(s) movidos a la Papelera'); _load();
  }
  void _propsSelected() {
    final sel=items.where((e)=>selected.contains(e.path)).toList();
    if(sel.length==1){ _props(sel.first); return; }
    final total=sel.where((e)=>!e.isDir).fold<int>(0,(a,e)=>a+e.size);
    showDialog(context:context, builder:(c)=>AlertDialog(
      title:Text('${sel.length} elementos'),
      content:Text('Carpetas: ${sel.where((e)=>e.isDir).length}\n'
        'Archivos: ${sel.where((e)=>!e.isDir).length}\n'
        'Tamaño total: ${fmtSize(total)}'),
      actions:[FilledButton(onPressed:()=>Navigator.pop(c), child:const Text('Cerrar'))]));
  }
  Widget _selectionBar() {
    final sel=selected.toList();
    final one=sel.length==1 ? items.where((e)=>e.path==sel.first).firstOrNull : null;
    return SelectionActionBar(count:sel.length,
      onClear:()=>setState(()=>selected.clear()),
      actions: isTrash ? [
        SelAction(Icons.restore_from_trash,'Restaurar',() async {
          for(final x in sel){ try{ await restoreFromTrash(x); }catch(_){} }
          selected.clear(); _msg('Restaurado(s)'); _load(); }, color:kGreen),
        SelAction(Icons.delete_forever,'Eliminar definitivo',() async {
          final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
            title:const Text('Eliminar definitivo'),
            content:Text('Se borrarán ${sel.length} elemento(s) para siempre. No se puede deshacer.'),
            actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
              FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Eliminar'))]));
          if(ok==true){ for(final x in sel) await deleteFromTrash(x);
            selected.clear(); _msg('Eliminado definitivo'); _load(); } }, color:kRed),
        SelAction(Icons.select_all,'Seleccionar todo',
          ()=>setState(()=>selected.addAll(displayed.map((e)=>e.path)))),
        SelAction(Icons.info,'Propiedades',_propsSelected),
      ] : [
        SelAction(Icons.delete,'Eliminar',_deleteSelected, color:kRed),
        SelAction(Icons.copy,'Copiar',(){ clipboard=sel; cut=false;
          _msg('${sel.length} copiado(s): entra en la carpeta destino y pulsa Pegar aquí'); setState((){}); }),
        SelAction(Icons.content_cut,'Mover',(){ clipboard=sel; cut=true;
          _msg('Entra en la carpeta destino y pulsa Pegar aquí'); setState((){}); }),
        SelAction(Icons.share,'Compartir',()=>_share(sel), color:kGold),
        SelAction(Icons.archive,'Comprimir',() async {
          await compressToZip(context, sel,
            destDir: isLibrary?File(sel.first).parent.path:path);
          selected.clear(); _load(); }),
        if(one!=null) SelAction(Icons.drive_file_rename_outline,'Renombrar',()=>_rename(one)),
        SelAction(Icons.info,'Propiedades',_propsSelected),
        SelAction(Icons.select_all,'Seleccionar todo',
          ()=>setState(()=>selected.addAll(displayed.map((e)=>e.path))), color:kGreen),
      ]);
  }
  Widget _mi(BuildContext c, IconData i, String t, VoidCallback f)=>ElectricMenuItem(icon:i, label:t,
    color: t.startsWith('Eliminar')?kRed:(t=='Compartir'?kGold:kCyan),
    onTap:() async { Navigator.pop(c); await Future<void>.delayed(const Duration(milliseconds:280)); f(); });
  void _msg(String m)=>ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(m)));
  Future<void> _share(List<String> paths) async {
    await showModalBottomSheet(context:context, backgroundColor:Colors.transparent, isScrollControlled:true,
      builder:(c)=>ElectricMenuSheet(title:'Compartir', children:[
      ElectricMenuItem(icon:Icons.send, label:'PasaArchivos (dentro de la app)', autofocus:true,
        subtitle:'Red local o internet, directo', onTap:(){ Navigator.pop(c);
          Navigator.push(context, MaterialPageRoute(builder:(_)=>PasaShareScreen(paths:paths))); }),
      ElectricMenuItem(icon:Icons.share, label:'Compartir de Android', color:kGold,
        onTap:(){ Navigator.pop(c); Share.shareXFiles(paths.map((p)=>XFile(p)).toList()); }),
    ])); }
  Future<void> _rename(FileItem it) async { final ctrl=TextEditingController(text:it.name);
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(title:const Text('Renombrar'),
      content:TextField(controller:ctrl, autofocus:true),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Guardar'))]));
    if(ok==true && ctrl.text.trim().isNotEmpty){ await File(it.path).rename('${File(it.path).parent.path}/${ctrl.text.trim()}'); _load(); } }
  void _props(FileItem it)=>showDialog(context:context, builder:(c)=>AlertDialog(title:Text(it.name),
    content:Text('Ruta: ${it.path}\nTipo: ${it.isDir?'Carpeta':it.ext}\nTamaño: ${it.isDir?'-':fmtSize(it.size)}\nModificado: ${it.modified}'),
    actions:[FilledButton(onPressed:()=>Navigator.pop(c), child:const Text('Cerrar'))]));
  Future<void> _create(bool folder) async { final ctrl=TextEditingController();
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      title:Text(folder?'Nueva carpeta':'Nuevo archivo'), content:TextField(controller:ctrl, autofocus:true),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Crear'))]));
    if(ok==true && ctrl.text.trim().isNotEmpty){ final p='$path/${ctrl.text.trim()}';
      folder?await Directory(p).create():await File(p).create(); _load(); } }

  // ── Organizar por tipo (pedido de Mauricio): crea una carpeta por tipo
  // y mueve ahí los archivos de ESTA carpeta, con confirmación, progreso
  // y deshacer. No toca subcarpetas ni sobrescribe (renombra si choca).
  String _typeFolder(String ext){
    if(imageExts.contains(ext)) return 'Imágenes';
    if(videoExts.contains(ext)) return 'Vídeos';
    if(audioExts.contains(ext)) return 'Audio';
    if(docExts.contains(ext)) return 'Documentos';
    if(ext=='apk'||ext=='aab'||ext=='xapk') return 'APK';
    if(archiveExts.contains(ext)) return 'Comprimidos';
    return 'Otros';
  }
  String _uniquePath(String dest){
    if(FileSystemEntity.typeSync(dest)==FileSystemEntityType.notFound) return dest;
    final dir=File(dest).parent.path; final name=dest.split('/').last;
    final dot=name.lastIndexOf('.');
    final stem=dot>0?name.substring(0,dot):name; final ext=dot>0?name.substring(dot):'';
    var i=1; while(true){ final cand='$dir/$stem ($i)$ext';
      if(FileSystemEntity.typeSync(cand)==FileSystemEntityType.notFound) return cand; i++; }
  }
  Future<void> _organize() async {
    if(isLibrary || isTrash) return;
    final files=items.where((e)=>!e.isDir).toList();
    if(files.isEmpty){ _msg('No hay archivos sueltos que organizar en esta carpeta'); return; }
    final groups=<String,List<FileItem>>{};
    for(final f in files) groups.putIfAbsent(_typeFolder(f.ext),()=>[]).add(f);
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      icon:const OrbIcon3D(icon:Icons.auto_awesome_motion, color:kCyan, size:56),
      title:const Text('Organizar por tipo'),
      content:Text('Se moverán ${files.length} archivo(s) de esta carpeta a:\n\n'
        '${groups.entries.map((e)=>'• ${e.key}: ${e.value.length}').join('\n')}\n\n'
        'Las subcarpetas no se tocan y nada se sobrescribe. Podrás deshacerlo.'),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Organizar'))]));
    if(ok!=true || !mounted) return;
    final progress=ValueNotifier<double>(0);
    showDialog(context:context, barrierDismissible:false, builder:(c)=>AlertDialog(
      title:const Text('Organizando…'),
      content:ValueListenableBuilder<double>(valueListenable:progress,
        builder:(_,v,__)=>Column(mainAxisSize:MainAxisSize.min, children:[
          LinearProgressIndicator(value:v, color:kCyan, backgroundColor:kCard2),
          const SizedBox(height:12), Text('${(v*files.length).round()} de ${files.length} archivo(s)')]))));
    final moves=<(String,String)>[]; var done=0; var errors=0;
    for(final entry in groups.entries){
      final dir=Directory('$path/${entry.key}');
      try{ await dir.create(recursive:true); }catch(_){ errors+=entry.value.length; done+=entry.value.length; progress.value=done/files.length; continue; }
      for(final f in entry.value){
        try{
          final dest=_uniquePath('${dir.path}/${f.name}');
          try{ await File(f.path).rename(dest); }
          catch(_){ await File(f.path).copy(dest); await File(f.path).delete(); }
          moves.add((f.path,dest));
        }catch(_){ errors++; }
        done++; progress.value=done/files.length;
      }
    }
    if(mounted) Navigator.pop(context); // cierra progreso
    try{ final s=await Store.load();
      s['lastOrganize']={'folder':path,'at':DateTime.now().toIso8601String(),
        'moves':moves.map((m)=>[m.$1,m.$2]).toList()};
      await Store.save(s); }catch(_){}
    selected.clear(); await _load();
    if(!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content:Text('Organizados ${moves.length} archivo(s) en ${groups.length} carpeta(s)${errors>0?' · $errors con error':''} ⚡'),
      duration:const Duration(seconds:12),
      action:moves.isEmpty?null:SnackBarAction(label:'Deshacer', onPressed:() async {
        var back=0;
        for(final (orig,dest) in moves.reversed){
          try{
            if(await File(dest).exists()){
              final target=_uniquePath(orig);
              try{ await File(dest).rename(target); }
              catch(_){ await File(dest).copy(target); await File(dest).delete(); }
              back++;
            }
          }catch(_){}
        }
        for(final name in groups.keys){
          try{ final d=Directory('$path/$name');
            if(await d.exists() && await d.list().isEmpty) await d.delete(); }catch(_){}
        }
        try{ final s=await Store.load(); s.remove('lastOrganize'); await Store.save(s); }catch(_){}
        await _load(); _msg('Deshecho: $back archivo(s) de vuelta');
      })));
  }

  // ── Restablecer organización (pedido de Mauricio): devuelve cada
  // archivo de la última organización a su sitio original, usando el
  // registro guardado (origen/destino), con confirmación y aviso de
  // los que ya no estén.
  Future<void> _restoreOrganize() async {
    Map<String,dynamic>? reg;
    try{ final s=await Store.load();
      reg=(s['lastOrganize'] as Map?)?.cast<String,dynamic>(); }catch(_){}
    final moves=((reg?['moves'] as List?)??[])
        .map((e)=>(e as List).map((x)=>'$x').toList())
        .where((e)=>e.length==2).toList();
    if(reg==null || moves.isEmpty){
      _msg('No hay ninguna organización guardada que restablecer'); return; }
    final folder='${reg['folder']??''}';
    final missing=moves.where((m)=>!File(m[1]).existsSync()).length;
    if(!mounted) return;
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      icon:const OrbIcon3D(icon:Icons.settings_backup_restore, color:kGold, size:56),
      title:const Text('Restablecer organización'),
      content:Text('Se devolverán ${moves.length-missing} archivo(s) a su lugar original en:\n$folder'
        '${missing>0?'\n\n⚠ $missing archivo(s) ya no están donde se organizaron y no se podrán devolver.':''}'),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Restablecer'))]));
    if(ok!=true || !mounted) return;
    var back=0; var gone=0; final dirs=<String>{};
    for(final m in moves.reversed){
      dirs.add(File(m[1]).parent.path);
      try{
        if(!await File(m[1]).exists()){ gone++; continue; }
        await Directory(File(m[0]).parent.path).create(recursive:true);
        final target=_uniquePath(m[0]);
        try{ await File(m[1]).rename(target); }
        catch(_){ await File(m[1]).copy(target); await File(m[1]).delete(); }
        back++;
      }catch(_){ gone++; }
    }
    for(final d in dirs){
      try{ final dir=Directory(d);
        if(await dir.exists() && await dir.list().isEmpty) await dir.delete(); }catch(_){}
    }
    try{ final s=await Store.load(); s.remove('lastOrganize'); await Store.save(s); }catch(_){}
    await _load();
    _msg('Restablecidos $back archivo(s) a su lugar${gone>0?' · $gone ya no estaban':''}');
  }
  IconData _icon(FileItem it){ if(it.isDir) return Icons.folder; if(imageExts.contains(it.ext)) return Icons.image;
    if(videoExts.contains(it.ext)) return Icons.movie; if(audioExts.contains(it.ext)) return Icons.music_note;
    if(it.ext=='pdf') return Icons.picture_as_pdf; if(it.ext=='apk') return Icons.android;
    if(archiveExts.contains(it.ext)) return Icons.archive; return Icons.insert_drive_file; }
  @override Widget build(BuildContext c){
    final crumbs=path.split('/').where((e)=>e.isNotEmpty).toList();
    return Scaffold(appBar:AppBar(title:Text(widget.title), actions:[
        if(isTrash && items.isNotEmpty) IconButton(icon:const Icon(Icons.delete_sweep), tooltip:'Vaciar papelera', onPressed:() async {
          final ok=await showDialog<bool>(context:context, builder:(c2)=>AlertDialog(title:const Text('Vaciar papelera'),
            content:Text('Se borrarán definitivamente ${items.length} elemento(s). No se puede deshacer.'),
            actions:[TextButton(onPressed:()=>Navigator.pop(c2,false), child:const Text('Cancelar')),
              FilledButton(onPressed:()=>Navigator.pop(c2,true), child:const Text('Vaciar'))]));
          if(ok==true){ await emptyTrash(); selected.clear(); _msg('Papelera vaciada'); _load(); } }),
        if(!isLibrary && !isTrash) IconButton(icon:const Icon(Icons.auto_awesome_motion, color:kCyan), tooltip:'Organizar por tipo', onPressed:_organize),
        if(!isLibrary && !isTrash) IconButton(icon:const Icon(Icons.settings_backup_restore, color:kGold), tooltip:'Restablecer organización', onPressed:_restoreOrganize),
        IconButton(icon:const Icon(Icons.search), tooltip:'Buscar en todo', onPressed:()=>Navigator.push(context, MaterialPageRoute(builder:(_)=>SearchScreen(currentFolder:path)))),
        IconButton(icon:Icon(grid?Icons.view_list:Icons.grid_view), onPressed:()=>setState(()=>grid=!grid)),
        PopupMenuButton<String>(onSelected:(v) async { switch(v){
          case 'hidden': hidden=!hidden; break; case 'asc': asc=!asc; break;
          case 'name': sort=SortMode.name; break; case 'date': sort=SortMode.date; break;
          case 'size': sort=SortMode.size; break; case 'type': sort=SortMode.type; break;
          case 'folder': await _create(true); return; case 'file': await _create(false); return;
          case 'organize': await _organize(); return;
          case 'restoreOrg': await _restoreOrganize(); return; }
          if(isLibrary){ if(mounted) setState((){}); } else _load(); }, itemBuilder:(_)=>[
          const PopupMenuItem(value:'name', child:Text('Ordenar por nombre')),
          const PopupMenuItem(value:'date', child:Text('Ordenar por fecha')),
          const PopupMenuItem(value:'size', child:Text('Ordenar por tamaño')),
          const PopupMenuItem(value:'type', child:Text('Ordenar por tipo')),
          const PopupMenuItem(value:'asc', child:Text('Invertir orden')),
          PopupMenuItem(value:'hidden', child:Text(hidden?'Ocultar ocultos':'Mostrar ocultos')),
          if(!isLibrary && !isTrash) const PopupMenuItem(value:'folder', child:Text('Nueva carpeta')),
          if(!isLibrary && !isTrash) const PopupMenuItem(value:'file', child:Text('Nuevo archivo')),
          if(!isLibrary && !isTrash) const PopupMenuItem(value:'organize', child:Text('Organizar por tipo')),
          if(!isLibrary && !isTrash) const PopupMenuItem(value:'restoreOrg', child:Text('Restablecer organización')),
        ])]),
      body: Column(children:[
        if(!isLibrary) SingleChildScrollView(scrollDirection:Axis.horizontal, padding:const EdgeInsets.symmetric(horizontal:8),
          child: Row(children:[ for(var i=0;i<crumbs.length;i++) TextButton(
            onPressed:(){ path='/'+crumbs.take(i+1).join('/'); _load(); },
            child:Text(crumbs[i], style:const TextStyle(color:kCyan))) ])),
        if(!loading) Padding(padding:const EdgeInsets.fromLTRB(14,6,14,0),
          child: Align(alignment:Alignment.centerLeft, child: Text(
            isLibrary ? '${displayed.length} archivo(s)${source.isEmpty?'':' · $source'}'
                      : '${displayed.length} elemento(s)',
            style:const TextStyle(color:Colors.white70, fontWeight:FontWeight.w600)))),
        Padding(padding:const EdgeInsets.symmetric(horizontal:12, vertical:4),
          child: TextField(decoration:const InputDecoration(prefixIcon:Icon(Icons.search), hintText:'Buscar en esta carpeta…',
            border:OutlineInputBorder(borderRadius:BorderRadius.all(Radius.circular(14)))),
            onChanged:(v)=>setState(()=>filter=v))),
        if(selected.isNotEmpty) _selectionBar(),
        if(clipboard.isNotEmpty) Container(
          margin:const EdgeInsets.fromLTRB(10,2,10,6), padding:const EdgeInsets.all(10),
          decoration:BoxDecoration(color:kCard2, borderRadius:BorderRadius.circular(16),
            border:Border.all(color:kGold.withOpacity(.7))),
          child: Row(children:[ const Icon(Icons.content_paste, color:kGold), const SizedBox(width:8),
            Expanded(child:Text('${clipboard.length} en portapapeles (${cut?'mover':'copiar'})',
              style:const TextStyle(fontWeight:FontWeight.w700))),
            FilledButton.icon(icon:const Icon(Icons.paste), label:const Text('Pegar aquí'),
              onPressed:() async {
              final dest=isLibrary?'/storage/emulated/0/Download':path; for(final p in clipboard) cut?await moveEntity(p,dest):await copyEntity(p,dest);
              clipboard=[]; selected.clear(); _msg('Pegado en $dest'); _load(); }),
            IconButton(icon:const Icon(Icons.close), tooltip:'Cancelar portapapeles',
              onPressed:()=>setState(()=>clipboard=[])) ])),
        Expanded(child: loading
          ? Center(child: Column(mainAxisSize:MainAxisSize.min, children:[
              const CircularProgressIndicator(), const SizedBox(height:16),
              Text(isLibrary?'Buscando en tu biblioteca…':'Cargando carpeta…',
                style:const TextStyle(color:Colors.white70, fontWeight:FontWeight.w600))]))
          : displayed.isEmpty ? _emptyState()
          : grid ? GridView.builder(cacheExtent:900, addAutomaticKeepAlives:false, padding:const EdgeInsets.all(12),
              gridDelegate:const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent:150, mainAxisSpacing:10, crossAxisSpacing:10),
              itemCount:displayed.length, itemBuilder:(_,i)=>RepaintBoundary(child:_tile(displayed[i])))
            : ListView.builder(cacheExtent:900, addAutomaticKeepAlives:false, itemCount:displayed.length, itemBuilder:(_,i)=>RepaintBoundary(child:_row(displayed[i])))),
      ])); }
  Widget _emptyState()=> isTrash && filter.isEmpty && error==null
    ? const Center(child: Padding(padding:EdgeInsets.all(28), child: Column(mainAxisSize:MainAxisSize.min, children:[
        Icon(Icons.delete_outline, size:64, color:kRed), SizedBox(height:14),
        Text('La papelera está vacía', style:TextStyle(fontSize:18, fontWeight:FontWeight.w800)),
        SizedBox(height:8),
        Text('Lo que elimines desde el explorador vendrá aquí. Podrás restaurarlo a su carpeta o borrarlo definitivamente.',
          textAlign:TextAlign.center, style:TextStyle(color:Colors.white70)) ])))
    : Center(child: Padding(padding:const EdgeInsets.all(28),
    child: Column(mainAxisSize:MainAxisSize.min, children:[
      Icon(error!=null?Icons.error_outline:Icons.folder_open, size:56, color:kGold),
      const SizedBox(height:14),
      Text(filter.isNotEmpty ? 'Sin resultados para "$filter"'
          : isLibrary ? 'No se encontraron archivos en ${widget.title}'
          : 'Carpeta vacía',
        textAlign:TextAlign.center, style:const TextStyle(fontSize:17, fontWeight:FontWeight.w800)),
      const SizedBox(height:8),
      Text(error!=null ? 'Error al cargar: $error'
          : isLibrary ? 'Si sabes que hay archivos, concede el permiso de acceso a todos los archivos y reintenta.'
          : 'No hay elementos visibles aquí.',
        textAlign:TextAlign.center, style:const TextStyle(color:Colors.white70)),
      const SizedBox(height:18),
      Wrap(spacing:10, alignment:WrapAlignment.center, children:[
        FilledButton.icon(icon:const Icon(Icons.refresh), label:const Text('Reintentar'), onPressed:_load),
        OutlinedButton.icon(icon:const Icon(Icons.lock_open), label:const Text('Conceder permiso'), onPressed:_grantAndRetry),
      ]),
    ])));
  Widget _thumb(FileItem it)=> FileThumb(path:it.path, name:it.name, ext:it.ext,
      isDir:it.isDir, sizeBytes:it.size, modifiedMs:it.modified.millisecondsSinceEpoch, size:52);
  Widget _row(FileItem it)=>Padding(padding:const EdgeInsets.symmetric(horizontal:10, vertical:4),
    child: FocusCard(onTap:(){ if(selected.isNotEmpty){ setState(()=>selected.contains(it.path)?selected.remove(it.path):selected.add(it.path)); } else _open(it); },
      onLong:(){ setState(()=>selected.add(it.path)); },
      child: Row(children:[ _thumb(it), const SizedBox(width:12),
        Expanded(child: Column(crossAxisAlignment:CrossAxisAlignment.start, children:[
          Text(it.name, maxLines:1, overflow:TextOverflow.ellipsis, style:const TextStyle(fontWeight:FontWeight.w600)),
          Text(it.isDir?'Carpeta':'${fmtSize(it.size)} · ${it.modified.toString().split(' ').first}',
            style:const TextStyle(color:Colors.white70, fontSize:12)) ])),
        if(favs.contains(it.path)) const Icon(Icons.star, color:kGold),
        if(selected.contains(it.path)) const Icon(Icons.check_circle, color:kGreen),
        IconButton(icon:const Icon(Icons.more_vert), onPressed:()=>_menu(it)) ])));
  Widget _tile(FileItem it)=>FocusCard(
    onTap:(){ if(selected.isNotEmpty){ setState(()=>selected.contains(it.path)?selected.remove(it.path):selected.add(it.path)); } else _open(it); },
    onLong:(){ setState(()=>selected.add(it.path)); },
    child: Stack(children:[ Column(mainAxisAlignment:MainAxisAlignment.center, children:[ _thumb(it),
      Text(it.name, maxLines:2, overflow:TextOverflow.ellipsis, textAlign:TextAlign.center, style:const TextStyle(fontSize:12)) ]),
      if(selected.contains(it.path)) const Positioned(top:0, left:0,
        child:Icon(Icons.check_circle, color:kGreen, size:26)),
      Positioned(top:-8, right:-8, child:IconButton(
        icon:const Icon(Icons.more_vert, size:20), onPressed:()=>_menu(it))) ]));
}


/// Top-level para compute(): stat en isolate, devuelve datos enviables
/// [ruta, tamaño, modificadoMs] sin bloquear el hilo principal.
List<List<Object>> _statRows(List<String> paths) {
  final out = <List<Object>>[];
  for (final p in paths) {
    if (p.isEmpty) continue;
    try {
      final st = File(p).statSync();
      if (st.type == FileSystemEntityType.file) {
        out.add([p, st.size, st.modified.millisecondsSinceEpoch]);
      }
    } catch (_) {}
  }
  return out;
}
