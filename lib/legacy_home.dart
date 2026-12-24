import 'ai_citation_view.dart';
import 'dart:convert';
import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'database.dart';
import 'model.dart';
import 'reader_store.dart';
import 'original_reader.dart';
import 'original_theme.dart';
import 'content_filters.dart';
import 'updates.dart';
import 'update_source_dialog.dart';
import 'transfers.dart';
import 'original_data.dart';
import 'local_ai_page.dart';

class LegacyHome extends StatefulWidget {
  const LegacyHome({super.key,required this.store,required this.workbenchBuilder});
  final LibraryDatabase store;
  final Widget Function(BuildContext,int,String?) workbenchBuilder;
  @override State<LegacyHome> createState()=>_LegacyHomeState();
}
class _LegacyHomeState extends State<LegacyHome> {
  late final ReaderStore reader=ReaderStore(widget.store);
  final search=TextEditingController();
  String page='home',language='arabic',mode='all',scope='all';
  int? typeFilter,yearFilter,occasionFilter;
  List<Category> categoryList=[];
  bool updating=false;
  List<DownloadStatus> updateReports=[];
  String updateSummary='';
  Map<String,String> prefs={};
  Map<String,dynamic> labels={};
  List<LibraryItem> documents=[];
  List<Map<String,Object?>> rows=[];
  bool busy=true;
  int generation=0;
  bool get night=>prefs['night']=='true';
  String get font=>prefs['font']??'Greta Arabic';
  double get fontSize=>double.tryParse(prefs['fontSize']??'24')??24;
  Color get canvas=>night?const Color(0xFF101C26):originalBlue;
  Color get paper=>night?const Color(0xFF17353A):originalCard;
  Color get writing=>night?Colors.white:Colors.black;
  List<String> localized(String name)=>(labels[name]?.toString()??'').split(',').map((s)=>s.trim()).where((s)=>s.isNotEmpty).toList();
  @override void initState(){super.initState();initialize();}
  @override void dispose(){search.dispose();super.dispose();}
  Future<void> initialize() async {
    try{
      await reader.initialize();
      prefs=await reader.preferences();
      labels=jsonDecode(await rootBundle.loadString('assets/legacy/localization.json')) as Map<String,dynamic>;
      await refreshLibrary();
      if(mounted)setState(()=>busy=false);
    }catch(e){if(mounted){setState(()=>busy=false);notice('تعذر تحميل المكتبة: $e');}}
  }
  void notice(String text){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(text)));}
  Future<void> setting(String key,String value) async {await reader.setPreference(key,value);if(mounted)setState(()=>prefs[key]=value);}
  Future<void> navigate(String next) async {
    if(next=='ai'){await openAi();return;}
    final request=++generation;
    setState((){page=next;rows=[];busy=true;});
    try{
      final data=switch(next){'bookmarks'=>await reader.bookmarks(),'history'=>await reader.history(),'concepts'=>await reader.concepts(),_=> <Map<String,Object?>>[]};
      if(mounted&&request==generation)setState((){rows=data;busy=false;});
    }catch(e){if(mounted&&request==generation){setState(()=>busy=false);notice('$e');}}
  }
  Future<void> openAi() async {
    final next=await Navigator.of(context).push<int>(MaterialPageRoute<int>(builder:(ctx)=>LocalAiPage(library:widget.store,
      onNavigate:(index)=>Navigator.of(ctx).pop(index),onOpenSource:(source)=>openLibraryCitation(context,widget.store.db,source))));
    if(mounted&&next!=null&&next!=2)await navigate(BasairNavigation.pages[next]);
  }
  Future<void> openDocument(String id,{String sequence=''}) async {
    final doc=await widget.store.documentById(id);
    if(doc==null){notice('المادة غير موجودة');return;}
    if(!mounted)return;
    await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>OriginalReader(
      library:widget.store,reader:reader,item:doc,preferences:prefs,initialSequence:sequence,searchTerm:page=='search'?search.text:'',searchMode:mode,
    )));
    if(mounted){setState((){});if(page=='bookmarks'||page=='history')await navigate(page);}
  }
  Future<void> runSearch() async {
    if(search.text.trim().isEmpty)return;
    final request=++generation;
    setState((){page='search';busy=true;rows=[];});
    try{
      final found=await reader.search(search.text,mode:mode,scope:scope,language:language,documentIds:visibleDocuments.map((d)=>d.id).toSet());
      if(mounted&&request==generation)setState((){rows=found;busy=false;});
    }catch(e){if(mounted){setState(()=>busy=false);notice('تعذر البحث: $e');}}
  }
  Future<void> saveBookmark(String id,{String sequence=''}) async {
    final collection=TextEditingController(text:'علامات عامة');
    final note=TextEditingController();
    final existing=(await reader.bookmarks()).map((b)=>b['collection'].toString()).toSet();
    if(!mounted){collection.dispose();note.dispose();return;}
    final okay=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('اختر من القائمة.. أو أنشئ قائمة محفوظات جديدة'),
      content:SizedBox(width:460,child:Column(mainAxisSize:MainAxisSize.min,children:[
        Wrap(spacing:6,children:[for(final name in existing)ActionChip(label:Text(name),onPressed:()=>collection.text=name)]),
        TextField(controller:collection,decoration:const InputDecoration(labelText:'قائمة المحفوظات')),
        TextField(controller:note,decoration:const InputDecoration(labelText:'ملاحظة اختيارية'),maxLines:2),
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ'))]));
    if(okay==true){await reader.bookmark(id,sequence:sequence,collection:collection.text,note:note.text);notice('تم الحفظ');}
    collection.dispose();note.dispose();
  }
  Widget header(){
    final title=switch(page){'content'=>'المكتبة','concepts'=>'المفاهيم القرآنية','bookmarks'=>'محفوظاتي','history'=>'سجل القراءة','month'=>'مواد هذا الشهر','search'=>'نتائج البحث',_=>'مساحتك للمعرفة'};
    return Container(color:originalNavy,padding:const EdgeInsets.fromLTRB(12,6,12,8),child:Column(children:[
      Row(children:[const BasairBrand(compact:true),const SizedBox(width:12),Expanded(child:Text(title,maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:basairMuted,fontSize:15))),
        IconButton(tooltip:page=='home'?'الإعدادات':'الرئيسية',onPressed:()=>navigate(page=='home'?'settings':'home'),icon:Icon(page=='home'?Icons.tune:Icons.home_outlined,color:originalGold)),
        IconButton(tooltip:'البث المباشر',onPressed:()=>navigate('live'),icon:const Icon(Icons.live_tv_outlined,color:basairMuted))]),
      const SizedBox(height:6),TextField(key:const Key('original-search'),controller:search,onSubmitted:(_)=>runSearch(),style:const TextStyle(fontSize:17,color:originalNavy),
        decoration:InputDecoration(hintText:'ابحث في مكتبتك… عنوان، عبارة، أو موضوع',prefixIcon:const Icon(Icons.search,color:basairAccent),
          suffixIcon:IconButton(tooltip:'بحث',onPressed:runSearch,icon:const Icon(Icons.arrow_back_rounded,color:basairAccent)))),
    ]));
  }
  Widget home(){
    Widget shortcut(String title,String subtitle,IconData icon,String dest)=>Material(color:const Color(0xFF1B3E42),borderRadius:BorderRadius.circular(10),child:InkWell(
      key:ValueKey('home-shortcut-$dest'),borderRadius:BorderRadius.circular(10),onTap:()=>navigate(dest),child:Padding(padding:const EdgeInsets.symmetric(horizontal:12,vertical:9),child:Row(children:[
        Icon(icon,color:originalGold,size:23),const SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,mainAxisSize:MainAxisSize.min,children:[Text(title,style:const TextStyle(color:Colors.white,fontSize:17,fontWeight:FontWeight.w600)),Text(subtitle,style:const TextStyle(color:basairMuted,fontSize:12),maxLines:1,overflow:TextOverflow.ellipsis)])),
        const Icon(Icons.chevron_left,color:basairMuted,size:18),
      ]))));
    return LayoutBuilder(builder:(context,box){
      final columns=box.maxWidth>=640&&MediaQuery.textScalerOf(context).scale(14)<=18?2:1;
      return ListView(key:const Key('basair-home-content'),padding:const EdgeInsets.all(12),children:[
        Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:const Color(0xFF17433E),borderRadius:BorderRadius.circular(12),border:Border.all(color:originalGold.withValues(alpha:.2))),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          const Text('بصائر • اقرأ لتفهم، وابحث لتتبصّر',style:TextStyle(fontSize:23,fontWeight:FontWeight.w700,color:Colors.white)),
          const Text(basairDescription,style:TextStyle(color:Color(0xFFC5DDD5),fontSize:14,height:1.5)),
          const SizedBox(height:8),Wrap(spacing:8,runSpacing:4,children:[FilledButton.icon(onPressed:()=>navigate('content'),icon:const Icon(Icons.menu_book_outlined,size:18),label:const Text('استكشف المكتبة')),TextButton.icon(onPressed:openAi,icon:const Icon(Icons.auto_awesome,color:originalGold,size:18),label:const Text('ابدأ محادثة',style:TextStyle(color:originalGold)))]),
        ])),
        const SizedBox(height:6),Wrap(spacing:8,runSpacing:2,children:[
          Chip(avatar:const Icon(Icons.library_books_outlined,size:16),label:Text('${documents.length} مادة')),
          Chip(avatar:const Icon(Icons.notes_rounded,size:16),label:Text('${documents.fold<int>(0,(n,d)=>n+d.segmentCount)} مقطع')),
          const Chip(avatar:Icon(Icons.shield_outlined,size:16),label:Text('ذكاء محلي • خصوصية المحتوى')),
        ]),const SizedBox(height:6),
        const Text('وصول سريع',style:TextStyle(color:Colors.white,fontSize:17,fontWeight:FontWeight.w600)),const SizedBox(height:6),
        Wrap(spacing:8,runSpacing:8,children:[
          for(final item in [
            ('المُحْتَوَى','المواد والنصوص والتصنيفات',Icons.menu_book_outlined,'content'),
            ('آخر قِرَاءَة','متابعة من موضعك السابق',Icons.history_rounded,'history'),
            ('المَحْفُوظَات','العلامات والاقتباسات',Icons.bookmarks_outlined,'bookmarks'),
            ('مَفَاهِيْم قُرْآنِيّة','المعاني والموضوعات',Icons.hub_outlined,'concepts'),
          ])SizedBox(width:(box.maxWidth-24-(columns-1)*8)/columns,child:shortcut(item.$1,item.$2,item.$3,item.$4)),
        ]),
        const SizedBox(height:8),shortcut('الذكاء الاصطناعي المحلي','محادثات وتحليل ومقارنة وبحوث متعددة الفصول',Icons.auto_awesome_outlined,'ai'),
        Wrap(spacing:8,runSpacing:2,children:[TextButton.icon(onPressed:()=>navigate('month'),icon:const Icon(Icons.calendar_month,color:originalGold,size:18),label:const Text('هَذا الشّهْر',style:TextStyle(color:originalGold))),TextButton.icon(onPressed:()=>openWorkbench(),icon:const Icon(Icons.edit_note,color:originalGold,size:18),label:const Text('إدارة المكتبة',style:TextStyle(color:originalGold))),TextButton.icon(onPressed:()=>navigate('about'),icon:const Icon(Icons.info_outline,color:originalGold,size:18),label:const Text('عن بصائر',style:TextStyle(color:originalGold)))]),
      ]);
    });
  }
  List<LibraryItem> get visibleDocuments=>documents.where((d){
    if(d.language!=language)return false;
    if(!matchesCategory(d,typeFilter,categoryList)||!matchesCategory(d,yearFilter,categoryList)||!matchesCategory(d,occasionFilter,categoryList))return false;
    if(page=='month'){
      final current=DateTime.now().month;
      final months=['يناير','فبراير','مارس','أبريل','مايو','يونيو','يوليو','أغسطس','سبتمبر','أكتوبر','نوفمبر','ديسمبر'];
      final date=normalizeArabic(d.date);
      if(!date.contains(normalizeArabic(months[current-1]))&&!RegExp('(?:-|/)$current(?:-|/)').hasMatch(date))return false;
    }
    return true;
  }).toList();
  Widget divider()=>const SizedBox(height:4);
  Widget recordTile(String title,String subtitle,VoidCallback onTap,{String code='',Widget? action})=>Container(
    margin:const EdgeInsets.symmetric(horizontal:10),
    child:Material(color:paper,borderRadius:BorderRadius.circular(10),child:ListTile(dense:true,contentPadding:const EdgeInsets.symmetric(horizontal:12),onTap:onTap,
      leading:code.isEmpty?null:Text(code,style:const TextStyle(color:Colors.grey,fontSize:18)),
      title:Text.rich(highlightedArabic(title,page=='search'?search.text:'',mode:mode),style:TextStyle(color:writing,fontSize:18)),
      subtitle:subtitle.isEmpty?null:Text.rich(highlightedArabic(subtitle,page=='search'?search.text:'',mode:mode),style:TextStyle(color:writing.withValues(alpha:.75),fontSize:16)),trailing:action)));
  Widget documentList(){
    final list=visibleDocuments;
    return Column(children:[
      Padding(padding:const EdgeInsets.symmetric(horizontal:10),child:filters()),
      Padding(padding:const EdgeInsets.symmetric(horizontal:10),child:Row(children:[
        Text('${list.length} مادة',key:const Key('content-result-count'),style:const TextStyle(color:originalGold,fontSize:18)),
        const Spacer(),TextButton.icon(onPressed:()=>openWorkbench(),icon:const Icon(Icons.edit_note,color:originalGold),
          label:const Text('المحرر',style:TextStyle(color:originalGold))),
        PopupMenuButton<int>(tooltip:'إدارة المكتبة',icon:const Icon(Icons.more_vert,color:originalGold),
          onSelected:(p)=>p==3?navigate('updates'):openWorkbench(toolPage:p),itemBuilder:(_)=>const [
            PopupMenuItem(value:0,child:Text('إضافة وتحرير المواد والمقاطع')),
            PopupMenuItem(value:1,child:Text('تهيئات التصنيفات')),
            PopupMenuItem(value:2,child:Text('استيراد وتصدير ونسخ احتياطي')),
            PopupMenuItem(value:3,child:Text('تحديث القاعدة الداخلية'))]),
      ])),
      if(page=='month')const Padding(padding:EdgeInsets.all(4),child:Text('مواد توافق الشهر الميلادي الحالي في تاريخها المسجل',style:TextStyle(color:originalGold))),
      Expanded(child:list.isEmpty?const Center(child:Text('لا توجد مواد مطابقة',style:TextStyle(color:originalCard))):ListView.separated(
        itemCount:list.length,separatorBuilder:(_,_)=>divider(),itemBuilder:(_,i){final d=list[i];return recordTile(d.title,[d.subtitle,d.date].where((v)=>v.isNotEmpty).toSet().join('\n'),()=>openDocument(d.id),code:d.code,
          action:PopupMenuButton<String>(icon:const Icon(Icons.more_vert,color:basairAccent),onSelected:(v) async {
            if(v=='edit')await openWorkbench(documentId:d.id);
            if(v=='save')await saveBookmark(d.id);
            if(v=='copy'){await Clipboard.setData(ClipboardData(text:await fullText(d)));notice('تم نسخ الكلمة كاملة');}
            if(v=='audio')await openLink(d.audio);if(v=='video')await openLink(d.video);
          },itemBuilder:(_)=>[const PopupMenuItem(value:'edit',child:Text('تحرير المادة والمقاطع')),const PopupMenuItem(value:'save',child:Text('حفظ المادة')),const PopupMenuItem(value:'copy',child:Text('نسخ الكلمة كاملة')),
            if(d.audio.isNotEmpty)const PopupMenuItem(value:'audio',child:Text('الصوت')),if(d.video.isNotEmpty)const PopupMenuItem(value:'video',child:Text('الفيديو'))]));})),
    ]);
  }
  Future<String> fullText(LibraryItem d) async => '${d.title}\n${d.date}\n\n${(await widget.store.segments(d.id)).map((p)=>cleanOriginalText(p.body)).join('\n\n')}';
  Future<void> openLink(String url) async {
    final uri=Uri.tryParse(url);
    if(uri==null||!['http','https'].contains(uri.scheme)){notice('الرابط غير متوفر');return;}
    try{if(!await launchUrl(uri,mode:LaunchMode.externalApplication))notice('تعذر فتح الرابط');}catch(e){notice('تعذر فتح الرابط: $e');}
  }
  String collectionFilter='';
  Widget records(){
    final collections=rows.map((r)=>r['collection']?.toString()??'').where((s)=>s.isNotEmpty).toSet();
    final ids=visibleDocuments.map((d)=>d.id).toSet();
    final shown=rows.where((r){
      if(page=='search'&&!ids.contains(r['document_id']))return false;
      return page!='bookmarks'||collectionFilter.isEmpty||r['collection']==collectionFilter;
    }).toList();
    return Column(children:[
      if(page=='search')Padding(padding:const EdgeInsets.symmetric(horizontal:10),child:filters()),
      if(page=='search')Wrap(spacing:12,children:[
        DropdownButton<String>(value:mode,dropdownColor:paper,style:TextStyle(color:writing,fontFamily:font,fontSize:18),
          items:const [DropdownMenuItem(value:'all',child:Text('جميع الكلمات')),DropdownMenuItem(value:'phrase',child:Text('نص العبارة')),DropdownMenuItem(value:'any',child:Text('إحدى هذه الكلمات'))],
          onChanged:(v){setState(()=>mode=v!);runSearch();}),
        DropdownButton<String>(value:scope,dropdownColor:paper,style:TextStyle(color:writing,fontFamily:font,fontSize:18),
          items:const [DropdownMenuItem(value:'all',child:Text('العناوين والمحتوى')),DropdownMenuItem(value:'title',child:Text('عنوان رئيسي')),DropdownMenuItem(value:'subtitle',child:Text('عنوان فرعي')),DropdownMenuItem(value:'body',child:Text('محتوى'))],
          onChanged:(v){setState(()=>scope=v!);runSearch();}),
        Text('عرض ${shown.length} نتيجة بحد أقصى 300',style:const TextStyle(color:originalGold)),
      ]),
      if(collections.isNotEmpty)Wrap(spacing:8,children:[for(final name in ['',...collections])ChoiceChip(label:Text(name.isEmpty?'الكل':name),
        selected:collectionFilter==name,onSelected:(_)=>setState(()=>collectionFilter=name))]),
      Expanded(child:shown.isEmpty?const Center(child:Text('لا توجد عناصر لعرضها',style:TextStyle(color:originalGold,fontSize:24))):ListView.separated(
        padding:const EdgeInsets.symmetric(vertical:12),itemCount:shown.length,separatorBuilder:(_,_)=>divider(),itemBuilder:(_,i){
          final r=shown[i];final id=r['document_id']?.toString()??r['id'].toString();
          final subtitle=[if(r['collection']!=null)r['collection'],if(r['note']!=null)r['note'],if(r['document_title']!=null&&r['document_title']!=r['title'])r['document_title'],
            if(r['body']!=null)searchExcerpt(cleanOriginalText(r['body'].toString()),page=='search'?search.text:'',mode:mode)].where((s)=>s!=null&&s.toString().isNotEmpty).join(' · ');
          return recordTile((r['title']??r['document_title']??'').toString(),subtitle,()=>openDocument(id,sequence:r['sequence']?.toString()??''),
            action:page=='bookmarks'?IconButton(tooltip:'حذف العلامة',icon:const Icon(Icons.delete_outline),onPressed:()async{
              final yes=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('سيتم حذف هذه العلامة'),actions:[
                TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),TextButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('موافق'))]));
              if(yes==true){await reader.removeBookmark(r['id'] as int);await navigate('bookmarks');}
            }):IconButton(tooltip:'حفظ',icon:const Icon(Icons.bookmark_add_outlined),onPressed:()=>saveBookmark(id,sequence:r['sequence']?.toString()??'')));
        })),
    ]);
  }
  Widget settings(){
    Widget row(String title,IconData icon,VoidCallback tap,{Widget? trailing})=>Material(color:paper,child:ListTile(dense:true,minTileHeight:40,leading:Icon(icon,color:night?originalGold:basairAccent,size:19),title:Text(title,style:TextStyle(color:writing,fontSize:16)),trailing:trailing??const Icon(Icons.chevron_left,size:16),onTap:tap));
    Widget group(String title,List<Widget> items)=>Card(margin:EdgeInsets.zero,child:Padding(padding:const EdgeInsets.symmetric(vertical:6),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[Padding(padding:const EdgeInsets.symmetric(horizontal:12,vertical:4),child:Text(title,style:TextStyle(color:night?originalGold:basairAccent,fontSize:15,fontWeight:FontWeight.bold))),...items])));
    return LayoutBuilder(builder:(context,box){
      final width=box.maxWidth>=760?(box.maxWidth-32)/2:box.maxWidth-24;
      return ListView(padding:const EdgeInsets.all(12),children:[Wrap(spacing:8,runSpacing:8,children:[
        SizedBox(width:width,child:group('القراءة والمظهر',[
          row('الوضع الليلي',Icons.brightness_4,()=>setting('night',(!night).toString()),trailing:Switch(value:night,onChanged:(v)=>setting('night',v.toString()),activeThumbColor:originalGold)),
          row('عرض التعليمات',Icons.help_outline,()=>setting('help',(prefs['help']=='false').toString()),trailing:Switch(value:prefs['help']!='false',onChanged:(v)=>setting('help',v.toString()),activeThumbColor:originalGold)),
          row('اختر نوع الخط',Icons.text_fields,()async{
            final selected=await showDialog<String>(context:context,builder:(ctx)=>SimpleDialog(title:const Text('اختر نوع الخط'),children:[for(final name in localized('optionlistFont'))
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,name),child:Text('الْحَمْدُ لِلَّهِ رَبِّ الْعَالَمِينَ',style:TextStyle(fontFamily:name,fontSize:26)))]));
            if(selected!=null)await setting('font',selected);
          }),
          Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:Column(children:[Text('معاينة حجم خط القراءة',style:TextStyle(fontFamily:font,fontSize:fontSize,color:writing)),Slider(value:fontSize.clamp(16,40),min:16,max:40,divisions:24,activeColor:basairAccent,onChanged:(v)=>setState(()=>prefs['fontSize']=v.toString()),onChangeEnd:(v)=>setting('fontSize',v.toString()))])),
          row('عربي / English',Icons.language,()=>setState(()=>language=language=='arabic'?'english':'arabic')),
        ])),
        SizedBox(width:width,child:group('المكتبة والبيانات',[
          row('المكتبة والمحرر — الميزات الإضافية',Icons.edit_note,()=>openWorkbench()),
          row('تهيئات التصنيفات',Icons.category,()=>openWorkbench(toolPage:1)),
          row('استيراد وتصدير · النسخ الاحتياطي',Icons.import_export,()=>openWorkbench(toolPage:2)),
          row('تحديث المحتوى',Icons.update,()=>navigate('updates')),
          row('نسخ المحفوظات كاملة',Icons.bookmark_border,()async{await Clipboard.setData(ClipboardData(text:await reader.bookmarkText()));notice('تم نسخ المحفوظات كاملة');}),
        ])),
        SizedBox(width:width,child:group('المساعد والبحث',[
          row('الذكاء الاصطناعي المحلي — دردشة وتحليل وبحث دلالي',Icons.psychology,openAi),
          Padding(padding:const EdgeInsets.symmetric(horizontal:12,vertical:4),child:Text('المحادثات والفهرسة والبحوث المطولة وإعدادات المحرك متاحة من شاشة المساعد.',style:TextStyle(color:writing.withValues(alpha:.7),fontSize:13,height:1.5))),
        ])),
        SizedBox(width:width,child:group('عن بصائر والمصادر',[
          row('حول التطبيق',Icons.info_outline,()=>navigate('about')),
          row('شارك التطبيق',Icons.share,()async{await Clipboard.setData(const ClipboardData(text:'بصائر — $basairDescription\nhttps://github.com/sly848723-prog/albynat/releases'));notice('تم نسخ تعريف بصائر ورابط التنزيل');}),
          row('إصدارات',Icons.book_outlined,()=>navigate('publications')),
          row('موقع مصدر المحتوى',Icons.web,()=>openLink('https://edu.albayynat.net.ye')),
        ])),
      ]),const Padding(padding:EdgeInsets.all(8),child:Text('بصائر • الإصدار $basairVersion • اقرأ. تدبّر. ابحث.',textAlign:TextAlign.center,style:TextStyle(color:basairMuted,fontSize:12)))]);
    });
  }
  Future<void> openWorkbench({int toolPage=0,String? documentId}) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder:(ctx)=>widget.workbenchBuilder(ctx,toolPage,documentId)));
    await refreshLibrary();if(mounted)setState((){});
  }
  Future<void> refreshLibrary() async {
    documents=await TransferService(widget.store).allFiltered();
    categoryList=await widget.store.categories();
  }
  void applyFilters(VoidCallback change) {
    setState(change);
    if(page=='search')runSearch();
  }
  Widget filters()=>ContentFilters(categories:categoryList,type:typeFilter,year:yearFilter,occasion:occasionFilter,
    onType:(v)=>applyFilters(()=>typeFilter=v),onYear:(v)=>applyFilters(()=>yearFilter=v),
    onOccasion:(v)=>applyFilters(()=>occasionFilter=v),onReset:()=>applyFilters((){typeFilter=null;yearFilter=null;occasionFilter=null;}));
  Widget updates()=>simplePage('تحديث القاعدة الداخلية',ListView(padding:const EdgeInsets.all(12),children:[
    Text('تحديث المحتوى والعناوين والتصنيفات مباشرة داخل قاعدة التطبيق',style:TextStyle(color:originalGold,fontSize:21)),
    const SizedBox(height:12),const Text('تُفحص بيانات الخادم في الذاكرة دون حفظ ملفات تحديث منفصلة، ثم تُدمج في القاعدة بعد نسخة احتياطية. تبقى المواد المعدلة والمحفوظات وموضع القراءة محفوظة.',style:TextStyle(color:originalCard,fontSize:16,height:1.5)),
    const SizedBox(height:16),Align(alignment:AlignmentDirectional.centerStart,child:FilledButton.icon(
      onPressed:updating?null:performUpdate,icon:const Icon(Icons.system_update_alt),label:const Text('تحديث القاعدة الداخلية الآن'))),
    const SizedBox(height:12),
    const Text('إذا كان الأصل ينزّل الملفات بنجاح، اختر مجلد تنزيلاته المكتملة لدمجها هنا مباشرة. لا نعدّل ملفات الأصل ولا ملف تعريف المتصفح. هذا مسار بديل وليس إصلاحًا مثبتًا لاتصال الخادم.',style:TextStyle(color:originalCard,fontSize:16,height:1.5)),
    Wrap(spacing:12,children:[
      TextButton.icon(onPressed:updating?null:mergeOriginalFolder,icon:const Icon(Icons.folder_open,color:originalGold),
        label:const Text('دمج تنزيلات التطبيق الأصلي',style:TextStyle(color:originalGold))),
      TextButton.icon(onPressed:updating?null:inspectOriginalSource,icon:const Icon(Icons.fact_check,color:originalGold),
        label:const Text('فحص مسار التطبيق الأصلي',style:TextStyle(color:originalGold))),
      TextButton.icon(onPressed:updating?null:()=>editUpdateSource(context,widget.store),icon:const Icon(Icons.link,color:originalGold),
        label:const Text('رابط مصدر التحديث',style:TextStyle(color:originalGold))),
      TextButton.icon(onPressed:updateReports.isEmpty?null:()async{
        await Clipboard.setData(ClipboardData(text:'$updateSummary\n${updateReports.map((r)=>'${r.filename}: ${r.status}\n${r.message}').join('\n\n')}'));
        notice('تم نسخ تقرير التحديث');
      },icon:const Icon(Icons.copy,color:originalGold),label:const Text('نسخ تقرير التشخيص',style:TextStyle(color:originalGold))),
    ]),
    if(updating)const Padding(padding:EdgeInsets.all(12),child:LinearProgressIndicator(color:originalGold)),
    if(updateSummary.isNotEmpty)Padding(padding:const EdgeInsets.symmetric(vertical:12),child:SelectableText(updateSummary,style:const TextStyle(color:originalGold,fontSize:21))),
    for(final r in updateReports)Padding(padding:const EdgeInsets.only(top:8),child:Material(color:paper,child:ListTile(title:Text(r.filename),subtitle:Text(r.message),trailing:Text(r.status)))),
  ]));
  void reportUpdate(DownloadStatus report) {if(mounted)setState(()=>updateReports.add(report));}
  Future<void> inspectOriginalSource() async {
    setState((){updating=true;updateReports=[];updateSummary='جارٍ فحص الملفين اللذين يطلبهما التطبيق الأصلي؛ دون تعديل القاعدة…';});
    try {
      await UpdateService(widget.store).inspectOriginalProtocol(onResult:reportUpdate);
      if(mounted)setState(()=>updateSummary='اكتمل فحص مسار الأصل فقط. انسخ التقرير للمقارنة؛ لم يحدث دمج ولم تُفسّر استجابات vr_new.txt وindex_new.txt كقائمة ملفات.');
    } catch(e) {if(mounted)setState(()=>updateSummary='تعذر فحص مسار الأصل: $e');}
    finally {if(mounted)setState(()=>updating=false);}
  }
  Future<void> mergeOriginalFolder() async {
    try {
      final folder=await getDirectoryPath(confirmButtonText:'اختيار مجلد تنزيلات الأصل');
      if(folder==null||!mounted)return;
      final yes=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('دمج تنزيلات الأصل'),
        content:Text('سيُقرأ new_ar_words.txt وnew_ar_words_h.txt والملفات الاختيارية المعروفة فقط من:\n$folder\nانتظر اكتمال تنزيل الأصل أولًا. سننشئ نسخة احتياطية ثم ندمج في القاعدة دون تعديل ملفاتك.'),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('دمج في القاعدة'))]));
      if(yes!=true||!mounted)return;
      setState((){updating=true;updateReports=[];updateSummary='';});
      final result=await UpdateService(widget.store).mergeOriginalDownloads(Directory(folder),onResult:reportUpdate);
      await refreshLibrary();
      if(mounted)setState(()=>updateSummary=result.summary);
    } catch(e) {if(mounted)setState(()=>updateSummary='تعذر دمج تنزيلات الأصل؛ لم تُدمج هذه المحاولة: $e');}
    finally {if(mounted)setState(()=>updating=false);}
  }
  Future<void> performUpdate() async {
    final yes=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('تحديث قاعدة التطبيق'),
      content:const Text('سيتم تنزيل التحديث وفحصه ثم دمجه مباشرة في القاعدة الداخلية بعد نسخة احتياطية، دون استبدال تعديلاتك. هل تتابع؟'),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('تحديث'))]));
    if(yes!=true||!mounted)return;
    setState((){updating=true;updateReports=[];updateSummary='';});
    try {
      final result=await UpdateService(widget.store).updateDatabase(onResult:(r){if(mounted)setState(()=>updateReports.add(r));});
      await refreshLibrary();
      if(mounted)setState(()=>updateSummary=result.summary);
    }catch(e){if(mounted)setState(()=>updateSummary='تعذر التحديث؛ لم تُدمج هذه المحاولة في القاعدة: $e');}
    finally{if(mounted)setState(()=>updating=false);}
  }
  Widget simplePage(String title,Widget body)=>Column(children:[Container(height:44,color:originalNavy,child:Row(children:[
    IconButton(tooltip:'رجوع',onPressed:()=>navigate('settings'),icon:const Icon(Icons.arrow_forward,color:originalGold)),
    Expanded(child:Text(title,textAlign:TextAlign.center,style:const TextStyle(color:originalGold,fontSize:20))),
    const SizedBox(width:48)])),Expanded(child:body)]);
  Widget publications()=>simplePage('إصدارات مصدر المحتوى',GridView.builder(padding:const EdgeInsets.all(10),gridDelegate:const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent:220,childAspectRatio:.68,crossAxisSpacing:8,mainAxisSpacing:8),itemCount:17,itemBuilder:(_,i)=>Card(child:Padding(padding:const EdgeInsets.all(6),child:Column(children:[Expanded(child:Image.asset('assets/imagesIssu/${i+1}.png',fit:BoxFit.contain)),Text('إصدار ${i+1}',style:const TextStyle(fontSize:12))])))));
  Widget about()=>simplePage('عن بصائر',BasairAbout(databasePath:widget.store.databasePath,
    onOpenData:()async{if(Platform.isWindows){await Process.start('explorer.exe',[widget.store.folder.path]);}else{notice(widget.store.folder.path);}},
    sourceNotes:ExpansionTile(title:const Text('نبذة المصدر التاريخية',style:TextStyle(fontSize:14)),children:[FutureBuilder<String>(future:rootBundle.loadString('assets/legacy/about.txt'),builder:(_,snapshot)=>Padding(padding:const EdgeInsets.all(10),child:SelectableText(snapshot.data??'جارٍ التحميل…',style:const TextStyle(fontSize:14,height:1.5))))])));
  Widget live()=>simplePage('البث المباشر',Center(child:Padding(padding:const EdgeInsets.all(24),child:Column(mainAxisSize:MainAxisSize.min,children:[
    const Icon(Icons.live_tv,color:originalGold,size:60),const SizedBox(height:20),
    const Text('البث المباشر يحتاج إلى اتصال وخدمة متاحة من الموقع الأصلي. لم يتم تأكيد توفر الخادم حالياً.',textAlign:TextAlign.center,style:TextStyle(color:originalCard,fontSize:24)),
    const SizedBox(height:18),FilledButton(onPressed:()=>openLink('https://edu.albayynat.net.ye'),child:const Text('فتح الموقع الرسمي')),
  ]))));
  @override Widget build(BuildContext context){
    final theme=originalTheme(font:font,night:night);
    Widget body=switch(page){'home'=>home(),'content'||'month'=>documentList(),'concepts'||'bookmarks'||'history'||'search'=>records(),
      'settings'=>settings(),'updates'=>updates(),'publications'=>publications(),'about'=>about(),'live'=>live(),_=>home()};
    final ordinary=!['settings','updates','publications','about','live'].contains(page);
    return Theme(data:theme,child:PopScope(canPop:page=='home',onPopInvokedWithResult:(didPop,_) {if(!didPop)navigate('home');},child:Scaffold(
      appBar:page=='settings'?AppBar(backgroundColor:originalNavy,foregroundColor:originalGold,title:const Text('الإعدادات'),
        leading:IconButton(tooltip:'الرئيسية',onPressed:()=>navigate('home'),icon:const Icon(Icons.arrow_forward))):null,
      bottomNavigationBar:BasairNavigation(index:page=='home'?0:page=='bookmarks'?3:['settings','updates','publications','about','live'].contains(page)?4:1,onSelected:(i)=>navigate(BasairNavigation.pages[i])),
      body:Column(children:[if(ordinary)header(),if(busy)const LinearProgressIndicator(color:originalGold,minHeight:2),Expanded(child:body)]),
    )));
  }
}
