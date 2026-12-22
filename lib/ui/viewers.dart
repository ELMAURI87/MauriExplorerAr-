import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:pdfx/pdfx.dart';
import 'package:share_plus/share_plus.dart';
import '../domain/models.dart'; import '../data/services.dart'; import 'theme.dart';
import 'incoming_open.dart';
import 'apk_install.dart';

class ImageViewer extends StatefulWidget { final List<FileItem> items; final int index;
  /// Abierto desde otra app (v2.0.28): muestra «Guardar en…».
  final bool external;
  const ImageViewer({super.key, required this.items, required this.index, this.external=false});
  @override State<ImageViewer> createState()=>_IV(); }
class _IV extends State<ImageViewer> { late PageController pc; int turns=0; late int cur;
  @override void initState(){ super.initState();
    cur=widget.items.isEmpty?0:widget.index.clamp(0, widget.items.length-1);
    pc=PageController(initialPage:cur); }
  @override void dispose(){ pc.dispose(); super.dispose(); }
  void _go(int d){ final n=(cur+d).clamp(0, widget.items.length-1);
    pc.animateToPage(n, duration:const Duration(milliseconds:250), curve:Curves.easeOut); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(widget.items.isEmpty?'Imagen':widget.items[cur].name),
    actions:[
      if(widget.external && widget.items.isNotEmpty) SaveCopyAction(item:widget.items[cur], external:true),
      if(widget.external && widget.items.isNotEmpty) ShareAction(item:widget.items[cur]),
      IconButton(icon:const Icon(Icons.chevron_left), tooltip:'Anterior', onPressed:cur>0?()=>_go(-1):null),
      IconButton(icon:const Icon(Icons.chevron_right), tooltip:'Siguiente', onPressed:cur<widget.items.length-1?()=>_go(1):null),
      IconButton(icon:const Icon(Icons.rotate_right), tooltip:'Girar', autofocus:true, onPressed:()=>setState(()=>turns++))]),
    body: widget.items.isEmpty ? const Center(child:Text('Sin imágenes'))
    : PageView.builder(controller:pc, itemCount:widget.items.length,
      onPageChanged:(i)=>setState((){ cur=i; turns=0; }),
      itemBuilder:(_,i)=>InteractiveViewer(minScale:.5, maxScale:6,
        child: Center(child: RotatedBox(quarterTurns:turns%4, child: Image.file(File(widget.items[i].path), fit:BoxFit.contain,
          errorBuilder:(_,__,___)=>Column(mainAxisSize:MainAxisSize.min, children:[
            const Icon(Icons.broken_image, size:64, color:kRed), const SizedBox(height:12),
            const Text('Esta imagen no se puede mostrar (dañada o formato no soportado).', textAlign:TextAlign.center),
            const SizedBox(height:12),
            FilledButton.icon(icon:const Icon(Icons.open_in_new), label:const Text('Abrir con…'),
              onPressed:() async { if(!await Native.openWith(widget.items[i].path,'image/*')) {
                if(mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Ninguna app puede abrir esta imagen'))); } }),
          ]))))))); }

class VideoViewer extends StatefulWidget { final FileItem item;
  /// Abierto desde otra app (v2.0.28): muestra «Guardar en…».
  final bool external;
  const VideoViewer({super.key, required this.item, this.external=false});
  @override State<VideoViewer> createState()=>_VV(); }
class _VV extends State<VideoViewer> { late VideoPlayerController vc; double speed=1; String? err;
  @override void initState(){ super.initState(); vc=VideoPlayerController.file(File(widget.item.path))
    ..initialize().then((_){ if(mounted){ setState((){}); vc.play(); } })
      .catchError((e){ if(mounted) setState(()=>err='$e'); });
    vc.addListener((){ if(mounted){ if(vc.value.hasError && err==null) err=vc.value.errorDescription; setState((){}); } }); }
  @override void dispose(){ vc.dispose(); super.dispose(); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(widget.item.name),
    actions:[ if(widget.external) SaveCopyAction(item:widget.item, external:true),
      if(widget.external) ShareAction(item:widget.item) ]),
    body: err!=null ? Center(child: Padding(padding:const EdgeInsets.all(24),
        child: Column(mainAxisSize:MainAxisSize.min, children:[
          const Icon(Icons.error_outline, size:56, color:kRed), const SizedBox(height:12),
          const Text('Este vídeo no se pudo reproducir (códec no soportado o archivo dañado).', textAlign:TextAlign.center),
          const SizedBox(height:8), Text(err!, style:const TextStyle(color:Colors.white54, fontSize:12), textAlign:TextAlign.center),
          const SizedBox(height:16),
          FilledButton.icon(icon:const Icon(Icons.open_in_new), label:const Text('Abrir con…'), autofocus:true,
            onPressed:() async { if(!await Native.openWith(widget.item.path,'video/*')) {
              if(mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Ninguna app puede abrir este vídeo'))); } }),
        ])))
    : Column(children:[ Expanded(child: Center(child: vc.value.isInitialized
      ? AspectRatio(aspectRatio:vc.value.aspectRatio, child:VideoPlayer(vc)) : const CircularProgressIndicator())),
      VideoProgressIndicator(vc, allowScrubbing:true, colors:const VideoProgressColors(playedColor:kCyan)),
      Row(mainAxisAlignment:MainAxisAlignment.center, children:[
        IconButton(icon:const Icon(Icons.replay_10, size:32), tooltip:'−10 s',
          onPressed:()=>vc.seekTo(vc.value.position-const Duration(seconds:10))),
        IconButton(icon:Icon(vc.value.isPlaying?Icons.pause:Icons.play_arrow, size:36), autofocus:true,
          onPressed:()=>vc.value.isPlaying?vc.pause():vc.play()),
        IconButton(icon:const Icon(Icons.forward_10, size:32), tooltip:'+10 s',
          onPressed:()=>vc.seekTo(vc.value.position+const Duration(seconds:10))),
        for(final s in [.5,1.0,1.5,2.0]) TextButton(onPressed:(){speed=s; vc.setPlaybackSpeed(s); setState((){});},
          child:Text('${s}x', style:TextStyle(color:speed==s?kGold:Colors.white))),
      ])])); }

class AudioViewer extends StatefulWidget { final List<FileItem> items; final int index;
  /// Abierto desde otra app (v2.0.28): muestra «Guardar en…».
  final bool external;
  const AudioViewer({super.key, required this.items, required this.index, this.external=false});
  @override State<AudioViewer> createState()=>_AV(); }
class _AV extends State<AudioViewer> { final player=AudioPlayer(); late int i; bool playing=false; Duration pos=Duration.zero, dur=Duration.zero;
  @override void initState(){ super.initState();
    i=widget.items.isEmpty?0:widget.index.clamp(0, widget.items.length-1); _play();
    player.onPositionChanged.listen((d)=>mounted?setState(()=>pos=d):null);
    player.onDurationChanged.listen((d)=>mounted?setState(()=>dur=d):null);
    player.onPlayerStateChanged.listen((st)=>mounted?setState(()=>playing=st==PlayerState.playing):null);
    player.onPlayerComplete.listen((_)=>_next()); }
  String? err;
  Future<void> _play() async { if(widget.items.isEmpty) return;
    if(mounted) setState((){ pos=Duration.zero; dur=Duration.zero; });
    try{ await player.play(DeviceFileSource(widget.items[i].path)); if(mounted) setState(()=>err=null); }
    catch(e){ if(mounted) setState((){ playing=false; err='No se pudo reproducir: $e'; }); } }
  void _next(){ if(i<widget.items.length-1){ i++; _play(); } else if(mounted) setState(()=>playing=false); }
  @override void dispose(){ player.dispose(); super.dispose(); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:const Text('Audio'),
    actions:[ if(widget.external && widget.items.isNotEmpty) SaveCopyAction(item:widget.items[i], external:true),
      if(widget.external && widget.items.isNotEmpty) ShareAction(item:widget.items[i]) ]),
    body: Column(mainAxisAlignment:MainAxisAlignment.center, children:[
      const Icon(Icons.music_note, size:110, color:kCyan),
      Text(widget.items.isEmpty?'Sin audios':widget.items[i].name, textAlign:TextAlign.center, style:const TextStyle(fontSize:20, fontWeight:FontWeight.bold)),
      if(err!=null) Padding(padding:const EdgeInsets.all(12), child:Text(err!, style:const TextStyle(color:kRed), textAlign:TextAlign.center)),
      Slider(value:dur.inMilliseconds==0?0:(pos.inMilliseconds/dur.inMilliseconds).clamp(0.0,1.0), activeColor:kCyan,
        onChanged:(v)=>player.seek(Duration(milliseconds:(v*dur.inMilliseconds).round()))),
      Text('${pos.toString().split('.').first} / ${dur.toString().split('.').first}'),
      Row(mainAxisAlignment:MainAxisAlignment.center, children:[
        IconButton(icon:const Icon(Icons.skip_previous, size:38), onPressed:(){ if(i>0){i--; _play();} }),
        IconButton(icon:Icon(playing?Icons.pause_circle:Icons.play_circle, size:64, color:kCyan), autofocus:true,
          onPressed:() async { try{ playing?await player.pause():await player.resume(); }catch(e){ if(mounted) setState(()=>err='No se pudo reproducir: $e'); } }),
        IconButton(icon:const Icon(Icons.skip_next, size:38), onPressed:_next),
      ])])); }

class PdfViewer extends StatefulWidget { final FileItem item;
  /// Abierto desde otra app (v2.0.28, p. ej. un PDF de WhatsApp
  /// elegido en «Abrir con»): barra visible «Guardar en…» para
  /// guardarlo donde Mauricio elija. Desde dentro de la app la
  /// misma acción actúa como «Guardar una copia en…».
  final bool external;
  const PdfViewer({super.key, required this.item, this.external=false});
  @override State<PdfViewer> createState()=>_PV(); }
class _PV extends State<PdfViewer> { late PdfControllerPinch pc; int page=1, total=0; String? err;
  @override void initState(){ super.initState();
    final doc=PdfDocument.openFile(widget.item.path);
    doc.then<void>((_) {}, onError: (Object e) { if (mounted) setState(() => err = '$e'); });
    pc=PdfControllerPinch(document:doc); }
  @override void dispose(){ pc.dispose(); super.dispose(); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(widget.item.name),
    actions:[
      if(!widget.external) SaveCopyAction(item:widget.item),
      if(!widget.external) ShareAction(item:widget.item),
      IconButton(icon:const Icon(Icons.chevron_left), tooltip:'Página anterior',
        onPressed: page>1 ? ()=>pc.previousPage(duration:const Duration(milliseconds:250), curve:Curves.easeOut) : null),
      IconButton(icon:const Icon(Icons.chevron_right), tooltip:'Página siguiente', autofocus:true,
        onPressed: total>0 && page<total ? ()=>pc.nextPage(duration:const Duration(milliseconds:250), curve:Curves.easeOut) : null),
      Center(child:Text(total>0?'$page / $total  ':'…  '))]),
    body: err!=null ? Center(child: Padding(padding:const EdgeInsets.all(24),
        child: Column(mainAxisSize:MainAxisSize.min, children:[
          const Icon(Icons.error_outline, size:56, color:kRed), const SizedBox(height:12),
          const Text('Este PDF no se pudo abrir (dañado o protegido).', textAlign:TextAlign.center),
          const SizedBox(height:8), Text(err!, style:const TextStyle(color:Colors.white54, fontSize:12), textAlign:TextAlign.center)])))
      : PdfViewPinch(controller:pc,
        onDocumentLoaded:(d){ if(mounted) setState(()=>total=d.pagesCount); },
        onPageChanged:(p){ if(mounted) setState(()=>page=p); }),
    bottomNavigationBar: widget.external ? SafeArea(child: Padding(
      padding:const EdgeInsets.fromLTRB(16,8,16,12),
      child: Row(children:[
        Expanded(child: FilledButton.icon(icon:const Icon(Icons.save_alt),
          label:const Text('Guardar en…'),
          onPressed:()=>saveCopyFlow(context, widget.item))),
        const SizedBox(width:12),
        OutlinedButton.icon(icon:const Icon(Icons.share),
          label:const Text('Compartir'),
          onPressed:()=>Share.shareXFiles([XFile(widget.item.path)])),
      ]))) : null); }

class TextViewer extends StatefulWidget { final FileItem item;
  /// Abierto desde otra app (v2.0.28): solo lectura y
  /// «Guardar en…» en vez de guardar encima de la copia temporal.
  final bool external;
  const TextViewer({super.key, required this.item, this.external=false});
  @override State<TextViewer> createState()=>_TV(); }
class _TV extends State<TextViewer> { final ctrl=TextEditingController(); bool loaded=false, readOk=false, dirty=false;
  bool truncated=false;
  @override void initState(){ super.initState(); _load();
    ctrl.addListener((){ if(readOk && !dirty && mounted) setState(()=>dirty=true); }); }
  @override void dispose(){ ctrl.dispose(); super.dispose(); }
  Future<void> _load() async {
    try{
      final f=File(widget.item.path); final len=await f.length();
      if(len>2*1024*1024){
        // Archivo grande: solo el principio, en solo lectura (cargar
        // todo en un TextField congelaba la pantalla).
        final bytes=await f.openRead(0, 256*1024).fold(<int>[],(a,c)=>a..addAll(c));
        ctrl.text=utf8.decode(bytes, allowMalformed: true);
        if(mounted) setState((){ loaded=true; truncated=true; });
        return;
      }
      ctrl.text=await f.readAsString();
      if(mounted) setState((){ loaded=true; readOk=true; });
    }catch(_){ ctrl.text='No se pudo leer como texto (puede ser binario).';
      if(mounted) setState(()=>loaded=true); }
  }
  Future<void> _save() async { try{ await File(widget.item.path).writeAsString(ctrl.text);
      if(mounted){ setState(()=>dirty=false); ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Guardado'))); } }
    catch(e){ if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('No se pudo guardar: $e'))); } }
  @override Widget build(BuildContext c)=>PopScope(canPop:!dirty,
    onPopInvokedWithResult:(didPop,_) async { if(didPop) return;
      final ok=await showDialog<bool>(context:c, builder:(c2)=>AlertDialog(
        title:const Text('Cambios sin guardar'),
        content:const Text('Tienes cambios sin guardar. ¿Salir sin guardar?'),
        actions:[TextButton(onPressed:()=>Navigator.pop(c2,false), child:const Text('Seguir editando')),
          FilledButton(onPressed:()=>Navigator.pop(c2,true), child:const Text('Salir'))]));
      if(ok==true && mounted) Navigator.pop(c); },
    child: Scaffold(appBar:AppBar(title:Text('${widget.item.name}${dirty?' *':''}'), actions:[
      if(widget.external) SaveCopyAction(item:widget.item, external:true),
      if(widget.external) ShareAction(item:widget.item),
      if(!widget.external) IconButton(icon:const Icon(Icons.save), tooltip:'Guardar', onPressed: readOk ? _save : null)]),
    body: loaded ? Column(children:[
      if(truncated) Container(width:double.infinity, color:kCard2, padding:const EdgeInsets.all(10),
        child:const Text('Archivo grande: se muestra solo el principio en solo lectura. Ábrelo con otra app para verlo entero.', style:TextStyle(color:kGold))),
      Expanded(child: Padding(padding:const EdgeInsets.all(12),
      child: TextField(controller:ctrl, maxLines:null, expands:true, readOnly:!readOk || widget.external,
        style:const TextStyle(fontFamily:'monospace', fontSize:14),
        decoration:const InputDecoration(border:OutlineInputBorder()))))]) : const Center(child:CircularProgressIndicator()))); }

/// Visor de APK (v2.0.30 rehecho): antes era un FutureBuilder
/// sin timeout ni reintento; si apkInfo tardaba, devolvía nulo o
/// la instalación se resolvía de vuelta a la propia app, al
/// repetir la apertura la pantalla quedaba blanca. Ahora la
/// carga tiene timeout y Reintentar, el error se enseña con
/// Volver, Instalar/Guardar están siempre disponibles y al
/// volver del instalador o de ajustes la superficie se redibuja.
class ApkViewer extends StatefulWidget {
  final FileItem item;
  /// Abierto desde otra app: muestra «Guardar en…» y Compartir.
  final bool external;
  const ApkViewer({super.key, required this.item, this.external = false});
  @override
  State<ApkViewer> createState() => _AKV();
}

class _AKV extends State<ApkViewer> with WidgetsBindingObserver {
  FileItem get item => widget.item;
  Map<String, dynamic>? _info;
  String? _error;
  bool _loading = true;
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Vuelta del instalador del sistema o de los ajustes de
    // orígenes desconocidos: redibujar siempre (nunca blanco) y,
    // si la información falló, reintentarla una vez.
    if (state == AppLifecycleState.resumed && mounted) {
      setState(() {});
      WidgetsBinding.instance.scheduleFrame();
      if (_error != null && !_loading) _load();
    }
  }

  Future<void> _load() async {
    final gen = ++_loadGen;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final info = await Native.apkInfo(item.path);
      if (!mounted || gen != _loadGen) return;
      if (info['ok'] == false) {
        setState(() {
          _loading = false;
          _info = info;
          _error = info['message'] as String? ??
              'Android no pudo leer este APK.';
        });
      } else {
        setState(() {
          _loading = false;
          _info = info;
          _error = null;
        });
      }
    } catch (_) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _error =
            'La información de este APK tardó demasiado o no se pudo leer. Pulsa Reintentar; también puedes instalarlo o guardarlo igualmente.';
      });
    }
  }

  Widget _actions() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FilledButton.icon(
            icon: const Icon(Icons.install_mobile),
            label: const Text('Instalar'),
            autofocus: true,
            onPressed: () => installApkFlow(context, item.path),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            icon: const Icon(Icons.save_alt),
            label: Text(widget.external ? 'Guardar en…' : 'Guardar una copia en…'),
            onPressed: () => saveCopyFlow(context, item),
          ),
        ],
      );

  @override
  Widget build(BuildContext c) => Scaffold(
        appBar: AppBar(
          title: Text(item.name),
          actions: [
            if (widget.external) SaveCopyAction(item: item, external: true),
            if (widget.external) ShareAction(item: item),
          ],
        ),
        body: _loading
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.android, size: 72, color: kGreen),
                    const SizedBox(height: 16),
                    Text(item.name,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            fontSize: 18, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 12),
                    const CircularProgressIndicator(),
                    const SizedBox(height: 12),
                    const Text('Leyendo la información del APK…'),
                    const SizedBox(height: 24),
                    _actions(),
                  ]),
                ),
              )
            : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.error_outline,
                            size: 64, color: kRed),
                        const SizedBox(height: 12),
                        Text(item.name,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 8),
                        Text(_error!, textAlign: TextAlign.center),
                        const SizedBox(height: 20),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            OutlinedButton.icon(
                              icon: const Icon(Icons.arrow_back),
                              label: const Text('Volver'),
                              onPressed: () => Navigator.maybePop(c),
                            ),
                            const SizedBox(width: 12),
                            FilledButton.icon(
                              icon: const Icon(Icons.refresh),
                              label: const Text('Reintentar'),
                              autofocus: true,
                              onPressed: _load,
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        _actions(),
                      ]),
                    ),
                  )
                : ListView(padding: const EdgeInsets.all(16), children: [
                    const Icon(Icons.android, size: 90, color: kGreen),
                    Text('${_info?['label'] ?? item.name}',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            fontSize: 22, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 12),
                    Text(
                        'Paquete: ${_info?['package'] ?? '-'}\nVersión: ${_info?['versionName'] ?? '-'} (${_info?['versionCode'] ?? '-'})\nTamaño: ${fmtSize(item.size)}\n\nPermisos:\n${(_info?['permissions'] as List? ?? []).join('\n')}'),
                    const SizedBox(height: 20),
                    _actions(),
                  ]),
      );
}
