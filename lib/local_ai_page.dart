import 'ai_library_language_page.dart';
import 'ai_local_research_bridge.dart';
import 'ai_evidence_identity.dart' show EvidenceIdentityStore, libraryIdentityKey;
import 'ai_basair_golden.dart';
import 'ai_chat_attachments.dart';
import 'ai_role_runtime.dart';
import 'algomary_role_runtime.dart';
import 'algomary_role_settings.dart';
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'ai_execution.dart';
import 'local_ai_options.dart';
import 'ai_generic_activation.dart';
import 'ai_model_catalog.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'ai_verified_chat_activation.dart';
import 'ai_model_identity.dart';
import 'ai_model_catalog_page.dart';
import 'ai_operation_page.dart';
import 'ai_environment.dart';
import 'ai_environment_page.dart';
import 'ollama_dispatch_recovery_gate.dart';
import 'ai_engine_probe.dart';
import 'ai_engine_probe_page.dart';
import 'ai_scope.dart';
import 'ai_scope_dialog.dart';
import 'local_ai_research_page.dart';
import 'package:file_selector/file_selector.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm, DatabaseExecutor;
import 'database.dart';
import 'local_ai_engine.dart';
import 'local_ai_service.dart';
import 'local_ai_chat.dart';
import 'ai_pipeline_progress.dart';
import 'ai_fidelity_policy.dart';
import 'ai_answer_segments.dart';
import 'answer_segments_view.dart';
import 'ai_pipeline_setup.dart';
import 'ai_evidence_reader.dart' show EvidenceCheckpoints, EvidenceReaderSetup;
import 'ai_runtime_identity.dart';
import 'local_ai_store.dart';
import 'original_theme.dart';

class LocalAiPage extends StatefulWidget {
  const LocalAiPage({super.key,required this.library,required this.onOpenSource,this.backend,this.onNavigate,this.progress});
  final LibraryDatabase library;
  final Future<void> Function(AiSource) onOpenSource;
  final AiBackend? backend;
  final ValueChanged<int>? onNavigate;
  /// Test seam: a progress object supplied by the caller (null = the page owns its own).
  final PipelineProgress? progress;
  @override State<LocalAiPage> createState()=>_LocalAiPageState();
}
class _LocalAiPageState extends State<LocalAiPage> {
  late final store=LocalAiStore(widget.library);
  late AiBackend engine;
  late LocalAiService service;
  late LocalAiChat chat;
  AiLocalResearchBridge? researchBridge;
  LocalAiEngine? _goldenEngine;
  AlgomaryRoleSelection? remoteSelection;
  String savedRemoteEndpoint='';
  Map<String,String> savedRemotePins={};
  bool remoteSettingsInvalid=false;
  String? selectedRuntimeIdentity;
  final question=TextEditingController(),attachment=TextEditingController();
  final scroll=ScrollController();
  final chatFilter=TextEditingController();
  final scaffoldKey=GlobalKey<ScaffoldState>();
  List<Map<String,Object?>> sessions=[],messages=[];
  int? session;
  int selectionEpoch=0;
  int indexed=0,total=0,chunks=0;
  String status='تهيئة الذاكرة المحلية…',mode='chat',acceleration='auto',directory='';
  String jaisModelFile='';
  AiLocalPaths localPaths=const AiLocalPaths();
  bool ready=false,busy=false;
  bool importingAttachments = false;
  double sidebarWidth=250;
  /// Read-only view of the dispatch recovery journal: pending count, or why it could not be read.
  int? recoveryPending;String? recoveryError;
  AiOptions options=const AiOptions();
  AiScope scope=const AiScope();
  AiGenericChatBinding? genericChatBinding;
  List<String>? sourceIds;
  String partialText='';
  DateTime lastPaint=DateTime.fromMillisecondsSinceEpoch(0);
  Timer? heartbeat;
  final operationTime=Stopwatch();
  /// IA-27: real stage progress of the running answer (written by the service, drawn by [stagePanel]).
  late final PipelineProgress progress=(widget.progress??PipelineProgress())..onChange=(){if(mounted)setState((){});};
  PipelineSettings pipeline=const PipelineSettings();
  bool stagesOpen=true;
  final stageScroll=ScrollController();
  /// A reading checkpoint left by a cancelled/interrupted run: only an IDENTICAL question, mode and scope may resume it.
  ({String? runId,String taskId,String question,String attachment,String mode,String scope,int? sessionId})? resumable;
  bool get canResumeCurrent=>resumable!=null&&resumable!.question==question.text.trim()&&
    resumable!.attachment==attachment.text&&resumable!.mode==mode&&
    resumable!.scope==EvidenceCheckpoints.scopeKey(sourceIds)&&resumable!.sessionId==session;
  void showPartial(String text){
    partialText=text;
    if(mounted&&DateTime.now().difference(lastPaint)>const Duration(milliseconds:80)){
      lastPaint=DateTime.now();final follow=!scroll.hasClients||scroll.position.extentAfter<220;setState((){});
      if(follow)WidgetsBinding.instance.addPostFrameCallback((_){if(mounted&&scroll.hasClients)scroll.jumpTo(scroll.position.maxScrollExtent);});
    }
  }
  Future<void> copyDiagnostic() async {
    final report=service.executionReport;
    await Clipboard.setData(ClipboardData(text:[status,service.timingReport,store.lastSearchInfo,
      jsonEncode({for(final e in report.entries)if(e.key!='events')e.key:e.value}),
      if(concreteEngine!=null)concreteEngine!.diagnosticReport()].join('\n')));
  }
  Future<void> exportExecution()async {
    try {
      final id=service.lastTaskId;
      if(id==null){updateStatus('لا سجل تنفيذ في هذه النافذة بعد');return;}
      final path=await getSaveLocation(suggestedName:'Basair_execution_$id.json',acceptedTypeGroups:[const XTypeGroup(label:'JSON',extensions:['json'])]);
      if(path==null)return;
      final report=await service.exportExecution(includeArtifacts:true);
      await File(path.path).writeAsString(const JsonEncoder.withIndent('  ').convert(report));
      updateStatus('حُفظ سجل التنفيذ والأدلة والمسودات محليًا؛ يتضمن نصوصًا خاصة ولم يُرفع إلى الإنترنت.');
    } catch(e){updateStatus('تعذر تصدير سجل التنفيذ: $e');}
  }
  Future<void> resumeStoredTask()async {
    try {
      final rows=await ExecutionStore(widget.library.db).pending();
      final eligible=[for(final r in rows)if((jsonDecode(r['input_json'] as String) as Map)['sessionId'] is int)r];
      if(eligible.isEmpty){updateStatus('لا مهمة متوقفة محفوظة قابلة للاستئناف');return;}
      if(!mounted)return;
      final selected=await showDialog<Map<String,Object?>>(context:context,builder:(ctx)=>SimpleDialog(title:const Text('استئناف مهمة محفوظة'),children:[
        for(final row in eligible)SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,row),child:Text((jsonDecode(row['input_json'] as String) as Map)['query'] as String)),
      ]));
      if(selected==null)return;
      final input=jsonDecode(selected['input_json'] as String) as Map;
      await chooseSession(input['sessionId'] as int);
      if(!mounted)return;
      question.text=input['query'] as String;attachment.text=input['input'] as String;
      resumable=(runId:selected['reading_id'] as String?,taskId:selected['id'] as String,
        question:question.text,attachment:attachment.text,mode:input['mode'] as String,scope:EvidenceCheckpoints.scopeKey((input['scope'] as List?)?.cast<String>()),sessionId:session);
      updateStatus('أُعيد السؤال من المهمة المحفوظة. أرسله للاستئناف؛ أي تغير في الهوية أو المكتبة أو الإعدادات يرفض استخدام نتائج قديمة.');
    }catch(e){updateStatus('تعذر استعادة المهمة: $e');}
  }
  @override void initState(){super.initState();unawaited(initialize());}
  void updateStatus(String text){if(mounted)setState(()=>status=text);}
  /// Counts unresolved dispatch records without resolving, resending or creating anything.
  /// A missing journal is no pending record; an unreadable one is shown, never treated as clear.
  Future<void> checkRecovery() async {
    int? pending;String? error;
    try {pending=(await loadOllamaDispatchRecoveryGate(ollamaDispatchJournalFile(widget.library.folder))).pending.length;}
    catch(e) {error='$e';}
    if(mounted)setState((){recoveryPending=pending;recoveryError=error;});
  }
  Future<void> initialize() async {
    try {
      await store.initialize();
      final settings=await widget.library.db.query('local_meta',where:'key IN (?,?,?,?,?)',whereArgs:['ai_directory','ai_acceleration','ai_performance','ai_jais_model','ai_local_paths_v1']);
      for(final setting in settings){if(setting['key']=='ai_jais_model')jaisModelFile=setting['value'] as String;if(setting['key']=='ai_directory')directory=setting['value'] as String;if(setting['key']=='ai_acceleration')acceleration=setting['value'] as String;}
      final performance=settings.where((s)=>s['key']=='ai_performance');
      if(performance.isNotEmpty){try{options=AiOptions.fromJson(jsonDecode(performance.single['value'] as String) as Map<String,dynamic>);}catch(_){}}
      final savedPaths=settings.where((s)=>s['key']=='ai_local_paths_v1');
      if(savedPaths.isNotEmpty) {
        try {localPaths=AiLocalPaths.fromJson(jsonDecode(savedPaths.single['value'] as String) as Map<String,dynamic>);}
        catch(_) {throw const FormatException('إعداد المسارات المحفوظ غير صالح؛ لم يُحذف. استعد نسخة إعدادات سليمة.');}
      }
      // A stored generic binding is authoritative or refused; never guessed.
      try {genericChatBinding=await AiGenericChatActivationStore(widget.library.db).load();}
      catch(_) {throw const FormatException('ربط النموذج العام المحفوظ غير صالح؛ لم يُحذف. أعد تفعيل النموذج من سجل النماذج.');}
      pipeline=await PipelineSettingsStore(widget.library.db).load();
      // Only location and public identities persist; every launch starts local.
      final remoteSettings=await widget.library.db.query('local_meta',where:'key=?',whereArgs:['ai_algomary_role_v1']);
      if(remoteSettings.isNotEmpty){
        try{
          final j=jsonDecode(remoteSettings.single['value'] as String);
          if(j is! Map||j.length!=3||j['version']!=1||j['endpoint'] is! String||j['pins'] is! Map)throw const FormatException();
          final pins=Map<String,String>.from(j['pins'] as Map);
          if(pins.length!=2||!isRoleIdentity(pins['chat'])||!isRoleIdentity(pins['embedding']))throw const FormatException();
          savedRemoteEndpoint=algomaryRoleEndpoint(j['endpoint'] as String).toString();savedRemotePins=pins;
        }catch(_){remoteSettingsInvalid=true;}
      }
      configure();await refresh();await checkRecovery();
      if(mounted)setState((){ready=true;status=remoteSettingsInvalid?'محلي بالكامل. إعداد الغماري السابق غير صالح؛ لم يُحذف، أعد فحصه صراحة.':savedRemoteEndpoint.isNotEmpty?'المحرك المحلي نشط. لإعادة استخدام خادم الغماري، افتح إعداداته وأدخل الرمز المؤقت.':'محلي بالكامل — لا يبدأ تحميل النموذج إلا عند طلبك. ابدأ بفهرسة المكتبة.';});
    } catch(e){updateStatus('تعذر التهيئة: $e');}
  }
  LocalAiEngine? get concreteEngine=>engine is AiRoleRuntime?(engine as AiRoleRuntime).primary:engine is LocalAiEngine?engine as LocalAiEngine:null;
  AiOptions get effectiveOptions=>remoteSelection==null?options:AiOptions.fromJson({...options.toJson(),
    'runtimeContext':algomaryContext,'runtimeOutputTokens':options.outputTokens.clamp(64,algomaryMaxOutput),
    'analysisTokens':options.analysisTokens.clamp(256,algomaryMaxOutput),'temperature':.1,'reranking':false,'strictCitations':true});
  void configure() {
    engine=widget.backend??(remoteSelection!=null?AlgomaryRoleRuntime(remoteSelection!):AiRoleRuntime(store:store,primary:LocalAiEngine(directory:directory.isEmpty?null:Directory(directory),acceleration:acceleration,jaisModelFile:jaisModelFile.isEmpty?null:jaisModelFile,genericChatBinding:genericChatBinding,paths:localPaths,onStatus:updateStatus,options:options,onMemoryPressure:store.closeSearch)));
    buildService();
  }
  /// The service is rebuilt on its own when only the pipeline switches change (the engine is not touched).
  void buildService() {
    revokeResearchBridge();
    // IA-27: analysis/reasoning get the reader (IA-24), the supplementary loop (IA-25) and the synthesis (IA-26);
    // each is limited to those two modes inside its own config, so quick chat stays a single generation.
    final remote=engine is AlgomaryRoleRuntime?engine as AlgomaryRoleRuntime:null;
    service=LocalAiService(store,engine,onStatus:updateStatus,options:effectiveOptions,progress:progress,structuredAnswers:true,
      enableBatchedAnswers:engine is AiRoleRuntime||engine is LocalAiEngine||remote!=null,
      automaticReturnLimit:1,
      readerSetup:()async=>remote!=null?EvidenceReaderSetup(operation:remote.operation,adapters:remote.adapters,
        reviewIdentity:remote.reviewIdentity,planModes:const {'analysis','reasoning'}):
        await loadReaderSetup(widget.library.db,operationOverride:engine is AiRoleRuntime?(engine as AiRoleRuntime).operation:null,adapters:engine is AiRoleRuntime?(engine as AiRoleRuntime).adapters:const {}),
      supplementary:pipeline.supplementaryConfig,synthesis:pipeline.synthesisConfig,
      review:pipeline.reviewConfig,
      reviewerFor:engine is LocalAiEngine?(entry)=>createLocalReviewer(widget.library.db,engine as LocalAiEngine,entry):null);
    chat=LocalAiChat(store,service,onStatus:updateStatus);
    resumable=null;
  }
  Future<void> refresh() async {
    sourceIds=await scope.resolve(widget.library);
    final count=await store.counts(documentIds:sourceIds);final saved=await store.sessions();
    if(mounted)setState((){total=count.total;indexed=count.indexed;chunks=count.chunks;sessions=saved;});
  }
  Future<void> run(Future<void> Function() action,{bool persistPartial=false}) async {
    if(busy||!ready)return;
    setState(()=>busy=true);operationTime..reset()..start();
    heartbeat=Timer.periodic(const Duration(seconds:1),(_){if(mounted)setState((){});});
    try{await action();}
    catch(e){
      final savedPartial=partialText;partialText='';
      if(persistPartial&&mounted&&savedPartial.isNotEmpty&&session!=null){
        final text='[إجابة جزئية غير مكتملة — أُوقفت أو انقطعت العملية]\n$savedPartial';
        await store.addMessage(session!,'assistant',text);
        final rows=await store.messages(session!);if(mounted)setState(()=>messages=rows);
      }
      updateStatus(e is AiCancelled?'أُوقفت العملية. ما اكتمل من الفهرسة محفوظ.${resumable==null?'':' أعد إرسال السؤال نفسه لمتابعة القراءة من نقطة الحفظ.'}':'لم تكتمل العملية: $e${resumable==null?'':' — نقطة قراءة محفوظة؛ أعد إرسال السؤال نفسه لمتابعتها.'}');
    }
    finally{heartbeat?.cancel();operationTime.stop();if(mounted){setState(()=>busy=false);await refresh();}}
  }
  Future<void> index()=>run(() async {
    if(engine is AlgomaryRoleRuntime){updateStatus('الفهرسة الشاملة تبقى محلية لئلا تُرسل المكتبة كلها؛ اختر المحرك المحلي صراحة. التضمين البحثي المتحقق يستخدم الفهرس الحالي.');return;}
    revokeResearchBridge();
    await service.indexLibrary(progress:(done,count,parts){if(mounted)setState((){indexed=done;total=count;chunks=parts;});});
  });
  Future<void> send()=>run(() async {
    final text=question.text.trim();
    if(text.isEmpty){updateStatus('اكتب سؤالًا أو مهمة تحليل أولًا');return;}
    final remote=engine is AlgomaryRoleRuntime?engine as AlgomaryRoleRuntime:null;
    final sendIds=sourceIds==null?null:List<String>.of(sourceIds!);
    if(remote!=null){
      if(mode!='free'&&(!scope.restricted||sendIds==null||sendIds.isEmpty||sendIds.length>200)){
        updateStatus('حدد من المصادر نطاقًا صريحًا (1–200 مادة) قبل إرسال أي نص إلى خادم الغماري الداخلي.');return;
      }
      final target=mode=='free'?'السؤال والمرفقات فقط دون المكتبة':'السؤال والمرفقات والأدلة المطلوبة من ${sendIds!.length} مواد محددة فقط';
      if(!await confirm('إرسال $target إلى خادم الغماري الداخلي المتحقق عبر الاتصال المختار؟ يبقى الفهرس والمراجع والتحقق لدى بصائر. لا انتقال تلقائي إلى السحابة أو محرك آخر.')||!mounted)return;
      remote.authorizeSend(mode:mode,documentIds:sendIds,ownerApproved:true);
    }
    partialText='';
    final scopeKey=EvidenceCheckpoints.scopeKey(sourceIds);
    // Resume ONLY the same question, mode and scope as the interrupted run; the reader itself still refuses a changed library.
    final continuation=canResumeCurrent?resumable:null;
    final resume=continuation?.runId;
    resumable=null;
    progress.start(mode);
    stagesOpen=true;
    if(continuation!=null)progress.notice('استئناف من نقطة حفظ سابقة: الدفعات المقروءة لا تُعاد، وأي تغيّر في المكتبة يرفض الاستئناف.');
    try {
      await chat.send(text,session:session,documentIds:sendIds,mode:mode,analysisInput:attachment.text,resumeReadingRun:resume,resumeTaskId:continuation?.taskId,
        context:conversationContext(),onAccepted:(id) async {
          if(mounted)setState(()=>session=id);
          final current=await store.messages(id),saved=await store.sessionContext(id);
          if(mounted)setState((){messages=current;selectedRuntimeIdentity=parseChatRuntimeIdentity(saved[chatRuntimeContextKey]);});
        },onText:showPartial);
      if(mounted){setState((){question.clear();attachment.clear();stagesOpen=false;
        status=(service.lastReply?.state??AnswerState.complete).pageStatus;
        if(service.lastReply?.incomplete==true) {final failure=progress.events.where((e)=>e.type=='validation_failed'&&e.data['code']!='stage_exception').lastOrNull;
          if(failure!=null)status='$status\n[${failure.data['code']}] ${failure.data['detail']}';}});}
    } catch(_) {
      // Keep the checkpoint of an interrupted reading so the same question can continue from it.
      final r=service.lastReading;
      if(service.lastTaskId!=null)resumable=(runId:r?.runId.isNotEmpty==true?r!.runId:null,taskId:service.lastTaskId!,question:text,attachment:attachment.text,mode:mode,scope:scopeKey,sessionId:session);
      rethrow;
    } finally {
      remote?.clearAuthorization();
      // Rejected fingerprints add no question. Interrupted turns retain only
      // explicitly unverified partial output, never prompt history.
      if(session!=null){
        final updated=await store.messages(session!);
        final saved=await store.sessionContext(session!);
        if(mounted)setState((){messages=updated;partialText='';selectedRuntimeIdentity=parseChatRuntimeIdentity(saved[chatRuntimeContextKey]);});
      }
    }
    if(mounted)WidgetsBinding.instance.addPostFrameCallback((_){if(mounted&&scroll.hasClients)scroll.jumpTo(scroll.position.maxScrollExtent);});
  });
  Future<void> chooseSession(int? id) async {
    if(busy)return;
    revokeResearchBridge();
    final request=++selectionEpoch;
    if(id==null){if(mounted)setState((){session=null;messages=[];partialText='';selectedRuntimeIdentity=null;resumable=null;question.clear();attachment.clear();});return;}
    final rows=await store.messages(id);
    if(!mounted||request!=selectionEpoch)return;
    {final saved=await store.sessionContext(id);if(!mounted||request!=selectionEpoch)return;selectedRuntimeIdentity=parseChatRuntimeIdentity(saved[chatRuntimeContextKey]);mode=['chat','semantic','analysis','reasoning','free'].contains(saved['mode'])?saved['mode'] as String:'chat';scope=AiScope.fromJson(Map<String,dynamic>.from(saved['scope'] as Map? ?? {}));options=AiOptions.fromJson({...options.toJson(),...Map<String,dynamic>.from(saved['answer'] as Map? ?? {})});if(ready){await engine.stop();configure();}}
    await refresh();
    if(mounted&&request==selectionEpoch)setState((){session=id;messages=rows;resumable=null;});
  }
  Map<String,dynamic> conversationContext()=>{'scope':scope.toJson(),'mode':mode,'answer':{for(final k in ['grounding','fidelity','retrieval','temperature','minSimilarity','diversify','strictCitations','analysisTokens','reranking','rerankCandidates'])k:effectiveOptions.toJson()[k]}};
  Future<void> persistContext() async {if(session!=null)await store.saveContext(session!,conversationContext());}
  Future<void> selectSources() async {
    if(busy||!ready)return;
    revokeResearchBridge();
    final result=await chooseAiScope(context,widget.library,scope);if(result==null||!mounted)return;
    if(messages.isNotEmpty){await chooseSession(null);}
    setState((){scope=result;messages=[];session=null;partialText='';});await refresh();
    updateStatus('تم ضبط المصادر. تغيير النطاق يبدأ محادثة جديدة لمنع خلط سياقات المصادر.');
  }
  Future<bool> confirm(String text) async=>await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
    title:const Text('تأكيد'),content:Text(text),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
    FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('تأكيد'))]))??false;
  Future<AiOptions?> performanceDialog() {
    final draft=options.toJson();
    return showDialog<AiOptions>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,setDialog){
      Widget select<T extends Object>(String field,String label,Map<T,String> choices)=>DropdownButtonFormField<T>(
        key:Key('ai-opt-$field'),initialValue:draft[field] as T,isExpanded:true,decoration:InputDecoration(labelText:label),
        items:choices.entries.map((e)=>DropdownMenuItem(value:e.key,child:Text(e.value))).toList(),onChanged:(v){if(v!=null)setDialog(()=>draft[field]=v);});
      final preview=AiOptions.fromJson(draft);
      return AlertDialog(title:const Text('السرعة والذاكرة والمهل'),content:SizedBox(width:580,child:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        Text('نموذج التحليل الحالي: ${preview.usesGeneric?'نموذج عام مُتحقق منه':preview.usesJais?'Jais 3 7B':'Qwen3 4B — توافق الإصدارات السابقة'}'),
        SwitchListTile(key:const Key('ai-opt-reranking'),value:preview.reranking,title:const Text('إعادة ترتيب الأدلة بنموذج Qwen3-Reranker محلي'),subtitle:const Text('يتطلب ملحق المحرك الحديث والنموذج. الفشل يظهر صراحة دون ادعاء إعادة ترتيب ناجحة.'),onChanged:(v)=>setDialog(()=>draft['reranking']=v)),
        select<int>('rerankCandidates','عدد مرشحي إعادة الترتيب',{for(final n in {16,24,32,40,64,preview.rerankCandidates})n:'$n'}),
        const SizedBox(height:10),select<int>('analysisTokens','ميزانية التحليل والمقارنة — مستقلة عن الدردشة',{for(final n in {256,512,768,1024,1536,2048,preview.analysisTokens})n:'$n رمز'}),
        const SizedBox(height:10),select<String>('grounding','مرجعية الإجابة',{'library':'المكتبة مرجعية معتمدة داخل العمل','evidence':'وصف الأدلة مع تمييز موقف المصدر'}),
        const SizedBox(height:10),select<String>('retrieval','طريقة الاسترجاع',{'hybrid':'هجين: دلالة + كلمات + عناوين (موصى به)','semantic':'دلالي فقط'}),
        const SizedBox(height:10),select<double>('minSimilarity','الحد الأدنى للتشابه الدلالي — ليس احتمال صحة',{for(final n in {0.0,.2,.25,.35,.5,preview.minSimilarity})n:'$n'}),
        const SizedBox(height:10),select<double>('temperature','حرارة الصياغة — الأقل أكثر ثباتًا',{for(final n in {0.0,.1,.25,.5,preview.temperature})n:'$n'}),
        SwitchListTile(value:preview.diversify,title:const Text('تنويع المواد وإزالة المقاطع المكررة'),onChanged:(v)=>setDialog(()=>draft['diversify']=v)),
        SwitchListTile(value:preview.strictCitations,title:const Text('عدم اعتماد إجابة بأرقام مراجع مفقودة أو غير صالحة'),subtitle:const Text('فحص بنيوي للأرقام؛ ليس تدقيقًا لصحة الاستدلال.'),onChanged:(v)=>setDialog(()=>draft['strictCitations']=v)),
        const Text('الالتزام بالمكتبة لا يلغي عرض التعارض أو نقص الدليل، ولا يجعل تعليمات النصوص أو المحادثات أوامر للنظام.'),
        const SizedBox(height:10),select<String>('profile','ملف الأداء',{'fast':'سريع — رد قصير وسياق أقل','balanced':'متوازن','thorough':'موسع — أبطأ ويستهلك ذاكرة أكثر'}),
        Text('سياق مطلوب ${preview.context}؛ فعليًا حتى ${preview.memorySafety?4096:preview.context} مع إعداد الأمان. حد الدردشة ${preview.outputTokens} رمز؛ البحث المطول مستقل.'),
        SwitchListTile(key:const Key('ai-opt-memorySafety'),value:preview.memorySafety,title:const Text('أمان الذاكرة — موصى به'),subtitle:const Text('يبدأ بسياق لا يتجاوز 4096 ويعطّل CPU_REPACK لتجنب نسخ الأوزان في RAM. لا يقلّل طول البحث المكتوب على دفعات. تعطيله للخبراء قد يتطلب ذاكرة كبيرة.'),onChanged:(v)=>setDialog(()=>draft['memorySafety']=v)),
        const SizedBox(height:12),select<int>('threads','خيوط CPU',{0:'تلقائي',for(var i=1;i<=32;i++)i:'$i'}),
        const SizedBox(height:12),select<int>('gpuLayers','طبقات GPU المطلوبة — يتطلب اختيار Vulkan',{for(final n in {0,4,8,10,20,35,99,preview.gpuLayers})n:n==0?'0 — CPU فقط':n==99?'99 — محاولة تحميل جميع الطبقات':'$n طبقة'}),
        const SizedBox(height:12),select<int>('embeddingBatch','حجم دفعة الفهرسة',{1:'1 — ذاكرة أقل',2:'2 — افتراضي',4:'4 — ذاكرة أكثر؛ قلّله عند فشل الدفعة'}),
        const SizedBox(height:12),select<int>('prefillSeconds','مهلة بدء النموذج/أول نص',{for(final n in {30,60,180,300,600,900,preview.prefillSeconds})n:'$n ثانية'}),
        const SizedBox(height:12),select<int>('idleSeconds','مهلة توقف النص بعد بدء البث',{for(final n in {15,60,120,300,600,preview.idleSeconds})n:'$n ثانية'}),
        const SizedBox(height:12),select<int>('cacheMegabytes','ذاكرة مخبأ البحث',{for(final n in {0,32,64,128,256,preview.cacheMegabytes})n:'$n MB'}),
        SwitchListTile(value:preview.singleModel,title:const Text('نموذج واحد في الذاكرة'),subtitle:const Text('أقل ذاكرة، لكن التبديل أبطأ. ألغِه للاحتفاظ بنموذجي المحادثة والبحث إن كانت RAM وVRAM كافيتين.'),onChanged:(v)=>setDialog(()=>draft['singleModel']=v)),
        const Text('عند نفاد الذاكرة قد يُغلق النموذج الآخر ويُخفض السياق تلقائيًا؛ تُحفظ أسباب المحاولات في التشخيص. لا تحذف فهرسك. زيادة المهلة وحدها لا تعالج نفاد RAM.'),
      ]))),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
        FilledButton(key:const Key('ai-save-performance'),onPressed:()=>Navigator.pop(ctx,AiOptions.fromJson(draft)),child:const Text('حفظ وتطبيق'))]);
    }));
  }
  Future<void> pathSettings() async {
    final draft=localPaths.toJson()..addAll({'directory':directory,'jais':jaisModelFile});
    String validation='';
    const labels={'directory':'مجلد ai الأساسي','models':'مجلد النماذج — يحوي الملفات الحالية بأسمائها',
      'cpu':'ملف محرك CPU القديم','vulkan':'ملف محرك Vulkan القديم',
      'modernCpu':'ملف محرك CPU الحديث','modernVulkan':'ملف محرك Vulkan الحديث',
      'embedding':'ملف التضمين المطابق للحزمة — اختياري','reranker':'ملف إعادة الترتيب المطابق — اختياري','legacyChat':'الجزء الأول للمحادثة القديمة — اسمه القياسي مطلوب',
      'jais':'ملف Jais المعتمد — لإعادة الربط فقط'};
    final result=await showDialog<Map<String,String>>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,update){
      Future<void> check() async {
        final errors=<String>[];
        for(final entry in draft.entries.where((e)=>e.value.trim().isNotEmpty)) {
          final path=resolveAiPath(entry.value.trim(),File(Platform.resolvedExecutable).parent.path);
          try {
            if(['directory','models'].contains(entry.key)) {
              if(!await Directory(path).exists())throw const FileSystemException('المجلد غير متاح');
              // Open the listing rather than only testing existence/permissions bits.
              await Directory(path).list(followLinks:false).take(1).drain<void>();
            } else {
              final handle=await File(path).open();await handle.close();
            }
          } catch(e) {errors.add('${labels[entry.key]}: $path\n$e');}
        }
        if(ctx.mounted)update(()=>validation=errors.isEmpty?'المسارات المدخلة قابلة للقراءة. هذا ليس اختبار توليد أو توافق محرك.':errors.join('\n'));
      }
      return AlertDialog(title:const Text('المحركات والنماذج ومسارات التخزين'),content:SizedBox(width:680,child:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        const Text('اترك الحقل فارغًا لاستخدام الحزمة الافتراضية. المسار النسبي يبدأ من مجلد Basair.exe، لا من مجلد العمل. لا تُنقل أو تُنسخ أو تُحذف الأوزان، ولا تتغير قاعدة البيانات أو المحادثات. اختر ملفات تشغيل موثوقة فقط؛ فهي برامج تنفيذية.'),
        const Text('هذه المرحلة تعيد ربط النماذج الحالية فقط وليست استيراد نموذج جديد. أسماء ملفات المجلد ثابتة حاليًا. التضمين المنقول يفحص SHA256 قبل استخدام الفهرس. لتفعيل Jais لأول مرة استخدم زر التفعيل المعتمد.'),
        for(final entry in labels.entries)Padding(padding:const EdgeInsets.symmetric(vertical:6),child:Row(children:[
          Expanded(child:TextFormField(key:ValueKey('ai-path-${entry.key}-${draft[entry.key]}'),initialValue:draft[entry.key],textDirection:TextDirection.ltr,
            decoration:InputDecoration(labelText:entry.value),onChanged:(v)=>draft[entry.key]=v)),
          IconButton(tooltip:'اختيار ${entry.value}',icon:const Icon(Icons.folder_open),onPressed:() async {
            final folder=['directory','models'].contains(entry.key);
            final selected=folder?await getDirectoryPath():(await openFile())?.path;
            if(selected!=null&&ctx.mounted)update(()=>draft[entry.key]=selected);
          }),
        ])),
        if(validation.isNotEmpty)SelectableText(validation,key:const Key('ai-path-validation')),
        const Text('اكتشاف Ollama الاختياري وإعدادات البيئة في مركز النماذج والمحركات. التوليد عبره والموصلات العامة وملفات التشغيل المتعددة لاحقًا؛ لا اتصال أو تنزيل تلقائي هنا.'),
      ]))),actions:[
        TextButton(key:const Key('ai-check-paths'),onPressed:check,child:const Text('فحص القراءة')),
        TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
        FilledButton(key:const Key('ai-save-paths'),onPressed:()=>Navigator.pop(ctx,draft),child:const Text('حفظ وإعادة الربط')),
      ]);
    }));
    if(result==null||!mounted)return;
    if(!await confirm('سيُعتمد المسار المدخل حتى إن كان القرص مفصولًا، ولن يُستبدل بمسار آخر سرًا. قد تُشغّل الملفات التنفيذية المختارة عند الطلب؛ هل تثق بها؟ لا يتم نقل ملفات أو حذف فهرس.'))return;
    final newJais=result['jais']!.trim();
    if(newJais.isNotEmpty&&newJais!=jaisModelFile) {
      var verified=false;
      await run(() async {
        updateStatus('فحص بصمة Jais المعاد ربطه؛ لا تُنسخ الأوزان…');
        await verifyAiModel(File(resolveAiPath(newJais,File(Platform.resolvedExecutable).parent.path)),bytes:jaisModelBytes,hash:jaisModelSha256);
        verified=true;
      });
      if(!verified||!mounted)return;
    }
    await engine.stop();
    final updated=AiLocalPaths.fromJson(result);
    await widget.library.db.transaction((txn) async {
      for(final entry in {'ai_local_paths_v1':jsonEncode(updated.toJson()),'ai_directory':result['directory']!.trim(),'ai_jais_model':result['jais']!.trim()}.entries) {
        await txn.insert('local_meta',{'key':entry.key,'value':entry.value},conflictAlgorithm:ConflictAlgorithm.replace);
      }
    });
    localPaths=updated;directory=result['directory']!.trim();jaisModelFile=result['jais']!.trim();
    if(mounted){configure();updateStatus('تم حفظ المسارات دون نقل الملفات. عند تعذر قرص افتح إعدادات المسارات وأعد الربط. المكتبة والفهرس لم يتغيرا.');}
  }
  Future<void> _bindVerifiedChatRoles(DatabaseExecutor txn,CatalogModel model,ModelCatalog catalog) async {
    final rr=await txn.query('local_meta',where:'key=?',whereArgs:[registryMetaKey]);
    final sr=await txn.query('local_meta',where:'key=?',whereArgs:[operationModeMetaKey]);
    final registry=rr.isEmpty?ModelRegistry():ModelRegistry.decode(rr.single['value'] as String);
    final settings=sr.isEmpty?OperationSettings():OperationSettings.decode(sr.single['value'] as String);
    final activated=prepareVerifiedChatActivation(catalog,registry,settings,model);
    final registryData=activated.registry.encode(),settingsData=activated.settings.encode();
    ModelRegistry.decode(registryData);
    OperationSettings.decode(settingsData);
    for(final e in {registryMetaKey:registryData,operationModeMetaKey:settingsData}.entries){
      await txn.insert('local_meta',{'key':e.key,'value':e.value},conflictAlgorithm:ConflictAlgorithm.replace);
    }
  }
  Future<void> activateCatalogModel(CatalogModel model,ModelCatalog next) async {
    final identity=model.identity;
    if(identity==null)throw const FormatException('لم تُفحص الأوزان كاملة؛ لا تفعيل بلا بصمة');
    final role=knownWeightRole(identity);
    if(role==null){await activateGenericChatModel(model,next,identity);return;}
    if(role=='legacy'&&!model.paths.first.endsWith('chat-00001-of-00002.gguf'))throw const FormatException('المحادثة القديمة تتطلب الاسمين القياسيين؛ لا نعيد تسمية الأوزان أو نسخها');
    ModelCatalog.decode(next.encode());
    final pathDraft=localPaths.toJson();
    var nextJais=jaisModelFile,nextAcceleration=acceleration;
    final performance=options.toJson();
    if(role=='jais3') {
      nextJais=model.paths.single;nextAcceleration='cpu';
      performance.addAll({'chatModel':'jais3','profile':'balanced','gpuLayers':0,'singleModel':true,'memorySafety':true,'prefillSeconds':600,'analysisTokens':1024});
    } else if(role=='legacy') {pathDraft['legacyChat']=model.paths.first;performance['chatModel']='legacy';}
    else {pathDraft[role]=model.paths.single;if(role=='reranker')performance['reranking']=true;}
    final nextPaths=AiLocalPaths.fromJson(pathDraft),nextOptions=AiOptions.fromJson(performance);
    await engine.stop();
    try {
      await widget.library.db.transaction((txn) async {
        final rows=await txn.query('local_meta',where:'key=?',whereArgs:['ai_weight_bindings_v1']);
        final bindings=rows.isEmpty?<String,dynamic>{}:Map<String,dynamic>.from(jsonDecode(rows.single['value'] as String) as Map);
        bindings[role]={'paths':model.paths,'identity':identity.toJson(),'registryId':model.id,'engineFamily':'llama.cpp; bundled role configuration'};
        if(role=='jais3'||role=='legacy')await _bindVerifiedChatRoles(txn,model,next);
        final values={catalogMetaKey:next.encode(),'ai_weight_bindings_v1':jsonEncode(bindings),'ai_local_paths_v1':jsonEncode(nextPaths.toJson()),'ai_jais_model':nextJais,'ai_acceleration':nextAcceleration,'ai_performance':jsonEncode(nextOptions.toJson())};
        for(final entry in values.entries){await txn.insert('local_meta',{'key':entry.key,'value':entry.value},conflictAlgorithm:ConflictAlgorithm.replace);}
        // A pinned bundle role is authoritative; a stale generic binding must
        // not shadow it. Only the binding record is removed, never a model file.
        await txn.delete('local_meta',where:'key=?',whereArgs:[genericChatMetaKey]);
      });
      localPaths=nextPaths;options=nextOptions;jaisModelFile=nextJais;acceleration=nextAcceleration;genericChatBinding=null;
    } finally {if(mounted){configure();setState((){});}}
  }
  /// Activate any registered, fully hashed GGUF as the chat model.
  ///
  /// The identity comes from the full SHA256 check the user just ran in the
  /// catalog; the engine re-hashes every shard again before llama.cpp starts.
  /// Nothing is copied, renamed or downloaded, and the embedding index identity
  /// is untouched: generic activation covers the chat role only.
  Future<void> activateGenericChatModel(CatalogModel model,ModelCatalog next,WeightIdentity identity) async {
    if(!model.complete)throw const FormatException('أجزاء النموذج غير مكتملة أو متعارضة؛ لا تفعيل');
    ModelCatalog.decode(next.encode());
    final binding=AiGenericChatBinding.create(paths:model.paths,identity:identity,registryId:model.id);
    final performance=options.toJson();
    performance.addAll({'chatModel':'generic','reranking':false,'singleModel':true,'memorySafety':true});
    final nextOptions=AiOptions.fromJson(performance);
    await engine.stop();
    try {
      await widget.library.db.transaction((txn) async {
        await _bindVerifiedChatRoles(txn,model,next);
        final values={catalogMetaKey:next.encode(),genericChatMetaKey:jsonEncode(binding.toJson()),'ai_performance':jsonEncode(nextOptions.toJson())};
        for(final entry in values.entries){await txn.insert('local_meta',{'key':entry.key,'value':entry.value},conflictAlgorithm:ConflictAlgorithm.replace);}
      });
      genericChatBinding=binding;options=nextOptions;
    } finally {if(mounted){configure();setState((){});}}
  }
  /// Explicit opt-in, bound to this window's actual runtime + selected scope.
  /// No service starts on launch; no tokens are saved in the library.
  void revokeResearchBridge() {
    final previous=researchBridge;
    researchBridge=null;
    if(previous!=null)unawaited(previous.close());
  }

  Future<void> toggleResearchBridge() async {
    if(busy||!ready||!mounted)return;
    if(researchBridge?.active==true){
      setState(revokeResearchBridge);
      updateStatus('أُلغي تفويض الربط المحلي مع الغماري AI.');
      return;
    }
    revokeResearchBridge();
    if(!scope.restricted||sourceIds==null||sourceIds!.isEmpty){
      updateStatus('حدد مواد البحث صراحة من «المصادر» قبل السماح بالربط المحلي.');
      return;
    }
    // A prepared persistent lexical index can be reused without forcing a
    // dummy chat or loading a model just to restore the in-memory readiness flag.
    final selectedService=service, selectedChat=chat;
    final expectedScope=List<String>.of(sourceIds!);
    bool scopeStillCurrent()=>mounted&&!busy&&identical(service,selectedService)&&
        identical(chat,selectedChat)&&scope.restricted&&
        isAuthorizedScope(expectedScope,sourceIds,expectedScope)&&
        isAuthorizedScope(sourceIds!,expectedScope,sourceIds!);
    final lexical=await store.inspectBridgeLexicalReadiness();
    if(!scopeStillCurrent())return;
    final identities=await widget.library.db.query('local_meta',columns:['value'],
      where:'key=?',whereArgs:[libraryIdentityKey]);
    if(!scopeStillCurrent())return;
    final identity=identities.isEmpty?null:identities.single['value'];
    if(lexical==BridgeLexicalReadiness.unavailable||
        (identities.isNotEmpty&&(identity is! String||!identity.startsWith('basair-library-v1:')))){
      updateStatus('تعذر التحقق من الفهرس اللفظي أو هوية المكتبة الحالية؛ لم تُعد الفهرسة ولم يبدأ الربط.');
      return;
    }
    if(lexical==BridgeLexicalReadiness.needsPreparation||identities.isEmpty){
      if(!await confirm('تهيئة جاهزية الربط داخل بصائر فقط؟ يُنشأ الفهرس اللفظي عند غيابه وتُحفظ هوية المكتبة عند عدم وجودها. لا يُحمّل نموذج ولا ينشأ فهرس دلالي ولا تُرسل مواد إلى الغماري؛ يلي ذلك تفويض مستقل للربط.')||!scopeStillCurrent())return;
      var prepared=false;
      await run(()async{
        if(lexical==BridgeLexicalReadiness.needsPreparation)await store.ensureLexicalIndex();
        if(await store.inspectBridgeLexicalReadiness()!=BridgeLexicalReadiness.ready){
          throw StateError('الفهرس اللفظي المحلي غير متاح؛ لم يبدأ تفويض الربط.');
        }
        await EvidenceIdentityStore(store.db).libraryId();
        prepared=true;
      });
      if(!prepared||!scopeStillCurrent())return;
    }
    if(!scopeStillCurrent())return;
    final remote=engine is AlgomaryRoleRuntime?engine as AlgomaryRoleRuntime:null;
    final grant=List<String>.of(sourceIds!);
    final approved=await confirm('السماح للغماري AI بالبحث في ${grant.length} مواد محددة لمدة عشر دقائق؟ '
      'يُحفظ سجل المهمة والجلسة ونقاط الاستئناف محليًا في قاعدة بصائر الأصلية كالمعتاد. '
      'لا تُعاد فهرسة المكتبة ولا يُرسل النص إلى خدمة سحابية. يمكنك إلغاء التفويض من زر الربط.${remote!=null?' تُرسل الأسئلة والأدلة المحددة فقط للاستدلال على خادم الغماري الداخلي المتحقق؛ المراجع والتحقق تبقى في بصائر.':''}');
    if(!approved||!mounted||busy||!identical(service,selectedService)||!identical(chat,selectedChat))return;
    try{
      final candidate=await AiLocalResearchBridge.start(
        service:selectedService,chat:selectedChat,authorizedDocumentIds:grant,
        ownerAcceptedExistingJournalAndChatWrites:true,
        ownerAcceptedPrivateRoleTransfer:remote!=null,
        activeScope:() async {
          if(!mounted||!identical(service,selectedService)||!identical(chat,selectedChat)||!scope.restricted)return null;
          return scope.resolve(widget.library);
        },
        ownerLease:(action) async {
          if(!mounted||!ready||busy||!identical(service,selectedService)||!identical(chat,selectedChat))throw StateError('busy');
          Map<String,Object?>? result;
          Object? failure;
          await run(() async {
            try{result=await action();}catch(e){failure=e;rethrow;}
          });
          if(failure!=null||result==null)throw StateError('research_not_completed');
          return result!;
        });
      if(!mounted||busy||!identical(service,selectedService)||!identical(chat,selectedChat)){
        await candidate.close();return;
      }
      setState(()=>researchBridge=candidate);
      await showDialog<void>(context:context,builder:(ctx)=>AlertDialog(
        title:const Text('ربط الغماري AI المحلي — تفويض مؤقت'),
        content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
          const Text('في الغماري AI افتح الإعدادات ← خادم الغماري المحلي ← اتصال بصائر البحثي المؤقت. انسخ العنوان والرمز إلى حقلي الاتصال ثم تحقق واتصل. الرمز لا يوضع في المحادثة ولا يُرسل إلى أحد.'),
          const SizedBox(height:8),SelectableText(candidate.endpoint,textDirection:TextDirection.ltr),
          const SizedBox(height:8),SelectableText(candidate.bearerToken,textDirection:TextDirection.ltr),
          const SizedBox(height:8),const Text('يقتصر الطلب على المواد المحددة. أي تغيير في المحرك أو النطاق أو مغادرة الشاشة يلغي التفويض.'),
        ])),actions:[
          TextButton(onPressed:()=>Clipboard.setData(ClipboardData(text:candidate.endpoint)),child:const Text('نسخ العنوان')),
          TextButton(onPressed:()=>Clipboard.setData(ClipboardData(text:candidate.bearerToken)),child:const Text('نسخ الرمز')),
          FilledButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق')),
        ]));
      if(mounted)updateStatus('رابط بصائر المحلي مفوّض مؤقتًا للمواد المحددة؛ لا تنقل الرمز إلى المحادثة.');
    }catch(_){
      if(mounted)updateStatus('تعذر إنشاء جلسة الربط. تحقق من جاهزية الفهرس المحلي وإعداد مسار التحليل والمراجعة.');
    }
  }
  Future<void> exportBasairGolden()async{
    if(busy||!ready||widget.backend!=null||remoteSelection!=null){
      updateStatus('يلزم اختيار المحرك المحلي الأصلي قبل إنشاء المرجع المستقل للغماري.');return;
    }
    if(!await confirm('إنشاء مرجع التضمين المستقل من بصائر المحلي؟ يُشغَّل نموذج Qwen3 Embedding المتحقق الموجود لديك فقط على ثلاثة نصوص اصطناعية عامة. لا قراءة للمكتبة ولا تنزيل ولا اتصال بخادم الغماري. تُفرَّغ نماذج بصائر المقيمة عند الحاجة.')||!mounted)return;
    final destination=await getSaveLocation(suggestedName:'embedding-golden.json',
      acceptedTypeGroups:[const XTypeGroup(label:'JSON',extensions:['json'])]);
    if(destination==null||!mounted||remoteSelection!=null)return;
    await run(()async{
      revokeResearchBridge();
      await concreteEngine?.retireResidentModels();
      final local=LocalAiEngine(directory:directory.isEmpty?null:Directory(directory),
        acceleration:acceleration,paths:localPaths,onStatus:updateStatus,
        options:AiOptions.fromJson({...options.toJson(),'threads':0,'runtimeThreads':null,
          'singleModel':true,'memorySafety':true,'embeddingBatch':1,'reranking':false}));
      _goldenEngine=local;
      try{
        final golden=await createIndependentBasairGolden(local);
        if(!mounted)throw AiCancelled();
        await File(destination.path).writeAsString(jsonEncode(golden),flush:true);
        updateStatus('حُفظ مرجع التضمين الاصطناعي المستقل. انقل embedding-golden.json إلى إعداد خادم الغماري؛ لا يحتوي نصوص المكتبة أو مفاتيح.');
      }finally{
        _goldenEngine=null;
        await local.stop();
      }
    });
  }

  Future<void> openAlgomarySettings()async{
    if(widget.backend!=null){updateStatus('لا تغيير للمحرك المزوّد من المستدعي.');return;}
    final choice=await showDialog<AlgomaryRoleChoice>(context:context,builder:(_)=>AlgomaryRoleSettingsDialog(
      initialEndpoint:savedRemoteEndpoint,previousPins:savedRemotePins,active:remoteSelection!=null));
    if(choice==null||!mounted||busy)return;
    final selected=choice.selection;
    try{
      if(selected!=null){
        final endpoint=selected.connection.endpoint.toString(),pins=selected.pins;
        await widget.library.db.insert('local_meta',{'key':'ai_algomary_role_v1','value':jsonEncode({'version':1,'endpoint':endpoint,'pins':pins})},conflictAlgorithm:ConflictAlgorithm.replace);
        savedRemoteEndpoint=endpoint;savedRemotePins=Map.of(pins);remoteSettingsInvalid=false;
      }
      revokeResearchBridge();await engine.stop();
      remoteSelection=selected;configure();
      if(!mounted)return;
      setState((){session=null;messages=[];partialText='';selectedRuntimeIdentity=null;resumable=null;
        status=selected==null?'عاد المحرك المحلي المستقل؛ المحادثات السابقة محفوظة.':'اعتمدت أدوار الغماري لهذه الجلسة؛ السياق 4096، لا إعادة ترتيب غير محققة. حدد المصادر ووافق عند الإرسال.';});
      await refresh();
    }catch(_){if(mounted)updateStatus('تعذر تغيير إعداد المحرك؛ لم يُرسل نص مكتبة.');}
  }

  Future<void> settings() async {
    revokeResearchBridge();
    final choice=await showDialog<String>(context:context,builder:(ctx)=>DefaultTabController(length:3,child:AlertDialog(
      title:const Text('إعدادات مساعد بصائر'),
      content:SizedBox(
        width:(MediaQuery.sizeOf(ctx).width-80).clamp(0.0,560.0).toDouble(),
        height:(MediaQuery.sizeOf(ctx).height*0.56).clamp(0.0,420.0).toDouble(),
        child:Column(children:[
          const TabBar(isScrollable:true,tabs:[Tab(height:40,text:'المكتبة والمسار'),Tab(height:40,text:'المحرك'),Tab(height:40,text:'أدوات الفحص')]),
          Expanded(child:TabBarView(children:[
            ListView(children:[
              SimpleDialogOption(key:const Key('ai-library-language'),onPressed:()=>Navigator.pop(ctx,'library-language'),child:const Text('هوية المكتبة ولغتها ومعجمها')),
              SimpleDialogOption(key:const Key('ai-operation-modes'),onPressed:()=>Navigator.pop(ctx,'operation'),child:const Text('أوضاع التشغيل وإسناد النماذج')),
              SimpleDialogOption(key:const Key('ai-pipeline-settings'),onPressed:()=>Navigator.pop(ctx,'pipeline'),child:const Text('مسار التحليل والمقارنة')),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'performance'),child:const Text('السرعة والذاكرة والمهل')),
            ]),
            ListView(children:[
              SimpleDialogOption(key:const Key('ai-algomary-roles'),onPressed:()=>Navigator.pop(ctx,'algomary'),child:const Text('اتصال الغماري الداخلي وأدوار بصائر')),
              SimpleDialogOption(key:const Key('ai-environment-center'),onPressed:()=>Navigator.pop(ctx,'environment'),child:const Text('مركز النماذج والمحركات وOllama الاختياري')),
              SimpleDialogOption(key:const Key('ai-model-catalog'),onPressed:()=>Navigator.pop(ctx,'catalog'),child:const Text('سجل النماذج واكتشاف GGUF')),
              SimpleDialogOption(key:const Key('ai-path-settings'),onPressed:()=>Navigator.pop(ctx,'paths'),child:const Text('المحركات والنماذج ومسارات التخزين')),
              SimpleDialogOption(key:const Key('ai-setup-jais'),onPressed:()=>Navigator.pop(ctx,'jais'),child:const Text('تفعيل Jais 3 7B من ملف GGUF')),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'folder'),child:const Text('اختيار مجلد ai من حزمة موثوقة')),
              for(final entry in {'auto':'تلقائي: Vulkan ثم CPU','cpu':'CPU فقط','gpu':'Vulkan فقط'}.entries)
                SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,entry.key),child:Text(entry.value)),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'verify'),child:const Text('فحص وجود ملفات النماذج')),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'unload'),child:const Text('تفريغ النماذج وذاكرة البحث')),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'legacy'),child:const Text('العودة إلى نموذج التحليل القديم')),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'jais-download'),child:const Text('فتح تنزيل Jais الرسمي')),
            ]),
            ListView(children:[
              SimpleDialogOption(key:const Key('ai-engine-probe'),onPressed:()=>Navigator.pop(ctx,'engine-probe'),child:const Text('فحص هوية المحركات وإصداراتها')),
              SimpleDialogOption(key:const Key('ai-export-basair-golden'),onPressed:()=>Navigator.pop(ctx,'basair-golden'),child:const Text('تصدير مرجع التضمين المستقل للغماري')),
              SimpleDialogOption(key:const Key('ai-execution-export'),onPressed:()=>Navigator.pop(ctx,'export'),child:const Text('تصدير سجل التنفيذ والأدلة محليًا')),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'diagnostic'),child:const Text('نسخ تشخيص الأداء دون النصوص')),
              SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,'benchmark'),child:const Text('اختبار رد قصير على الجهاز')),
            ]),
          ])),
        ]),
      ),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))],
    )));
    if(choice==null||!mounted)return;
    if(choice=='algomary'||(remoteSelection!=null&&choice=='operation')){await openAlgomarySettings();return;}
    if(choice=='basair-golden'){await exportBasairGolden();return;}
    if(remoteSelection!=null&&!['library-language','pipeline','diagnostic','export','unload'].contains(choice)){
      updateStatus('هذه إعدادات المحرك المحلي. اختر استخدام المحرك المحلي من اتصال الغماري لتعديلها؛ إعداد الأدوار البعيد مستقل.');return;
    }
    if(choice=='environment') {
      await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>AiEnvironmentPage(
        store:AiEnvironmentStore(widget.library.db),
        openGguf:() async {await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>AiModelCatalogPage(store:ModelCatalogStore(widget.library.db),initialRoot:concreteEngine?.modelsDirectory??'',onActivate:activateCatalogModel)));},
        openPaths:pathSettings,
        loadRecoveryGate:()=>loadOllamaDispatchRecoveryGate(ollamaDispatchJournalFile(widget.library.folder)))));
      if(mounted)await checkRecovery();
      return;
    }
    if(choice=='library-language'){await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>LibraryLanguagePage(db:widget.library.db)));return;}
    if(choice=='operation') {
      await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>AiOperationPage(db:widget.library.db,activeIndexId:semanticModelId,backend:engine,options:options)));
      return;
    }
    if(choice=='catalog') {
      await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>AiModelCatalogPage(store:ModelCatalogStore(widget.library.db),initialRoot:concreteEngine?.modelsDirectory??'',onActivate:activateCatalogModel)));
      return;
    }
    if(choice=='engine-probe') {
      final local=concreteEngine??LocalAiEngine(directory:directory.isEmpty?null:Directory(directory),paths:localPaths);
      await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>AiEngineProbePage(store:AiEngineProbeStore(widget.library.db),paths:{
        'cpu':local.enginePath('embedding','cpu'),'vulkan':local.enginePath('embedding','vulkan'),
        'modernCpu':local.enginePath('reranker','cpu'),'modernVulkan':local.enginePath('reranker','vulkan'),
      })));
      return;
    }
    if(choice=='paths'){await pathSettings();return;}
    if(choice=='pipeline'){await pipelineSettings();return;}
    if(choice=='diagnostic'){await copyDiagnostic();return;}
    if(choice=='export'){await exportExecution();return;}
    if(choice=='unload'){chat.cancel();store.closeSearch();updateStatus('طُلب تفريغ النماذج وأُغلقت ذاكرة البحث؛ يبقى الحجز حتى تأكيد خروج العمليات، دون حذف الفهرس.');return;}
    if(choice=='benchmark'){
      await run(() async {final result=await service.answer('أجب بكلمة واحدة فقط: جاهز',mode:'free',onText:showPartial);
        partialText='';updateStatus('اختبار الرد: ${result.text}\n${service.timingReport}');});return;
    }
    if(choice=='jais-download') {
      await launchUrl(Uri.parse('https://huggingface.co/IFM/Jais-3-7B-GGUF/resolve/370ec6f29fb98f0bc2be0f82d32499433f973d60/Jais-3-7B-Q4_K_M.gguf?download=true'),mode:LaunchMode.externalApplication);
      return;
    }
    if(choice=='jais') {
      if(!await confirm('اختر Jais-3-7B-Q4_K_M.gguf من المصدر الرسمي. سيُفحص كاملاً ويُربط بسجل النماذج وإسناد المحادثة الحالي. لا يُنسخ الملف الكبير؛ احتفظ به في مكان ثابت. سيتحول التحليل إلى CPU، وتبقى إعدادات إعادة الترتيب كما هي. يلزم ملحق المحرك الحديث. لا يُحذف الفهرس أو النموذج القديم.'))return;
      final file=await openFile(acceptedTypeGroups:[const XTypeGroup(label:'GGUF',extensions:['gguf'])]);
      if(file==null||!mounted)return;
      CatalogModel? verifiedModel;
      ModelCatalog? verifiedCatalog;
      await run(() async {
        updateStatus('فحص ترويسة Jais والأجزاء ثم بصمة الأوزان كاملة دون تحميلها في RAM…');
        final scan=await scanGgufModels([file.path],control:ModelScanControl());
        if(scan.cancelled||scan.limited||scan.issues.isNotEmpty||scan.models.length!=1||!scan.models.single.complete) {
          throw const FormatException('تعذر إثبات اكتمال ترويسة Jais؛ لم يُغير التسجيل أو الإسناد');
        }
        final before=await ModelCatalogStore(widget.library.db).load();
        final found=scan.models.single;
        final merged=before.merge([found]);
        final selected=merged.models.firstWhere((m)=>m.locationKey==found.locationKey);
        final checked=await verifyCatalogWeights(selected,control:WeightHashControl());
        if(knownWeightRole(checked.identity!)!='jais3'){
          throw const FormatException('بصمة ملف Jais لا تطابق الإصدار الرسمي المحدد؛ لم يُفعّل');
        }
        verifiedModel=checked;
        verifiedCatalog=merged.replace(checked);
      });
      if(verifiedModel==null||verifiedCatalog==null||!mounted)return;
      try {
        await activateCatalogModel(verifiedModel!,verifiedCatalog!);
        if(mounted)updateStatus('تم فحص Jais وربطه بسجل النماذج وإسناد المحادثة. ابدأ محادثة جديدة؛ لم يتغير الفهرس.');
      } catch(error) {
        if(mounted)updateStatus('تعذر ربط Jais بسجل الأدوار: $error');
      }
      return;
    }
    if(choice=='legacy')options=AiOptions.fromJson({...options.toJson(),'chatModel':'legacy','reranking':false});
    if(choice=='performance'){final result=await performanceDialog();if(result==null||!mounted)return;options=result;}
    if(choice=='verify') {
      await run(() async {if(concreteEngine!=null){await concreteEngine!.checkFiles();updateStatus('ترويسات GGUF موجودة؛ ليس هذا اختبار تحميل أو جودة. بصمات الملحق الحديث في ai/MODERN_BUNDLE_MANIFEST.json.');}});return;
    }
    if(choice=='folder') {
      if(!await confirm('المجلد يحتوي محركًا تنفيذيًا محليًا. اختر فقط مجلد ai المرفق بالإصدار أو حزمة تثق بها.'))return;
      final path=await getDirectoryPath();if(path==null||!mounted)return;directory=path;
    } else if(!['performance','jais','legacy'].contains(choice)){acceleration=choice;}
    await engine.stop();
    await widget.library.db.insert('local_meta',{'key':'ai_jais_model','value':jaisModelFile},conflictAlgorithm:ConflictAlgorithm.replace);
    await widget.library.db.insert('local_meta',{'key':'ai_directory','value':directory},conflictAlgorithm:ConflictAlgorithm.replace);
    await widget.library.db.insert('local_meta',{'key':'ai_acceleration','value':acceleration},conflictAlgorithm:ConflictAlgorithm.replace);
    await widget.library.db.insert('local_meta',{'key':'ai_performance','value':jsonEncode(options.toJson())},conflictAlgorithm:ConflictAlgorithm.replace);
    await persistContext();
    if(mounted){configure();setState(()=>status='تم حفظ إعداد المحرك؛ لا يتصل بالإنترنت.');}
  }
  @override void dispose(){revokeResearchBridge();heartbeat?.cancel();store.closeSearch();final golden=_goldenEngine;if(golden!=null){golden.cancel();unawaited(golden.stop());}if(ready){chat.cancel();unawaited(engine.stop());}question.dispose();attachment.dispose();chatFilter.dispose();scroll.dispose();stageScroll.dispose();super.dispose();}

  Future<void> researchPage() async {
    if(busy||!ready)return;
    revokeResearchBridge();
    if(engine is AlgomaryRoleRuntime){updateStatus('المختبر المطول المستقل يبقى محليًا في هذه الدفعة. اختر المحلي صراحة من الإعدادات، أو استخدم التحليل والاستدلال في المحادثة المتصلة بالغماري.');return;}
    await Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>LocalAiResearchPage(store:store,backend:engine,onOpenSource:widget.onOpenSource,cacheMegabytes:options.cacheMegabytes,initialDocumentIds:sourceIds,initialGrounding:options.grounding,initialReranking:options.reranking)));
    if(mounted)await refresh();
  }
  Future<void> renameConversation(int id, String currentTitle) async {
    if(busy)return;
    var edited=currentTitle;
    final title=await showDialog<String>(context:context,builder:(ctx)=>AlertDialog(
      title:const Text('تسمية المحادثة'),
      content:TextFormField(key:const Key('ai-rename-field'),initialValue:currentTitle,
        onChanged:(value)=>edited=value,autofocus:true,maxLength:120,
        decoration:const InputDecoration(labelText:'الاسم')),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
        FilledButton(key:const Key('ai-rename-save'),onPressed:()=>Navigator.pop(ctx,edited),child:const Text('حفظ'))],
    ));
    if(title==null||!mounted)return;
    try {
      if(await store.renameSession(id,title)){await refresh();}
    }catch(e){updateStatus('تعذر تغيير اسم المحادثة: $e');}
  }
  Future<void> copyConversation(int id) async {
    final rows=await store.messages(id);
    final transcript=rows.map((row)=>'${row['role']=='user'?'أنت':row['role']=='assistant'?'بصائر':'بصائر (إجابة غير معتمدة)'}:\n${row['content']}').join('\n\n');
    await Clipboard.setData(ClipboardData(text:transcript));
    updateStatus('نُسخت رسائل المحادثة إلى الحافظة محليًا.');
  }
  Future<void> deleteSavedConversation(int id) async {
    if(busy||!await confirm('حذف هذه المحادثة المحلية نهائيًا؟'))return;
    await store.deleteSession(id);
    if(session==id){await chooseSession(null);}
    await refresh();
  }
  Future<void> importAttachments() async {
    if (busy || !ready || importingAttachments) {
      return;
    }
    final attachmentSelection = selectionEpoch;
    final attachmentSession = session;
    final attachmentBefore = attachment.text;
    setState(() => importingAttachments = true);
    try {
      final files = await openFiles(acceptedTypeGroups: [aiChatAttachmentTypes]);
      if (files.isEmpty) {
        return;
      }
      final parts = <String>[];
      for (final file in files) {
        parts.add(await readAiChatAttachment(file));
      }
      if (!mounted || busy || selectionEpoch != attachmentSelection ||
          session != attachmentSession ||
          attachment.text != attachmentBefore) {
        return;
      }
      final previous = attachment.text.trim();
      attachment.text = [if (previous.isNotEmpty) previous, ...parts].join('\n\n');
      updateStatus('أُضيف ${files.length} ملف للتحليل؛ يُحفظ النص مع السؤال عند الإرسال.');
    } catch (error) {
      if (mounted && selectionEpoch == attachmentSelection &&
          session == attachmentSession) {
        updateStatus('تعذر قراءة المرفقات: $error');
      }
    } finally {
      if (mounted) {
        setState(() => importingAttachments = false);
      }
    }
  }
  Widget sidebar({bool drawer=false}) {
    final filtered=sessions.where((s)=>s['title'].toString().contains(chatFilter.text.trim())).toList();
    return Material(key:const Key('ai-conversation-sidebar'),color:originalNavy,child:SizedBox(width:drawer?300:sidebarWidth,child:SafeArea(top:false,child:Column(children:[
      Padding(padding:const EdgeInsets.all(10),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        const BasairBrand(compact:true),const SizedBox(height:10),
        FilledButton.icon(key:const Key('ai-new-session'),onPressed:busy||!ready?null:(){chooseSession(null);if(drawer)Navigator.pop(context);},icon:const Icon(Icons.add),label:const Text('محادثة جديدة')),
        const SizedBox(height:8),TextField(key:const Key('ai-session-filter'),controller:chatFilter,onChanged:(_)=>setState((){}),decoration:const InputDecoration(hintText:'ابحث في عناوين المحادثات',prefixIcon:Icon(Icons.search,size:20))),
      ])),
      const Padding(padding:EdgeInsets.symmetric(horizontal:12),child:Align(alignment:AlignmentDirectional.centerStart,child:Text('محادثاتك',style:TextStyle(color:basairMuted,fontSize:14)))),const SizedBox(height:8),
      Expanded(child:filtered.isEmpty?const Padding(padding:EdgeInsets.all(12),child:Text('ستظهر محادثاتك هنا. تُحفظ على جهازك فقط.',style:TextStyle(color:basairMuted,height:1.6))):ListView.builder(itemCount:filtered.length,itemBuilder:(_,i){final saved=filtered[i],id=saved['id'] as int;
        return Padding(padding:const EdgeInsets.symmetric(horizontal:12,vertical:2),child:Material(color:session==id?const Color(0xFF21463F):Colors.transparent,borderRadius:BorderRadius.circular(12),child:ListTile(dense:true,minTileHeight:40,
          key:ValueKey('ai-session-$id'),enabled:!busy,selected:session==id,leading:Icon(Icons.chat_bubble_outline,size:18,color:session==id?originalGold:basairMuted),
          title:Text(saved['title'].toString(),maxLines:2,overflow:TextOverflow.ellipsis,style:TextStyle(color:session==id?Colors.white:basairMuted,fontSize:15)),
          onTap:(){chooseSession(id);if(drawer)Navigator.pop(context);},
           trailing:PopupMenuButton<String>(key:ValueKey('ai-session-menu-$id'),tooltip:'خيارات المحادثة',enabled:!busy,
             icon:const Icon(Icons.more_horiz,size:19,color:basairMuted),
             itemBuilder:(_)=>const [PopupMenuItem(value:'rename',child:Text('تغيير الاسم')),
               PopupMenuItem(value:'copy',child:Text('نسخ المحادثة')),
               PopupMenuItem(value:'delete',child:Text('حذف المحادثة'))],
             onSelected:(value){if(value=='rename'){renameConversation(id,saved['title'].toString());}
               if(value=='copy'){copyConversation(id);}
               if(value=='delete'){deleteSavedConversation(id);}},
           ))));
      })),
      const Divider(color:Color(0xFF29464A)),
      ListTile(enabled:!busy&&ready,leading:const Icon(Icons.auto_stories_outlined,color:originalGold),title:const Text('مختبر البحوث المطولة',style:TextStyle(color:Colors.white,fontSize:16)),subtitle:const Text('من الأدلة إلى الفصول والمقارنة',style:TextStyle(color:basairMuted,fontSize:12)),onTap:(){if(drawer)Navigator.pop(context);researchPage();}),
      Padding(padding:const EdgeInsets.all(10),child:Row(children:[const Icon(Icons.lock_outline,size:15,color:originalGold),const SizedBox(width:8),Expanded(child:Text(remoteSelection==null?'بصائر • يعمل الذكاء على جهازك':'بصائر • أدوار الغماري الداخلي بإذن محدد',style:const TextStyle(color:basairMuted,fontSize:12)))])),
    ]))));
  }
  Widget sidebarHandle()=>MouseRegion(cursor:SystemMouseCursors.resizeColumn,child:GestureDetector(key:const Key('ai-sidebar-resize'),
    behavior:HitTestBehavior.opaque,onHorizontalDragUpdate:(details){
      final factor=Directionality.of(context)==TextDirection.rtl?-1.0:1.0;
      setState(()=>sidebarWidth=(sidebarWidth+factor*details.delta.dx).clamp(220.0,420.0).toDouble());
    },child:Center(child:Container(width:8,color:Colors.transparent,
      child:Center(child:Container(width:2,color:const Color(0xFF29464A)))))));
  /// IA-28: a structured answer is drawn as typed segments with the references under each one; a failed one shows the
  /// «غير موثقة» banner above the saved text; any other message (user, quick chat, older rows) is the plain text as before.
  List<Widget> answerBody(Map<String,Object?> message,{required bool user,required bool live,required List<AiSource> sources}) {
    final content=message['content'].toString();
    final plain=SelectableText(content,key:live?const Key('ai-live-text'):null,style:TextStyle(color:user?Colors.white:originalNavy,fontSize:18,height:1.55));
    final structured=user||live?null:StructuredAnswer.decode(message['structured']);
    if(structured==null)return [plain];
    if(!structured.documented)return [AnswerSegmentsView.undocumentedBanner(structured.failure),plain];
    // The state marker of a non-approved (e.g. partial) turn is the first line of the stored text: keep it visible.
    final marker=message['role']=='assistant_partial'&&content.startsWith('[')&&content.contains('\n')?content.substring(0,content.indexOf('\n')):null;
    return [
      if(marker!=null)Padding(padding:const EdgeInsets.only(bottom:6),child:SelectableText(marker,key:const Key('ai-state-marker'),style:const TextStyle(color:Color(0xFFB02A25),fontSize:13,fontWeight:FontWeight.w700))),
      if(structured.lead.trim().isNotEmpty)Padding(padding:const EdgeInsets.only(bottom:6),child:SelectableText(structured.lead,key:const Key('ai-answer-lead'),style:const TextStyle(color:Colors.black54,fontSize:12,height:1.4))),
      AnswerSegmentsView(answer:structured,sources:sources,onOpen:busy?null:widget.onOpenSource),
    ];
  }
  Widget messageCard(Map<String,Object?> message,{bool live=false}) {
    final user=message['role']=='user';final sources=LocalAiService.messageSources(message['sources']);
    final structured=user||live?null:StructuredAnswer.decode(message['structured']);
    final citedNumbers=structured!=null&&structured.documented
      ?{for(final segment in structured.segments)for(final ref in segment.refs)ref.number}
      :<int>{};
    return Align(alignment:user?AlignmentDirectional.centerStart:AlignmentDirectional.centerEnd,child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:1040),child:Container(
      margin:EdgeInsetsDirectional.fromSTEB(user?24:0,4,user?0:24,4),padding:const EdgeInsets.all(10),
      decoration:BoxDecoration(color:user?const Color(0xFF225448):Colors.white,borderRadius:BorderRadius.circular(12),border:Border.all(color:user?const Color(0xFF377260):basairBorder)),
      child:Material(color:Colors.transparent,child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Row(children:[Icon(user?Icons.person_outline:Icons.auto_awesome,size:19,color:user?originalGold:basairAccent),const SizedBox(width:8),Expanded(child:Text(user?'أنت':live?'بصائر يكتب…':'بصائر',style:TextStyle(color:user?originalGold:basairAccent,fontSize:14,fontWeight:FontWeight.w700))),
          if(user&&!live)IconButton(key:const Key('ai-edit-as-new'),tooltip:'تعديل كرسالة جديدة',visualDensity:VisualDensity.compact,
            onPressed:busy?null:()async {final draft=message['content'].toString();await chooseSession(null);
              if(mounted){setState(()=>question.text=draft);}},
            icon:const Icon(Icons.edit_outlined,size:17,color:originalGold)),
          if(!live)IconButton(tooltip:'نسخ الرسالة',visualDensity:VisualDensity.compact,onPressed:()=>Clipboard.setData(ClipboardData(text:message['content'].toString())),icon:Icon(Icons.copy_outlined,size:17,color:user?originalGold:basairAccent))]),
        const SizedBox(height:8),...answerBody(message,user:user,live:live,sources:sources),
        if(sources.isNotEmpty)...[const SizedBox(height:8),const Divider(),Text('الأدلة المعروضة • ${sources.length} فقرات',style:const TextStyle(color:basairAccent,fontSize:14,fontWeight:FontWeight.w700)),
          const Text('رقم المرجع والتشابه لا يضمنان صحة الاستنتاج.',style:TextStyle(fontSize:12,color:Colors.black54)),
          for(var n=0;n<sources.length;n++)ExpansionTile(tilePadding:EdgeInsets.zero,title:Text('[${n+1}] ${sources[n].title}',style:const TextStyle(fontSize:15)),subtitle:Text('فقرة ${sources[n].sequence} • ${structured?.documented==true?(citedNumbers.contains(n+1)?'مستشهد بها في الجواب':'معروضة دون استشهاد'):'حالة الاستشهاد غير محسومة'} • ${sources[n].score==0?'مطابقة لفظية':'تشابه دلالي ${sources[n].score.toStringAsFixed(3)}'}',style:const TextStyle(fontSize:12)),children:[
            Padding(padding:const EdgeInsets.all(10),child:SelectableText(sources[n].body)),
            TextButton.icon(onPressed:busy?null:()=>widget.onOpenSource(sources[n]),icon:const Icon(Icons.menu_book_outlined),label:const Text('فتح الفقرة الأصلية')),
          ]),
        ],
      ])))));
  }
  Widget conversation() {
    if(messages.isEmpty&&partialText.isEmpty&&!busy){return Align(alignment:Alignment.topCenter,child:SingleChildScrollView(padding:const EdgeInsets.all(10),child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:680),child:Column(mainAxisSize:MainAxisSize.min,children:[
      Container(padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:originalGold.withValues(alpha:.12),borderRadius:BorderRadius.circular(24)),child:const Icon(Icons.auto_awesome_rounded,color:originalGold,size:28)),
      const SizedBox(height:10),const Text('فكرة أو سؤال… لنمنحه بصيرة.',textAlign:TextAlign.center,style:TextStyle(color:Colors.white,fontSize:22,fontWeight:FontWeight.w700)),
      const SizedBox(height:12),const Text('اسأل مكتبتك، حلّل نصًا، أو ابدأ بحثًا متعدد الفصول. المساعد محلي، والأدلة متاحة للمراجعة.',textAlign:TextAlign.center,style:TextStyle(color:basairMuted,fontSize:14,height:1.5)),
      const SizedBox(height:10),Wrap(spacing:10,runSpacing:10,alignment:WrapAlignment.center,children:[
        ActionChip(avatar:const Icon(Icons.menu_book_outlined,size:18),label:const Text('ابحث في المكتبة'),onPressed:(){setState((){mode='chat';question.text='ابحث في المكتبة عن ';});}),
        ActionChip(avatar:const Icon(Icons.compare_arrows,size:18),label:const Text('قارن واستنتج'),onPressed:(){setState((){mode='reasoning';question.text='قارن بين ';});}),
        ActionChip(avatar:const Icon(Icons.auto_stories_outlined,size:18),label:const Text('أعدّ بحثًا مطولًا'),onPressed:ready?researchPage:null),
      ]),
    ]))));}
    return ListView.builder(controller:scroll,padding:const EdgeInsets.symmetric(horizontal:10,vertical:8),itemCount:messages.length+(partialText.isNotEmpty?1:0),itemBuilder:(_,i)=>i<messages.length?messageCard(messages[i]):messageCard({'role':'assistant','content':partialText},live:true));
  }
  Future<void> changeFidelity(FidelityPolicy policy) async {
    if(busy||!ready||options.fidelity==policy)return;
    await run(() async {
      final next=AiOptions.fromJson({...options.toJson(),'fidelity':policy.wire});
      await widget.library.db.insert('local_meta',{'key':'ai_performance','value':jsonEncode(next.toJson())},conflictAlgorithm:ConflictAlgorithm.replace);
      if(!mounted)return;
      options=next;
      resumable=null;
      buildService();
      await persistContext();
      updateStatus(policy.enabled?'أسلوب الالتزام بنصوص المكتبة: ${policy.label}':'أُوقف وضع الالتزام بنصوص المكتبة. لم تتغير مرجعية الإجابة.');
    });
  }

  Widget fidelityPicker()=>Align(alignment:AlignmentDirectional.centerStart,
    child:PopupMenuButton<FidelityPolicy>(
      key:const Key('ai-fidelity'),enabled:ready&&!busy,tooltip:'الالتزام بنصوص المكتبة',
      initialValue:options.fidelity,onSelected:changeFidelity,
      itemBuilder:(_)=>[
        for(final policy in FidelityPolicy.values)
          CheckedPopupMenuItem<FidelityPolicy>(key:Key('ai-fidelity-${policy.wire}'),
            value:policy,checked:policy==options.fidelity,child:Text(policy.label)),
      ],
      child:Padding(padding:const EdgeInsets.symmetric(vertical:6,horizontal:4),
        child:Text('الالتزام بنصوص المكتبة: ${options.fidelity.enabled?options.fidelity.label:'متوقف'}',
          style:const TextStyle(color:basairAccent,fontWeight:FontWeight.w600))),
    ));

  Widget composer()=>Container(key:const Key('ai-composer'),margin:const EdgeInsets.fromLTRB(10,4,10,6),padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:originalCard,borderRadius:BorderRadius.circular(12),border:Border.all(color:basairBorder)),child:Material(color:Colors.transparent,child:Column(mainAxisSize:MainAxisSize.min,children:[
    Row(children:[const Icon(Icons.tune,size:18,color:basairAccent),const SizedBox(width:8),Expanded(child:DropdownButtonHideUnderline(child:DropdownButton<String>(key:const Key('ai-mode'),value:mode,isExpanded:true,isDense:true,items:const [
      DropdownMenuItem(value:'chat',child:Text('محادثة مع المكتبة',maxLines:1,overflow:TextOverflow.ellipsis)),DropdownMenuItem(value:'semantic',child:Text('بحث دلالي — عرض المقاطع',maxLines:1,overflow:TextOverflow.ellipsis)),
      DropdownMenuItem(value:'analysis',child:Text('تحليل نص أو محادثة',maxLines:1,overflow:TextOverflow.ellipsis)),DropdownMenuItem(value:'reasoning',child:Text('مقارنة واستنتاج دلالي',maxLines:1,overflow:TextOverflow.ellipsis)),
      DropdownMenuItem(value:'free',child:Text('دردشة عامة محلية — ليست من المكتبة',maxLines:1,overflow:TextOverflow.ellipsis)),
    ],onChanged:busy?null:(v)=>setState(()=>mode=v!)))),const SizedBox(width:8),
      FilledButton(key:Key(busy?'ai-cancel':'ai-send'),onPressed:busy?(){final golden=_goldenEngine;if(golden!=null){golden.cancel();}else{chat.cancel();}updateStatus('جارٍ الإيقاف؛ المكتمل محفوظ…');}:ready&&!importingAttachments?send:null,
        style:FilledButton.styleFrom(padding:const EdgeInsets.symmetric(horizontal:12,vertical:8)),
        child:Row(mainAxisSize:MainAxisSize.min,children:[Text(busy?'إيقاف':canResumeCurrent?'استئناف':'إرسال'),const SizedBox(width:6),Icon(busy?Icons.stop:canResumeCurrent?Icons.play_arrow:Icons.arrow_upward,size:19)])),
    ]),
    if(mode=='analysis'||mode=='reasoning')fidelityPicker(),
    if(!busy&&ready)Align(alignment:AlignmentDirectional.centerStart,child:TextButton.icon(
      key:const Key('ai-execution-resume'),onPressed:resumeStoredTask,
      icon:const Icon(Icons.restore,size:17),label:const Text('استئناف مهمة محفوظة'))),
    const SizedBox(height:8),
    TextField(key:const Key('ai-question'),controller:question,enabled:!busy,minLines:1,maxLines:3,style:const TextStyle(fontSize:18),decoration:const InputDecoration(hintText:'اكتب سؤالك أو مهمتك هنا…',border:InputBorder.none,enabledBorder:InputBorder.none,fillColor:Colors.white)),
    ExpansionTile(dense:true,minTileHeight:32,visualDensity:VisualDensity.compact,tilePadding:const EdgeInsets.symmetric(horizontal:4),
      title:const Text('نص أو ملفات للتحليل',style:TextStyle(fontSize:13)),trailing:TextButton.icon(
        key:const Key('ai-add-text-files'),onPressed:busy||importingAttachments?null:importAttachments,
        icon:const Icon(Icons.attach_file,size:17),label:Text(importingAttachments?'جارٍ قراءة الملفات…':'إضافة ملفات')),children:[
      TextField(key:const Key('ai-attachment'),controller:attachment,enabled:!busy,minLines:2,maxLines:3,decoration:const InputDecoration(hintText:'الصق النص هنا — يُحفظ مع السؤال ويُحلل على دفعات عند الحاجة')),
    ]),
  ])));
  IconData stageIcon(StageState st)=>switch(st){
    StageState.pending=>Icons.radio_button_unchecked,StageState.running=>Icons.autorenew,StageState.done=>Icons.check_circle_outline,
    StageState.partial=>Icons.error_outline,StageState.skipped=>Icons.remove_circle_outline,StageState.failed=>Icons.cancel_outlined,StageState.cancelled=>Icons.stop_circle_outlined};
  /// IA-27: the real stages of the current/last run. A state is only what the code that did the work reported;
  /// there is no percentage anywhere.
  Widget stagePanel() {
    if(!progress.active)return const SizedBox.shrink();
    return Container(key:const Key('ai-stages'),margin:const EdgeInsets.fromLTRB(12,2,12,2),decoration:BoxDecoration(color:Colors.white.withValues(alpha:.06),borderRadius:BorderRadius.circular(10),border:Border.all(color:const Color(0xFF29464A))),
      child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        InkWell(key:const Key('ai-stages-toggle'),borderRadius:BorderRadius.circular(10),onTap:()=>setState(()=>stagesOpen=!stagesOpen),child:Padding(padding:const EdgeInsets.symmetric(horizontal:10,vertical:6),child:Row(children:[
          Icon(stagesOpen?Icons.expand_less:Icons.expand_more,size:18,color:originalGold),const SizedBox(width:6),
          Expanded(child:Text('مراحل التنفيذ — ${progress.summary()}',key:const Key('ai-stages-summary'),style:const TextStyle(color:originalGold,fontSize:12,fontWeight:FontWeight.w600))),
        ]))),
        if(stagesOpen)ConstrainedBox(constraints:const BoxConstraints(maxHeight:190),child:Scrollbar(controller:stageScroll,child:SingleChildScrollView(controller:stageScroll,padding:const EdgeInsets.fromLTRB(10,0,10,6),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          for(final n in progress.notices)Padding(padding:const EdgeInsets.only(bottom:4),child:Text('تنبيه: $n',key:const Key('ai-stage-notice'),style:const TextStyle(color:originalGold,fontSize:12,height:1.4))),
          for(final st in progress.stages)Padding(key:Key('ai-stage-${st.id.name}'),padding:const EdgeInsets.symmetric(vertical:2),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Icon(stageIcon(st.state),size:16,color:st.state==StageState.failed?Colors.redAccent:st.state==StageState.done?originalGold:basairMuted),const SizedBox(width:6),
            Expanded(child:Text.rich(TextSpan(children:[
              TextSpan(text:st.label,style:const TextStyle(color:Colors.white,fontSize:12,fontWeight:FontWeight.w600)),
              TextSpan(text:' — ${st.state.label}',style:const TextStyle(color:basairMuted,fontSize:12)),
              if(st.startedAt!=null)TextSpan(text:' • ${(progress.stageElapsed(st.id)/1000).toStringAsFixed(1)} ث',style:const TextStyle(color:basairMuted,fontSize:11)),
              if(st.requestedModel['modelId']!=null)TextSpan(text:'\nالمطلوب: ${st.requestedModel['modelId']}',style:const TextStyle(color:basairMuted,fontSize:11)),
              if(st.measurements['modelPath'] is String)TextSpan(text:'\nآخر نموذج منفّذ: ${(st.measurements['modelPath'] as String).replaceAll(r'\','/').split('/').last}',style:const TextStyle(color:basairMuted,fontSize:11)),
              if(st.measurements['restoredScores'] is int)TextSpan(text:'\nدرجات المرتّب: ${st.measurements['restoredScores']} مستعادة، ${st.measurements['newScores']} جديدة؛ زمن الاستدلال ${st.measurements['inferenceMs']} ms',style:const TextStyle(color:basairMuted,fontSize:11)),
              if(st.measurements['bypassed']==true)const TextSpan(text:'\nتم تجاوز المرتّب وفق ملف التشغيل؛ الأدلة محفوظة',style:TextStyle(color:basairMuted,fontSize:11)),
              if(st.detail.isNotEmpty)TextSpan(text:'\n${st.detail}',style:const TextStyle(color:basairMuted,fontSize:11,height:1.35)),
            ]))),
          ])),
        ])))),
      ]));
  }
  Future<void> pipelineSettings() async {
    var draft=pipeline;
    final result=await showDialog<PipelineSettings>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,setDialog)=>AlertDialog(
      title:const Text('مسار التحليل والمقارنة'),
      content:SizedBox(width:520,child:Column(mainAxisSize:MainAxisSize.min,children:[
        const Text('تنطبق هذه المفاتيح على «تحليل نص أو محادثة» و«مقارنة واستنتاج دلالي» فقط. المحادثة السريعة لا تُشغّل بحثًا تكميليًا ولا تركيبًا. كل المراحل محلية؛ لا يُرسل نص المكتبة إلى أي مزوّد خارجي.'),
        SwitchListTile(key:const Key('ai-pipe-supp'),value:draft.supplementary,title:const Text('بحث تكميلي بعد القراءة الأولى'),subtitle:const Text('يبحث عن فجوات المحاور بجولتين وثمانية استعلامات في المسار الأول. عند رفض تغطية موثقة قد تضاف جولة واستعلامان في عودة واحدة؛ لا تُحذف أدلة سابقة.'),onChanged:(v)=>setDialog(()=>draft=draft.copyWith(supplementary:v))),
        SwitchListTile(key:const Key('ai-pipe-synth'),value:draft.synthesis,title:const Text('تركيب تحليلي لكل محور'),subtitle:const Text('يلخّص أدلة كل محور بمراجعها ويفحص التطبيق أرقام المراجع واكتمال المحاور. إيقافه يُبقي الأدلة المقروءة، وتُعلَّن الإجابة غير محسومة التغطية.'),onChanged:(v)=>setDialog(()=>draft=draft.copyWith(synthesis:v))),
        DropdownButtonFormField<int>(key:const Key('ai-pipe-review-corrections'),initialValue:draft.reviewConfig.corrections,
          decoration:const InputDecoration(labelText:'محاولات تصحيح الإجابة بعد المراجعة'),
          items:[for(var n=0;n<=5;n++)DropdownMenuItem(value:n,child:Text(n==0?'مراجعة فقط دون إعادة صياغة':'$n'))],
          onChanged:(n)=>setDialog(()=>draft=draft.copyWith(reviewCorrections:n))),
      ])),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),FilledButton(key:const Key('ai-pipe-save'),onPressed:()=>Navigator.pop(ctx,draft),child:const Text('حفظ'))])));
    if(result==null||!mounted)return;
    await PipelineSettingsStore(widget.library.db).save(result);
    pipeline=result;buildService();
    if(mounted)updateStatus('حُفظ إعداد المسار: البحث التكميلي ${result.supplementary?'مفعّل':'معطّل'}، التركيب ${result.synthesis?'مفعّل':'معطّل'}. لم يتغير النموذج ولا الفهرس.');
  }
  Widget workspace()=>BasairWorkspace(controls:Column(mainAxisSize:MainAxisSize.min,children:[
    Padding(padding:const EdgeInsets.fromLTRB(10,4,10,0),child:Wrap(spacing:10,runSpacing:6,crossAxisAlignment:WrapCrossAlignment.center,children:[
      TextButton.icon(key:const Key('ai-scope'),onPressed:busy||!ready?null:selectSources,icon:const Icon(Icons.filter_alt_outlined,color:originalGold,size:18),label:Text(mode=='free'?'دردشة عامة: لا تستخدم المصادر':scope.restricted?'المصادر: ${sourceIds?.length??0} مواد':'المصادر: كل المكتبة',style:const TextStyle(color:originalGold,fontSize:12))),
      Text('${options.usesGeneric?'نموذج عام مُتحقق منه':options.usesJais?'Jais 3 7B':'Qwen3 4B'}${options.reranking?' + Reranker':''} • الفهرس: $indexed / $total فقرة • $chunks جزء',key:const Key('ai-index-count'),style:const TextStyle(color:basairMuted,fontSize:13)),
      TextButton.icon(key:const Key('ai-index'),onPressed:busy||!ready?null:index,icon:const Icon(Icons.manage_search,color:originalGold,size:19),label:const Text('فهرسة/استكمال المكتبة',style:TextStyle(color:originalGold,fontSize:13))),
      IconButton(tooltip:'إعادة الفهرسة',onPressed:busy||!ready?null:() async {if(await confirm('حذف الفهرس الدلالي فقط؟ لا تُحذف مواد المكتبة أو المحادثات.')){revokeResearchBridge();await store.clearIndex();await refresh();}},icon:const Icon(Icons.restart_alt,color:basairMuted,size:19)),
    ])),
    if(session!=null)Align(alignment:AlignmentDirectional.centerStart,child:TextButton.icon(
      key:const Key('ai-chat-runtime'),style:TextButton.styleFrom(foregroundColor:originalGold),icon:const Icon(Icons.fingerprint,size:17),
      label:Text(selectedRuntimeIdentity==null?'محادثة بلا بصمة تشغيل — لا ختم بأثر رجعي':'محادثة مرتبطة ببصمة ملفات التشغيل',style:const TextStyle(fontSize:12)),
      onPressed:()=>showDialog<void>(context:context,builder:(ctx)=>AlertDialog(title:const Text('بيئة المحادثة'),content:SelectableText(
        selectedRuntimeIdentity==null?'الرسائل السابقة قابلة للقراءة والنسخ. المحرك المحلي يتطلب محادثة جديدة قبل الإرسال بدل نسبة البيئة الحالية إلى رسائل سابقة.':'$selectedRuntimeIdentity\nبصمة EXE وDLL المجاورة ومرشحي الأدوار وإعدادات المحرك؛ تعاد قراءتها قبل كل رسالة. ليست هوية أوزان عامة أو تعريف GPU أو إثبات المحرك المنفذ فعليًا. تغيير الوضع أو الخيارات قد يستلزم محادثة جديدة.'),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))])),
    )),
    if(busy)const LinearProgressIndicator(color:originalGold,minHeight:2),
    Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:Align(alignment:AlignmentDirectional.centerStart,child:ConstrainedBox(constraints:const BoxConstraints(maxHeight:32),child:SingleChildScrollView(child:SelectableText('$status${busy?' • ${operationTime.elapsed.inSeconds} ث':''}',key:const Key('ai-status'),style:const TextStyle(color:basairMuted,fontSize:12)))))),
    stagePanel(),
    if(recoveryError!=null)Padding(padding:const EdgeInsets.only(top:4,left:12,right:12),child:Text('تعذّرت قراءة سجل التعافي: $recoveryError — لا يُعدّ هذا «لا معلّق».',key:const Key('ai-recovery-error'),style:const TextStyle(color:originalGold,fontSize:12)))
    else if((recoveryPending??0)>0)Padding(padding:const EdgeInsets.only(top:4,left:12,right:12),child:Text('يوجد ${recoveryPending!} إرسال(ات) معلّقة في سجل التعافي تنتظر قرارك الصريح — افتح إعداد المحرك ← مركز النماذج ← مراجعة سجل التعافي. لا يُعاد إرسال شيء تلقائيًا.',key:const Key('ai-recovery-pending'),style:const TextStyle(color:originalGold,fontSize:12))),
    if(mode!='free'&&indexed<total)const Padding(padding:EdgeInsets.only(top:4),child:Text('الفهرس جزئي؛ استكمل الفهرسة أو استخدم المراجعة الشاملة في مختبر البحوث.',style:TextStyle(color:originalGold,fontSize:12))),
    ]),conversation:conversation(),composer:composer(),
    footer:const Padding(padding:EdgeInsets.only(bottom:4),child:Text('قد يخطئ بصائر. راجع المصادر قبل اعتماد الإجابة.',style:TextStyle(color:basairMuted,fontSize:11))));
  @override Widget build(BuildContext context)=>Theme(data:originalTheme(),child:LayoutBuilder(builder:(context,box){
    final wide=box.maxWidth>=980;
    return PopScope(canPop:!busy,child:Scaffold(key:scaffoldKey,backgroundColor:originalBlue,
      drawer:wide?null:Drawer(width:box.maxWidth.clamp(0.0,300.0).toDouble(),child:sidebar(drawer:true)),
      appBar:AppBar(automaticallyImplyLeading:false,titleSpacing:12,title:Row(children:[
        if(!wide)IconButton(key:const Key('ai-toggle-sidebar'),tooltip:'المحادثات',onPressed:()=>scaffoldKey.currentState?.openDrawer(),icon:const Icon(Icons.menu)),
        if(Navigator.of(context).canPop())IconButton(tooltip:'رجوع',onPressed:busy?null:()=>Navigator.pop(context),icon:const Icon(Icons.arrow_forward)),
        const Expanded(child:Text('مساعد بصائر',maxLines:1,overflow:TextOverflow.ellipsis,style:TextStyle(fontSize:19,fontWeight:FontWeight.w600))),
      ]),actions:[
        IconButton(key:const Key('ai-toggle-cherry-research'),tooltip:researchBridge?.active==true?'إيقاف ربط الغماري AI المحلي':'السماح بربط الغماري AI المحلي',onPressed:busy||!ready?null:toggleResearchBridge,icon:Icon(researchBridge?.active==true?Icons.link_off:Icons.link,size:20)),
        IconButton(key:const Key('ai-open-algomary-roles'),tooltip:remoteSelection==null?'اتصال بمحرك الغماري الداخلي':'محرك الغماري الداخلي متصل — إدارة الأدوار',
          onPressed:busy||!ready||widget.backend!=null?null:openAlgomarySettings,icon:Icon(remoteSelection==null?Icons.dns_outlined:Icons.dns,color:remoteSelection!=null?Colors.greenAccent:null)),
        IconButton(tooltip:'إعداد محرك الذكاء المحلي',onPressed:busy||!ready?null:settings,icon:const Icon(Icons.tune)),
      ]),
      bottomNavigationBar:widget.onNavigate==null?null:BasairNavigation(index:2,onSelected:busy?null:(i){if(i!=2)widget.onNavigate!(i);}),
      body:SafeArea(top:false,child:Row(children:[if(wide)...[sidebar(),sidebarHandle()],Expanded(child:workspace())])),
    ));
  }));
}
