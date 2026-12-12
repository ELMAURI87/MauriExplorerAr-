import 'dart:io';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:pdfx/pdfx.dart';
import '../domain/models.dart'; import '../data/services.dart'; import 'theme.dart';

class ImageViewer extends StatefulWidget { final List<FileItem> items; final int index;
  const ImageViewer({super.key, required this.items, required this.index});
  @override State<ImageViewer> createState()=>_IV(); }
class _IV extends State<ImageViewer> { late PageController pc; int turns=0;
  @override void initState(){ super.initState(); pc=PageController(initialPage:widget.index); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(widget.items[widget.index].name),
    actions:[IconButton(icon:const Icon(Icons.rotate_right), onPressed:()=>setState(()=>turns++))]),
    body: PageView.builder(controller:pc, itemCount:widget.items.length,
      itemBuilder:(_,i)=>InteractiveViewer(minScale:.5, maxScale:6,
        child: Center(child: RotatedBox(quarterTurns:turns%4, child: Image.file(File(widget.items[i].path), fit:BoxFit.contain)))))); }

class VideoViewer extends StatefulWidget { final FileItem item; const VideoViewer({super.key, required this.item});
  @override State<VideoViewer> createState()=>_VV(); }
class _VV extends State<VideoViewer> { late VideoPlayerController vc; double speed=1;
  @override void initState(){ super.initState(); vc=VideoPlayerController.file(File(widget.item.path))
    ..initialize().then((_){ setState((){}); vc.play(); }); vc.addListener(()=>mounted?setState((){}):null); }
  @override void dispose(){ vc.dispose(); super.dispose(); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(widget.item.name)),
    body: Column(children:[ Expanded(child: Center(child: vc.value.isInitialized
      ? AspectRatio(aspectRatio:vc.value.aspectRatio, child:VideoPlayer(vc)) : const CircularProgressIndicator())),
      VideoProgressIndicator(vc, allowScrubbing:true, colors:const VideoProgressColors(playedColor:kCyan)),
      Row(mainAxisAlignment:MainAxisAlignment.center, children:[
        IconButton(icon:Icon(vc.value.isPlaying?Icons.pause:Icons.play_arrow, size:36),
          onPressed:()=>vc.value.isPlaying?vc.pause():vc.play()),
        for(final s in [.5,1.0,1.5,2.0]) TextButton(onPressed:(){speed=s; vc.setPlaybackSpeed(s); setState((){});},
          child:Text('${s}x', style:TextStyle(color:speed==s?kGold:Colors.white))),
      ])])); }

class AudioViewer extends StatefulWidget { final List<FileItem> items; final int index;
  const AudioViewer({super.key, required this.items, required this.index});
  @override State<AudioViewer> createState()=>_AV(); }
class _AV extends State<AudioViewer> { final player=AudioPlayer(); late int i; bool playing=false; Duration pos=Duration.zero, dur=Duration.zero;
  @override void initState(){ super.initState(); i=widget.index; _play();
    player.onPositionChanged.listen((d)=>mounted?setState(()=>pos=d):null);
    player.onDurationChanged.listen((d)=>mounted?setState(()=>dur=d):null);
    player.onPlayerComplete.listen((_)=>_next()); }
  Future<void> _play() async { await player.play(DeviceFileSource(widget.items[i].path)); setState(()=>playing=true); }
  void _next(){ if(i<widget.items.length-1){ i++; _play(); } }
  @override void dispose(){ player.dispose(); super.dispose(); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:const Text('Audio')),
    body: Column(mainAxisAlignment:MainAxisAlignment.center, children:[
      const Icon(Icons.music_note, size:110, color:kCyan),
      Text(widget.items[i].name, textAlign:TextAlign.center, style:const TextStyle(fontSize:20, fontWeight:FontWeight.bold)),
      Slider(value:dur.inMilliseconds==0?0:pos.inMilliseconds/dur.inMilliseconds, activeColor:kCyan,
        onChanged:(v)=>player.seek(Duration(milliseconds:(v*dur.inMilliseconds).round()))),
      Text('${pos.toString().split('.').first} / ${dur.toString().split('.').first}'),
      Row(mainAxisAlignment:MainAxisAlignment.center, children:[
        IconButton(icon:const Icon(Icons.skip_previous, size:38), onPressed:(){ if(i>0){i--; _play();} }),
        IconButton(icon:Icon(playing?Icons.pause_circle:Icons.play_circle, size:64, color:kCyan),
          onPressed:() async { playing?await player.pause():await player.resume(); setState(()=>playing=!playing); }),
        IconButton(icon:const Icon(Icons.skip_next, size:38), onPressed:_next),
      ])])); }

class PdfViewer extends StatefulWidget { final FileItem item; const PdfViewer({super.key, required this.item});
  @override State<PdfViewer> createState()=>_PV(); }
class _PV extends State<PdfViewer> { late PdfControllerPinch pc; int page=1, total=0;
  @override void initState(){ super.initState(); pc=PdfControllerPinch(document:PdfDocument.openFile(widget.item.path)); }
  @override void dispose(){ pc.dispose(); super.dispose(); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(widget.item.name),
    actions:[Center(child:Text('$page / $total  '))]),
    body: PdfViewPinch(controller:pc, onDocumentLoaded:(d)=>setState(()=>total=d.pagesCount),
      onPageChanged:(p)=>setState(()=>page=p))); }

class TextViewer extends StatefulWidget { final FileItem item; const TextViewer({super.key, required this.item});
  @override State<TextViewer> createState()=>_TV(); }
class _TV extends State<TextViewer> { final ctrl=TextEditingController(); bool loaded=false;
  @override void initState(){ super.initState(); File(widget.item.path).readAsString().then((s){ ctrl.text=s; setState(()=>loaded=true); })
    .catchError((_){ ctrl.text='No se pudo leer como texto.'; setState(()=>loaded=true); }); }
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(widget.item.name), actions:[
      IconButton(icon:const Icon(Icons.save), onPressed:() async { await File(widget.item.path).writeAsString(ctrl.text);
        if(mounted) ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content:Text('Guardado'))); })]),
    body: loaded ? Padding(padding:const EdgeInsets.all(12),
      child: TextField(controller:ctrl, maxLines:null, expands:true,
        style:const TextStyle(fontFamily:'monospace', fontSize:14),
        decoration:const InputDecoration(border:OutlineInputBorder()))) : const Center(child:CircularProgressIndicator())); }

class ApkViewer extends StatelessWidget { final FileItem item; const ApkViewer({super.key, required this.item});
  @override Widget build(BuildContext c)=>Scaffold(appBar:AppBar(title:Text(item.name)),
    body: FutureBuilder<Map<String,dynamic>>(future:Native.apkInfo(item.path), builder:(c,s){
      if(!s.hasData) return const Center(child:CircularProgressIndicator());
      final m=s.data!;
      return ListView(padding:const EdgeInsets.all(16), children:[
        const Icon(Icons.android, size:90, color:kGreen),
        Text('${m['label'] ?? item.name}', textAlign:TextAlign.center, style:const TextStyle(fontSize:22, fontWeight:FontWeight.bold)),
        const SizedBox(height:12),
        Text('Paquete: ${m['package'] ?? '-'}\nVersión: ${m['versionName'] ?? '-'} (${m['versionCode'] ?? '-'})\nTamaño: ${fmtSize(item.size)}\n\nPermisos:\n${(m['permissions'] as List? ?? []).join('\n')}'),
        const SizedBox(height:20),
        FilledButton.icon(icon:const Icon(Icons.install_mobile), label:const Text('Instalar'),
          onPressed:()=>Native.installApk(item.path)),
      ]); })); }
