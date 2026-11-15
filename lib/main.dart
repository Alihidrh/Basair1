import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';
import 'database.dart';
import 'model.dart';
import 'transfers.dart';
import 'updates.dart';
import 'update_source_dialog.dart';
import 'legacy_home.dart';
import 'original_theme.dart';
import 'content_filters.dart';
import 'reader_store.dart';

const ink=originalNavy;
const golden=originalGold;
const inkGrey=Color(0xFF406075);
const background=originalBlue;
const soft=Color(0xFFCBD3D7);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final db=await LibraryDatabase.open();
    runApp(AlbaynatApp(store:db));
  }catch(e){
    runApp(MaterialApp(home:Scaffold(body:Directionality(textDirection:TextDirection.rtl,
      child:Center(child:SelectableText('تعذر فتح مكتبة البينات: $e'))))));
  }
}

class AlbaynatApp extends StatelessWidget {
  const AlbaynatApp({super.key,required this.store});
  final LibraryDatabase store;
  @override Widget build(BuildContext context)=>MaterialApp(
    debugShowCheckedModeBanner:false,title:'البينات',
    theme:originalTheme(),
    builder:(context,child)=>Directionality(textDirection:TextDirection.rtl,child:child??const SizedBox()),
    home:LegacyHome(store:store,workbenchBuilder:(_,page,id)=>DesktopHome(store:store,initialPage:page,initialDocumentId:id)),
  );
}

class DesktopHome extends StatefulWidget {
  const DesktopHome({super.key,required this.store,this.initialPage=0,this.initialDocumentId});
  final LibraryDatabase store;
  final int initialPage;
  final String? initialDocumentId;
  @override State<DesktopHome> createState()=>_DesktopHomeState();
}

class _DesktopHomeState extends State<DesktopHome> {
  final find=TextEditingController();
  int page=0;
  int pageOffset=0;
  List<Category> categoryList=[];
  List<Map<String,Object?>> legacyGroups=[];
  List<LibraryItem> docs=[];
  Map<String,int> stats={};
  LibraryItem? active;
  List<TextPart> parts=[];
  List<Map<String,Object?>> headings=[];
  final selectedIds=<String>{};
  int? typeFilter,occasionFilter,yearFilter;
  bool busy=false;
  List<DownloadStatus> downloadReports=[];
  bool downloading=false;
  Map<String,String> preferences={};

  @override void initState(){super.initState();page=widget.initialPage;load();}
  @override void dispose(){find.dispose();super.dispose();}
  void toast(String message){if(!mounted)return;ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()..showSnackBar(SnackBar(content:Text(message),duration:const Duration(seconds:4)));}
  Future<void> load({bool refreshDetail=true}) async {
    if(mounted)setState(()=>busy=true);
    try{
      final reader=ReaderStore(widget.store);
      await reader.initialize();
      final saved=await reader.preferences();
      final cats=await widget.store.categories();
      final list=await widget.store.documents(search:find.text,type:typeFilter,
        occasion:occasionFilter,year:yearFilter,offset:pageOffset);
      final counts=await widget.store.statistics();
      final old=await widget.store.legacyGroups();
      if(!mounted)return;
      setState((){preferences=saved;categoryList=cats;legacyGroups=old;docs=list;stats=counts;busy=false;});
      if(refreshDetail&&active==null&&widget.initialDocumentId!=null){
        final item=await widget.store.documentById(widget.initialDocumentId!);
        if(item!=null)await openItem(item);
      }
      if(refreshDetail&&active!=null){
        final item=await widget.store.documentById(active!.id);
        if(item!=null){await openItem(item);}else if(mounted){setState((){active=null;parts=[];headings=[];});}
      }
    }catch(e){if(mounted){setState(()=>busy=false);toast('فشل القراءة: $e');}}
  }
  Future<void> openItem(LibraryItem item) async {
    final chunks=await widget.store.segments(item.id);
    final subs=await widget.store.headings(item.id);
    if(mounted)setState((){active=item;parts=chunks;headings=subs;});
  }
  Future<bool> confirm(String title,String description) async => await showDialog<bool>(context:context,
    builder:(ctx)=>AlertDialog(title:Text(title),content:Text(description),actions:[
      TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
      FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('تأكيد'))]))??false;

  List<Category> forDimension(String dimension)=>categoryList.where((c)=>c.dimension==dimension).toList();
  Widget dropdown(String name,String dim,int? current,ValueChanged<int?> changed,{bool compact=false}) {
    return SizedBox(width:compact?180:220,child:DropdownButtonFormField<int?>(
      value:categoryList.any((e)=>e.id==current)?current:null,
      isExpanded:true,decoration:InputDecoration(labelText:name,contentPadding:const EdgeInsets.symmetric(horizontal:12,vertical:12)),
      items:[const DropdownMenuItem<int?>(value:null,child:Text('الكل')),
        ...forDimension(dim).map((c)=>DropdownMenuItem<int?>(value:c.id,
          child:Text(c.path,overflow:TextOverflow.ellipsis,maxLines:1)))],
      onChanged:changed));
  }

  @override Widget build(BuildContext context){
    final size=MediaQuery.sizeOf(context);
    final narrow=size.width<920;
    return Theme(data:originalTheme(font:preferences['font']??'Adobe Arabic',night:preferences['night']=='true'),child:Scaffold(
      appBar:AppBar(flexibleSpace:const DecoratedBox(decoration:BoxDecoration(image:DecorationImage(image:AssetImage('assets/images/maintop.png'),fit:BoxFit.contain))),toolbarHeight:84,titleSpacing:16,title:Row(children:[
        Container(width:100,height:60,decoration:BoxDecoration(color:originalNavy,borderRadius:BorderRadius.circular(8)),
          child:Image.asset('assets/images/logo.png',fit:BoxFit.contain,alignment:Alignment.center)),
        const SizedBox(width:12),Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          const Text('البيّنات',style:TextStyle(fontWeight:FontWeight.w800,fontSize:24,letterSpacing:0.3,color:originalGold)),
          Text('مكتبة النصوص والمحاضرات',style:TextStyle(fontSize:12,color:inkGrey)),
        ]),const Spacer(),
        if(!narrow)Text('${stats['documents']??0} مادة · ${stats['segments']??0} مقطع',
          style:const TextStyle(color:inkGrey,fontSize:13)),
        const SizedBox(width:10),IconButton(onPressed:()=>load(),tooltip:'تحديث العرض',icon:const Icon(Icons.refresh)),
      ]),bottom:PreferredSize(preferredSize:const Size.fromHeight(3),child:Container(height:3,color:golden))),
      body:Row(children:[
        NavigationRail(selectedIndex:page,extended:size.width>1180,backgroundColor:originalNavy,unselectedIconTheme:const IconThemeData(color:originalCard),selectedIconTheme:const IconThemeData(color:originalGold),unselectedLabelTextStyle:const TextStyle(color:originalCard),selectedLabelTextStyle:const TextStyle(color:originalGold),
          minWidth:72,labelType:size.width>1180?NavigationRailLabelType.none:NavigationRailLabelType.selected,
          onDestinationSelected:(value)=>setState(()=>page=value),
          destinations:const [
            NavigationRailDestination(icon:Icon(Icons.menu_book_outlined),selectedIcon:Icon(Icons.menu_book),label:Text('المكتبة والمحرر')),
            NavigationRailDestination(icon:Icon(Icons.category_outlined),selectedIcon:Icon(Icons.category),label:Text('تهيئات التصنيفات')),
            NavigationRailDestination(icon:Icon(Icons.import_export),selectedIcon:Icon(Icons.file_download),label:Text('استيراد وتصدير')),
            NavigationRailDestination(icon:Icon(Icons.cloud_download_outlined),selectedIcon:Icon(Icons.cloud_download),label:Text('تحديثات الإنترنت')),
            NavigationRailDestination(icon:Icon(Icons.info_outline),selectedIcon:Icon(Icons.info),label:Text('حول البرنامج')),
          ]),
        const VerticalDivider(width:1),
        Expanded(child:Material(color:preferences['night']=='true'?const Color(0xFF2B3A46):originalCard,
          child:switch(page){0=>_library(),1=>_categoryPage(),2=>_transfersPage(),3=>_updatesPage(),_=>_aboutPage()})),
      ]),
    ));
  }

  Widget _pageHeading(String title,String subtitle,[Widget? trailing])=>Padding(
    padding:const EdgeInsets.fromLTRB(20,18,20,12),child:Row(children:[
      Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Text(title,style:const TextStyle(fontWeight:FontWeight.bold,fontSize:21)),
        const SizedBox(height:4),Text(subtitle,style:const TextStyle(fontSize:12,color:inkGrey))])),
      if(trailing!=null)trailing,
    ]));

  Widget _library(){
    return Column(children:[
      _pageHeading('المكتبة ومحرر البيانات','قراءة المحاضرات والبحث وتعديل المواد والمقاطع وتصنيفاتها',
        FilledButton.icon(onPressed:()=>editDocument(),icon:const Icon(Icons.add),label:const Text('مادة جديدة'))),
      Padding(padding:const EdgeInsets.symmetric(horizontal:20),child:Wrap(spacing:10,runSpacing:10,children:[
        SizedBox(width:240,child:TextField(controller:find,
          onSubmitted:(_){pageOffset=0;load(refreshDetail:false);},decoration:InputDecoration(prefixIcon:const Icon(Icons.search),
            hintText:'ابحث في النصوص والعناوين',suffixIcon:IconButton(onPressed:()=>load(refreshDetail:false),icon:const Icon(Icons.arrow_back))))),
        SizedBox(width:MediaQuery.sizeOf(context).width-160,child:ContentFilters(categories:categoryList,
          type:typeFilter,year:yearFilter,occasion:occasionFilter,
          onType:(v){setState((){typeFilter=v;pageOffset=0;});load(refreshDetail:false);},
          onYear:(v){setState((){yearFilter=v;pageOffset=0;});load(refreshDetail:false);},
          onOccasion:(v){setState((){occasionFilter=v;pageOffset=0;});load(refreshDetail:false);},
          onReset:(){setState((){typeFilter=null;yearFilter=null;occasionFilter=null;pageOffset=0;});load(refreshDetail:false);})),
      ])),
      if(selectedIds.isNotEmpty)Padding(padding:const EdgeInsets.fromLTRB(20,6,20,0),child:Card(color:soft,child:Padding(padding:const EdgeInsets.symmetric(horizontal:12,vertical:6),
        child:Row(children:[Text('تم تحديد ${selectedIds.length} مادة'),const SizedBox(width:12),
          FilledButton.tonalIcon(onPressed:bulkAssign,icon:const Icon(Icons.sell_outlined),label:const Text('ربط جماعي بتصنيف')),
          const Spacer(),TextButton(onPressed:()=>setState(()=>selectedIds.clear()),child:const Text('إلغاء التحديد'))])))),
      if(busy)const LinearProgressIndicator(minHeight:2,color:golden),
      Expanded(child:LayoutBuilder(builder:(ctx,box){
        final slim=box.maxWidth<740;
        final list=_itemList();
        final view=_reader();
        if(slim){
          return active==null?list:Column(children:[
            Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:Align(alignment:Alignment.centerRight,
              child:TextButton.icon(onPressed:()=>setState(()=>active=null),icon:const Icon(Icons.arrow_forward),label:const Text('العودة للمواد')))),
            Expanded(child:view),
          ]);
        }
        return Row(children:[SizedBox(width:box.maxWidth*0.39,child:list),const VerticalDivider(width:1),Expanded(child:view)]);
      })),
    ]);
  }

  Widget _itemList()=>Column(children:[
    Container(height:42,color:soft,padding:const EdgeInsets.symmetric(horizontal:12),child:Row(children:[
      Expanded(child:Text('عرض ${docs.isEmpty?0:pageOffset+1}–${pageOffset+docs.length}',
        maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(fontSize:12,color:inkGrey))),
      IconButton(icon:const Icon(Icons.chevron_right),tooltip:'الصفحة السابقة',onPressed:pageOffset==0?null:(){
        setState(()=>pageOffset=(pageOffset-250).clamp(0,20000));load(refreshDetail:false);}),
      IconButton(icon:const Icon(Icons.chevron_left),tooltip:'الصفحة التالية',onPressed:docs.length<250?null:(){
        setState(()=>pageOffset+=250);load(refreshDetail:false);}),
      IconButton(tooltip:'تحديد النتائج',icon:const Icon(Icons.select_all),
        onPressed:()=>setState(()=>selectedIds.addAll(docs.map((d)=>d.id)))),
    ])),
    Expanded(child:docs.isEmpty?const Center(child:Text('لا توجد مواد مطابقة للفلاتر')):
      ListView.builder(itemCount:docs.length,itemBuilder:(context,index){
        final d=docs[index], chosen=selectedIds.contains(d.id);
        return Material(color:active?.id==d.id?soft:Colors.transparent,child:InkWell(onTap:()=>openItem(d),
          child:Padding(padding:const EdgeInsets.fromLTRB(8,11,10,11),child:Row(children:[
            Checkbox(value:chosen,onChanged:(checked)=>setState((){if(checked==true){selectedIds.add(d.id);}else{selectedIds.remove(d.id);}})),
            Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
              Text(d.title,maxLines:2,overflow:TextOverflow.ellipsis,
                style:TextStyle(fontWeight:FontWeight.w700,color:ink,fontSize:20)),
              const SizedBox(height:5),Text('${d.code}  •  ${d.segmentCount} مقطع',style:const TextStyle(fontSize:11,color:inkGrey)),
              if(d.categories.isNotEmpty)Text(d.categories.map((e)=>e.name).join(' • '),
                maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(fontSize:11,color:Color(0xFF9B7612))),
            ])),const Icon(Icons.chevron_left,color:inkGrey,size:19),
          ]))),);
      })),
  ]);

  Widget _reader(){
    if(active==null){return const Center(child:Column(mainAxisSize:MainAxisSize.min,children:[
      Icon(Icons.library_books_outlined,size:52,color:Color(0xFFB6AB8B)),SizedBox(height:12),
      Text('اختر مادة من القائمة لقراءة النصوص وتعديلها',style:TextStyle(color:inkGrey)),
    ]));}
    final d=active!;
    final headingBySeq=<String,List<String>>{};
    for(final row in headings){
      final seq=row['sequence'].toString();
      if(seq!='000'){headingBySeq.putIfAbsent(seq,()=>[]).add(row['title'].toString());}
    }
    return Column(children:[
      Padding(padding:const EdgeInsets.fromLTRB(18,14,18,12),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Text(d.title,style:const TextStyle(fontWeight:FontWeight.bold,fontSize:20)),
        if(d.subtitle.isNotEmpty)Padding(padding:const EdgeInsets.only(top:5),child:Text(d.subtitle,
          style:const TextStyle(fontSize:14,color:inkGrey))),
        const SizedBox(height:7),Text(d.date.isEmpty?'المادة رقم ${d.code}':'${d.date}  ·  رقم ${d.code}',
          style:const TextStyle(fontSize:12,color:inkGrey)),
        if(d.categories.isNotEmpty)Padding(padding:const EdgeInsets.only(top:8),child:Wrap(spacing:6,runSpacing:4,
          children:[for(final c in d.categories)Chip(label:Text(c.path),visualDensity:VisualDensity.compact,backgroundColor:soft)])),
        Padding(padding:const EdgeInsets.only(top:10),child:Wrap(spacing:7,runSpacing:6,children:[
          OutlinedButton.icon(onPressed:()=>editDocument(d),icon:const Icon(Icons.edit_outlined),label:const Text('تحرير المادة')),
          FilledButton.icon(onPressed:()=>editPart(),icon:const Icon(Icons.add),label:const Text('إضافة مقطع')),
          if(d.audio.startsWith('http'))TextButton.icon(onPressed:()=>openLink(d.audio),icon:const Icon(Icons.headphones),label:const Text('الصوت')),
          if(d.video.startsWith('http'))TextButton.icon(onPressed:()=>openLink(d.video),icon:const Icon(Icons.ondemand_video),label:const Text('الفيديو')),
        ])),
      ])),const Divider(height:1),
      Expanded(child:ListView.builder(itemCount:parts.length,itemBuilder:(ctx,index){
        final s=parts[index];
        return Card(margin:const EdgeInsets.fromLTRB(12,8,12,0),child:Padding(padding:const EdgeInsets.all(16),
          child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Row(children:[Text('المقطع ${s.sequence}',style:const TextStyle(fontWeight:FontWeight.bold,color:Color(0xFF97730D))),
              const Spacer(),IconButton(tooltip:'تحرير النص',onPressed:()=>editPart(s),icon:const Icon(Icons.edit_note)),
            ]),
            for(final h in headingBySeq[s.sequence]??const <String>[])Padding(padding:const EdgeInsets.only(bottom:8),
              child:Text(h,style:const TextStyle(fontSize:16,fontWeight:FontWeight.bold))),
            SelectableText(s.body,style:const TextStyle(fontSize:24,height:1.65)),
          ])));
      })),
    ]);
  }

  Future<void> openLink(String url) async {
    try{final uri=Uri.parse(url);if(uri.scheme=='https')await launchUrl(uri,mode:LaunchMode.externalApplication);}catch(e){toast('تعذر فتح الرابط: $e');}
  }

  Future<Set<int>?> pickCategories(Set<int> initially) async {
    final state=<int>{...initially};
    return showDialog<Set<int>>(context:context,builder:(dialogCtx)=>StatefulBuilder(builder:(dialogCtx,rebuild){
      return AlertDialog(title:const Text('تصنيفات المادة'),content:SizedBox(width:740,height:460,
        child:ListView(children:[for(final dim in ['type','occasion','year'])...[
          Padding(padding:const EdgeInsets.only(top:10,bottom:8),child:Text(switch(dim){
            'type'=>'النوع والسلسلة','occasion'=>'المناسبة',_=>'العام الهجري'},
            style:const TextStyle(fontWeight:FontWeight.bold,fontSize:15))),
          Wrap(spacing:6,runSpacing:4,children:[for(final c in forDimension(dim))FilterChip(
            label:Text(c.path),selected:state.contains(c.id),onSelected:(v)=>rebuild((){
              if(v){state.add(c.id);}else{state.remove(c.id);}
            }))]),const Divider(),
        ]])),actions:[
          TextButton(onPressed:()=>Navigator.pop(dialogCtx),child:const Text('إلغاء')),
          FilledButton(onPressed:()=>Navigator.pop(dialogCtx,state),child:Text('حفظ (${state.length})')),
        ]);
    }));
  }

  Future<void> editDocument([LibraryItem? source]) async {
    final code=TextEditingController(text:source?.code??'');
    final title=TextEditingController(text:source?.title??'');
    final subtitle=TextEditingController(text:source?.subtitle??'');
    final date=TextEditingController(text:source?.date??'');
    final audio=TextEditingController(text:source?.audio??'');
    final video=TextEditingController(text:source?.video??'');
    final categoryIds=<int>{if(source!=null)...source.categories.map((e)=>e.id)};
    var language=source?.language??'arabic';
    final result=await showDialog<bool>(context:context,builder:(dialogCtx)=>StatefulBuilder(builder:(dialogCtx,rebuild)=>AlertDialog(
      title:Text(source==null?'إضافة مادة':'تعديل المادة ${source.code}'),
      content:SizedBox(width:680,height:540,child:ListView(children:[
        TextField(controller:code,enabled:source==null,decoration:const InputDecoration(labelText:'رقم المادة *')),
        const SizedBox(height:10),TextField(controller:title,maxLines:2,decoration:const InputDecoration(labelText:'العنوان الأول *')),
        const SizedBox(height:10),TextField(controller:subtitle,maxLines:2,decoration:const InputDecoration(labelText:'العنوان الثاني')),
        const SizedBox(height:10),TextField(controller:date,decoration:const InputDecoration(labelText:'التاريخ')),
        const SizedBox(height:10),TextField(controller:audio,decoration:const InputDecoration(labelText:'رابط الصوت')),
        const SizedBox(height:10),TextField(controller:video,decoration:const InputDecoration(labelText:'رابط الفيديو')),
        const SizedBox(height:10),DropdownButtonFormField<String>(value:language,
          items:const [DropdownMenuItem(value:'arabic',child:Text('عربي')),
            DropdownMenuItem(value:'english',child:Text('إنجليزي'))],
          onChanged:source==null?(v)=>rebuild(()=>language=v??'arabic'):null,
          decoration:const InputDecoration(labelText:'اللغة')),
        const SizedBox(height:10),OutlinedButton.icon(onPressed:()async{
          final next=await pickCategories(categoryIds);
          if(next!=null){rebuild((){categoryIds..clear()..addAll(next);});}
        },icon:const Icon(Icons.category),label:Text('اختيار التصنيفات (${categoryIds.length})')),
        if(categoryIds.isNotEmpty)Padding(padding:const EdgeInsets.only(top:8),child:Wrap(spacing:6,runSpacing:6,
          children:[for(final c in categoryList.where((e)=>categoryIds.contains(e.id)))
            Chip(label:Text(c.path),onDeleted:()=>rebuild(()=>categoryIds.remove(c.id)))])),
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(dialogCtx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(dialogCtx,true),child:const Text('حفظ المادة'))],
    )));
    if(result!=true)return;
    try{
      await widget.store.saveDocument(originalId:source?.id,code:code.text,title:title.text,
        subtitle:subtitle.text,date:date.text,audio:audio.text,video:video.text,
        language:language,categoryIds:categoryIds);
      await load(refreshDetail:false);
      final id=source?.id??'$language:${code.text.trim()}';
      final doc=await widget.store.documentById(id);
      if(doc!=null)await openItem(doc);
      toast('تم حفظ المادة وتصنيفاتها');
    }catch(e){toast('تعذر الحفظ: $e');}
  }

  Future<void> editPart([TextPart? existing]) async {
    if(active==null){toast('اختر مادة أولًا');return;}
    final seq=TextEditingController(text:existing?.sequence??'${parts.length+1}'.padLeft(3,'0'));
    final body=TextEditingController(text:existing?.body??'');
    final result=await showDialog<String>(context:context,builder:(ctx)=>AlertDialog(
      title:Text(existing==null?'إضافة مقطع':'تحرير المقطع ${existing.sequence}'),
      content:SizedBox(width:780,height:440,child:Column(children:[
        TextField(controller:seq,decoration:const InputDecoration(labelText:'رقم المقطع')),
        const SizedBox(height:10),Expanded(child:TextField(controller:body,maxLines:null,expands:true,
          textAlignVertical:TextAlignVertical.top,decoration:const InputDecoration(labelText:'المحتوى'))),
      ])),actions:[
        if(existing!=null)TextButton(onPressed:()=>Navigator.pop(ctx,'delete'),child:const Text('حذف المقطع',style:TextStyle(color:Colors.red))),
        TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,'save'),child:const Text('حفظ')),
      ]));
    if(result==null)return;
    try{
      if(result=='delete'){
        if(!await confirm('حذف المقطع','سيُحذف المقطع من قاعدة البيانات الجديدة.'))return;
        await widget.store.deleteSegment(existing!.id);
      }else{
        await widget.store.saveSegment(active!.id,id:existing?.id,sequence:seq.text,body:body.text);
      }
      final item=await widget.store.documentById(active!.id);
      if(item!=null)await openItem(item);
      toast('تم تحديث المقاطع');
    }catch(e){toast('تعذر تحديث المقطع: $e');}
  }

  Future<void> bulkAssign() async {
    if(selectedIds.isEmpty)return;
    int? chosen;
    var replace=false;
    final result=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,rebuild)=>AlertDialog(
      title:Text('تصنيف ${selectedIds.length} مادة دفعة واحدة'),content:SizedBox(width:500,
        child:Column(mainAxisSize:MainAxisSize.min,children:[
          DropdownButtonFormField<int>(value:chosen,isExpanded:true,
            decoration:const InputDecoration(labelText:'اختر التصنيف المطلوب'),
            items:[for(final c in categoryList)DropdownMenuItem(value:c.id,child:Text(c.path))],
            onChanged:(v)=>rebuild(()=>chosen=v)),
          CheckboxListTile(value:replace,title:const Text('استبدال تصنيفات البعد نفسه'),
            subtitle:const Text('عند إلغاء الاختيار، يُضاف التصنيف دون إزالة التصنيفات الأخرى'),
            onChanged:(v)=>rebuild(()=>replace=v??false)),
        ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
          FilledButton(onPressed:chosen==null?null:()=>Navigator.pop(ctx,true),child:const Text('تطبيق على المواد'))])));
    if(result!=true||chosen==null)return;
    try{
      final n=await widget.store.bulkCategories(selectedIds,chosen!,replaceDimension:replace);
      setState(()=>selectedIds.clear());await load();toast('تم ربط $n مادة بالتصنيف');
    }catch(e){toast('فشل الربط الجماعي: $e');}
  }

  Widget _categoryPage()=>Column(children:[
    _pageHeading('تهيئات التصنيفات','أسماء عربية وفروع متداخلة، مستقلة عن الرموز القديمة',
      FilledButton.icon(onPressed:()=>editCategory(),icon:const Icon(Icons.add),label:const Text('إضافة تصنيف'))),
    Expanded(child:ListView(padding:const EdgeInsets.all(20),children:[
      for(final d in ['type','occasion','year'])Card(child:Padding(padding:const EdgeInsets.all(15),child:Column(
        crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(switch(d){'type'=>'أولًا: النوع والسلاسل','occasion'=>'ثانيًا: المناسبات',_=>'ثالثًا: العام الهجري'},
            style:const TextStyle(fontSize:17,fontWeight:FontWeight.bold)),const SizedBox(height:8),
          for(final c in forDimension(d))ListTile(dense:true,leading:Icon(c.parentId==null?Icons.folder_outlined:Icons.subdirectory_arrow_left),
            title:Text(c.path),subtitle:Text('${c.count} مادة مرتبطة مباشرة'),
            trailing:Wrap(spacing:4,children:[IconButton(tooltip:'تعديل الاسم',onPressed:()=>editCategory(c),icon:const Icon(Icons.edit_outlined)),
              IconButton(tooltip:'حذف غير المستخدم',onPressed:()async{
                if(!await confirm('حذف التصنيف','لا يمكن حذف التصنيفات المستخدمة أو التي لها فروع.'))return;
                try{await widget.store.deleteCategory(c.id);await load();toast('تم الحذف');}catch(e){toast('$e');}
              },icon:const Icon(Icons.delete_outline))])),
        ]))),const SizedBox(height:14),
      Card(child:ExpansionTile(title:const Text('ترحيل الرموز والوسوم القديمة إلى أسماء تصنيفات'),
        subtitle:Text('${legacyGroups.length} مجموعة من البيانات السابقة — تستخدم الرموز هنا للترحيل فقط'),
        children:[for(final g in legacyGroups.take(250))ListTile(dense:true,
          title:Text(g['legacy'].toString()),
          subtitle:Text('${g['n']} مادة  ·  ${g['origin']=='user_tag'?'وسم محفوظ':g['origin']=='compiled_tag'?'وسم داخلي':'رمز تصنيف قديم'}'),
          trailing:TextButton.icon(onPressed:()=>mapLegacy(g),icon:const Icon(Icons.route),label:const Text('ربط بالاسم')),
        )])),
    ])),
  ]);

  Future<void> mapLegacy(Map<String,Object?> g) async {
    int? category;
    final yes=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,refresh)=>AlertDialog(
      title:const Text('ربط مجموعة قديمة بتصنيف ظاهر'),
      content:SizedBox(width:550,child:Column(mainAxisSize:MainAxisSize.min,children:[
        Text('المجموعة: ${g['legacy']} (${g['n']} مادة)'),const SizedBox(height:12),
        DropdownButtonFormField<int>(value:category,isExpanded:true,
          decoration:const InputDecoration(labelText:'اسم التصنيف الصحيح'),
          items:[for(final c in categoryList)DropdownMenuItem(value:c.id,child:Text(c.path))],
          onChanged:(next)=>refresh(()=>category=next)),
        const SizedBox(height:8),const Text('سيضاف هذا التصنيف إلى جميع المواد التابعة للمجموعة. لن تُحذف التصنيفات الأخرى.'),
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:category==null?null:()=>Navigator.pop(ctx,true),child:const Text('ربط الكل'))])));
    if(yes!=true||category==null)return;
    try{
      final n=await widget.store.mapLegacyCategory(g['legacy'].toString(),g['origin'].toString(),category!);
      await load();toast('تم ربط $n مادة باسم التصنيف المختار');
    }catch(e){toast('تعذر الترحيل: $e');}
  }

  Future<void> editCategory([Category? c]) async {
    final name=TextEditingController(text:c?.name??'');
    String dimension=c?.dimension??'type';
    int? parent=c?.parentId;
    final result=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,rebuild)=>AlertDialog(
      title:Text(c==null?'إضافة تصنيف':'تعديل تصنيف'),content:SizedBox(width:500,child:Column(mainAxisSize:MainAxisSize.min,children:[
        DropdownButtonFormField<String>(value:dimension,
          decoration:const InputDecoration(labelText:'البعد'),
          items:const [DropdownMenuItem(value:'type',child:Text('النوع / السلسلة')),
            DropdownMenuItem(value:'occasion',child:Text('المناسبة')),
            DropdownMenuItem(value:'year',child:Text('العام الهجري'))],
          onChanged:c==null?(v)=>rebuild((){dimension=v??'type';parent=null;}):null),
        const SizedBox(height:12),TextField(controller:name,decoration:const InputDecoration(labelText:'الاسم المعروض *')),
        const SizedBox(height:12),DropdownButtonFormField<int?>(value:parent,
          isExpanded:true,decoration:const InputDecoration(labelText:'ضمن تصنيف أب (اختياري)'),
          items:[const DropdownMenuItem<int?>(value:null,child:Text('تصنيف رئيسي')),
            for(final other in forDimension(dimension).where((e)=>e.id!=c?.id))
              DropdownMenuItem<int?>(value:other.id,child:Text(other.path))],
          onChanged:c==null?(v)=>rebuild(()=>parent=v):null),
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ'))])));
    if(result!=true)return;
    try{if(c==null){await widget.store.addCategory(dimension,name.text,parent:parent);}
      else{await widget.store.renameCategory(c.id,name.text);}
      await load();toast('تم حفظ إعداد التصنيف');
    }catch(e){toast('فشل حفظ التصنيف: $e');}
  }

  Widget _transfersPage()=>ListView(padding:const EdgeInsets.all(20),children:[
    _pageHeading('استيراد وتصدير','تصدير المواد المطابقة للفلاتر أو المواد المحددة، مع التصنيفات والعناوين والمقاطع'),
    Card(child:Padding(padding:const EdgeInsets.all(18),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      const Text('تصدير مكتبتك',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold)),const SizedBox(height:8),
      Text('التحديد الحالي: ${selectedIds.length} مادة. عند عدم التحديد، يشمل التصدير جميع المواد المطابقة للفلاتر.'),
      const SizedBox(height:14),Wrap(spacing:9,runSpacing:9,children:[
        FilledButton.icon(onPressed:()=>exportData('Excel'),icon:const Icon(Icons.grid_on),label:const Text('تصدير Excel')),
        OutlinedButton.icon(onPressed:()=>exportData('JSON'),icon:const Icon(Icons.data_object),label:const Text('تصدير JSON')),
        OutlinedButton.icon(onPressed:()=>exportData('CSV'),icon:const Icon(Icons.table_rows),label:const Text('تصدير CSV')),
      ]),
    ]))),const SizedBox(height:14),
    Card(child:Padding(padding:const EdgeInsets.all(18),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      const Text('استيراد البيانات والتصنيفات',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold)),const SizedBox(height:8),
      const Text('اختر Excel أو CSV أو JSON. يقبل تعدد التصنيفات في كل حقل مفصولًا بعلامة |، ويسجلها كعلاقات فعلية.'),
      const SizedBox(height:12),Wrap(spacing:9,runSpacing:9,children:[
        FilledButton.tonalIcon(onPressed:importData,icon:const Icon(Icons.upload_file),label:const Text('استيراد ملف بيانات')),
        OutlinedButton.icon(onPressed:importOriginal,icon:const Icon(Icons.folder_zip_outlined),label:const Text('استيراد ملفات التحديث الأصلية TXT')),
      ]),
    ]))),const SizedBox(height:14),
    Card(child:Padding(padding:const EdgeInsets.all(18),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      const Text('النسخة الاحتياطية',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold)),const SizedBox(height:8),
      const Text('تنشئ نسخة متسقة من قاعدة SQLite في مجلد مستقل دون حذف البيانات الحالية.'),
      const SizedBox(height:10),Align(alignment:Alignment.centerRight,child:OutlinedButton.icon(onPressed:()async{
        try{final file=await widget.store.backup();toast('تم حفظ النسخة: $file');}catch(e){toast('$e');}
      },icon:const Icon(Icons.backup_outlined),label:const Text('إنشاء نسخة احتياطية'))),
    ]))),
  ]);

  Future<void> exportData(String format) async {
    try{
      var items=await TransferService(widget.store).allFiltered(search:find.text,type:typeFilter,
        occasion:occasionFilter,year:yearFilter);
      if(selectedIds.isNotEmpty)items=items.where((e)=>selectedIds.contains(e.id)).toList();
      final file=await TransferService(widget.store).export(format:format,items:items);
      if(file!=null)toast('تم تصدير ${items.length} مادة إلى $file');
    }catch(e){toast('فشل التصدير: $e');}
  }
  Future<void> importData() async {
    try{
      final list=await TransferService(widget.store).readImportFile();
      if(list.isEmpty){toast('لم يتم اختيار ملف أو لا يحتوي على مواد صالحة');return;}
      if(!await confirm('تأكيد الاستيراد','سيتم دمج ${list.length} مادة وتصنيفاتها، مع الاحتفاظ بتعديلات المواد الموجودة وإنشاء نسخة احتياطية أولًا.'))return;
      await widget.store.backup();
      final n=await widget.store.importEntries(list,source:'file_import');
      await load();toast('تم استيراد $n مادة');
    }catch(e){toast('تعذر الاستيراد: $e');}
  }
  Future<void> importOriginal() async {
    try{
      final chosen=await openFiles(acceptedTypeGroups:[const XTypeGroup(label:'النصوص الأصلية',extensions:['txt'])]);
      if(chosen.isEmpty)return;
      final files=<String,Uint8List>{};
      for(final selected in chosen){
        final file=p.basename(selected.path);
        if(UpdateService.names.contains(file))files[file]=await selected.readAsBytes();
      }
      if(!files.containsKey('new_ar_words.txt')){toast('حدد ملف new_ar_words.txt مع بقية الملفات');return;}
      if(!await confirm('استيراد ملفات النسخة القديمة','سيُستورد محتوى ${files.length} ملفات إلى قاعدة النسخة الجديدة، دون تعديل مجلد Documents.'))return;
      await widget.store.backup();
      final n=await TransferService(widget.store).importOriginalFiles(files);
      await load();toast('تم دمج $n مادة من الملفات الأصلية');
    }catch(e){toast('تعذر استيراد الملفات الأصلية: $e');}
  }

  Widget _updatesPage()=>ListView(padding:const EdgeInsets.all(20),children:[
    _pageHeading('تحديثات المحتوى عبر الإنترنت','تنزيل ودمج مباشر في قاعدة التطبيق الداخلية — دون ملفات تحديث منفصلة'),
    Card(child:Padding(padding:const EdgeInsets.all(18),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      const Text('خادم التطبيق الأصلي',style:TextStyle(fontWeight:FontWeight.bold,fontSize:22)),
      TextButton.icon(onPressed:downloading?null:()=>editUpdateSource(context,widget.store),
        icon:const Icon(Icons.link),label:const Text('رابط مصدر التحديث')),
      const SizedBox(height:12),
      const Text('بعد موافقتك تُفحص البيانات في الذاكرة، وتُنشأ نسخة احتياطية، ثم تُدمج المواد والعناوين والتصنيفات والروابط في معاملة واحدة. فشل التنزيل أو الفحص لا يغيّر المكتبة.'),
      const SizedBox(height:12),FilledButton.icon(onPressed:downloading?null:downloadUpdates,
        icon:const Icon(Icons.system_update_alt),label:const Text('تحديث القاعدة الداخلية الآن')),
      if(downloading)const Padding(padding:EdgeInsets.only(top:12),child:LinearProgressIndicator()),
    ]))),
    if(downloadReports.isNotEmpty)TextButton.icon(onPressed:()async{
      await Clipboard.setData(ClipboardData(text:downloadReports.map((r)=>'${r.filename}: ${r.status}\n${r.message}').join('\n\n')));
      toast('تم نسخ تقرير التحديث');
    },icon:const Icon(Icons.copy),label:const Text('نسخ تقرير التشخيص')),
    for(final report in downloadReports)Material(color:originalCard,child:ListTile(title:Text(report.filename),
      subtitle:Text(report.message),trailing:Text(report.status))),
  ]);
  Future<void> downloadUpdates() async {
    if(!await confirm('تحديث قاعدة البيانات','سيتم تنزيل المحتوى وفحصه ودمجه مباشرة في قاعدة التطبيق بعد نسخة احتياطية، مع حماية تعديلاتك والمحفوظات. هل تتابع؟'))return;
    if(!mounted)return;
    setState((){downloading=true;downloadReports=[];});
    try {
      final result=await UpdateService(widget.store).updateDatabase(onResult:(status){
        if(mounted)setState(()=>downloadReports.add(status));
      });
      await load();toast(result.summary);
    }catch(e){toast('لم يتم دمج التحديث: $e');}
    finally{if(mounted)setState(()=>downloading=false);}
  }

  Widget _aboutPage()=>ListView(padding:const EdgeInsets.all(20),children:[
    _pageHeading('عن البينات','إعادة بناء تطبيق Windows باستخدام Flutter، وليست واجهة ويب محلية'),
    Card(child:Padding(padding:const EdgeInsets.all(18),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      const Text('البيّنات — Flutter Desktop V8',style:TextStyle(fontSize:19,fontWeight:FontWeight.bold)),
      const SizedBox(height:10),const Text('قاعدة البيانات محفوظة في مجلد خاص بهذه النسخة، ولن تعدّل بيانات التطبيق القديم أو ملف app.so.'),
      const SizedBox(height:10),SelectableText(widget.store.databasePath),
      const SizedBox(height:10),const Text('البيانات المستعادة: نسخة مُعاد بناؤها من الموارد والملفات المحفوظة. لا يمكن استعادة الشيفرة الأصلية من ملف app.so بصورة مطابقة حرفيًا.'),
      const SizedBox(height:12),Wrap(spacing:8,children:[
        OutlinedButton.icon(onPressed:()async{
          await Clipboard.setData(ClipboardData(text:widget.store.databasePath));toast('تم نسخ مسار القاعدة');
        },icon:const Icon(Icons.copy),label:const Text('نسخ مسار قاعدة البيانات')),
        OutlinedButton.icon(onPressed:()async{
          final path=widget.store.folder.path;
          if(Platform.isWindows){await Process.start('explorer.exe',[path],runInShell:true);}else{toast(path);}
        },icon:const Icon(Icons.folder_open),label:const Text('فتح مجلد البيانات')),
      ]),
    ]))),
  ]);
}

class SwitchPage extends StatelessWidget {
  const SwitchPage({super.key,required this.page,required this.library,required this.categories,
    required this.transfers,required this.updates,required this.about});
  final int page;final Widget library,categories,transfers,updates,about;
  @override Widget build(BuildContext context)=>switch(page){
    1=>categories,2=>transfers,3=>updates,4=>about,_=>library,
  };
}
