import 'package:flutter/material.dart';
const kBg = Color(0xFF04101F); const kCard = Color(0xFF0B2A4A); const kCard2 = Color(0xFF123A63);
const kCyan = Color(0xFF19C2FF); const kGold = Color(0xFFFFC94D); const kGreen = Color(0xFF2EE6A8);
ThemeData mauriTheme() => ThemeData.dark(useMaterial3:true).copyWith(
  scaffoldBackgroundColor: kBg,
  colorScheme: const ColorScheme.dark(primary:kCyan, secondary:kGold, tertiary:kGreen, surface:kCard, onSurface:Colors.white),
  appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF071E38), foregroundColor: Colors.white, elevation: 4),
  cardTheme: CardThemeData(color:kCard, elevation:6, shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18), side:const BorderSide(color:kCyan, width:.6))),
  filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(backgroundColor:kCyan, foregroundColor:Colors.black, shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(14)))),
  focusColor: kGold.withOpacity(.35),
);
BoxDecoration card3d({bool focused=false}) => BoxDecoration(
  gradient: const LinearGradient(colors:[kCard2,kCard], begin:Alignment.topLeft, end:Alignment.bottomRight),
  borderRadius: BorderRadius.circular(18),
  border: Border.all(color: focused?kGold:kCyan.withOpacity(.55), width: focused?3:1),
  boxShadow: [BoxShadow(color:Colors.black.withOpacity(.55), blurRadius:10, offset:const Offset(0,5)), if(focused) BoxShadow(color:kGold.withOpacity(.5), blurRadius:16)],
);
class FocusCard extends StatefulWidget { final Widget child; final VoidCallback? onTap; final VoidCallback? onLong;
  const FocusCard({super.key, required this.child, this.onTap, this.onLong});
  @override State<FocusCard> createState()=>_FocusCardState(); }
class _FocusCardState extends State<FocusCard> { bool f=false;
  @override Widget build(BuildContext c)=> Focus(onFocusChange:(v)=>setState(()=>f=v),
    child: InkWell(onTap:widget.onTap, onLongPress:widget.onLong, borderRadius:BorderRadius.circular(18),
      child: AnimatedScale(scale:f?1.04:1, duration:const Duration(milliseconds:140),
        child: Container(decoration:card3d(focused:f), padding:const EdgeInsets.all(12), child:widget.child)))); }
