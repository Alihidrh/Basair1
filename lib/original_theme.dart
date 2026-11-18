import 'package:flutter/material.dart';

// Compatibility names keep reading preferences and existing feature modules
// intact while every screen shares the Basair visual identity.
const originalBlue=Color(0xFF102D31);
const originalNavy=Color(0xFF091F24);
const originalGold=Color(0xFF83DFC0);
const originalCard=Color(0xFFF0F6F4);
const basairAccent=Color(0xFF176B58);
const basairMuted=Color(0xFF9EB6B5);
const basairBorder=Color(0xFFCFDDDA);

class BasairBrand extends StatelessWidget {
  const BasairBrand({super.key,this.compact=false,this.light=true});
  final bool compact,light;
  @override Widget build(BuildContext context)=>Semantics(label:'بصائر',child:Row(mainAxisSize:MainAxisSize.min,children:[
    Container(width:compact?36:46,height:compact?36:46,decoration:BoxDecoration(
      gradient:const LinearGradient(colors:[Color(0xFF73D8B2),Color(0xFF35A78B)],begin:Alignment.topRight,end:Alignment.bottomLeft),
      borderRadius:BorderRadius.circular(14)),child:const Icon(Icons.auto_stories_rounded,color:originalNavy,size:25)),
    const SizedBox(width:12),Column(crossAxisAlignment:CrossAxisAlignment.start,mainAxisSize:MainAxisSize.min,children:[
      Text('بصائر',style:TextStyle(fontFamily:'Greta Arabic',fontSize:compact?22:28,fontWeight:FontWeight.w700,color:light?Colors.white:originalNavy)),
      if(!compact)Text('مكتبتك. أسئلتك. آفاق أوسع.',style:TextStyle(color:light?basairMuted:basairAccent,fontSize:13)),
    ]),
  ]));
}
class BasairNavigation extends StatelessWidget {
  const BasairNavigation({super.key,required this.index,required this.onSelected});
  final int index;
  final ValueChanged<int>? onSelected;
  static const pages=['home','content','ai','bookmarks','settings'];
  @override Widget build(BuildContext context)=>NavigationBar(key:const Key('basair-bottom-navigation'),selectedIndex:index,onDestinationSelected:onSelected,destinations:const [
    NavigationDestination(icon:Icon(Icons.home_outlined),selectedIcon:Icon(Icons.home_rounded),label:'الرئيسية'),
    NavigationDestination(icon:Icon(Icons.menu_book_outlined),selectedIcon:Icon(Icons.menu_book_rounded),label:'المكتبة'),
    NavigationDestination(icon:Icon(Icons.auto_awesome_outlined),selectedIcon:Icon(Icons.auto_awesome),label:'المساعد'),
    NavigationDestination(icon:Icon(Icons.bookmarks_outlined),selectedIcon:Icon(Icons.bookmarks_rounded),label:'محفوظاتي'),
    NavigationDestination(icon:Icon(Icons.tune_outlined),selectedIcon:Icon(Icons.tune_rounded),label:'الإعدادات'),
  ]);
}
ThemeData originalTheme({String font='Greta Arabic',bool night=false}) {
  final paper=night?const Color(0xFF17353A):originalCard;
  final writing=night?const Color(0xFFE4F0ED):originalNavy;
  final scheme=ColorScheme.fromSeed(seedColor:basairAccent,brightness:night?Brightness.dark:Brightness.light).copyWith(
    primary:basairAccent,onPrimary:Colors.white,secondary:basairAccent,surface:paper,onSurface:writing);
  final rounded=RoundedRectangleBorder(borderRadius:BorderRadius.circular(18));
  return ThemeData(useMaterial3:true,fontFamily:font,brightness:night?Brightness.dark:Brightness.light,
    scaffoldBackgroundColor:night?const Color(0xFF0B2025):originalBlue,colorScheme:scheme,
    textTheme:(night?ThemeData.dark():ThemeData.light()).textTheme.apply(fontFamily:font,bodyColor:writing,displayColor:writing),
    appBarTheme:const AppBarTheme(backgroundColor:originalNavy,foregroundColor:Colors.white,elevation:0,scrolledUnderElevation:0,centerTitle:false,toolbarHeight:66),
    cardTheme:CardThemeData(color:paper,elevation:0,margin:const EdgeInsets.symmetric(horizontal:8,vertical:6),shape:rounded),
    dialogTheme:DialogThemeData(backgroundColor:paper,shape:rounded),
    bottomSheetTheme:BottomSheetThemeData(backgroundColor:paper,shape:rounded),
    navigationBarTheme:NavigationBarThemeData(backgroundColor:originalNavy,indicatorColor:originalGold.withValues(alpha:.18),height:76,
      labelTextStyle:WidgetStateProperty.resolveWith((s)=>TextStyle(fontFamily:font,fontSize:14,fontWeight:s.contains(WidgetState.selected)?FontWeight.w700:FontWeight.w400,color:s.contains(WidgetState.selected)?originalGold:basairMuted)),
      iconTheme:WidgetStateProperty.resolveWith((s)=>IconThemeData(color:s.contains(WidgetState.selected)?originalGold:basairMuted,size:24))),
    inputDecorationTheme:InputDecorationTheme(filled:true,fillColor:night?const Color(0xFF102A30):Colors.white,
      labelStyle:TextStyle(color:writing,fontSize:16),hintStyle:const TextStyle(color:Color(0xFF607D79),fontSize:16),
      contentPadding:const EdgeInsets.symmetric(horizontal:16,vertical:14),
      border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:basairBorder)),
      enabledBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide(color:night?const Color(0xFF36554F):basairBorder)),
      focusedBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:basairAccent,width:2))),
    filledButtonTheme:FilledButtonThemeData(style:FilledButton.styleFrom(backgroundColor:originalGold,foregroundColor:originalNavy,padding:const EdgeInsets.symmetric(horizontal:20,vertical:15),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(12)))),
    outlinedButtonTheme:OutlinedButtonThemeData(style:OutlinedButton.styleFrom(foregroundColor:writing,side:const BorderSide(color:basairBorder),padding:const EdgeInsets.symmetric(horizontal:18,vertical:14),shape:rounded)),
    textButtonTheme:TextButtonThemeData(style:TextButton.styleFrom(foregroundColor:night?originalGold:basairAccent)),
    chipTheme:ChipThemeData(backgroundColor:paper,selectedColor:originalGold.withValues(alpha:.3),side:BorderSide.none,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(10))),
    tooltipTheme:const TooltipThemeData(waitDuration:Duration(milliseconds:500)),dividerColor:writing.withValues(alpha:.12),
  );
}
