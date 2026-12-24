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
const basairVersion='12.17';
const basairDescription='مكتبة عربية للقراءة والبحث والتحليل، بمساعد ذكاء اصطناعي يعمل على جهازك.';


class BasairBrand extends StatelessWidget {
  const BasairBrand({super.key,this.compact=false,this.light=true});
  final bool compact,light;
  @override Widget build(BuildContext context)=>Semantics(label:'بصائر',child:Row(mainAxisSize:MainAxisSize.min,children:[
    Container(width:compact?30:38,height:compact?30:38,decoration:BoxDecoration(
      gradient:const LinearGradient(colors:[Color(0xFF73D8B2),Color(0xFF35A78B)],begin:Alignment.topRight,end:Alignment.bottomLeft),
      borderRadius:BorderRadius.circular(compact?9:12)),child:Icon(Icons.auto_stories_rounded,color:originalNavy,size:compact?19:25)),
    const SizedBox(width:8),Column(crossAxisAlignment:CrossAxisAlignment.start,mainAxisSize:MainAxisSize.min,children:[
      Text('بصائر',style:TextStyle(fontFamily:'Greta Arabic',fontSize:compact?20:24,fontWeight:FontWeight.w700,color:light?Colors.white:originalNavy)),
      if(!compact)Text('اقرأ. تدبّر. ابحث.',style:TextStyle(color:light?basairMuted:basairAccent,fontSize:13)),
    ]),
  ]));
}
/// Shared compact navigation adapts to logical screen width (including DPI)
/// and accessible text scaling. Labels of hidden destinations remain semantic.
bool basairCompactNavigation(BuildContext context) =>
    MediaQuery.sizeOf(context).width < 720 ||
    MediaQuery.textScalerOf(context).scale(12) > 15;
double basairNavigationHeight(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(12) > 15 ? 72 :
    MediaQuery.sizeOf(context).width >= 1100 ? 56 : 60;

/// Keeps the conversation viewport available when controls expand or a short
/// screen/high text scale reduces usable height. Every control remains scrollable.
class BasairWorkspace extends StatelessWidget {
  const BasairWorkspace({super.key, required this.controls, required this.conversation,
    required this.composer, required this.footer});
  final Widget controls, conversation, composer, footer;
  @override Widget build(BuildContext context) => LayoutBuilder(builder:(context,box){
    if (!box.hasBoundedHeight) {
      return Column(mainAxisSize:MainAxisSize.min,children:[controls,conversation,composer,footer]);
    }
    final height=box.maxHeight;
    Widget bounded(Widget child,double fraction,String key) => ConstrainedBox(
      constraints:BoxConstraints(maxHeight:height*fraction),
      child:SingleChildScrollView(key:Key(key),primary:false,child:child));
    return Column(children:[
      bounded(controls,height < 650 ? .30 : .36,'basair-workspace-controls'),
      Expanded(child:conversation),
      bounded(composer,height < 650 ? .46 : .42,'basair-workspace-composer'),
      bounded(footer,.10,'basair-workspace-footer'),
    ]);
  });
}
class BasairNavigation extends StatelessWidget {
  const BasairNavigation({super.key,required this.index,required this.onSelected});
  final int index;
  final ValueChanged<int>? onSelected;
  static const pages=['home','content','ai','bookmarks','settings'];
  @override Widget build(BuildContext context)=>NavigationBar(key:const Key('basair-bottom-navigation'),selectedIndex:index,onDestinationSelected:onSelected,
    height:basairNavigationHeight(context),labelBehavior:basairCompactNavigation(context)?NavigationDestinationLabelBehavior.onlyShowSelected:NavigationDestinationLabelBehavior.alwaysShow,destinations:const [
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
    primary:night?originalGold:basairAccent,onPrimary:night?originalNavy:Colors.white,secondary:night?originalGold:basairAccent,surface:paper,onSurface:writing);
  final rounded=RoundedRectangleBorder(borderRadius:BorderRadius.circular(12));
  return ThemeData(useMaterial3:true,visualDensity:VisualDensity.compact,fontFamily:font,brightness:night?Brightness.dark:Brightness.light,
    scaffoldBackgroundColor:night?const Color(0xFF0B2025):originalBlue,colorScheme:scheme,
    textTheme:(night?ThemeData.dark():ThemeData.light()).textTheme.apply(fontFamily:font,bodyColor:writing,displayColor:writing),
    appBarTheme:const AppBarTheme(backgroundColor:originalNavy,foregroundColor:Colors.white,elevation:0,scrolledUnderElevation:0,centerTitle:false,toolbarHeight:48),
    cardTheme:CardThemeData(color:paper,elevation:0,margin:const EdgeInsets.symmetric(horizontal:6,vertical:3),shape:rounded),
    dialogTheme:DialogThemeData(backgroundColor:paper,shape:rounded),
    bottomSheetTheme:BottomSheetThemeData(backgroundColor:paper,shape:rounded),
    navigationBarTheme:NavigationBarThemeData(backgroundColor:originalNavy,indicatorColor:originalGold.withValues(alpha:.18),height:60,
      labelTextStyle:WidgetStateProperty.resolveWith((s)=>TextStyle(fontFamily:font,fontSize:12,fontWeight:s.contains(WidgetState.selected)?FontWeight.w700:FontWeight.w400,color:s.contains(WidgetState.selected)?originalGold:basairMuted)),
      iconTheme:WidgetStateProperty.resolveWith((s)=>IconThemeData(color:s.contains(WidgetState.selected)?originalGold:basairMuted,size:21))),
    listTileTheme:const ListTileThemeData(dense:true,minVerticalPadding:4,horizontalTitleGap:10,contentPadding:EdgeInsets.symmetric(horizontal:12)),
    iconButtonTheme:IconButtonThemeData(style:IconButton.styleFrom(minimumSize:const Size(36,36),visualDensity:VisualDensity.standard,padding:const EdgeInsets.all(6),iconSize:20)),
    inputDecorationTheme:InputDecorationTheme(isDense:true,filled:true,fillColor:night?const Color(0xFF102A30):Colors.white,
      labelStyle:TextStyle(color:writing,fontSize:16),hintStyle:const TextStyle(color:Color(0xFF607D79),fontSize:16),
      contentPadding:const EdgeInsets.symmetric(horizontal:10,vertical:10),
      border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:basairBorder)),
      enabledBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide(color:night?const Color(0xFF36554F):basairBorder)),
      focusedBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:basairAccent,width:2))),
    filledButtonTheme:FilledButtonThemeData(style:FilledButton.styleFrom(backgroundColor:originalGold,foregroundColor:originalNavy,minimumSize:const Size(40,40),tapTargetSize:MaterialTapTargetSize.shrinkWrap,visualDensity:VisualDensity.standard,padding:const EdgeInsets.symmetric(horizontal:12,vertical:8),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(12)))),
    outlinedButtonTheme:OutlinedButtonThemeData(style:OutlinedButton.styleFrom(foregroundColor:writing,minimumSize:const Size(40,40),tapTargetSize:MaterialTapTargetSize.shrinkWrap,visualDensity:VisualDensity.standard,side:const BorderSide(color:basairBorder),padding:const EdgeInsets.symmetric(horizontal:12,vertical:8),shape:rounded)),
    textButtonTheme:TextButtonThemeData(style:TextButton.styleFrom(foregroundColor:night?originalGold:basairAccent)),
    chipTheme:ChipThemeData(backgroundColor:paper,selectedColor:originalGold.withValues(alpha:.3),side:BorderSide.none,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(10))),
    tooltipTheme:const TooltipThemeData(waitDuration:Duration(milliseconds:500)),dividerColor:writing.withValues(alpha:.12),
  );
}

/// Shared product introduction; historical source attribution stays separate.
class BasairAbout extends StatelessWidget {
  const BasairAbout({super.key,required this.databasePath,this.onOpenData,this.onCopyData,this.sourceNotes});
  final String databasePath;
  final VoidCallback? onOpenData,onCopyData;
  final Widget? sourceNotes;
  @override Widget build(BuildContext context) {
    final colors=Theme.of(context).colorScheme;
    Widget section(String title,List<Widget> children)=>Card(child:Padding(padding:const EdgeInsets.all(12),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[Text(title,style:TextStyle(color:colors.primary,fontSize:17,fontWeight:FontWeight.w700)),const SizedBox(height:6),...children])));
    return ListView(key:const Key('basair-about'),padding:const EdgeInsets.all(10),children:[
      Card(child:Padding(padding:const EdgeInsets.all(12),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        BasairBrand(light:Theme.of(context).brightness==Brightness.dark),const SizedBox(height:6),const Text(basairDescription,style:TextStyle(fontSize:17,height:1.5)),
        const SizedBox(height:4),const Text('بصائر • الإصدار $basairVersion • اقرأ لتفهم، وابحث لتتبصّر.',style:TextStyle(fontSize:13,color:basairAccent)),
      ]))),
      section('ماذا يمكنك أن تنجز؟',const [
        Text('''• اقرأ المواد وابحث في النصوص والمفاهيم، واحفظ الاقتباسات وموضع القراءة.
• نظّم مكتبتك وحرّر النصوص وصنّفها، واستورد وصدّر بياناتك وخذ نسخًا احتياطية.
• حاور مكتبتك أو حلّل نصًا وقارن الأفكار، وأنشئ بحوثًا متعددة الفصول مع مراجعة المراجع.''',style:TextStyle(fontSize:15,height:1.6)),
      ]),
      section('خصوصيتك وحدود المساعد',const [Text('المحادثات والفهرس والبحوث محفوظة محليًا، والاستدلال يعمل على جهازك. تحديث المحتوى والروابط والبث الخارجي تحتاج اتصالًا. قد يخطئ المساعد؛ تشابه النصوص أو وجود رقم مرجع لا يثبت صحة الاستنتاج. راجع الأصل قبل الاعتماد.',style:TextStyle(fontSize:15,height:1.6))]),
      section('بياناتك واستمرارية العمل',[
        const Text('بصائر يرحّل قاعدة الإصدارات السابقة إلى Basair/basair.sqlite بنسخة SQLite متسقة وفحص سلامة، ويحتفظ بالأصل. الفهرس والمحادثات محفوظة، ولا حاجة لإعادة الفهرسة بسبب الاسم. أغلق النسخة القديمة وخذ احتياطيًا قبل التحديث.',style:TextStyle(fontSize:15,height:1.6)),
        const SizedBox(height:6),SelectableText(databasePath,style:const TextStyle(fontSize:12),textDirection:TextDirection.ltr),
        if(onCopyData!=null)Align(alignment:AlignmentDirectional.centerStart,child:TextButton.icon(onPressed:onCopyData,icon:const Icon(Icons.copy),label:const Text('نسخ مسار قاعدة البيانات'))),
        if(onOpenData!=null)Align(alignment:AlignmentDirectional.centerStart,child:TextButton.icon(onPressed:onOpenData,icon:const Icon(Icons.folder_open),label:const Text('فتح مجلد البيانات'))),
      ]),
      section('عن المحتوى والمشروع',[
        const Text('بصائر تطبيق معرفي مستقل في هويته وواجهته، أُعيد بناؤه من الموارد والبيانات المقدمة. تبقى أسماء المؤلفين والمصادر والإصدارات كما وردت، ولا يُنسب محتواها إلى التطبيق. المصدر البرمجي مُعاد البناء وليس استرجاعًا حرفيًا للشيفرة الأصلية.',style:TextStyle(fontSize:14,height:1.6)),
        if(sourceNotes!=null)sourceNotes!,
      ]),
    ]);
  }
}
