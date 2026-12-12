import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import '../domain/models.dart'; import '../data/services.dart'; import 'theme.dart'; import 'viewers.dart'; import 'archives.dart'; import 'network.dart'; import 'search.dart';

class ExplorerScreen extends StatefulWidget { final String title; final String path; final Set<String>? onlyExts;
  const ExplorerScreen({super.key, required this.title, required this.path, this.onlyExts});
  @override State<ExplorerScreen> createState()=>_ES(); }
class _ES extends State<ExplorerScreen> {
  late String path; List<FileItem> items=[]; bool grid=false, hidden=false, asc=true, loading=true;
  SortMode sort=SortMode.name; String filter=''; final selected=<String>{};
  List<String> clipboard=[]; bool cut=false; Set<String> favs={};
  @override void initState(){ super.initState(); path=widget.path; _load(); }
  Future<void> _load() async { setState(()=>loading=true);
    final store=await Store.load(); favs=((store['favs'] as List?)??[]).cast<String>().toSet();
    try { var all = widget.onlyExts==null ? await listDir(path, hidden:hidden, sort:sort, asc:asc, filter:filter)
        : await _scan(path, widget.onlyExts!);
      items=all; } catch(e){ items=[]; }
    if(mounted) setState(()=>loading=false); }
  Future<List<FileItem>> _scan(String root, Set<String> exts) async {
    final out=<FileItem>[]; var count=0;
    try { await for(final e in Directory(root).list(recursive:true, followLinks:false)) {
      if(e is File){ final ext=e.path.split('.').last.toLowerCase();
        if(exts.contains(ext) && (filter.isEmpty || e.path.toLowerCase().contains(filter.toLowerCase()))){
          try{ out.add(FileItem(e, await e.stat())); }catch(_){} if(++count>2000) break; } } } } catch(_){}
    out.sort((a,b)=>b.modified.compareTo(a.modified)); return out; }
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
    await showModalBottomSheet(context:context, backgroundColor:kCard, builder:(c)=>SafeArea(child:Wrap(children:[
      _mi(c, Icons.open_in_new, 'Abrir', ()=>_open(it)),
      _mi(c, Icons.apps, 'Abrir con…', ()=>Native.openWith(it.path,'*/*')),
      _mi(c, Icons.copy, 'Copiar', (){ clipboard=sel; cut=false; _msg('${sel.length} copiado(s)'); }),
      _mi(c, Icons.content_cut, 'Mover (cortar)', (){ clipboard=sel; cut=true; _msg('Pega en la carpeta destino'); }),
      _mi(c, Icons.drive_file_rename_outline, 'Renombrar', ()=>_rename(it)),
      _mi(c, Icons.delete, 'Eliminar (papelera)', () async { for(final p in sel) await trashEntity(p); selected.clear(); _load(); }),
      _mi(c, Icons.star, favs.contains(it.path)?'Quitar de favoritos':'Favorito', () async {
        favs.contains(it.path)?favs.remove(it.path):favs.add(it.path);
        final s=await Store.load(); s['favs']=favs.toList(); await Store.save(s); setState((){}); }),
      _mi(c, Icons.share, 'Compartir', ()=>_share(sel)),
      _mi(c, Icons.archive, 'Comprimir a ZIP', () async { await compressToZip(context, sel, destDir: path); _load(); }),
      if(archiveExts.contains(it.ext)) _mi(c, Icons.unarchive, 'Extraer…', ()=>Navigator.push(context, MaterialPageRoute(builder:(_)=>ArchiveScreen(path:it.path)))),
      _mi(c, Icons.folder_open, 'Ir a su carpeta', ()=>Navigator.push(context, MaterialPageRoute(
        builder:(_)=>ExplorerScreen(title:'Carpeta', path:File(it.path).parent.path)))),
      _mi(c, Icons.info, 'Propiedades', ()=>_props(it)),
    ]))); }
  ListTile _mi(BuildContext c, IconData i, String t, VoidCallback f)=>ListTile(leading:Icon(i,color:kCyan), title:Text(t),
    onTap:(){ Navigator.pop(c); f(); });
  void _msg(String m)=>ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(m)));
  Future<void> _share(List<String> paths) async {
    await showModalBottomSheet(context:context, backgroundColor:kCard, builder:(c)=>SafeArea(child:Wrap(children:[
      ListTile(leading:const Icon(Icons.send,color:kCyan), title:const Text('PasaArchivos (dentro de la app)'),
        subtitle:const Text('Fase 4: elegir dispositivo y enviar'), onTap:(){ Navigator.pop(c); _msg('PasaArchivos llega en la fase 4'); }),
      ListTile(leading:const Icon(Icons.share,color:kGold), title:const Text('Compartir de Android'),
        onTap:(){ Navigator.pop(c); Share.shareXFiles(paths.map((p)=>XFile(p)).toList()); }),
    ]))); }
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
  IconData _icon(FileItem it){ if(it.isDir) return Icons.folder; if(imageExts.contains(it.ext)) return Icons.image;
    if(videoExts.contains(it.ext)) return Icons.movie; if(audioExts.contains(it.ext)) return Icons.music_note;
    if(it.ext=='pdf') return Icons.picture_as_pdf; if(it.ext=='apk') return Icons.android;
    if(archiveExts.contains(it.ext)) return Icons.archive; return Icons.insert_drive_file; }
  @override Widget build(BuildContext c){
    final crumbs=path.split('/').where((e)=>e.isNotEmpty).toList();
    return Scaffold(appBar:AppBar(title:Text(widget.title), actions:[
        IconButton(icon:const Icon(Icons.search), tooltip:'Buscar en todo', onPressed:()=>Navigator.push(context, MaterialPageRoute(builder:(_)=>SearchScreen(currentFolder:path)))),
        IconButton(icon:Icon(grid?Icons.view_list:Icons.grid_view), onPressed:()=>setState(()=>grid=!grid)),
        PopupMenuButton<String>(onSelected:(v) async { switch(v){
          case 'hidden': hidden=!hidden; break; case 'asc': asc=!asc; break;
          case 'name': sort=SortMode.name; break; case 'date': sort=SortMode.date; break;
          case 'size': sort=SortMode.size; break; case 'type': sort=SortMode.type; break;
          case 'folder': await _create(true); return; case 'file': await _create(false); return; }
          _load(); }, itemBuilder:(_)=>[
          const PopupMenuItem(value:'name', child:Text('Ordenar por nombre')),
          const PopupMenuItem(value:'date', child:Text('Ordenar por fecha')),
          const PopupMenuItem(value:'size', child:Text('Ordenar por tamaño')),
          const PopupMenuItem(value:'type', child:Text('Ordenar por tipo')),
          const PopupMenuItem(value:'asc', child:Text('Invertir orden')),
          PopupMenuItem(value:'hidden', child:Text(hidden?'Ocultar ocultos':'Mostrar ocultos')),
          const PopupMenuItem(value:'folder', child:Text('Nueva carpeta')),
          const PopupMenuItem(value:'file', child:Text('Nuevo archivo')),
        ])]),
      body: Column(children:[
        SingleChildScrollView(scrollDirection:Axis.horizontal, padding:const EdgeInsets.symmetric(horizontal:8),
          child: Row(children:[ for(var i=0;i<crumbs.length;i++) TextButton(
            onPressed:(){ path='/'+crumbs.take(i+1).join('/'); _load(); },
            child:Text(crumbs[i], style:const TextStyle(color:kCyan))) ])),
        Padding(padding:const EdgeInsets.symmetric(horizontal:12, vertical:4),
          child: TextField(decoration:const InputDecoration(prefixIcon:Icon(Icons.search), hintText:'Buscar en esta carpeta…',
            border:OutlineInputBorder(borderRadius:BorderRadius.all(Radius.circular(14)))),
            onChanged:(v){ filter=v; _load(); })),
        if(selected.isNotEmpty || clipboard.isNotEmpty) Container(color:kCard2, padding:const EdgeInsets.all(8),
          child: Row(children:[ Expanded(child:Text(selected.isNotEmpty?'${selected.length} seleccionado(s)':'${clipboard.length} en portapapeles')),
            if(clipboard.isNotEmpty) FilledButton(onPressed:() async {
              for(final p in clipboard) cut?await moveEntity(p,path):await copyEntity(p,path);
              clipboard=[]; selected.clear(); _load(); }, child:const Text('Pegar aquí')),
            IconButton(icon:const Icon(Icons.close), onPressed:()=>setState((){selected.clear(); clipboard=[];})) ])),
        Expanded(child: loading?const Center(child:CircularProgressIndicator())
          : items.isEmpty?const Center(child:Text('Carpeta vacía'))
          : grid ? GridView.builder(padding:const EdgeInsets.all(12),
              gridDelegate:const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent:150, mainAxisSpacing:10, crossAxisSpacing:10),
              itemCount:items.length, itemBuilder:(_,i)=>_tile(items[i]))
            : ListView.builder(itemCount:items.length, itemBuilder:(_,i)=>_row(items[i]))),
      ])); }
  Widget _thumb(FileItem it)=> imageExts.contains(it.ext)
    ? ClipRRect(borderRadius:BorderRadius.circular(10), child:Image.file(File(it.path), width:52, height:52, fit:BoxFit.cover,
        cacheWidth:156, errorBuilder:(_,__,___)=>Icon(_icon(it), color:kCyan, size:40)))
    : FileIcon3D(name:it.name, ext:it.ext, isDir:it.isDir, size:52);
  Widget _row(FileItem it)=>Padding(padding:const EdgeInsets.symmetric(horizontal:10, vertical:4),
    child: FocusCard(onTap:(){ if(selected.isNotEmpty){ setState(()=>selected.contains(it.path)?selected.remove(it.path):selected.add(it.path)); } else _open(it); },
      onLong:(){ setState(()=>selected.add(it.path)); _menu(it); },
      child: Row(children:[ _thumb(it), const SizedBox(width:12),
        Expanded(child: Column(crossAxisAlignment:CrossAxisAlignment.start, children:[
          Text(it.name, maxLines:1, overflow:TextOverflow.ellipsis, style:const TextStyle(fontWeight:FontWeight.w600)),
          Text(it.isDir?'Carpeta':'${fmtSize(it.size)} · ${it.modified.toString().split(' ').first}',
            style:const TextStyle(color:Colors.white70, fontSize:12)) ])),
        if(favs.contains(it.path)) const Icon(Icons.star, color:kGold),
        if(selected.contains(it.path)) const Icon(Icons.check_circle, color:kGreen),
        IconButton(icon:const Icon(Icons.more_vert), onPressed:()=>_menu(it)) ])));
  Widget _tile(FileItem it)=>FocusCard(onTap:()=>_open(it), onLong:(){ setState(()=>selected.add(it.path)); _menu(it); },
    child: Column(mainAxisAlignment:MainAxisAlignment.center, children:[ _thumb(it),
      Text(it.name, maxLines:2, overflow:TextOverflow.ellipsis, textAlign:TextAlign.center, style:const TextStyle(fontSize:12)) ]));
}
