import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'database.dart';
import 'model.dart';
import 'reader_store.dart';
import 'original_theme.dart';
import 'original_data.dart';

const _navy = originalNavy;
const _gold = originalGold;

TextSpan highlightedArabic(String text,String query,{String mode='phrase',TextStyle? style}) {
  final ranges=arabicMatchRanges(text,query,mode:mode);
  if(ranges.isEmpty)return TextSpan(text:text,style:style);
  final spans=<InlineSpan>[];
  var offset=0;
  for(final range in ranges) {
    if(range.start>offset)spans.add(TextSpan(text:text.substring(offset,range.start)));
    spans.add(TextSpan(text:text.substring(range.start,range.end),style:const TextStyle(backgroundColor:_gold,color:Colors.black)));
    offset=range.end;
  }
  if(offset<text.length)spans.add(TextSpan(text:text.substring(offset)));
  return TextSpan(style:style,children:spans);
}

class OriginalReader extends StatefulWidget {
  const OriginalReader({super.key, required this.library, required this.reader,
    required this.item, required this.preferences, this.initialSequence = '', this.searchTerm = '', this.searchMode='phrase'});
  final LibraryDatabase library;
  final ReaderStore reader;
  final LibraryItem item;
  final Map<String, String> preferences;
  final String initialSequence, searchTerm, searchMode;
  @override State<OriginalReader> createState() => _OriginalReaderState();
}

class _OriginalReaderState extends State<OriginalReader> {
  final scroll = ScrollController();
  final find = TextEditingController();
  final selected = <int>{};
  final anchors = <int, GlobalKey>{};
  List<TextPart> parts = [];
  int activeMatch=-1;
  List<TextPart> get matchingParts=>parts.where((p)=>matchesArabicSearch(body(p),find.text,mode:widget.searchMode)).toList();
  Future<void> moveMatch(int delta) async {
    final hits=matchingParts;
    if(hits.isEmpty){notice('لا توجد نتائج');return;}
    setState(()=>activeMatch=activeMatch<0?(delta<0?hits.length-1:0):(activeMatch+delta)%hits.length);
    await jump(hits[activeMatch].sequence);
  }
  List<Map<String, Object?>> headings = [];
  Timer? debounce, autoScroll;
  bool loading = true, ready = false;
  String? error;
  bool get night => widget.preferences['night'] == 'true';
  double get size => (double.tryParse(widget.preferences['fontSize'] ?? '') ?? 24).clamp(16,40);
  String get font => widget.preferences['font'] ?? 'Adobe Arabic';
  Color get paper => night ? const Color(0xFF172E30) : const Color(0xFFF8FAF6);
  String body(TextPart part) => cleanOriginalText(part.body);
  String get chosenText => parts.where((p) => selected.isEmpty || selected.contains(p.id)).map(body).join('\n\n');
  @override void initState() {
    super.initState(); find.text = widget.searchTerm; load();
    scroll.addListener(() {
      if (!ready) return;
      debounce?.cancel();
      debounce = Timer(const Duration(milliseconds:650), () { unawaited(savePosition()); });
    });
  }
  void notice(String text) { if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(text))); }
  Future<void> savePosition() async {
    if(!ready || !scroll.hasClients) return;
    final position = scroll.offset;
    try { await widget.reader.remember(widget.item.id, position:position); }
    catch(e) { notice('تعذر حفظ موضع القراءة: $e'); }
  }
  Future<void> load() async {
    try {
      final raw = await widget.library.segments(widget.item.id);
      final seen = <String>{};
      final loaded = raw.where((p) => seen.add('${p.sequence}:${body(p)}')).toList();
      final index = await widget.library.headings(widget.item.id);
      final last = await widget.reader.lastPosition(widget.item.id);
      if(!mounted) return;
      setState(() { parts=loaded; headings=index; loading=false;
        for(final part in parts) { anchors[part.id]=GlobalKey(); }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if(!mounted || !scroll.hasClients) return;
        if(widget.initialSequence.isNotEmpty && widget.initialSequence!='000') {
          await jump(widget.initialSequence);
        } else {
          scroll.jumpTo(((last?['position'] as num?)?.toDouble() ?? 0).clamp(0,scroll.position.maxScrollExtent));
        }
        if(!mounted) return;
        ready=true;
        await savePosition();
        if(mounted && widget.preferences['help']!='false' && widget.preferences['readerHelpSeen']!='true') {
          await widget.reader.setPreference('readerHelpSeen','true');
          widget.preferences['readerHelpSeen']='true';
          if(!mounted) return;
          await showDialog<void>(context:context,builder:(ctx)=>AlertDialog(title:const Text('تعليمات القراءة'),
            content:const Text('اضغط مطولاً على الفقرة لتحديد أكثر من فقرة.\nيمكن تحديد جزء من النص لنسخه.\nمن الشريط السفلي: نسخ، محفوظات، قصاصة فنية، وتمرير تلقائي.'),
            actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('موافق'))]));
        }
      });
    } catch(e) { if(mounted) setState(() { loading=false; error='$e'; }); }
  }
  Future<void> jump(String sequence) async {
    final matches=parts.where((p)=>p.sequence==sequence);
    if(matches.isEmpty) { notice('المقطع المطلوب غير متوفر'); return; }
    final target=anchors[matches.first.id]?.currentContext;
    if(target!=null) await Scrollable.ensureVisible(target,duration:const Duration(milliseconds:250),alignment:0.05);
  }
  Future<void> copy() async {
    await Clipboard.setData(ClipboardData(text:'${widget.item.title}\n${widget.item.date}\n\n$chosenText'));
    notice(selected.isEmpty?'تم نسخ المادة كاملة':'تم نسخ الفقرات المحددة');
  }
  Future<void> bookmark() async {
    final collection=TextEditingController(text:'علامات عامة');
    final note=TextEditingController();
    final okay=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('حفظ علامة قراءة'),
      content:SizedBox(width:420,child:Column(mainAxisSize:MainAxisSize.min,children:[
        TextField(controller:collection,decoration:const InputDecoration(labelText:'قائمة المحفوظات')),
        TextField(controller:note,decoration:const InputDecoration(labelText:'ملاحظة')),
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ'))]));
    if(okay==true) {
      try {
        final chosen=parts.where((p)=>selected.contains(p.id)).toList();
        if(chosen.isEmpty) { await widget.reader.bookmark(widget.item.id,collection:collection.text,note:note.text); }
        for(final p in chosen) { await widget.reader.bookmark(widget.item.id,sequence:p.sequence,collection:collection.text,note:note.text); }
        notice('تم الحفظ');
      } catch(e) { notice('تعذر الحفظ: $e'); }
    }
    collection.dispose(); note.dispose();
  }
  void toggleAutoScroll() {
    if(autoScroll!=null) { autoScroll!.cancel(); setState(()=>autoScroll=null); return; }
    setState(() { autoScroll=Timer.periodic(const Duration(milliseconds:60), (_) {
      if(!scroll.hasClients) return;
      if(scroll.offset>=scroll.position.maxScrollExtent) { autoScroll?.cancel(); if(mounted) setState(()=>autoScroll=null); return; }
      scroll.jumpTo((scroll.offset+1.5).clamp(0,scroll.position.maxScrollExtent));
    }); });
  }
  Future<void> changeSize(double delta) async {
    final value=(size+delta).clamp(16,40).toString();
    await widget.reader.setPreference('fontSize',value);
    if(mounted) setState(()=>widget.preferences['fontSize']=value);
  }
  Future<void> contents() => showDialog<void>(context:context,builder:(ctx)=>AlertDialog(title:const Text('العناوين الفرعية'),
    content:SizedBox(width:600,height:450,child:headings.isEmpty?const Center(child:Text('لا توجد عناوين فرعية')):ListView.builder(
      itemCount:headings.length,itemBuilder:(_,i)=>ListTile(title:Text('${headings[i]['title']}'),onTap:() {
        Navigator.pop(ctx); jump('${headings[i]['sequence']}');
      }))),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))]));
  Future<void> media(String url) async {
    final uri=Uri.tryParse(url);
    try { if(uri==null || !['http','https'].contains(uri.scheme) || !await launchUrl(uri,mode:LaunchMode.externalApplication)) notice('الرابط غير متوفر'); }
    catch(e) { notice('تعذر فتح الرابط: $e'); }
  }
  @override void dispose() {
    debounce?.cancel(); autoScroll?.cancel();
    unawaited(savePosition()); scroll.dispose(); find.dispose(); super.dispose();
  }
  @override Widget build(BuildContext context) => Theme(data:originalTheme(font:font,night:night),child:Scaffold(backgroundColor:_navy,
    appBar:AppBar(toolbarHeight:56,backgroundColor:_navy,foregroundColor:_gold,title:Text('${widget.item.title}\n${widget.item.date}',maxLines:2,style:const TextStyle(fontSize:18)),
      actions:[IconButton(tooltip:'العناوين الفرعية',onPressed:contents,icon:const Icon(Icons.toc)),
        IconButton(tooltip:'تصغير الخط',onPressed:()=>changeSize(-1),icon:const Icon(Icons.text_decrease)),
        IconButton(tooltip:'تكبير الخط',onPressed:()=>changeSize(1),icon:const Icon(Icons.text_increase)),
        PopupMenuButton<String>(onSelected:(v) { if(v=='audio')media(widget.item.audio); if(v=='video')media(widget.item.video); },itemBuilder:(_)=>[
          if(widget.item.audio.isNotEmpty)const PopupMenuItem(value:'audio',child:Text('الصوت — مشغل خارجي')),
          if(widget.item.video.isNotEmpty)const PopupMenuItem(value:'video',child:Text('الفيديو — مشغل خارجي'))])]),
    body:loading?const Center(child:CircularProgressIndicator()):error!=null?Center(child:SelectableText(error!)):Column(children:[
      Padding(padding:const EdgeInsets.all(8),child:TextField(key:const Key('reader-find'),controller:find,onChanged:(_)=>setState(()=>activeMatch=-1),onSubmitted:(_)=>moveMatch(1),
        style:const TextStyle(color:Colors.white),decoration:InputDecoration(fillColor:_navy,hintText:'بحث داخل المادة',hintStyle:const TextStyle(color:Colors.white70),
          suffixIcon:IconButton(tooltip:'الانتقال للنتيجة التالية',icon:const Icon(Icons.search,color:_gold),onPressed:()=>moveMatch(1))))),
      if(find.text.trim().isNotEmpty)Wrap(crossAxisAlignment:WrapCrossAlignment.center,spacing:12,children:[
        Text('الفقرات المطابقة: ${matchingParts.length}${activeMatch<0?'':' — ${activeMatch+1}/${matchingParts.length}'}',key:const Key('reader-match-count'),style:const TextStyle(color:_gold)),
        IconButton(tooltip:'النتيجة السابقة',onPressed:matchingParts.isEmpty?null:()=>moveMatch(-1),icon:const Icon(Icons.arrow_upward,color:_gold)),
        IconButton(tooltip:'النتيجة التالية',onPressed:matchingParts.isEmpty?null:()=>moveMatch(1),icon:const Icon(Icons.arrow_downward,color:_gold)),
        IconButton(tooltip:'مسح بحث المادة',onPressed:()=>setState((){find.clear();activeMatch=-1;}),icon:const Icon(Icons.clear,color:_gold)),
      ]),
      Expanded(child:Scrollbar(controller:scroll,thumbVisibility:true,child:SingleChildScrollView(controller:scroll,child:Column(children:[
        for(final part in parts) GestureDetector(key:anchors[part.id],onLongPress:()=>setState(() { if(!selected.add(part.id))selected.remove(part.id); }),
          onTap:selected.isEmpty?null:()=>setState(() { if(!selected.add(part.id))selected.remove(part.id); }),
          child:Container(width:double.infinity,margin:const EdgeInsets.symmetric(horizontal:10,vertical:3),padding:const EdgeInsets.all(10),
            decoration:BoxDecoration(color:paper,borderRadius:BorderRadius.circular(10),border:Border.all(color:selected.contains(part.id)?_gold:
              matchesArabicSearch(body(part),find.text,mode:widget.searchMode)?Colors.orange:Colors.transparent,width:2)),
            child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
              Align(alignment:AlignmentDirectional.centerEnd,child:Checkbox(value:selected.contains(part.id),activeColor:_gold,
                onChanged:(v)=>setState(() { if(v==true) { selected.add(part.id); } else { selected.remove(part.id); } }))),
              SelectableText.rich(highlightedArabic(body(part),find.text,mode:widget.searchMode),style:TextStyle(fontFamily:font,fontSize:size,height:1.65,color:night?Colors.white:Colors.black)),
            ]))),
        const SizedBox(height:30),
      ])))),
    ]),
    bottomNavigationBar:SafeArea(child:Container(color:_navy,child:Wrap(alignment:WrapAlignment.center,children:[
      TextButton.icon(onPressed:copy,icon:const Icon(Icons.copy,color:_gold),label:Text(selected.isEmpty?'نسخ الكل':'نسخ (${selected.length})',style:const TextStyle(color:_gold))),
      TextButton.icon(onPressed:bookmark,icon:const Icon(Icons.bookmark_add,color:_gold),label:const Text('حفظ',style:TextStyle(color:_gold))),
      TextButton.icon(onPressed:()=>showDialog<void>(context:context,builder:(_)=>_Clipping(text:chosenText,title:widget.item.title,font:font)),icon:const Icon(Icons.image,color:_gold),label:const Text('قصاصة فنية',style:TextStyle(color:_gold))),
      TextButton.icon(onPressed:toggleAutoScroll,icon:Icon(autoScroll==null?Icons.play_arrow:Icons.pause,color:_gold),label:const Text('تمرير',style:TextStyle(color:_gold))),
      if(selected.isNotEmpty)IconButton(tooltip:'إلغاء التحديد',onPressed:()=>setState(selected.clear),icon:const Icon(Icons.clear,color:_gold)),
    ]))),
  ));
}

class _Clipping extends StatefulWidget {
  const _Clipping({required this.text,required this.title,required this.font});
  final String text,title,font;
  @override State<_Clipping> createState()=>_ClippingState();
}
class _ClippingState extends State<_Clipping> {
  final boundary=GlobalKey();
  late final TextEditingController text=TextEditingController(text:widget.text);
  int template=0;
  double fontSize=26;
  late String font=widget.font;
  TextAlign alignment=TextAlign.justify;
  TextDirection direction=TextDirection.rtl;
  bool bold=false,showTitle=true;
  Color ink=Colors.black;
  bool saving=false;
  Widget option<T>(String label,T value,Map<T,String> choices,ValueChanged<T> onChanged,String key)=>SizedBox(width:180,child:DropdownButtonFormField<T>(
    key:Key(key),initialValue:value,isExpanded:true,decoration:InputDecoration(labelText:label),
    items:choices.entries.map((e)=>DropdownMenuItem<T>(value:e.key,child:Text(e.value))).toList(),
    onChanged:saving?null:(v){if(v!=null)setState(()=>onChanged(v));}));
  Future<void> save() async {
    setState(()=>saving=true);
    try {
      final target=await getSaveLocation(suggestedName:'Basair_clipping.png',acceptedTypeGroups:[const XTypeGroup(label:'PNG',extensions:['png'])]);
      if(target==null || !mounted) return;
      await WidgetsBinding.instance.endOfFrame;
      final render=boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      // Bound PNG dimensions and pixel allocation even for a long selection.
      final area=render.size.width*render.size.height;
      final ratio=math.min(2.0,math.min(12000/render.size.longestSide,math.sqrt(16000000/area)));
      final image=await render.toImage(pixelRatio:ratio);
      try {
        final data=await image.toByteData(format:ui.ImageByteFormat.png);
        await File(target.path).writeAsBytes(data!.buffer.asUint8List());
      } finally { image.dispose(); }
      if(mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم حفظ القصاصة')));
    } catch(e) { if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر حفظ القصاصة: $e'))); }
    finally { if(mounted)setState(()=>saving=false); }
  }
  @override void dispose() { text.dispose(); super.dispose(); }
  @override Widget build(BuildContext context)=>AlertDialog(title:const Text('قصاصة فنية — حرّر النص قبل الحفظ'),
    content:SizedBox(width:720,height:610,child:Column(children:[
      TextField(key:const Key('clipping-text'),controller:text,maxLines:2,enabled:!saving,onChanged:(_)=>setState((){}),decoration:const InputDecoration(labelText:'نص القصاصة')),
      SizedBox(height:180,child:SingleChildScrollView(child:Wrap(spacing:10,runSpacing:8,crossAxisAlignment:WrapCrossAlignment.center,children:[
        option<int>('الخلفية',template,{0:'خلفية رمادية',for(var i=1;i<=4;i++)i:'القالب الأصلي $i',101:'القالب الأصلي 101'},(v)=>template=v,'clipping-template'),
        option<String>('الخط',font,{'Adobe Arabic':'Adobe Arabic','Greta Arabic':'Greta Arabic','Bashir':'Bashir','KFGQPC Uthman Taha Naskh':'عثمان طه'},(v)=>font=v,'clipping-font'),
        option<TextAlign>('محاذاة النص',alignment,{TextAlign.right:'يمين',TextAlign.center:'وسط',TextAlign.left:'يسار',TextAlign.justify:'ضبط'},(v)=>alignment=v,'clipping-alignment'),
        option<TextDirection>('اتجاه النص',direction,{TextDirection.rtl:'من اليمين لليسار',TextDirection.ltr:'من اليسار لليمين'},(v)=>direction=v,'clipping-direction'),
        option<Color>('لون النص',ink,{Colors.black:'أسود',_navy:'كحلي',Colors.white:'أبيض'},(v)=>ink=v,'clipping-color'),
        FilterChip(key:const Key('clipping-bold'),label:const Text('خط عريض'),selected:bold,onSelected:saving?null:(v)=>setState(()=>bold=v)),
        FilterChip(key:const Key('clipping-title'),label:const Text('إظهار العنوان'),selected:showTitle,onSelected:saving?null:(v)=>setState(()=>showTitle=v)),
        SizedBox(width:230,child:Row(children:[Text('حجم ${fontSize.round()}'),Expanded(child:Slider(key:const Key('clipping-size'),value:fontSize,min:16,max:40,divisions:24,onChanged:saving?null:(v)=>setState(()=>fontSize=v)))])),
      ]))),
      Expanded(child:SingleChildScrollView(child:RepaintBoundary(key:boundary,child:Container(width:600,padding:const EdgeInsets.all(32),
        decoration:BoxDecoration(color:const Color(0xFFF8FAF6),image:template==0?null:DecorationImage(image:AssetImage('assets/imagesTeak/$template.jpg'),fit:BoxFit.fill)),
        child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          if(showTitle)...[Text(widget.title,textAlign:TextAlign.center,style:TextStyle(fontFamily:font,fontSize:24,fontWeight:FontWeight.bold,color:_navy)),const Divider()],
          Text(text.text.length>5000?String.fromCharCodes(text.text.runes.take(5000)):text.text,key:const Key('clipping-preview-text'),textAlign:alignment,textDirection:direction,
            style:TextStyle(fontFamily:font,fontSize:fontSize,height:1.6,color:ink,fontWeight:bold?FontWeight.bold:FontWeight.normal)),
          const SizedBox(height:16),const Text('بصائر',textAlign:TextAlign.center,style:TextStyle(color:_navy,fontSize:22)),
        ]))))),
      if(text.text.length>5000)const Text('القصاصة تقتصر على أول 5000 حرف؛ اختصر النص أو حدّد فقرات أقل.'),
    ])),actions:[TextButton(onPressed:saving?null:()=>Navigator.pop(context),child:const Text('إغلاق')),
      FilledButton(onPressed:saving?null:save,child:Text(saving?'جارٍ الحفظ…':'حفظ PNG'))]);
}
