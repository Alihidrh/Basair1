import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'ai_answer_segments.dart';
import 'ai_answer_text_verifier.dart';
import 'ai_evidence_identity.dart';
import 'ai_pipeline_progress.dart';
import 'ai_role_runtime.dart';
import 'algomary_role_runtime.dart';
import 'ai_source.dart';
import 'local_ai_chat.dart';
import 'local_ai_service.dart';
import 'local_ai_store.dart';

/// Candidate integration for an ALREADY ACTIVE Basair window, not a library loader.
/// Requires the owner to accept the normal Basair chat/checkpoint/journal writes.
/// The owning window must hold its existing UI operation lease across the action.
typedef OwnerLease = Future<Map<String, Object?>> Function(
    Future<Map<String, Object?>> Function() action);
typedef ActiveScope = Future<List<String>?> Function();

bool isAuthorizedScope(List<String> granted, List<String>? active,
    List<String> requested) {
  if (active == null || granted.isEmpty || requested.isEmpty ||
      requested.length > 200 || requested.toSet().length != requested.length) {
    return false;
  }
  final a=active.toSet(), g=granted.toSet();
  return requested.every((id)=>id.isNotEmpty && g.contains(id) && a.contains(id));
}

/// Approval uses Basair's own final state, semantic review decision, and literal
/// verification. Do not display raw generated prose as approved evidence.
StructuredAnswer? verifyResearchReply(AiReply reply, List<AiSource> exact,
    Set<String> authorized) {
  final answer=reply.structured;
  if (!reply.state.approved || answer == null || !answer.documented ||
      answer.assessment?['decision']!='model_review_passed' ||
      exact.isEmpty || exact.length!=reply.sources.length ||
      exact.any((e)=>!authorized.contains(e.documentId) ||
          !e.hasEvidenceIdentity || e.bodyIsExcerpt ||
          e.bodySha256!=paragraphDigest(e.body))) {return null;}
  final check=verifyAnswerText(answer,exact);
  if (check.failures.isNotEmpty || !check.answer.documented) return null;
  return check.answer;
}

/// Only selected local-role runtime with active explicit owner grant. No request
/// from the client can specify a path, model, runtime, library, or free-chat mode.
class AiLocalResearchBridge {
  AiLocalResearchBridge._(this._service,this._chat,this._scope,this._lease,
      this._grant,this._token,this._expires);
  final LocalAiService _service;
  final LocalAiChat _chat;
  final ActiveScope _scope;
  final OwnerLease _lease;
  final List<String> _grant;
  final String _token;
  final DateTime _expires;
  HttpServer? _server;
  Timer? _expiryTimer;
  bool _busy=false,_revoked=false,_runningOwnerAction=false;
  LocalAiStore get _store=>_service.store;

  /// No initialization is performed here: the selected active store must have
  /// initialized via the original UI and already have its existing lexical index.
  /// Only native AiRoleRuntime or the concrete, separately authorized private Algomary runtime.
  static Future<AiLocalResearchBridge> start({
    required LocalAiService service,
    required LocalAiChat chat,
    required ActiveScope activeScope,
    required OwnerLease ownerLease,
    required List<String> authorizedDocumentIds,
    required bool ownerAcceptedExistingJournalAndChatWrites,
    bool ownerAcceptedPrivateRoleTransfer=false,
    Duration ttl=const Duration(minutes:10),
  }) async {
    final remote=service.backend is AlgomaryRoleRuntime?service.backend as AlgomaryRoleRuntime:null;
    if (!ownerAcceptedExistingJournalAndChatWrites ||
        !identical(chat.service,service) || !identical(chat.store,service.store) ||
        (service.backend is! AiRoleRuntime&&(remote==null||!ownerAcceptedPrivateRoleTransfer)) || !service.structuredAnswers ||
        service.review==null || service.readerSetup==null ||
        service.supplementary==null || service.synthesis==null ||
        !service.store.initializedForResearchBridge || service.store.ftsAvailable!=true || ttl<=Duration.zero ||
        ttl>const Duration(minutes:30)) {throw StateError('research_not_ready');}
    final grant=List<String>.unmodifiable(authorizedDocumentIds);
    if(!isAuthorizedScope(grant,await activeScope(),grant)) {
      throw StateError('scope_not_authorized');
    }
    if(remote!=null)await remote.freshBridgeMetadata();
    final random=Random.secure();
    final token=base64Url.encode(List<int>.generate(32,(_)=>random.nextInt(256)));
    final bridge=AiLocalResearchBridge._(service,chat,activeScope,ownerLease,
        grant,token,DateTime.now().add(ttl));
    // Read-only readiness: no initialize(), indexLibrary(), or ensureLexicalIndex().
    await bridge._revisions();
    final server=await HttpServer.bind(InternetAddress.loopbackIPv4,0,shared:false);
    bridge._server=server;
    bridge._expiryTimer=Timer(ttl,()=>unawaited(bridge.close()));
    server.listen((r)=>unawaited(bridge._handle(r).catchError((Object _){})));
    return bridge;
  }

  /// Display these locally in Basair to the OWNER only; never log or send a token
  /// as a model prompt. Copy into the secure main-process Cherry connection.
  String get endpoint=>'http://127.0.0.1:${_server?.port}';
  String get bearerToken=>_token;
  bool get active=>_valid&&_server!=null;
  bool get _valid=>!_revoked&&DateTime.now().isBefore(_expires);

  Future<({String library,int corpus,int index})> _revisions() async {
    // active store ftsAvailable==true ensures lexicalCandidates will not create/rebuild.
    if(!_store.initializedForResearchBridge||_store.ftsAvailable!=true)throw StateError('index_not_ready');
    final db=_store.db;
    final meta=await db.query('local_meta',columns:['key','value'],
        where:'key IN (?,?)',whereArgs:[libraryIdentityKey,'ai_fts_v1_ready']);
    final m={for(final row in meta)row['key']:row['value']};
    final id=m[libraryIdentityKey];
    if(id is! String||!id.startsWith('basair-library-v1:')||
        m['ai_fts_v1_ready']!='1'){throw StateError('index_not_ready');}
    final corpus=(await db.rawQuery('SELECT value FROM ai_corpus_revision WHERE id=1')).single['value'];
    final index=(await db.rawQuery('SELECT value FROM ai_search_revision WHERE id=1')).single['value'];
    if(corpus is! int||index is! int)throw StateError('index_not_ready');
    return (library:id,corpus:corpus,index:index);
  }

  bool _authorized(String? value) {
    final expected='Bearer $_token';
    if(value==null||value.length!=expected.length)return false;
    var different=0;
    for(var i=0;i<expected.length;i++){different|=value.codeUnitAt(i)^expected.codeUnitAt(i);}
    return different==0;
  }

  Future<void> _reply(HttpResponse res,int code,Map<String,Object?> data) async {
    res.statusCode=code;
    res.headers.contentType=ContentType.json;
    res.headers.set(HttpHeaders.cacheControlHeader,'no-store');
    res.headers.set('X-Content-Type-Options','nosniff');
    res.write(jsonEncode(data));await res.close();
  }

  Future<void> _handle(HttpRequest r) async {
    final res=r.response;
    if(!_valid || r.connectionInfo?.remoteAddress.address!='127.0.0.1' ||
        !_authorized(r.headers.value(HttpHeaders.authorizationHeader)) ||
        r.headers.value('Origin')!=null) {
      await _reply(res,403,{'error':'unauthorized'});return;
    }
    if(r.method=='GET'&&r.uri.path=='/v1/basair/research/capabilities'&&!r.uri.hasQuery){
      final selected=await _scope();
      if(selected==null||!isAuthorizedScope(_grant,selected,_grant)){
        await _reply(res,403,{'error':'scope_not_authorized'});return;
      }
      final remote=_service.backend is AlgomaryRoleRuntime?_service.backend as AlgomaryRoleRuntime:null;
      Map<String,Object?>? runtime;
      if(remote!=null){
        try{runtime=await remote.freshBridgeMetadata();}
        catch(_){await _reply(res,503,{'error':'research_not_completed'});return;}
      }
      if(!_valid){await _reply(res,403,{'error':'revoked'});return;}
      if(!isAuthorizedScope(_grant,await _scope(),_grant)){await _reply(res,403,{'error':'scope_not_authorized'});return;}
      await _reply(res,200,{'contract':'basair-research/v1','modes':['analysis'],
        'documentIds':_grant,'expiresAt':_expires.toUtc().toIso8601String(),
        'journalConsent':true,'privateLocalOnly':true,if(runtime!=null)'runtime':runtime});return;
    }
    if(r.method!='POST'||r.uri.path!='/v1/basair/answer'||r.uri.hasQuery||
        r.headers.contentType?.mimeType!='application/json') {
      await _reply(res,404,{'error':'not_found'});return;
    }
    if(_busy){await _reply(res,409,{'error':'busy'});return;}
    _busy=true;
    try{
      final bytes=<int>[];
      await for(final chunk in r.timeout(const Duration(seconds:10))){
        if(bytes.length+chunk.length>32768)throw const FormatException();
        bytes.addAll(chunk);
      }
      final data=jsonDecode(utf8.decode(bytes));
      if(data is! Map<String,dynamic>||
          data.keys.toSet().difference({'query','documentIds'}).isNotEmpty||
          data['query'] is! String||data['documentIds'] is! List||
          (data['documentIds'] as List).any((x)=>x is! String)){throw const FormatException();}
      final query=(data['query'] as String).trim();
      final ids=List<String>.unmodifiable((data['documentIds'] as List).cast<String>());
      if(query.isEmpty||query.runes.length>1600)throw const FormatException();
      if(!isAuthorizedScope(_grant,await _scope(),ids)) {
        await _reply(res,403,{'error':'scope_not_authorized'});return;
      }
      final result=await _lease(()=>_answer(query,ids));
      if(utf8.encode(jsonEncode(result)).length>4*1024*1024)throw StateError('response_too_large');
      if(_valid){await _reply(res,200,result);}
      else {await _reply(res,403,{'error':'revoked'});}
    }on FormatException{await _reply(res,400,{'error':'invalid_request'});}
    catch(_){await _reply(res,503,{'error':'research_not_completed'});}
    finally{_busy=false;}
  }

  Future<Map<String,Object?>> _answer(String query,List<String> ids) async {
    if(!_valid||!isAuthorizedScope(_grant,await _scope(),ids)) {
      throw StateError('scope_not_authorized');
    }
    final before=await _revisions();
    // LocalAiChat.send uses prepareTask, prepareChatRuntime, execution identity,
    // actual LocalAiService.answer and releaseChatRuntime; retains existing journal.
    // New dedicated local conversation per request; never reuse arbitrary history.
    _service.progress?.start('analysis');
    final remote=_service.backend is AlgomaryRoleRuntime?_service.backend as AlgomaryRoleRuntime:null;
    _runningOwnerAction=true;
    try {
      remote?.authorizeSend(mode:'analysis',documentIds:ids,ownerApproved:true);
      await _chat.send(query,mode:'analysis',documentIds:ids,
          context:const {'origin':'authorized_local_research_bridge'});
    } finally {
      remote?.clearAuthorization();
      _runningOwnerAction=false;
    }
    final reply=_service.lastReply;
    if(reply==null||!_valid||before!=await _revisions()||
        !isAuthorizedScope(_grant,await _scope(),ids)){throw StateError('changed');}
    final exact=<AiSource>[];
    final sources=<Map<String,Object?>>[];
    for(final source in reply.sources){
      if(!ids.contains(source.documentId)||source.libraryId!=before.library||
          source.libraryRevision!=before.corpus||!source.hasEvidenceIdentity) {
        throw StateError('source_mismatch');
      }
      final resolved=await EvidenceIdentityStore(_store.db).resolve(source);
      final fresh=resolved.source;
      if(!resolved.usable||fresh==null||fresh.bodySha256!=paragraphDigest(fresh.body)||
          fresh.bodyIsExcerpt||fresh.body.length>24000){throw StateError('source_changed');}
      exact.add(fresh);
      final rows=await _store.db.query('documents',columns:['audio_url','video_url'],
          where:'id=?',whereArgs:[fresh.documentId],limit:1);
      if(rows.length!=1)throw StateError('source_changed');
      final links=<String,String>{};
      for(final kind in ['audio','video']){
        final value=rows.single['${kind}_url'];
        if(value is String&&value.length<=4096){
          final url=Uri.tryParse(value);
          if(url!=null&&['http','https'].contains(url.scheme)&&url.host.isNotEmpty&&
              url.userInfo.isEmpty&&!value.contains(RegExp(r'[\x00-\x1f\x7f]'))){links[kind]=value;}
        }
      }
      sources.add({'documentId':fresh.documentId,'sequence':fresh.sequence,
        'title':fresh.title,'date':fresh.date,'body':fresh.body,
        'segmentId':fresh.segmentId,'bodySha256':fresh.bodySha256,
        'libraryId':fresh.libraryId,'libraryRevision':fresh.libraryRevision,
        'evidenceVersion':fresh.evidenceVersion,'originalMediaLinks':links});
    }
    if(before!=await _revisions()||!_valid||
        !isAuthorizedScope(_grant,await _scope(),ids)){throw StateError('changed');}
    final approved=verifyResearchReply(reply,exact,ids.toSet());
    if(approved==null){return {'contract':'basair-research/v1',
      'status':reply.sources.isEmpty?'no_verified_evidence':'not_approved',
      'state':reply.state.name,'sources':sources,'segments':const [],
      'semanticTruthVerified':false};}
    return {'contract':'basair-research/v1','status':'approved_grounded',
      'state':reply.state.name,'sources':sources,
      'segments':approved.segments.map((s)=>s.toJson()).toList(),
      'semanticTruthVerified':false};
  }

  Future<void> close() async {
    _revoked=true;_expiryTimer?.cancel();
    // Cancel only work actually started by this bridge while its lease is held.
    if(_runningOwnerAction)_chat.cancel();
    final server=_server;_server=null;
    if(server!=null)await server.close(force:true);
  }
}
