import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import '../domain/models.dart'; import '../domain/downloads_filter.dart'; import '../data/services.dart'; import 'theme.dart'; import 'viewers.dart'; import 'apk_install.dart'; import 'archives.dart'; import 'network.dart'; import 'search.dart'; import 'thumb.dart';

class ExplorerScreen extends StatefulWidget { final String title; final String path; final Set<String>? onlyExts;
  /// Categoría de BIBLIOTECA (images/video/audio/documents/apk/compressed/recent):
  /// se carga vía MediaStore nativo, no escaneando todo el almacenamiento.
  final String? libraryKind;
  /// Lista fija de rutas (Favoritos): se muestran esos elementos.
  final List<String>? fixedPaths;
  const ExplorerScreen({super.key, required this.title, required this.path, this.onlyExts, this.libraryKind, this.fixedPaths});
  @override State<ExplorerScreen> createState()=>_ES(); }
class _ES extends State<ExplorerScreen> {
  late String path; List<FileItem> items=[]; bool grid=false, hidden=false, asc=false, loading=true;
  // Orden por defecto al entrar en cualquier carpeta: fecha descendente
  // (más recientes primero). Si Mauricio cambia el orden a mano, su
  // elección se guarda y se respeta en todas las carpetas.
  SortMode sort=SortMode.date; String filter=''; final selected=<String>{};
  // Favoritos: estado único compartido (Favorites), no una copia por
  // pantalla (esa copia vieja borraba favoritos al marcar en otra).
  Set<String> get favs => Favorites.current;
  List<String> missingFavs=[];
  List<(String,String)> roots=const [('/storage/emulated/0','Interno')];
  String? error; String source='';
  int _loadGen=0;
  final ScrollController _scroll=ScrollController();
  bool get isLibrary => widget.libraryKind!=null;
  bool get isFixed => widget.fixedPaths!=null;
  // «Ocultar carpetas» (v2.0.25): solo en Descargas y sus subcarpetas.
  // La vista se muestra tal cual; al activar el interruptor las
  // carpetas desaparecen de la lista (sin borrarse) y solo se ven
  // archivos; al desactivarlo vuelven al instante. Preferencia
  // guardada en Store (downloadsHideFolders).
  bool hideFolders=false;
  bool get inDownloads => !isLibrary && !isFixed && !isTrash &&
      isDownloadsPath(path, roots.map((r)=>r.$1).toList());
  int get hiddenFolders => hiddenFolderCount(items, inDownloads && hideFolders);
  void _setHideFolders(bool v){
    setState(()=>hideFolders=v);
    // Una carpeta seleccionada que queda oculta no debe seguir en la
    // selección (no se actúa sobre lo que no se ve).
    if(v) selected.removeWhere((p)=>items.any((e)=>e.path==p && e.isDir));
    Store.update((s){ s['downloadsHideFolders']=v; });
  }
  // Papelera también dentro de una carpeta eliminada (antes isTrash se
  // perdía al abrirla y no había Restaurar dentro).
  bool get isTrash => isInside(path, kTrashDir);
  StreamSubscription<StorageSnapshot>? _volSub;
  @override void dispose(){ Favorites.notifier.removeListener(_onFavsChanged); _volSub?.cancel(); _scroll.dispose(); super.dispose(); }
  void _onFavsChanged(){ if(!mounted) return; if(isFixed){ _load(); } else setState((){}); }
  @override void initState(){ super.initState(); path=widget.path;
    Favorites.ensureLoaded();
    Favorites.notifier.addListener(_onFavsChanged);
    storageRoots().then((r){ if(mounted) setState(()=>roots=r); });
    // USB/SD en vivo: al conectar/desconectar se refrescan las raíces
    // (y el listado si estabas en esa unidad) sin reiniciar la app.
    _volSub=Native.volumeEvents.listen((_) async {
      final r=await storageRoots(); if(!mounted) return;
      setState(()=>roots=r);
      if(!isLibrary && !isFixed) {
        // USB desconectada estando dentro: no quedarse en su raíz
        // muerta ni con su capacidad; volver al interno.
        if(!r.any((root)=>isInside(path, root.$1))) path=primaryRoot;
        _load();
      }
    }, onError: (_){});
    _initSort(); }
  /// Aplica el orden guardado por el usuario (si lo cambió a mano);
  /// sin preferencia guardada queda el defecto: fecha descendente.
  Future<void> _initSort() async {
    try{ final s=await Store.load();
      final m=s['sortMode'] as String?; final a=s['sortAsc'] as bool?;
      if(m!=null) sort=SortMode.values.firstWhere((e)=>e.name==m, orElse:()=>SortMode.date);
      if(a!=null) asc=a;
      hideFolders=s['downloadsHideFolders']==true;
    }catch(_){}
    if(mounted) _load(); }
  Future<void> _saveSortPref() => Store.update((s){ s['sortMode']=sort.name; s['sortAsc']=asc; });
  Future<void> _load() async { if(mounted) setState(()=>loading=true);
    error=null;
    // Token de generación: una carga lenta de otra carpeta no puede
    // sobrescribir la actual.
    final gen=++_loadGen;
    await Favorites.ensureLoaded(); await Favorites.refresh();
    List<FileItem> loaded=[];
    try {
      if(isFixed) { loaded=await _loadFixed(); source='favoritos guardados'; }
      else if(isLibrary) { loaded=await _loadLibrary(widget.libraryKind!); }
      else if(widget.onlyExts!=null) { loaded=await _scanKnown(widget.onlyExts!, [path]); source='carpetas conocidas'; }
      else { loaded=await listDir(path, hidden:hidden, sort:sort, asc:asc); source=''; }
      // .meta de la papelera nunca es un elemento operable.
      if(path==kTrashDir) loaded=loaded.where((e)=>e.name!='.meta').toList();
    } catch(e){ loaded=[]; error='$e'; }
    if(!mounted || gen!=_loadGen) return;
    items=loaded;
    // Podar selección fantasma (rutas que ya no están en la lista).
    selected.removeWhere((p)=>!items.any((e)=>e.path==p));
    setState(()=>loading=false); }
  Future<List<FileItem>> _loadFixed() async {
    final out=<FileItem>[]; final missing=<String>[];
    await Favorites.refresh();
    for(final p in Favorites.current){
      try{ final t=await FileSystemEntity.type(p);
        if(t==FileSystemEntityType.notFound){ missing.add(p); continue; }
        final e=t==FileSystemEntityType.directory?Directory(p):File(p);
        out.add(FileItem(e, await e.stat())); }catch(_){ missing.add(p); }
    }
    // Los que ya no existen no desaparecen en silencio: se avisa y se
    // pueden limpiar (antes la lista salía vacía sin explicación).
    missingFavs=missing;
    out.sort((a,b){ if(a.isDir!=b.isDir) return a.isDir?-1:1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase()); });
    return out;
  }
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
    error=null; // el respaldo funcionó: no dejar el error de MediaStore pegado
    return out;
  }
  Set<String>? _extsFor(String kind)=>switch(kind){
    'images'=>imageExts, 'video'=>videoExts, 'audio'=>audioExts,
    'documents'=>docExts, 'apk'=>{'apk'}, 'compressed'=>archiveExts, _=>null};
  List<String> _foldersFor(String kind){
    final r=primaryRoot;
    final wa=['$r/Android/media/com.whatsapp/WhatsApp/Media','$r/WhatsApp/Media',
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
              if(name=='Android' && dir==primaryRoot) continue;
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
    // «Ocultar carpetas» en Descargas: la búsqueda en esta carpeta
    // también respeta el filtro (no muestra carpetas ocultas).
    out=visibleWithHideFolders(out, inDownloads && hideFolders);
    if(isLibrary || widget.onlyExts!=null || isFixed){ out.sort((a,b){
      // Carpetas primero (igual que listDir en carpetas normales).
      if(a.isDir!=b.isDir) return a.isDir?-1:1;
      int r=0;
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
    // Visores alimentados de lo VISIBLE (filtro y orden aplicados);
    // índice protegido: si el archivo desapareció, se abre solo él.
    final same=displayed.where((e)=>!e.isDir).toList();
    Widget? v;
    if(imageExts.contains(it.ext)){ var imgs=same.where((e)=>imageExts.contains(e.ext)).toList();
      var ix=imgs.indexWhere((e)=>e.path==it.path); if(ix<0){ imgs=[it]; ix=0; }
      v=ImageViewer(items:imgs, index:ix); }
    else if(videoExts.contains(it.ext)) v=VideoViewer(item:it);
    else if(audioExts.contains(it.ext)){ var auds=same.where((e)=>audioExts.contains(e.ext)).toList();
      var ix=auds.indexWhere((e)=>e.path==it.path); if(ix<0){ auds=[it]; ix=0; }
      v=AudioViewer(items:auds, index:ix); }
    else if(archiveExts.contains(it.ext)) v=ArchiveScreen(path:it.path);
    else if(it.ext=='pdf') v=PdfViewer(item:it);
    else if(it.ext=='apk') v=ApkViewer(item:it);
    else if({'txt','md','json','xml','csv','log','dart','kt','java','py','js','html','css'}.contains(it.ext)) v=TextViewer(item:it);
    if(v!=null) Navigator.push(context, MaterialPageRoute(builder:(_)=>v!));
    else { Native.openWith(it.path, '*/*').then((ok){ if(!ok) _msg('Ninguna app puede abrir ${it.name}'); }); } }
  /// Menú ⋮ de cada elemento: muestra las opciones que corresponden
  /// según el tipo (carpeta, comprimido, APK, imagen/vídeo/audio/PDF,
  /// archivo) y el contexto (Papelera, Favoritos, Biblioteca, selección
  /// múltiple). Antes era una lista genérica: «Abrir con…» en carpetas,
  /// un solo «Extraer…» sin extraer de verdad, APK sin Instalar, sin
  /// Organizar en carpetas, sin Seleccionar, y si había selección
  /// activa el menú actuaba sobre los seleccionados aunque tocaras el
  /// ⋮ de otro elemento (título de uno, acciones de otros).
  Future<void> _menu(FileItem it) async {
    // Alcance: si este elemento forma parte de la selección, el menú
    // actúa sobre toda la selección; si no, solo sobre este elemento.
    final inSel = selected.contains(it.path);
    final sel = inSel ? selected.toList() : [it.path];
    final multi = sel.length>1;
    // v2.0.18: el menú se construye como datos y se muestra en un
    // diálogo (la hoja inferior salía vacía en el teléfono de Mauricio).
    // Si algo falla al construir las opciones, el error se muestra
    // dentro del propio menú y quedan las opciones básicas.
    List<MenuOption> options;
    String? menuError;
    try {
      options = _menuOptions(it, sel, inSel, multi);
    } catch (e) {
      menuError = '$e';
      options = [
        MenuOption(Icons.open_in_new, 'Abrir', () => _open(it)),
        MenuOption(Icons.info, 'Propiedades', () => _props(it)),
      ];
    }
    final chosen = await showItemMenuDialog(context,
        title: multi ? '${sel.length} elementos seleccionados' : it.name,
        subtitle: multi ? it.name : (it.isDir ? 'Carpeta · ${it.path}' : '${fmtSize(it.size)} · ${it.path}'),
        options: options,
        error: menuError);
    if (chosen == null || !mounted) return;
    await chosen.action();
  }

  List<MenuOption> _menuOptions(FileItem it, List<String> sel, bool inSel, bool multi) {
    final fav = Favorites.contains(it.path);
    final isArchive = !it.isDir && archiveExts.contains(it.ext);
    final canExtract = isArchive && isBrowsableArchive(it.path);
    final isApk = !it.isDir && it.ext=='apk';
    final openLabel = it.isDir ? 'Abrir carpeta'
      : isArchive ? 'Explorar comprimido'
      : isApk ? 'Información y permisos'
      : imageExts.contains(it.ext) ? 'Abrir imagen'
      : videoExts.contains(it.ext) ? 'Reproducir vídeo'
      : audioExts.contains(it.ext) ? 'Reproducir audio'
      : it.ext=='pdf' ? 'Abrir PDF'
      : 'Abrir';
    final openIcon = it.isDir ? Icons.folder_open
      : isArchive ? Icons.folder_zip
      : isApk ? Icons.android
      : imageExts.contains(it.ext) ? Icons.image
      : videoExts.contains(it.ext) ? Icons.play_circle_fill
      : audioExts.contains(it.ext) ? Icons.music_note
      : it.ext=='pdf' ? Icons.picture_as_pdf
      : Icons.open_in_new;
    if (isTrash) {
      return [
        if (it.isDir) MenuOption(Icons.folder_open, 'Ver contenido', () => _open(it)),
        MenuOption(Icons.restore_from_trash,
            multi ? 'Restaurar ${sel.length} elemento(s)' : 'Restaurar a su carpeta',
            () => _restoreSel(sel), color: kGreen),
        MenuOption(Icons.info, multi ? 'Propiedades (solo este)' : 'Propiedades',
            () => _props(it)),
        MenuOption(Icons.delete_forever,
            multi ? 'Eliminar definitivo ${sel.length}' : 'Eliminar definitivo',
            () => _deleteForeverSel(sel), destructive: true),
      ];
    }
    return [
      MenuOption(openIcon, multi ? '$openLabel (solo este)' : openLabel, () => _open(it)),
      if (isApk && !multi)
        MenuOption(Icons.install_mobile, 'Instalar',
            () => installApkFlow(context, it.path)),
      if (canExtract && !multi) ...[
        MenuOption(Icons.unarchive, 'Extraer aquí', () async {
          if (await extractArchiveTo(context, it.path, 'here')) _load();
        }),
        MenuOption(Icons.create_new_folder, 'Extraer en carpeta nueva', () async {
          if (await extractArchiveTo(context, it.path, 'new')) _load();
        }),
        MenuOption(Icons.drive_file_move, 'Extraer en otra ruta…', () async {
          if (await extractArchiveTo(context, it.path, 'pick')) _load();
        }),
      ],
      if (it.isDir && !multi)
        MenuOption(Icons.auto_awesome_motion, 'Organizar por tipo (esta carpeta)',
            () => _organizeIn(it.path)),
      if (!it.isDir && !multi)
        MenuOption(Icons.apps, 'Abrir con…', () async {
          if (!await Native.openWith(it.path, '*/*')) _msg('Ninguna app puede abrir ${it.name}');
        }),
      MenuOption(Icons.copy, multi ? 'Copiar ${sel.length} a…' : 'Copiar a…',
          () => _copyMove(sel, move: false)),
      MenuOption(Icons.content_cut, multi ? 'Mover ${sel.length} a…' : 'Mover a…',
          () => _copyMove(sel, move: true)),
      MenuOption(Icons.share, multi ? 'Compartir ${sel.length}' : 'Compartir',
          () => _share(sel), color: kGold),
      MenuOption(Icons.archive, multi ? 'Comprimir ${sel.length} a ZIP' : 'Comprimir a ZIP',
          () async {
        await compressToZip(context, sel,
            destDir: isLibrary || isFixed ? File(it.path).parent.path : path);
        _load();
      }),
      if (!multi)
        MenuOption(Icons.drive_file_rename_outline, 'Renombrar', () => _rename(it)),
      MenuOption(fav ? Icons.star : Icons.star_border,
          multi
              ? (sel.every((p) => Favorites.contains(p))
                  ? 'Quitar ${sel.length} de favoritos'
                  : 'Añadir ${sel.length} a favoritos')
              : (fav ? 'Quitar de favoritos' : 'Añadir a favoritos'),
          () => multi ? _toggleFavSel(sel) : _toggleFav(it), color: kGold),
      MenuOption(inSel ? Icons.check_circle : Icons.radio_button_unchecked,
          inSel ? 'Quitar de la selección' : 'Seleccionar',
          () => setState(() => inSel ? selected.remove(it.path) : selected.add(it.path))),
      if (isLibrary || isFixed || File(it.path).parent.path != path)
        MenuOption(Icons.folder_open, 'Ir a su carpeta', () => Navigator.push(context,
            MaterialPageRoute(builder: (_) => ExplorerScreen(
                title: 'Carpeta', path: File(it.path).parent.path)))),
      MenuOption(Icons.info, multi ? 'Propiedades (resumen)' : 'Propiedades',
          () => multi ? _propsSelected() : _props(it)),
      // Eliminar desde el menú = misma confirmación y conteo que la barra.
      MenuOption(Icons.delete,
          multi ? 'Eliminar ${sel.length} (papelera)' : 'Eliminar (papelera)', () async {
        if (!selected.contains(it.path)) { selected.clear(); selected.add(it.path); }
        await _deleteSelected();
      }, destructive: true),
    ];
  }
  Future<void> _toggleFav(FileItem it) async {
    try{ final added=await Favorites.toggle(it.path);
      _msg(added?'Añadido a favoritos ⭐':'Quitado de favoritos'); }
    catch(_){ _msg('No se pudo guardar el favorito (permiso de almacenamiento)'); }
    if(isFixed) _load(); else if(mounted) setState((){});
  }
  Future<void> _toggleFavSel(List<String> sel) async {
    final allFav=sel.every((p)=>Favorites.contains(p));
    try{ if(allFav){ await Favorites.removeAll(sel); _msg('Quitados de favoritos'); }
      else { await Favorites.addAll(sel); _msg('Añadidos a favoritos ⭐'); } }
    catch(_){ _msg('No se pudo guardar (permiso de almacenamiento)'); }
    if(isFixed) _load(); else if(mounted) setState((){});
  }
  Future<void> _restoreSel(List<String> sel) async {
    var done=0, errors=0; String? lastDest;
    for(final x in sel){ try{ final dest=await restoreFromTrash(x); lastDest=dest; done++;
      await Favorites.remap(x, dest); }catch(_){ errors++; } }
    selected.clear();
    _msg(done==1 && lastDest!=null ? 'Restaurado en $lastDest'
      : 'Restaurados $done de ${sel.length}${errors>0?' · $errors con error':''}');
    _load();
  }
  Future<void> _deleteForeverSel(List<String> sel) async {
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      title:const Text('Eliminar definitivo'),
      content:Text('Se borrarán ${sel.length} elemento(s) para siempre. No se puede deshacer.'),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Eliminar'))]));
    if(ok!=true) return;
    var done=0, errors=0;
    final deleted=<String>[];
    for(final x in sel){ try{ await deleteFromTrash(x); done++; deleted.add(x); }catch(_){ errors++; } }
    await Favorites.removeAll(deleted);
    selected.clear();
    _msg('Eliminados $done de ${sel.length}${errors>0?' · $errors con error':''}');
    _load();
  }

  // ── Barra de selección múltiple completa y visible (explorador y
  // BIBLIOTECA comparten esta pantalla): eliminar, copiar, mover,
  // compartir, comprimir, renombrar (si uno), propiedades y todo.
  /// Copiar/Mover con selector de destino completo (raíces interno y
  /// SD/USB, migas, subir, crear carpeta), igual que en búsqueda.
  /// Antes se usaba un portapapeles local a la pantalla: al entrar en
  /// una subcarpeta se perdía y no había forma de llegar a otra unidad.
  Future<void> _copyMove(List<String> sel, {required bool move}) async {
    final initial = isLibrary ? File(sel.first).parent.path : path;
    final dest = await pickFolder(context,
        initial: initial,
        title: move ? 'Mover a…' : 'Copiar a…',
        exclude: sel);
    if (dest == null || !mounted) return;
    var done = 0; var errors = 0; var wasCancelled=false;
    final remaps=<(String,String)>[];
    final remaining = <String>{};
    await runWithProgress(context, title: move ? 'Moviendo…' : 'Copiando…',
        task: (onProgress, isCancelled) async {
      for (var i = 0; i < sel.length; i++) {
        if (isCancelled()) { wasCancelled=true; remaining.addAll(sel.sublist(i)); return; }
        onProgress(i / sel.length, sel[i].split('/').last);
        try {
          final real = move
              ? await moveEntity(sel[i], dest, isCancelled: isCancelled)
              : await copyEntity(sel[i], dest, isCancelled: isCancelled);
          done++;
          if(move && real!=sel[i]) remaps.add((sel[i],real));
        } catch (e) { if('$e'.contains('cancelado')){ wasCancelled=true; remaining.addAll(sel.sublist(i)); return; } errors++; remaining.add(sel[i]); }
      }
      onProgress(1, 'Listo');
    });
    for(final (o,n) in remaps) await Favorites.remap(o,n);
    // Si se canceló o hubo errores, lo pendiente sigue seleccionado.
    selected.clear(); selected.addAll(remaining.where((p)=>FileSystemEntity.typeSync(p)!=FileSystemEntityType.notFound));
    _msg('${move ? 'Movidos' : 'Copiados'} $done de ${sel.length} a $dest'
        '${errors > 0 ? ' · $errors con error' : ''}${wasCancelled ? ' · cancelado' : ''}');
    _load();
  }
  void _goPath(String p){ if(isTrash && !isInside(p, kTrashDir)) p=kTrashDir;
    path=p; selected.clear(); filter='';
    if(_scroll.hasClients) _scroll.jumpTo(0);
    _load(); }
  void _goUp(){ if(isTrash){ if(path!=kTrashDir) _goPath(File(path).parent.path); return; }
    if(canGoUp(path, roots)) _goPath(File(path).parent.path); }
  Future<void> _deleteSelected() async {
    final sel=selected.toList();
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      title:const Text('Eliminar'),
      content:Text('¿Mover ${sel.length} elemento(s) a la papelera de MauriExplorerAr?'),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Eliminar'))]));
    if(ok!=true) return;
    var done=0, errors=0, noOrigin=0;
    for(final x in sel){ try{ final (dst,saved)=await trashEntity(x); done++; if(!saved) noOrigin++;
      await Favorites.remap(x, dst); }catch(_){ errors++; } }
    selected.clear();
    _msg('$done elemento(s) movidos a la Papelera'
      '${errors>0?' · $errors con error':''}'
      '${noOrigin>0?' · ⚠ $noOrigin sin origen guardado: al restaurar irán a Descargas':''}');
    _load();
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
        SelAction(Icons.restore_from_trash,'Restaurar',()=>_restoreSel(sel), color:kGreen),
        SelAction(Icons.delete_forever,'Eliminar definitivo',()=>_deleteForeverSel(sel), color:kRed),
        SelAction(Icons.select_all,'Seleccionar todo',
          ()=>setState(()=>selected.addAll(displayed.map((e)=>e.path)))),
        SelAction(Icons.info,'Propiedades',_propsSelected),
      ] : [
        SelAction(Icons.delete,'Eliminar',_deleteSelected, color:kRed),
        SelAction(Icons.copy,'Copiar',()=>_copyMove(sel, move:false)),
        SelAction(Icons.content_cut,'Mover',()=>_copyMove(sel, move:true)),
        SelAction(Icons.share,'Compartir',()=>_share(sel), color:kGold),
        SelAction(Icons.star, sel.every((p)=>Favorites.contains(p))?'Quitar de favoritos':'Favoritos', ()=>_toggleFavSel(sel), color:kGold),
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
  void _msg(String m)=>ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(m)));
  Future<void> _share(List<String> paths) => showShareSheet(context, paths);
  Future<void> _rename(FileItem it) async { final ctrl=TextEditingController(text:it.name);
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(title:const Text('Renombrar'),
      content:TextField(controller:ctrl, autofocus:true),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Guardar'))]));
    final name=ctrl.text.trim();
    if(ok==true && name.isNotEmpty){
      if(name.contains('/') || name.contains('\\') || name=='.' || name=='..'){
        _msg('Nombre no válido: no puede llevar / ni ser . o ..'); return; }
      var dest='${File(it.path).parent.path}/$name';
      if(dest==it.path) return;
      // rename sobrescribiría el destino sin avisar: preguntar antes.
      if(await FileSystemEntity.type(dest)!=FileSystemEntityType.notFound){
        if(!mounted) return;
        final choice=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
          title:const Text('Ya existe'),
          content:Text('Ya hay un elemento llamado «$name» en esta carpeta. ¿Usar un nombre único?'),
          actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
            FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Nombre único'))]));
        if(choice!=true) return;
        dest=_uniquePath(dest);
      }
      try{ it.isDir ? await Directory(it.path).rename(dest) : await File(it.path).rename(dest);
        if(selected.remove(it.path)) selected.add(dest);
        await Favorites.remap(it.path, dest);
      } catch(e){ _msg('No se pudo renombrar: $e'); }
      _load(); } }
  void _props(FileItem it)=>showDialog(context:context, builder:(c)=>AlertDialog(title:Text(it.name),
    content:Text('Ruta: ${it.path}\nTipo: ${it.isDir?'Carpeta':it.ext}\nTamaño: ${it.isDir?'-':fmtSize(it.size)}\nModificado: ${it.modified}'),
    actions:[FilledButton(onPressed:()=>Navigator.pop(c), child:const Text('Cerrar'))]));
  Future<void> _create(bool folder) async { final ctrl=TextEditingController();
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      title:Text(folder?'Nueva carpeta':'Nuevo archivo'), content:TextField(controller:ctrl, autofocus:true),
      actions:[TextButton(onPressed:()=>Navigator.pop(c,false), child:const Text('Cancelar')),
        FilledButton(onPressed:()=>Navigator.pop(c,true), child:const Text('Crear'))]));
    final name=ctrl.text.trim();
    if(ok==true && name.isNotEmpty){
      if(name.contains('/') || name.contains('\\') || name=='.' || name=='..'){
        _msg('Nombre no válido: no puede llevar / ni ser . o ..'); return; }
      final p='$path/$name';
      if(await FileSystemEntity.type(p)!=FileSystemEntityType.notFound){
        _msg('Ya existe «$name» en esta carpeta'); return; }
      try{ folder?await Directory(p).create():await File(p).create(); _msg(folder?'Carpeta creada':'Archivo creado'); }
      catch(e){ _msg('No se pudo crear: $e'); }
      _load(); } }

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
    if(isLibrary || isTrash || isFixed) return;
    await _organizeIn(path);
  }
  /// Organizar por tipo en una carpeta concreta (la actual o la del
  /// elemento del menú ⋮): mismos grupos, confirmación y deshacer.
  Future<void> _organizeIn(String folder) async {
    List<FileItem> files;
    try{ files=(await listDir(folder, hidden:hidden, sort:SortMode.name, asc:true))
        .where((e)=>!e.isDir).toList(); }
    catch(_){ _msg('No se pudo leer la carpeta para organizarla'); return; }
    if(files.isEmpty){ _msg('No hay archivos sueltos que organizar en esta carpeta'); return; }
    final groups=<String,List<FileItem>>{};
    for(final f in files) groups.putIfAbsent(_typeFolder(f.ext),()=>[]).add(f);
    final ok=await showDialog<bool>(context:context, builder:(c)=>AlertDialog(
      icon:const OrbIcon3D(icon:Icons.auto_awesome_motion, color:kCyan, size:56),
      title:const Text('Organizar por tipo'),
      content:Text('Se moverán ${files.length} archivo(s) de «${folder.split('/').last}» a:\n\n'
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
      final dir=Directory('$folder/${entry.key}');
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
    for(final (o,d) in moves) await Favorites.remap(o,d);
    try{ final s=await Store.load();
      s['lastOrganize']={'folder':folder,'at':DateTime.now().toIso8601String(),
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
              await Favorites.remap(dest, target);
              back++;
            }
          }catch(_){}
        }
        for(final name in groups.keys){
          try{ final d=Directory('$folder/$name');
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
        await Favorites.remap(m[1], target);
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
    final canPopNow = isLibrary || isFixed || path==widget.path ||
        !isInside(path, widget.path);
    return PopScope(canPop: canPopNow,
      onPopInvokedWithResult:(didPop,_){ if(didPop) return;
        if(isInside(path, widget.path) && path!=widget.path) _goUp();
        else if(mounted) Navigator.pop(context); },
      child: Scaffold(appBar:AppBar(title:Text(widget.title), actions:[
        if(isTrash && items.isNotEmpty) IconButton(icon:const Icon(Icons.delete_sweep), tooltip:'Vaciar papelera', onPressed:() async {
          final ok=await showDialog<bool>(context:context, builder:(c2)=>AlertDialog(title:const Text('Vaciar papelera'),
            content:Text('Se borrarán definitivamente ${items.length} elemento(s). No se puede deshacer.'),
            actions:[TextButton(onPressed:()=>Navigator.pop(c2,false), child:const Text('Cancelar')),
              FilledButton(onPressed:()=>Navigator.pop(c2,true), child:const Text('Vaciar'))]));
          if(ok==true){ final (done,errors)=await emptyTrash(); await Favorites.removeAll([kTrashDir]); selected.clear();
            _msg(errors==0?'Papelera vaciada ($done elemento(s))':'Vaciados $done · $errors con error'); _load(); } }),
        if(!isLibrary && !isTrash && !isFixed) IconButton(icon:const Icon(Icons.auto_awesome_motion, color:kCyan), tooltip:'Organizar por tipo', onPressed:_organize),
        if(!isLibrary && !isTrash && !isFixed) IconButton(icon:const Icon(Icons.settings_backup_restore, color:kGold), tooltip:'Restablecer organización', onPressed:_restoreOrganize),
        IconButton(icon:const Icon(Icons.search), tooltip:'Buscar en todo', onPressed:()=>Navigator.push(context, MaterialPageRoute(builder:(_)=>SearchScreen(currentFolder:path)))),
        IconButton(icon:Icon(grid?Icons.view_list:Icons.grid_view), onPressed:()=>setState(()=>grid=!grid)),
        PopupMenuButton<String>(onSelected:(v) async { switch(v){
          case 'hidden': hidden=!hidden; break; case 'asc': asc=!asc; break;
          case 'name': sort=SortMode.name; break; case 'date': sort=SortMode.date; break;
          case 'size': sort=SortMode.size; break; case 'type': sort=SortMode.type; break;
          case 'hideFolders': _setHideFolders(!hideFolders); return;
          case 'folder': await _create(true); return; case 'file': await _create(false); return;
          case 'organize': await _organize(); return;
          case 'restoreOrg': await _restoreOrganize(); return; }
          // El orden elegido a mano se guarda y se respeta en todas
          // las carpetas (el defecto sin preferencia es fecha desc.).
          if(const {'name','date','size','type','asc'}.contains(v)) _saveSortPref();
          if(isLibrary){ if(mounted) setState((){}); } else _load(); }, itemBuilder:(_)=>[
          CheckedPopupMenuItem(value:'name', checked:sort==SortMode.name, child:const Text('Ordenar por nombre')),
          CheckedPopupMenuItem(value:'date', checked:sort==SortMode.date, child:const Text('Ordenar por fecha')),
          CheckedPopupMenuItem(value:'size', checked:sort==SortMode.size, child:const Text('Ordenar por tamaño')),
          CheckedPopupMenuItem(value:'type', checked:sort==SortMode.type, child:const Text('Ordenar por tipo')),
          PopupMenuItem(value:'asc', child:Text(asc?'Orden: ascendente (tocar para descendente)':'Orden: descendente (tocar para ascendente)')),
          if(!isTrash) PopupMenuItem(value:'hidden', child:Text(hidden?'Ocultar ocultos':'Mostrar ocultos')),
          if(inDownloads) CheckedPopupMenuItem(value:'hideFolders', checked:hideFolders, child:const Text('Ocultar carpetas')),
          if(!isLibrary && !isTrash && !isFixed) const PopupMenuItem(value:'folder', child:Text('Nueva carpeta')),
          if(!isLibrary && !isTrash && !isFixed) const PopupMenuItem(value:'file', child:Text('Nuevo archivo')),
          if(!isLibrary && !isTrash && !isFixed) const PopupMenuItem(value:'organize', child:Text('Organizar por tipo')),
          if(!isLibrary && !isTrash && !isFixed) const PopupMenuItem(value:'restoreOrg', child:Text('Restablecer organización')),
        ])]),
      body: Column(children:[
        if(!isLibrary && !isTrash && !isFixed) RootsChips(current:path, onPick:_goPath),
        if(!isLibrary && !isFixed) Row(children:[
          Padding(padding:const EdgeInsets.only(left:10),
            child: FilledButton.tonalIcon(icon:const Icon(Icons.arrow_upward, size:18),
              label:const Text('Subir'),
              onPressed: (isTrash ? path!=kTrashDir : canGoUp(path, roots)) ? _goUp : null)),
          Expanded(child: PathCrumbs(path:path, onPick:_goPath,
              minPath: isTrash ? kTrashDir : null)) ]),
        if(!loading) Padding(padding:const EdgeInsets.fromLTRB(14,6,14,0),
          child: Align(alignment:Alignment.centerLeft, child: Text(
            isLibrary ? '${displayed.length} archivo(s)${items.length>=800?' (límite de 800 alcanzado: puede haber más)':''}${source.isEmpty?'':' · $source'}'
                      : isFixed ? '${displayed.length} favorito(s)'
                      : '${displayed.length} elemento(s)',
            style:const TextStyle(color:Colors.white70, fontWeight:FontWeight.w600)))),
        if(isFixed && missingFavs.isNotEmpty) Padding(padding:const EdgeInsets.fromLTRB(14,4,14,0),
          child: Row(children:[ const Icon(Icons.warning_amber, color:kGold, size:20), const SizedBox(width:8),
            Expanded(child: Text('${missingFavs.length} favorito(s) ya no se encuentran (movidos o borrados fuera de la app)',
              style:const TextStyle(color:Colors.white70, fontSize:12))),
            TextButton(onPressed:() async { final n=await Favorites.pruneMissing();
              _msg('Limpiados $n favorito(s) no encontrados'); _load(); }, child:const Text('Limpiar')) ])),
        Padding(padding:const EdgeInsets.symmetric(horizontal:12, vertical:4),
          child: TextField(decoration:const InputDecoration(prefixIcon:Icon(Icons.search), hintText:'Buscar en esta carpeta…',
            border:OutlineInputBorder(borderRadius:BorderRadius.all(Radius.circular(14)))),
            onChanged:(v)=>setState(()=>filter=v))),
        // Interruptor visible de Descargas: «Ocultar carpetas».
        // El Switch es enfocable con D-pad en TV; tocar la fila
        // también alterna. Con el filtro activo se avisa cuántas
        // carpetas están ocultas (no se han borrado).
        if(inDownloads) Padding(padding:const EdgeInsets.fromLTRB(12,0,12,4),
          child: Material(color:Colors.white.withOpacity(0.06),
            borderRadius:BorderRadius.circular(14),
            child: InkWell(borderRadius:BorderRadius.circular(14),
              onTap:()=>_setHideFolders(!hideFolders),
              child: Padding(padding:const EdgeInsets.symmetric(horizontal:12, vertical:2),
                child: Row(children:[
                  Icon(hideFolders?Icons.folder_off:Icons.folder, color:kFolder, size:22),
                  const SizedBox(width:10),
                  Expanded(child: Column(crossAxisAlignment:CrossAxisAlignment.start, children:[
                    const Text('Ocultar carpetas', style:TextStyle(fontWeight:FontWeight.w700)),
                    if(hideFolders && hiddenFolders>0)
                      Text('$hiddenFolders carpeta(s) oculta(s): no se han borrado',
                        style:const TextStyle(color:Colors.white70, fontSize:12)),
                  ])),
                  Switch(value:hideFolders, onChanged:_setHideFolders),
                ]))))),
        if(selected.isNotEmpty) _selectionBar(),
        Expanded(child: loading
          ? Center(child: Column(mainAxisSize:MainAxisSize.min, children:[
              const CircularProgressIndicator(), const SizedBox(height:16),
              Text(isLibrary?'Buscando en tu biblioteca…':'Cargando carpeta…',
                style:const TextStyle(color:Colors.white70, fontWeight:FontWeight.w600))]))
          : displayed.isEmpty ? _emptyState()
          : grid ? GridView.builder(controller:_scroll, cacheExtent:900, addAutomaticKeepAlives:false, padding:const EdgeInsets.all(12),
              gridDelegate:const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent:150, mainAxisSpacing:10, crossAxisSpacing:10),
              itemCount:displayed.length, itemBuilder:(_,i)=>RepaintBoundary(child:_tile(displayed[i])))
            : ListView.builder(controller:_scroll, cacheExtent:900, addAutomaticKeepAlives:false, itemCount:displayed.length, itemBuilder:(_,i)=>RepaintBoundary(child:_row(displayed[i])))),
      ]))); }
  Widget _emptyState()=> inDownloads && hideFolders && hiddenFolders>0 && filter.isEmpty && error==null
    ? Center(child: Padding(padding:const EdgeInsets.all(28), child: Column(mainAxisSize:MainAxisSize.min, children:[
        const Icon(Icons.folder_off, size:64, color:kFolder), const SizedBox(height:14),
        const Text('Aquí solo hay carpetas y están ocultas', style:TextStyle(fontSize:18, fontWeight:FontWeight.w800), textAlign:TextAlign.center),
        const SizedBox(height:8),
        Text('$hiddenFolders carpeta(s) oculta(s) por «Ocultar carpetas». No se han borrado: desactiva la opción para verlas.',
          textAlign:TextAlign.center, style:const TextStyle(color:Colors.white70)),
        const SizedBox(height:18),
        FilledButton.icon(icon:const Icon(Icons.folder), label:const Text('Mostrar carpetas'),
          onPressed:()=>_setHideFolders(false)),
      ])))
    : isFixed && filter.isEmpty && error==null
    ? Center(child: Padding(padding:const EdgeInsets.all(28), child: Column(mainAxisSize:MainAxisSize.min, children:[
        const Icon(Icons.star_border, size:64, color:kGold), const SizedBox(height:14),
        const Text('Aún no tienes favoritos', style:TextStyle(fontSize:18, fontWeight:FontWeight.w800)),
        const SizedBox(height:8),
        const Text('Toca la estrella ⭐ de cualquier archivo o carpeta (o usa ⋮ → Añadir a favoritos) y aparecerá aquí.',
          textAlign:TextAlign.center, style:TextStyle(color:Colors.white70)),
        const SizedBox(height:18),
        FilledButton.icon(icon:const Icon(Icons.folder_open), label:const Text('Explorar almacenamiento'),
          onPressed:()=>Navigator.push(context, MaterialPageRoute(
            builder:(_)=>ExplorerScreen(title:'Almacenamiento', path:primaryRoot)))),
      ])))
    : isTrash && filter.isEmpty && error==null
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
      onLong:(){ setState(()=>selected.contains(it.path)?selected.remove(it.path):selected.add(it.path)); },
      onMenu:()=>_menu(it),
      child: Row(children:[ _thumb(it), const SizedBox(width:12),
        Expanded(child: Column(crossAxisAlignment:CrossAxisAlignment.start, children:[
          Text(it.name, maxLines:1, overflow:TextOverflow.ellipsis, style:const TextStyle(fontWeight:FontWeight.w600)),
          Text(it.isDir?'Carpeta':'${fmtSize(it.size)} · ${it.modified.toString().split(' ').first}',
            style:const TextStyle(color:Colors.white70, fontSize:12)) ])),
        IconButton(icon:Icon(Favorites.contains(it.path)?Icons.star:Icons.star_border,
            color:Favorites.contains(it.path)?kGold:Colors.white54),
          tooltip:Favorites.contains(it.path)?'Quitar de favoritos':'Añadir a favoritos',
          onPressed:()=>_toggleFav(it)),
        if(selected.contains(it.path)) const Icon(Icons.check_circle, color:kGreen),
        IconButton(icon:const Icon(Icons.more_vert), focusColor:kGold.withOpacity(.35),
          tooltip:'Opciones', onPressed:()=>_menu(it)) ])));
  Widget _tile(FileItem it)=>FocusCard(
    onTap:(){ if(selected.isNotEmpty){ setState(()=>selected.contains(it.path)?selected.remove(it.path):selected.add(it.path)); } else _open(it); },
    onLong:(){ setState(()=>selected.contains(it.path)?selected.remove(it.path):selected.add(it.path)); },
    onMenu:()=>_menu(it),
    child: Stack(clipBehavior:Clip.none, children:[ Column(mainAxisAlignment:MainAxisAlignment.center, children:[ _thumb(it),
      Text(it.name, maxLines:2, overflow:TextOverflow.ellipsis, textAlign:TextAlign.center, style:const TextStyle(fontSize:12)),
      Text(it.isDir?'Carpeta':'${fmtSize(it.size)} · ${it.modified.toString().split(' ').first}',
        maxLines:1, overflow:TextOverflow.ellipsis, textAlign:TextAlign.center,
        style:const TextStyle(fontSize:10, color:Colors.white60)) ]),
      if(selected.contains(it.path)) const Positioned(top:0, left:0,
        child:Icon(Icons.check_circle, color:kGreen, size:26)),
      Positioned(top:0, right:30, child:IconButton(
        icon:Icon(Favorites.contains(it.path)?Icons.star:Icons.star_border, size:20,
          color:Favorites.contains(it.path)?kGold:Colors.white54),
        padding:EdgeInsets.zero, constraints:const BoxConstraints.tightFor(width:32,height:32),
        tooltip:Favorites.contains(it.path)?'Quitar de favoritos':'Añadir a favoritos',
        onPressed:()=>_toggleFav(it))),
      Positioned(top:0, right:0, child:IconButton(
        icon:const Icon(Icons.more_vert, size:20), focusColor:kGold.withOpacity(.35),
        tooltip:'Opciones', onPressed:()=>_menu(it))) ]));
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
