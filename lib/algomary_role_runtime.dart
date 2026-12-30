import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'ai_engine_adapter.dart';
import 'ai_execution_event.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'local_ai_engine.dart';
import 'local_ai_store.dart' show semanticModelId;

const algomaryRoleProvider='algomary-verified-roles-v1';
const algomaryContext=4096, algomaryMaxOutput=1024;
const _embeddingSha='06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439';
const _chatSha='a8caa7fecf38d064f216f66d3d59641c1fbefdca9756af0703f4a872ab852eeb';
const _tasks={'chat','plan','read','query','analyze','synthesize','write','review','correct'};
const _prefix='/api/basair/roles/';
final _hex=RegExp(r'^[0-9a-f]{64}$');
bool isRoleIdentity(Object? value)=>value is String&&_hex.hasMatch(value);
void _need(bool ok,String code){if(!ok)throw AlgomaryRoleFailure(code);}
Map<String,dynamic> _map(Object? value){
  _need(value is Map<String,dynamic>,'invalid_response');return value as Map<String,dynamic>;
}
String _digest(Object? value)=>sha256.convert(utf8.encode(jsonEncode(value))).toString();
bool _samePins(Map<String,String> a,Object? value){
  if(value is! Map||a.length!=value.length)return false;
  return a.entries.every((e)=>value[e.key]==e.value);
}
String _nonce(){final r=Random.secure();return List.generate(24,(_)=>r.nextInt(256).toRadixString(16).padLeft(2,'0')).join();}
class AlgomaryRoleFailure implements Exception {
  const AlgomaryRoleFailure(this.code);
  final String code;
  @override String toString()=>switch(code){
    'unsafe_endpoint'=>'عنوان غير آمن. استخدم HTTPS بشهادة موثوقة أو HTTP على 127.0.0.1 / ::1 فقط.',
    'invalid_token'=>'يلزم رمز أدوار بصائر المخصص، وليس مفتاح إدارة الغماري.',
    'identity_changed'=>'تغيرت بصمة الدور منذ التحقق؛ أعد فحص الاتصال واعتماد البصمة صراحة.',
    'role_unavailable'=>'دور مطلوب غير متاح أو غير محقق؛ استخدم المحرك المحلي صراحة أو أعد التحقق.',
    'scope_required'=>'حدد نطاق مواد البحث وامنح إذنًا صريحًا لهذه العملية قبل إرسال أي نص.',
    'remote_index_disabled'=>'لا فهرسة شاملة عبر الخادم؛ اختر المحرك المحلي صراحة.',
    'lease_required'=>'لا توجد عهدة دور صالحة لهذه العملية؛ أعد الطلب بعد التحقق.',
    'lease_expired'=>'انتهت عهدة الدور. لم يُعتمد الناتج؛ يمكن متابعة المهمة من نقطة الحفظ بإذن جديد.',
    'release_unconfirmed'=>'تعذر تأكيد تحرير عهدة الدور؛ أعد الاتصال بعد انتهاء العهدة، ولم يُعد تشغيل الطلب.',
    'reranker_unverified'=>'إعادة الترتيب غير محققة على الخادم؛ لا ادعاء بنتائج ترتيب جديدة.',
    'transport'=>'تعذر الاتصال الآمن بالخادم أو انتهت المهلة. تحقق من عنوان HTTPS والثقة بالشهادة؛ لا إعادة إرسال تلقائية.',
    'role_auth_required'=>'رمز أدوار بصائر غير معتمد لدى الخادم. استخدم الرمز الخاص بالأدوار وليس مفتاح المحادثة.',
    'role_tls_required'=>'خادم الغماري يشترط HTTPS موثوقًا للأدلة خارج الجهاز نفسه.',
    'roles_disabled'||'role_config_or_acl_invalid'||'role_config_invalid'||'role_runtime_unavailable'=>'أدوار بصائر لم تُجهّز أو لم تتحقق صلاحياتها على الخادم. يلزم فحص إعدادات BasairRoles من مدير الخادم.',
    'role_not_found'||'http_404'=>'واجهة أدوار بصائر غير متاحة على هذا الإصدار من الخادم. تحقق من حزمة الغماري الداعمة للأدوار.',
    'role_gateway_admission_failed'=>'لم يسمح الخادم باستدعاء الدور حاليًا (ازدحام أو موارد). لم يُبدّل المحرك تلقائيًا.',
    'generation_incomplete'=>'توقف الخادم عند حد المخرجات قبل إكمال الدور؛ لم تُعتمد الإجابة الجزئية.',
    _=>'تعذر تنفيذ الدور الموثق ($code). لا انتقال تلقائي إلى محرك آخر.',
  };
}
/// No DNS name over HTTP; no URL credentials, query, path, proxy or redirect.
Uri algomaryRoleEndpoint(String input){
  final u=Uri.tryParse(input.trim());
  _need(u!=null&&u.isAbsolute&&u.hasAuthority&&u.host.isNotEmpty&&u.userInfo.isEmpty&&
    !u.hasQuery&&!u.hasFragment&&(u.path.isEmpty||u.path=='/')&&u.port>=1&&u.port<=65535&&
    (u.scheme=='https'||(u.scheme=='http'&&{'127.0.0.1','::1'}.contains(u.host))),'unsafe_endpoint');
  final checked=u!;return Uri(scheme:checked.scheme,host:checked.host,port:checked.hasPort?checked.port:null);
}
class AlgomaryRoleInfo{
  const AlgomaryRoleInfo({required this.available,required this.model,this.identity,this.reason});
  final bool available;
  final String model;
  final String? identity,reason;
  Map<String,Object?> toJson()=>{'available':available,'model':model,if(identity!=null)'identity':identity,if(reason!=null)'reason':reason};
}
class AlgomaryRoleCapabilities{
  const AlgomaryRoleCapabilities(this.chat,this.embedding,this.reranker);
  final AlgomaryRoleInfo chat,embedding,reranker;
  bool get ready=>chat.available&&embedding.available;
  Map<String,String> get pins=>{if(chat.available)'chat':chat.identity!,if(embedding.available)'embedding':embedding.identity!};
  factory AlgomaryRoleCapabilities.parse(Map<String,dynamic> j){
    _need(j['version']==1&&j['enabled']==true&&j['remote_tls_required']==true&&j['lease_ttl_seconds']==900&&
      j['max_embedding_batch']==16&&j['max_calls_per_lease']==256,'invalid_capabilities');
    final envelope=_map(j['context_envelope']);
    _need(envelope['tokens']==algomaryContext&&envelope['max_output_tokens']==algomaryMaxOutput&&
      envelope['reserved_prompt_margin']==64&&envelope['max_messages']==64&&
      envelope['max_request_bytes']==256*1024&&envelope['max_text_bytes']==128*1024,'invalid_capabilities');
    final roles=_map(j['roles']);
    AlgomaryRoleInfo parse(String role){
      final r=_map(roles[role]);final model='local-$role';
      _need(r['available'] is bool&&r['model']==model,'invalid_capabilities');
      if(r['available']==false){
        final reason=r['reason'];
        return AlgomaryRoleInfo(available:false,model:model,reason:reason is String&&RegExp(r'^[a-z0-9_]{1,80}$').hasMatch(reason)?reason:'unverified');
      }
      _need(role!='reranker'&&isRoleIdentity(r['identity'])&&r['context_tokens']==algomaryContext&&
        r['runtime_verified']==true&&r['tokenizer_verified']==true,'invalid_capabilities');
      if(role=='embedding'){
        _need(r['weights_sha256']==_embeddingSha&&r['weights_bytes']==639150592&&r['semantic_model_id']==semanticModelId&&
          r['dimension']==1024&&r['pooling']=='last'&&r['normalization']=='l2'&&r['golden_compared']==true,'embedding_identity_mismatch');
      }else{
        final tasks=r['task_roles'];
        _need(r['weights_sha256']==_chatSha&&r['weights_bytes']==5592226016&&tasks is List&&tasks.length==_tasks.length&&tasks.toSet().containsAll(_tasks),'chat_identity_mismatch');
      }
      return AlgomaryRoleInfo(available:true,model:model,identity:r['identity'] as String);
    }
    return AlgomaryRoleCapabilities(parse('chat'),parse('embedding'),parse('reranker'));
  }
  Map<String,Object?> bridgeMetadata(Uri endpoint)=>{'backend':algomaryRoleProvider,'transport':endpoint.scheme=='https'?'https':'loopback',
    'experimental':true,'roles':{for(final role in ['planner','reader','reasoner','reviewer','composer','tokenization'])role:chat.toJson(),
      'embedding':embedding.toJson(),'reranker':reranker.toJson()}};
}
/// Token lives only in memory. No owner key, TLS bypass, redirect or generic chat.
class AlgomaryRoleConnection{
  AlgomaryRoleConnection(String endpoint,String bearer):endpoint=algomaryRoleEndpoint(endpoint),_bearer=bearer.trim(){
    _need(RegExp(r'^basair-role-[0-9a-f]{64}$').hasMatch(_bearer),'invalid_token');
  }
  final Uri endpoint;
  final String _bearer;
  Future<Map<String,dynamic>> request(String method,String path,{Map<String,Object?>? body,String? lease})async{
    _need({'GET','POST'}.contains(method)&&{'${_prefix}capabilities','${_prefix}lease','${_prefix}lease/status','${_prefix}lease/release',
      '${_prefix}tokenize','${_prefix}complete','/v1/embeddings'}.contains(path),'invalid_route');
    _need(lease==null||isRoleIdentity(lease),'invalid_lease');
    final client=HttpClient();
    client.findProxy=(_)=>'DIRECT';
    client.connectionTimeout=const Duration(seconds:20);
    Future<Map<String,dynamic>> work()async{
      final req=await client.openUrl(method,endpoint.replace(path:path));
      req.followRedirects=false;req.persistentConnection=false;
      req.headers.set(HttpHeaders.authorizationHeader,'Bearer $_bearer');
      req.headers.set(HttpHeaders.acceptHeader,'application/json');
      if(lease!=null)req.headers.set('X-Basair-Role-Lease',lease);
      if(body!=null){final bytes=utf8.encode(jsonEncode(body));_need(bytes.length<=256*1024,'request_too_large');
        req.headers.contentType=ContentType.json;req.contentLength=bytes.length;req.add(bytes);}
      final res=await req.close();final bytes=<int>[];
      await for(final chunk in res){_need(bytes.length+chunk.length<=4*1024*1024,'response_too_large');bytes.addAll(chunk);}
      if(res.statusCode!=200){
        String code='http_${res.statusCode}';
        try{final err=jsonDecode(utf8.decode(bytes));final value=err is Map&&err['error'] is Map?(err['error'] as Map)['message']:null;
          if(value is String&&(value=='roles_disabled'||RegExp(r'^role_[a-z0-9_]{1,80}$').hasMatch(value)))code=value;}catch(_){}
        throw AlgomaryRoleFailure(code);
      }
      _need(res.headers.contentType?.mimeType=='application/json','invalid_response_type');return _map(jsonDecode(utf8.decode(bytes)));
    }
    try{return await work().timeout(const Duration(minutes:10));}
    on AlgomaryRoleFailure{rethrow;}catch(_){throw const AlgomaryRoleFailure('transport');}
    finally{client.close(force:true);}
  }
  Future<AlgomaryRoleCapabilities> discover()async=>AlgomaryRoleCapabilities.parse(await request('GET','${_prefix}capabilities'));
}
/// Constructed only after visually approving verified pins.
class AlgomaryRoleSelection{
  AlgomaryRoleSelection(this.connection,AlgomaryRoleCapabilities verified):pins=Map.unmodifiable(verified.pins){
    _need(verified.ready&&pins.length==2,'role_unavailable');
  }
  final AlgomaryRoleConnection connection;
  final Map<String,String> pins;
  Future<AlgomaryRoleCapabilities> recheck()async{
    final latest=await connection.discover();_need(latest.ready,'role_unavailable');_need(_samePins(pins,latest.pins),'identity_changed');return latest;
  }
}
String _task(ModelTask task)=>switch(task){
  ModelTask.chat=>'chat',ModelTask.plan||ModelTask.classify=>'plan',ModelTask.read||ModelTask.extract=>'read',
  ModelTask.query||ModelTask.gap=>'query',ModelTask.analyze=>'analyze',ModelTask.synthesize=>'synthesize',
  ModelTask.write=>'write',ModelTask.review||ModelTask.languageCheck=>'review',ModelTask.correct=>'correct',
  _=>throw const AlgomaryRoleFailure('role_unavailable'),
};
/// No fake local GGUF/DLL identity or persistent registry record. Search/index/quote
/// logic stays in the original LocalAiService; this implements only role inference.
class AlgomaryRoleRuntime implements AiBackend,AiBatchBackend,AiResearchBackend,AiAnalysisBackend,AiTokenBudgetBackend,
    AiChatRuntimeBackend,AiResearchRuntimeBackend,ExecutionIdentityBackend,AiAssignedTaskBackend,ExecutionTelemetryBackend{
  AlgomaryRoleRuntime(this.selection){
    _entry=ModelEntry(id:'algomary-private-chat-v1',name:'Jais 3 — خادم الغماري المتحقق',origin:ModelOrigin.externalProvider,
      providerRef:algomaryRoleProvider,kind:ModelKind.llm,engine:engineExternal,tasks:languageTasks,
      weightId:'algomary-role-v1:${selection.pins['chat']!}',bytes:5592226016,contextLength:algomaryContext,maxNewTokens:algomaryMaxOutput,
      state:ModelState.ready,stateNote:'إسناد مؤقت خاص لا يسجل كملف محلي؛ يتطلب عهدة متحققة');
    _adapter=AlgomaryPrivateRoleAdapter(this);
    operation=OperationPlan(AiOperationMode.single,{for(final task in ModelTask.values)task:
      languageTasks.contains(task)?TaskAssignment.ok(task,_entry,AssignmentSource.singleChoice):
      TaskAssignment.failed(task,AssignmentFailure.notAssigned,task==ModelTask.rerank?'إعادة الترتيب غير محققة على الخادم':'التضمين المتحقق عبر عقد الدور الخاص')});
  }
  final AlgomaryRoleSelection selection;
  late final ModelEntry _entry;
  late final AlgomaryPrivateRoleAdapter _adapter;
  late final OperationPlan operation;
  final _telemetry=StreamController<Map<String,Object?>>.broadcast(sync:true);
  @override Stream<Map<String,Object?>> get executionTelemetry=>_telemetry.stream;
  Map<String,EngineAdapter> get adapters=>{engineExternal:_adapter,('model:${_entry.id}'):_adapter};
  String get reviewIdentity=>'algomary-role-v1:${selection.pins['chat']!}';
  ModelTask selectedTask=ModelTask.chat;
  String? _mode,_scopeId,_scopeHash,_lease;
  List<String>? _ids;
  Map<String,String> _leased={};
  DateTime? _expires;
  bool _closed=false,_busy=false,_uncertainRelease=false;
  int _epoch=0;
  Future<void>? _releasing;
  bool get hasLiveLease=>!_closed&&_lease!=null&&_expires!=null&&DateTime.now().isBefore(_expires!);
  void _event(String type,Map<String,Object?> data){if(!_telemetry.isClosed)_telemetry.add({'type':type,'backend':algomaryRoleProvider,...data});}
  void _check(int epoch){if(_closed||epoch!=_epoch)throw AiCancelled();}
  bool _validScope(List<String>? ids,String mode){
    if(mode=='free')return true;
    return ids!=null&&ids.isNotEmpty&&ids.length<=200&&ids.toSet().length==ids.length&&ids.every((id)=>id.isNotEmpty&&id.length<=256);
  }
  /// The owning UI/bridge must obtain explicit consent for exact selected documents.
  void authorizeSend({required String mode,required List<String>? documentIds,required bool ownerApproved}){
    _need(!_closed&&!_busy&&_mode==null&&_lease==null&&ownerApproved&&{'free','chat','semantic','analysis','reasoning','research'}.contains(mode)&&
      _validScope(documentIds,mode),'scope_required');
    _mode=mode;_ids=mode=='free'?const []:(List<String>.of(documentIds!)..sort());
    _scopeHash=_digest({'purpose':'algomary-private-scope-v1','documents':_ids});_scopeId=_nonce();
  }
  void verifyAuthorizedScope(String mode,List<String>? documentIds){
    _need(_mode==mode&&_ids!=null&&_validScope(documentIds,mode),'scope_required');
    final ids=mode=='free'?<String>[]:(List<String>.of(documentIds!)..sort());
    _need(ids.length==_ids!.length&&List.generate(ids.length,(i)=>ids[i]==_ids![i]).every((x)=>x),'scope_required');
  }
  void clearAuthorization(){_epoch++;_mode=null;_ids=null;_scopeId=null;_scopeHash=null;_release();}
  Future<Map<String,Object?>> freshBridgeMetadata()async=>(await selection.recheck()).bridgeMetadata(selection.connection.endpoint);
  @override Future<void> prepareTask(String question,String mode)async{
    _need(_mode==mode&&_scopeId!=null&&!_closed&&!_busy,'scope_required');selectedTask=ModelTask.chat;
  }
  @override Future<void> selectTask(ModelTask task)async{
    if(_closed)throw AiCancelled();_need(!_busy,'role_busy');if(task!=ModelTask.embedding)_task(task);selectedTask=task;
    _event('role_selected',{'requestedTask':task.name,'requestedRegistryId':_entry.id,'expectedRoleIdentity':selection.pins[task==ModelTask.embedding?'embedding':'chat']});
  }
  Future<void> _releaseId(String id)async{
    try{final result=await selection.connection.request('POST','${_prefix}lease/release',body:{},lease:id);
      if(result['released']!=true)_uncertainRelease=true;}catch(_){_uncertainRelease=true;}
  }
  void _release(){final id=_lease;_lease=null;_expires=null;_leased={};if(id!=null)_releasing=_releaseId(id);}
  Future<String> _prepare(String purpose,{required bool retrieval,required bool reranker})async{
    _need(_mode!=null&&_scopeId!=null&&_scopeHash!=null&&!_closed&&!_busy&&_lease==null,'scope_required');
    _need(!reranker,'reranker_unverified');if(_mode=='free')_need(!retrieval,'scope_required');
    final epoch=_epoch;_busy=true;
    try{
      await _releasing;_check(epoch);_need(!_uncertainRelease,'release_unconfirmed');await selection.recheck();_check(epoch);
      final pins={for(final role in ['chat',if(retrieval)'embedding'])role:selection.pins[role]!};
      final result=await selection.connection.request('POST','${_prefix}lease',body:{'scope_id':_scopeId,'roles':pins.keys.toList(),'expected_identities':pins});
      final id=result['lease_id'];
      if(isRoleIdentity(id)){
        final expires=result['expires_in_seconds'];
        if(_closed||epoch!=_epoch||!_samePins(pins,result['identities'])||expires is! int||expires<1||expires>900){
          await _releaseId(id as String);_check(epoch);throw const AlgomaryRoleFailure('identity_changed');}
        _lease=id as String;_leased=Map.unmodifiable(pins);_expires=DateTime.now().add(Duration(seconds:expires));
      }else{_uncertainRelease=true;throw const AlgomaryRoleFailure('invalid_lease');}
      return 'basair-$purpose-algomary-runtime-v1:${_digest({'endpoint':selection.connection.endpoint.toString(),'roles':pins,'scope':_scopeHash,'context':algomaryContext,'contract':algomaryRoleProvider})}';
    }finally{_busy=false;}
  }
  @override Future<String> prepareChatRuntime({bool includeRetrieval=true,bool includeReranker=false})=>_prepare('chat',retrieval:includeRetrieval,reranker:includeReranker);
  @override Future<String> prepareResearchRuntime({bool includeRetrieval=true,bool includeReranker=false})=>_prepare('research',retrieval:includeRetrieval,reranker:includeReranker);
  String _liveLease(){_need(_lease!=null,'lease_required');_need(hasLiveLease,'lease_expired');return _lease!;}
  Future<T> _exclusive<T>(Future<T> Function(int,String) action)async{
    _need(!_busy,'role_busy');final id=_liveLease();final epoch=_epoch;_busy=true;
    try{_check(epoch);final value=await action(epoch,id);_check(epoch);_need(_lease==id,'lease_required');return value;}on AlgomaryRoleFailure{clearAuthorization();rethrow;}finally{_busy=false;}
  }
  Future<void> _validate()=>_exclusive((epoch,id)async{
    final r=await selection.connection.request('GET','${_prefix}lease/status',lease:id);_check(epoch);
    _need(r['lease_id']==id&&r['active']==true&&_samePins(_leased,r['identities']),'identity_changed');
    final remaining=r['expires_in_seconds'];_need(remaining is int&&remaining>0&&remaining<=900,'lease_expired');
  });
  @override Future<void> validateChatRuntime()=>_validate();
  @override Future<void> validateResearchRuntime()=>_validate();
  @override Future<void> validateExecutionIdentity()=>_validate();
  @override void releaseChatRuntime()=>_release();
  @override void releaseResearchRuntime()=>_release();
  @override Future<String> prepareExecutionIdentity({required bool retrieval,required bool reranker})async{
    _need(!reranker,'reranker_unverified');_need(!retrieval||_leased.containsKey('embedding'),'role_unavailable');await _validate();
    return 'basair-execution-algomary-v1:${_digest({'endpoint':selection.connection.endpoint.toString(),'pins':_leased,'scope':_scopeHash,'context':algomaryContext,'contract':algomaryRoleProvider})}';
  }
  void _response(Map<String,dynamic> r,String role){
    _need(_leased[role]!=null&&r['model']=='local-$role'&&r['basair_identity']==_leased[role]&&r['actual_context']==algomaryContext,'identity_changed');
  }
  List<Map<String,String>> _messages(List<Map<String,String>> m){
    _need(m.isNotEmpty&&m.length<=64&&m.every((v)=>v.length==2&&{'system','user','assistant'}.contains(v['role'])&&v['content']!=null&&v['content']!.runes.length<=32768),'invalid_messages');
    _need(utf8.encode(jsonEncode(m)).length<=128*1024,'request_too_large');return [for(final v in m)Map<String,String>.of(v)];
  }
  Future<int> _token(String id,int epoch,{String? text,List<Map<String,String>>? messages})async{
    final req=<String,Object?>{'role':'chat',if(text!=null)'content':text,if(messages!=null)'messages':_messages(messages)};
    _need(text==null||text.runes.length<=32768&&utf8.encode(text).length<=128*1024,'request_too_large');
    final r=await selection.connection.request('POST','${_prefix}tokenize',body:req,lease:id);_check(epoch);_response(r,'chat');
    final n=r['tokens'];_need(r['role']=='chat'&&n is int&&n>=0&&n<=algomaryContext*8&&(messages==null||n>0),'invalid_token_count');return n as int;
  }
  @override Future<int> contextTokens()async{_liveLease();return algomaryContext;}
  @override Future<int> countPromptTokens(List<Map<String,String>> messages)=>_exclusive((e,id)=>_token(id,e,messages:messages));
  @override Future<int> countText(String text)=>_exclusive((e,id)=>_token(id,e,text:text));
  @override Future<GenerationOutput> generateTask(ModelTask task,GenerationRequest request)=>_exclusive((epoch,id)async{
    final role=_task(task);final m=_messages(request.messages);final output=request.maxTokens??700;
    if(output<1||output>algomaryMaxOutput)throw const ExecutionBudgetFailure('ميزانية صياغة تتجاوز 1024 رمزًا المتحقق منها');
    final count=await _token(id,epoch,messages:m);_check(epoch);
    if(count+output+64>algomaryContext)throw const ExecutionBudgetFailure('سياق الغماري المتحقق لا يتسع للنص كاملاً؛ لم يُبتر');
    _event('role_dispatch',{'requestedTask':task.name,'requestedRegistryId':_entry.id,'expectedRoleIdentity':_leased['chat']});
    final r=await selection.connection.request('POST','${_prefix}complete',lease:id,body:{'role':role,'messages':m,'max_tokens':output});
    _check(epoch);_response(r,'chat');final text=r['text'],finish=r['finish_reason'];
    _need(r['role']==role&&text is String&&text.trim().isNotEmpty&&utf8.encode(text).length<=128*1024&&{'stop','length'}.contains(finish),'invalid_completion');
    // A length-limited completion is partial even if it happens to parse.
    // Do not expose it as a completed role or pass it into the verifier.
    if(finish!='stop'){
      _event('generation_failed',{'requestedTask':task.name,'code':'generation_incomplete','finishReason':finish});
      throw const AlgomaryRoleFailure('generation_incomplete');
    }
    _event('generation_complete',{'requestedTask':task.name,'actualRoleIdentity':_leased['chat'],'contextActual':algomaryContext,
      'finishReason':finish,'streamed':false,'actualExecutionProven':true});
    final answer=text as String;request.onText?.call(answer);return GenerationOutput(answer,streamed:false);
  });
  @override Future<String> complete(List<Map<String,String>> m,{int maxTokens=700})async=>(await generateTask(selectedTask,GenerationRequest(m,maxTokens:maxTokens))).text;
  @override Future<String> completeResearch(List<Map<String,String>> m,{int maxTokens=768,void Function(String)? onText})async=>(await generateTask(ModelTask.read,GenerationRequest(m,kind:GenerationKind.research,maxTokens:maxTokens,onText:onText))).text;
  @override Future<String> completeAnalysis(List<Map<String,String>> m,{int maxTokens=1024,void Function(String)? onText})async=>(await generateTask(selectedTask,GenerationRequest(m,kind:GenerationKind.analysis,maxTokens:maxTokens,onText:onText))).text;
  @override Future<List<double>> embed(String text)async=>(await embedMany([text])).single;
  @override Future<List<List<double>>> embedMany(List<String> texts)async{
    if(texts.isEmpty)return [];
    return _exclusive((epoch,id)async{
      _need(_leased.containsKey('embedding'),'role_unavailable');
      _need(texts.length<=256&&texts.every((t)=>t.trim().isNotEmpty&&t.runes.length<=3000),'request_too_large');
      final result=<List<double>>[];
      for(var offset=0;offset<texts.length;offset+=16){
        final batch=texts.skip(offset).take(16).toList();
        final r=await selection.connection.request('POST','/v1/embeddings',lease:id,body:{'model':'local-embedding','input':batch,'encoding_format':'float'});
        _check(epoch);_response(r,'embedding');final rows=r['data'];
        _need(r['object']=='list'&&rows is List&&rows.length==batch.length,'invalid_embedding');final list=rows as List;
        for(var i=0;i<list.length;i++){
          final row=_map(list[i]);final vector=row['embedding'];
          _need(row['object']=='embedding'&&row['index']==i&&vector is List&&vector.length==1024&&vector.every((x)=>x is num&&x.isFinite),'invalid_embedding');
          final values=(vector as List).map((x)=>(x as num).toDouble()).toList();final norm=sqrt(values.fold<double>(0,(sum,x)=>sum+x*x));
          _need(norm.isFinite&&norm>=.98&&norm<=1.02,'invalid_embedding');result.add(values);
        }
      }
      _event('embedding_complete',{'actualRoleIdentity':_leased['embedding'],'dimension':1024,'items':result.length,'contextActual':algomaryContext,'actualExecutionProven':true});return result;
    });
  }
  @override void cancel()=>clearAuthorization();
  @override Future<void> stop()async{if(_closed)return;_closed=true;clearAuthorization();await _releasing;await _telemetry.close();}
  bool authorizes(ModelEntry entry,ModelTask task)=>hasLiveLease&&_mode!=null&&entry.id==_entry.id&&entry.providerRef==algomaryRoleProvider&&
    entry.weightId==_entry.weightId&&entry.engine==engineExternal&&languageTasks.contains(task);
}
class AlgomaryPrivateRoleAdapter implements EngineAdapter,EngineTokenBudgetAdapter,ExecutionCheckpointGuard,AuthorizedPrivateRoleAdapter{
  AlgomaryPrivateRoleAdapter(this.runtime);
  final AlgomaryRoleRuntime runtime;
  @override String get engineId=>engineExternal;
  @override bool get selectsModel=>true;
  @override Set<EngineCapability> get capabilities=>{EngineCapability.generate,EngineCapability.research,EngineCapability.analyze,EngineCapability.embed};
  @override bool authorizesPrivateRole(ModelEntry entry,ModelTask task)=>runtime.authorizes(entry,task);
  @override AiTokenBudgetBackend get tokens=>runtime;
  @override Future<void> verifyCheckpointIdentity()=>runtime.validateExecutionIdentity();
  @override Future<GenerationOutput> generate(GenerationRequest r)=>runtime.generateTask(r.task??switch(r.kind){GenerationKind.research=>ModelTask.read,GenerationKind.analysis=>ModelTask.analyze,GenerationKind.chat=>ModelTask.chat},r);
  @override Future<List<List<double>>> embed(List<String> texts)=>runtime.embedMany(texts);
  @override Future<List<AiRank>> rerank(String q,List<String> docs)=>Future.error(const AlgomaryRoleFailure('reranker_unverified'));
  @override void cancel()=>runtime.cancel();
  @override Future<void> stop()async{} // borrowed adapter; runtime owns lease
}

