import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'data/services.dart'; import 'domain/models.dart'; import 'ui/theme.dart'; import 'ui/explorer.dart';
void main()=>runApp(const ProviderScope(child: MauriApp()));
class MauriApp extends StatelessWidget { const MauriApp({super.key});
  @override Widget build(BuildContext c)=>MaterialApp(title:'MauriExplorerAr', theme:mauriTheme(),
    debugShowCheckedModeBanner:false, home:const HomeScreen()); }
class HomeScreen extends StatefulWidget { const HomeScreen({super.key});
  @override State<HomeScreen> createState()=>_HS(); }
class _HS extends State<HomeScreen> { bool granted=true; List<String> vols=['/storage/emulated/0']; List<String> shared=[];
  @override void initState(){ super.initState(); _init(); }
  Future<void> _init() async { granted=await Native.hasAllFiles(); vols=await Native.volumes();
    shared=await Native.sharedFiles(); if(mounted) setState(()=>{}); }
  @override Widget build(BuildContext c){
    const root='/storage/emulated/0';
    final cats=<(String,IconData,String,Set<String>?)>[
      ('Almacenamiento interno', Icons.phone_android, root, null),
      ('SD / USB', Icons.sd_card, vols.length>1?vols[1]:root, null),
      ('Descargas', Icons.download, '$root/Download', null),
      ('Imágenes', Icons.image, root, imageExts),
      ('Vídeos', Icons.movie, root, videoExts),
      ('Audio', Icons.music_note, root, audioExts),
      ('Documentos', Icons.description, root, docExts),
      ('APK', Icons.android, root, {'apk'}),
      ('Recientes', Icons.history, '$root/Download', null),
      ('Red', Icons.lan, root, null),
    ];
    return Scaffold(appBar:AppBar(title:const Text('MauriExplorerAr')),
      body: ListView(padding:const EdgeInsets.all(16), children:[
        Container(decoration:card3d(), padding:const EdgeInsets.all(18), child:const Column(children:[
          Icon(Icons.folder_open, size:64, color:kCyan),
          Text('MauriExplorerAr', style:TextStyle(fontSize:26, fontWeight:FontWeight.bold)),
          Text('Creado por Mauricio Flores', style:TextStyle(color:kGold, fontWeight:FontWeight.w600)),
        ])),
        if(!granted) Padding(padding:const EdgeInsets.only(top:14), child: FilledButton.icon(
          icon:const Icon(Icons.lock_open), label:const Text('Permitir acceso a todos los archivos'),
          onPressed:() async { await Native.requestAllFiles(); _init(); })),
        if(shared.isNotEmpty) Padding(padding:const EdgeInsets.only(top:14),
          child: Text('Archivos compartidos recibidos: ${shared.length}', style:const TextStyle(color:kGreen))),
        const SizedBox(height:16),
        GridView.builder(shrinkWrap:true, physics:const NeverScrollableScrollPhysics(),
          gridDelegate:const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent:190, mainAxisSpacing:12, crossAxisSpacing:12, childAspectRatio:1.25),
          itemCount:cats.length, itemBuilder:(_,i){ final cat=cats[i];
            return FocusCard(onTap:(){
              if(cat.$1=='Red'){ ScaffoldMessenger.of(c).showSnackBar(const SnackBar(
                content:Text('Red y PasaArchivos: fase 4'))); return; }
              Navigator.push(c, MaterialPageRoute(builder:(_)=>ExplorerScreen(
                title:cat.$1, path:cat.$3, onlyExts:cat.$4))); },
              child: Column(mainAxisAlignment:MainAxisAlignment.center, children:[
                Icon(cat.$2, size:44, color:kCyan), const SizedBox(height:8),
                Text(cat.$1, textAlign:TextAlign.center, style:const TextStyle(fontWeight:FontWeight.w600)) ])); }),
      ])); } }
