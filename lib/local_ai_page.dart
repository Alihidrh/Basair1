import 'dart:async';
import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;
import 'database.dart';
import 'local_ai_engine.dart';
import 'local_ai_service.dart';
import 'local_ai_store.dart';
import 'original_theme.dart';

class LocalAiPage extends StatefulWidget {
  const LocalAiPage({super.key,required this.library,required this.onOpenSource,this.backend});
  final LibraryDatabase library;
  final Future<void> Function(AiSource) onOpenSource;
  final AiBackend? backend;
  @override State<LocalAiPage> createState()=>_LocalAiPageState();
}
class _LocalAiPageState extends State<LocalAiPage> {
  late final store=LocalAiStore(widget.library);
  late AiBackend engine;
  late LocalAiService service;
  final question=TextEditingController(),attachment=TextEditingController();
  final scroll=ScrollController();
  List<Map<String,Object?>> sessions=[],messages=[];
  int? session;
  int indexed=0,total=0,chunks=0;
  String status='تهيئة الذاكرة المحلية…',mode='chat',acceleration='auto',directory='';
  bool ready=false,busy=false;
  @override void initState(){super.initState();unawaited(initialize());}
  void updateStatus(String text){if(mounted)setState(()=>status=text);}
  Future<void> initialize() async {
    try {
      await store.initialize();
      final settings=await widget.library.db.query('local_meta',where:'key IN (?,?)',whereArgs:['ai_directory','ai_acceleration']);
      for(final setting in settings){if(setting['key']=='ai_directory')directory=setting['value'] as String;if(setting['key']=='ai_acceleration')acceleration=setting['value'] as String;}
      configure();await refresh();
      if(mounted)setState((){ready=true;status='محلي بالكامل — لا يبدأ تحميل النموذج إلا عند طلبك. ابدأ بفهرسة المكتبة.';});
    } catch(e){updateStatus('تعذر التهيئة: $e');}
  }
  void configure() {
    engine=widget.backend??LocalAiEngine(directory:directory.isEmpty?null:Directory(directory),acceleration:acceleration,onStatus:updateStatus);
    service=LocalAiService(store,engine,onStatus:updateStatus);
  }
  Future<void> refresh() async {
    final count=await store.counts();final saved=await store.sessions();
    if(mounted)setState((){total=count.total;indexed=count.indexed;chunks=count.chunks;sessions=saved;});
  }
  Future<void> run(Future<void> Function() action) async {
    if(busy||!ready)return;
    setState(()=>busy=true);
    try{await action();}
    catch(e){updateStatus('لم تكتمل العملية: $e');}
    finally{if(mounted){setState(()=>busy=false);await refresh();}}
  }
  Future<void> index()=>run(() async {
    await service.indexLibrary(progress:(done,count,parts){if(mounted)setState((){indexed=done;total=count;chunks=parts;});});
  });
  Future<void> send()=>run(() async {
    final text=question.text.trim();
    if(text.isEmpty){updateStatus('اكتب سؤالًا أو مهمة تحليل أولًا');return;}
    if(text.runes.length>3000||attachment.text.runes.length>60000){updateStatus('حد السؤال 3000 حرف، والنص المرفق 60000 حرف');return;}
    final prior=messages.map((m)=>{'role':m['role'].toString(),'content':m['content'].toString()}).toList();
    session??=await store.createSession(String.fromCharCodes(text.runes.take(70)));
    await store.addMessage(session!,'user',attachment.text.isEmpty?text:'$text\n\n[نص/محادثة للتحليل]\n${attachment.text}');
    final current=await store.messages(session!);
    final updatedSessions=await store.sessions();
    if(mounted)setState((){messages=current;sessions=updatedSessions;});
    final reply=await service.answer(text,mode:mode,analysisInput:attachment.text,history:prior);
    await store.addMessage(session!,'assistant',reply.text,sources:reply.sources);
    final updated=await store.messages(session!);
    if(mounted){setState((){messages=updated;question.clear();attachment.clear();status='اكتملت الإجابة محليًا. راجع المصادر وحدود الاستنتاج.';});
      WidgetsBinding.instance.addPostFrameCallback((_){if(mounted&&scroll.hasClients)scroll.jumpTo(scroll.position.maxScrollExtent);});}
  });
  Future<void> chooseSession(int? id) async {
    if(busy)return;
    final rows=id==null?<Map<String,Object?>>[]:await store.messages(id);
    if(mounted)setState((){session=id;messages=rows;});
  }
  Future<bool> confirm(String text) async=>await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
    title:const Text('تأكيد'),content:Text(text),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
    FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('تأكيد'))]))??false;
  Future<void> settings() async {
    final choice=await showDialog<String>(context:context,builder:(ctx)=>SimpleDialog(title:const Text('المحرك المحلي'),children:[
      SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'folder'),child:const Text('اختيار مجلد ai من حزمة موثوقة')),
      for(final entry in {'auto':'تلقائي: Vulkan ثم CPU عند الفشل','cpu':'CPU فقط — الأكثر توافقًا','gpu':'Vulkan فقط — يلزم تعريف GPU متوافق'}.entries)
        SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,entry.key),child:Text(entry.value)),
      SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'verify'),child:const Text('فحص وجود ملفات النماذج')),
    ]));
    if(choice==null||!mounted)return;
    if(choice=='verify') {
      await run(() async {if(engine is LocalAiEngine){await (engine as LocalAiEngine).checkFiles();updateStatus('ملفات GGUF موجودة. بصمات SHA256 للمراجعة في ai/BUNDLE_MANIFEST.json.');}});return;
    }
    if(choice=='folder') {
      if(!await confirm('المجلد يحتوي محركًا تنفيذيًا محليًا. اختر فقط مجلد ai المرفق بالإصدار أو حزمة تثق بها.'))return;
      final path=await getDirectoryPath();if(path==null||!mounted)return;directory=path;
    } else {acceleration=choice;}
    await engine.stop();
    await widget.library.db.insert('local_meta',{'key':'ai_directory','value':directory},conflictAlgorithm:ConflictAlgorithm.replace);
    await widget.library.db.insert('local_meta',{'key':'ai_acceleration','value':acceleration},conflictAlgorithm:ConflictAlgorithm.replace);
    if(mounted){configure();setState(()=>status='تم حفظ إعداد المحرك؛ لا يتصل بالإنترنت.');}
  }
  @override void dispose(){if(ready){service.cancel();unawaited(engine.stop());}question.dispose();attachment.dispose();scroll.dispose();super.dispose();}

  Widget conversation() => messages.isEmpty?const Center(child:Padding(padding:EdgeInsets.all(24),child:Text(
    'اسأل عن موضوع في المكتبة، أو الصق نصًا/محادثة لتحليلها.\nالبحث دلالي حقيقي بنموذج محلي، وليس مجرد تطابق كلمات.\nتُحفظ الجلسات داخل قاعدة التطبيق ويمكن حذفها.\nقد يخطئ النموذج؛ افتح المصدر قبل اعتماد الإجابة.',textAlign:TextAlign.center,style:TextStyle(color:originalGold,fontSize:22)))):
    ListView.builder(controller:scroll,padding:const EdgeInsets.all(12),itemCount:messages.length,itemBuilder:(_,i){
      final message=messages[i];final sources=LocalAiService.messageSources(message['sources']);
      return Card(color:message['role']=='user'?originalCard:const Color(0xFFD2D9DD),child:Padding(padding:const EdgeInsets.all(14),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Row(children:[Text(message['role']=='user'?'أنت':'المساعد المحلي — راجع الاستنتاج',style:const TextStyle(fontWeight:FontWeight.bold)),const Spacer(),
          IconButton(tooltip:'نسخ الرسالة',onPressed:()=>Clipboard.setData(ClipboardData(text:message['content'].toString())),icon:const Icon(Icons.copy))]),
        SelectableText(message['content'].toString(),style:const TextStyle(fontSize:21,height:1.5)),
        if(sources.isNotEmpty)...[const Divider(),const Text('المقاطع المسترجعة — رقم المرجع لا يضمن صحة الاستنتاج',style:TextStyle(fontWeight:FontWeight.bold)),
          for(var n=0;n<sources.length;n++)ExpansionTile(tilePadding:EdgeInsets.zero,title:Text('[${n+1}] ${sources[n].title} — فقرة ${sources[n].sequence}'),
            subtitle:Text('تشابه دلالي: ${sources[n].score.toStringAsFixed(3)} — ليس احتمال صحة'),children:[
              Padding(padding:const EdgeInsets.all(8),child:SelectableText(sources[n].body)),
              TextButton.icon(onPressed:busy?null:()=>widget.onOpenSource(sources[n]),icon:const Icon(Icons.menu_book),label:const Text('فتح الفقرة في المكتبة')),
            ]),],
      ])));
    });
  @override Widget build(BuildContext context)=>Theme(data:originalTheme(),child:Scaffold(backgroundColor:originalBlue,
    appBar:AppBar(title:const Text('المساعد الذكي المحلي — دون إنترنت'),actions:[
      IconButton(tooltip:'جلسة جديدة',onPressed:busy||!ready?null:()=>chooseSession(null),icon:const Icon(Icons.add_comment)),
      IconButton(tooltip:'إعداد محرك الذكاء المحلي',onPressed:busy||!ready?null:settings,icon:const Icon(Icons.settings)),
    ]),body:SafeArea(child:Column(children:[
      Padding(padding:const EdgeInsets.all(8),child:Wrap(spacing:10,runSpacing:4,crossAxisAlignment:WrapCrossAlignment.center,children:[
        Text('الفهرس: $indexed / $total فقرة · $chunks جزء',key:const Key('ai-index-count'),style:const TextStyle(color:originalGold)),
        FilledButton.icon(key:const Key('ai-index'),onPressed:busy||!ready?null:index,icon:const Icon(Icons.manage_search),label:const Text('فهرسة/استكمال المكتبة')),
        TextButton(onPressed:busy||!ready?null:() async {if(await confirm('حذف الفهرس الدلالي فقط؟ لا تُحذف مواد المكتبة أو المحادثات.')){await store.clearIndex();await refresh();}},child:const Text('إعادة الفهرسة',style:TextStyle(color:originalGold))),
        if(busy)FilledButton.icon(key:const Key('ai-cancel'),onPressed:(){service.cancel();updateStatus('جارٍ إيقاف العملية؛ يحتفظ الفهرس بما اكتمل…');},icon:const Icon(Icons.stop),label:const Text('إيقاف')),
      ])),
      if(busy)LinearProgressIndicator(value:status.startsWith('فهرسة')&&total>0?indexed/total:null,color:originalGold),
      Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:SelectableText(status,key:const Key('ai-status'),style:const TextStyle(color:originalGold))),
      if(indexed<total)const Text('الفهرس جزئي. الفهرسة الأولى قد تستغرق وقتًا طويلًا؛ يمكن إيقافها واستكمالها.',style:TextStyle(color:Colors.white)),
      Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:Row(children:[
        Expanded(child:DropdownButton<int>(key:const Key('ai-sessions'),value:session,isExpanded:true,hint:const Text('الجلسات المحفوظة محليًا',style:TextStyle(color:originalGold)),
          dropdownColor:originalCard,style:const TextStyle(color:originalGold),items:sessions.map((s)=>DropdownMenuItem<int>(value:s['id'] as int,child:Text(s['title'].toString(),maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.black)))).toList(),
          onChanged:busy?null:chooseSession)),
        IconButton(tooltip:'حذف الجلسة',onPressed:busy||session==null?null:() async {if(await confirm('حذف هذه المحادثة المحلية نهائيًا؟')){await store.deleteSession(session!);await chooseSession(null);await refresh();}},icon:const Icon(Icons.delete_outline,color:originalGold)),
      ])),
      Expanded(child:conversation()),
      Material(color:originalCard,child:Padding(padding:const EdgeInsets.all(10),child:Column(mainAxisSize:MainAxisSize.min,children:[
        Row(children:[Expanded(child:DropdownButton<String>(key:const Key('ai-mode'),value:mode,isExpanded:true,items:const [
          DropdownMenuItem(value:'chat',child:Text('محادثة مع المكتبة')),
          DropdownMenuItem(value:'semantic',child:Text('بحث دلالي — عرض المقاطع')),
          DropdownMenuItem(value:'analysis',child:Text('تحليل نص أو محادثة')),
          DropdownMenuItem(value:'reasoning',child:Text('مقارنة واستنتاج دلالي')),
          DropdownMenuItem(value:'free',child:Text('دردشة عامة محلية — ليست من المكتبة')),
        ],onChanged:busy?null:(v)=>setState(()=>mode=v!))),const SizedBox(width:8),
          FilledButton.icon(key:const Key('ai-send'),onPressed:busy||!ready?null:send,icon:const Icon(Icons.send),label:const Text('إرسال'))]),
        TextField(key:const Key('ai-question'),controller:question,enabled:!busy,maxLines:2,decoration:const InputDecoration(hintText:'السؤال أو مهمة التحليل — حتى 3000 حرف')),
        ExpansionTile(title:const Text('نص/محادثة للتحليل — حتى 60000 حرف، تُحفظ ضمن الجلسة محليًا'),children:[
          TextField(key:const Key('ai-attachment'),controller:attachment,enabled:!busy,minLines:2,maxLines:4,decoration:const InputDecoration(hintText:'الصق المحادثة أو النص هنا')),
        ]),
      ]))),
    ])),
  ));
}
