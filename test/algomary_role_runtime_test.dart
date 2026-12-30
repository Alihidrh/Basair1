import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:albaynat_true_rebuild/algomary_role_runtime.dart';
import 'package:albaynat_true_rebuild/algomary_role_settings.dart';
import 'package:albaynat_true_rebuild/ai_engine_adapter.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_runtime_identity.dart';
import 'package:albaynat_true_rebuild/ai_execution_event.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_chat.dart';
import 'package:albaynat_true_rebuild/ai_local_research_bridge.dart';
import 'package:albaynat_true_rebuild/ai_role_runtime.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_setup.dart';
import 'package:albaynat_true_rebuild/ai_evidence_identity.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart';
import 'package:albaynat_true_rebuild/ai_supplementary_search.dart';
import 'ai_evidence_reader_test.dart' show verdictsFor;
import 'ai_supplementary_search_test.dart' show seed, qc, small, attributed, isGapPrompt;
import 'ai_synthesis_test.dart' show cfg2, defaultMap, defaultReduce;
import 'support/semantic_review_fixture.dart';

String hex(String ch)=>List.filled(64,ch).join();
String get bearer=>'basair-role-${hex('f')}';
Map<String,dynamic> capabilities({String? chatPin,bool embedding=true,String? embeddingHash})=>{
  'version':1,'enabled':true,'lease_ttl_seconds':900,'remote_tls_required':true,'max_embedding_batch':16,'max_calls_per_lease':256,
  'context_envelope':{'tokens':4096,'max_output_tokens':1024,'reserved_prompt_margin':64,'max_messages':64,
    'max_request_bytes':262144,'max_text_bytes':131072},
  'roles':{
    'chat':{'available':true,'model':'local-chat','identity':chatPin??hex('a'),'context_tokens':4096,
      'weights_sha256':'a8caa7fecf38d064f216f66d3d59641c1fbefdca9756af0703f4a872ab852eeb','weights_bytes':5592226016,
      'runtime_verified':true,'tokenizer_verified':true,'task_roles':['chat','plan','read','query','analyze','synthesize','write','review','correct']},
    'embedding':embedding?{'available':true,'model':'local-embedding','identity':hex('b'),'context_tokens':4096,
      'weights_sha256':embeddingHash??'06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439','weights_bytes':639150592,
      'runtime_verified':true,'tokenizer_verified':true,'semantic_model_id':'qwen3-embedding-0.6b-q8_0-1024-chunk650-v1',
      'dimension':1024,'pooling':'last','normalization':'l2','golden_compared':true}:
      {'available':false,'model':'local-embedding','reason':'role_runtime_unverified'},
    'reranker':{'available':false,'model':'local-reranker','reason':'unverified_identity'}
  }
};
class Fixture{
  late HttpServer server;
  final calls=<String>[];
  final tasks=<String>[];
  final posted=<Map<String,dynamic>>[];
  Map<String,String> leased={};
  String chatPin=hex('a');
  bool wrongResultIdentity=false,wrongEmbedding=false,redirect=false;
  String finishReason='stop';
  bool scriptedPipeline=false;
  int tokens=10,releases=0;
  Completer<void>? holdCompletion;
  String get url=>'http://127.0.0.1:${server.port}';
  Future<void> start()async{
    server=await HttpServer.bind(InternetAddress.loopbackIPv4,0);
    server.listen((req)async{
      try{
        final path=req.uri.path;calls.add(path);
        Future<void> send(int status,Map<String,Object?> data)async{
          req.response.statusCode=status;req.response.headers.contentType=ContentType.json;req.response.write(jsonEncode(data));await req.response.close();
        }
        if(req.headers.value('authorization')!='Bearer $bearer'){await send(401,{'error':{'message':'role_auth_required'}});return;}
        if(redirect){
          req.response.statusCode=302;req.response.headers.set('location','$url/unexpected');await req.response.close();return;
        }
        Map<String,dynamic> body={};if(req.method=='POST'){
          body=jsonDecode(await utf8.decoder.bind(req).join()) as Map<String,dynamic>;posted.add(body);
        }
        if(path.endsWith('/capabilities')){await send(200,capabilities(chatPin:chatPin));return;}
        if(path.endsWith('/lease')){
          leased=Map<String,String>.from(body['expected_identities'] as Map);
          await send(200,{'lease_id':hex('c'),'expires_in_seconds':900,'identities':leased});return;
        }
        if(req.headers.value('X-Basair-Role-Lease')!=hex('c')){await send(403,{'error':{'message':'role_invalid_lease'}});return;}
        if(path.endsWith('/lease/status')){await send(200,{'lease_id':hex('c'),'active':true,'identities':leased,'expires_in_seconds':890});return;}
        if(path.endsWith('/lease/release')){releases++;await send(200,{'released':true,'inflight_result_discarded':false});return;}
        if(path.endsWith('/tokenize')){
          final content=body['content'] as String? ??
              (body['messages'] as List? ?? []).map((m)=>(m as Map)['content']).join('\n');
          final count=scriptedPipeline?(content.length/2).ceil():tokens;
          await send(200,{'role':'chat','model':'local-chat','basair_identity':leased['chat'],'actual_context':4096,'tokens':count});return;
        }
        if(path.endsWith('/complete')){
          tasks.add(body['role'] as String);await holdCompletion?.future;
          final messages=[for(final m in body['messages'] as List)Map<String,String>.from(m as Map)];
          final result=scriptedPipeline?_scriptedResearch(messages):'إجابة اختبارية';
          await send(200,{'role':body['role'],'model':'local-chat','basair_identity':wrongResultIdentity?hex('d'):leased['chat'],
            'actual_context':4096,'text':result,'finish_reason':finishReason});return;
        }
        if(path=='/v1/embeddings'){
          final items=body['input'] as List;
          await send(200,{'object':'list','model':'local-embedding','basair_identity':leased['embedding'],'actual_context':4096,
            'data':[for(var i=0;i<items.length;i++){'object':'embedding','index':wrongEmbedding?i+1:i,
              'embedding':[1.0,...List.filled(1023,0.0)]}]});return;
        }
        await send(404,{'error':{'message':'role_not_found'}});
      }catch(_){try{await req.response.close();}catch(_){}}
    });
  }
  // Identical deterministic test-protocol decisions to the native pipeline
  // fixture, not real semantic model judgments or model quality evidence.
  String _scriptedResearch(List<Map<String,String>> messages){
    final user=messages.last['content']!;
    if(user.contains('<answer_review_data>'))return semanticReviewFixture(messages);
    if(user.contains('<answer_correction_data>')){
      final data=jsonDecode(user.split('<answer_correction_data>\n').last.split('\n</answer_correction_data>').first) as Map;
      final sources=data['sources'] as List;
      return jsonEncode({'segments':[for(var i=0;i<sources.length;i++)
        {'kind':'quote','text':(sources[i] as Map)['body'],'refs':[i+1]}]});
    }
    if(isGapPrompt(messages))return attributed('الإنفاق التطوعي');
    if(user.contains('<library_data>'))return '{"segments":[{"kind":"quote","text":"اقتباس مخترع للفحص","refs":[1]}]}';
    if(user.contains('<notes>'))return defaultReduce(messages,0);
    if(user.contains('<passages>')&&user.contains('\nالتاريخ: '))return defaultMap(messages,0);
    return verdictsFor(messages);
  }
  Future<AlgomaryRoleRuntime> runtime()async{
    final c=AlgomaryRoleConnection(url,bearer);return AlgomaryRoleRuntime(AlgomaryRoleSelection(c,await c.discover()));
  }
  Future<void> close()=>server.close(force:true).then((_) {});
}
Future<void> until(bool Function() ready)async{
  final stop=DateTime.now().add(const Duration(seconds:5));
  while(!ready()&&DateTime.now().isBefore(stop)){await Future<void>.delayed(const Duration(milliseconds:10));}
  expect(ready(),isTrue);
}
final prompt=[{'role':'user','content':'سؤال اصطناعي'}];
Future<List<Map<String,Object?>>> storeMarker(LibraryDatabase library)=>library.db.query('local_meta',where:'key=?',whereArgs:['ai_fts_v1_ready']);

class _RealLoopbackHttp extends HttpOverrides {}
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  final prior=HttpOverrides.current;
  setUpAll((){HttpOverrides.global=_RealLoopbackHttp();});
  tearDownAll((){HttpOverrides.global=prior;});
  test('reject remote cleartext / owner key / untrusted URL components',(){
    for(final bad in ['http://106.168.2.174:18110','https://user:pass@host','https://host/path','https://host?x=y','http://localhost:1']){
      expect(()=>algomaryRoleEndpoint(bad),throwsA(isA<AlgomaryRoleFailure>()));
    }
    expect(()=>AlgomaryRoleConnection('http://127.0.0.1:1','owner-key'),throwsA(isA<AlgomaryRoleFailure>()));
    expect(algomaryRoleEndpoint('https://internal.example:443').scheme,'https');
  });
  test('capabilities require exact index and model identities; no reranker claim',(){
    final good=AlgomaryRoleCapabilities.parse(capabilities());
    expect(good.ready,isTrue);expect(good.reranker.available,isFalse);
    expect(()=>AlgomaryRoleCapabilities.parse(capabilities(embeddingHash:hex('d'))),throwsA(isA<AlgomaryRoleFailure>()));
    expect(AlgomaryRoleCapabilities.parse(capabilities(embedding:false)).ready,isFalse);
    final wire=good.bridgeMetadata(Uri.parse('https://internal.example'));
    expect((wire['roles'] as Map).keys.toSet(),{'planner','reader','reasoner','reviewer','composer','embedding','tokenization','reranker'});
    expect(jsonEncode(wire),isNot(contains(bearer)));
  });
  test('scope, lease, roles, tokenizer, vectors, and genuine completion request',()async{
    final f=Fixture();await f.start();addTearDown(f.close);
    final r=await f.runtime();addTearDown(r.stop);
    final count=f.calls.length;
    await expectLater(r.prepareChatRuntime(),throwsA(isA<AlgomaryRoleFailure>()));expect(f.calls.length,count);
    expect(()=>r.authorizeSend(mode:'analysis',documentIds:null,ownerApproved:true),throwsA(isA<AlgomaryRoleFailure>()));
    r.authorizeSend(mode:'analysis',documentIds:['A'],ownerApproved:true);
    expect(()=>r.verifyAuthorizedScope('analysis',['B']),throwsA(isA<AlgomaryRoleFailure>()));
    r.verifyAuthorizedScope('analysis',['A']);await r.prepareTask('سؤال','analysis');
    final id=await r.prepareChatRuntime();expect(parseChatRuntimeIdentity(id),startsWith('basair-chat-algomary-runtime-v1:'));
    expect(id,isNot(startsWith('basair-chat-runtime-v1:')));
    await r.validateChatRuntime();
    final entry=r.operation.of(ModelTask.read).entry!;
    expect(permitsAuthorizedPrivateRole(entry,ModelTask.read,r.adapters[engineExternal]),isTrue);
    expect(permitsAuthorizedPrivateRole(entry,ModelTask.read,LlamaCppAdapter(r)),isFalse);
    expect(await r.countPromptTokens(prompt),10);expect(await r.contextTokens(),4096);
    for(final task in [ModelTask.plan,ModelTask.read,ModelTask.analyze,ModelTask.synthesize,ModelTask.write,ModelTask.review,ModelTask.correct]){
      final output=await r.generateTask(task,GenerationRequest(prompt,maxTokens:128));expect(output.text,'إجابة اختبارية');expect(output.streamed,isFalse);
    }
    expect(f.tasks,['plan','read','analyze','synthesize','write','review','correct']);
    final embeddings=await r.embedMany(['نص 1','نص 2']);
    expect(embeddings.map((x)=>x.length).toList(),[1024,1024]);expect(embeddings.first.first,1);
    final lease=f.posted.firstWhere((x)=>x.containsKey('scope_id'));
    expect(lease['scope_id'],matches(RegExp(r'^[a-f0-9]{48}$')));
    expect(jsonEncode(lease),isNot(contains('وثيقة')));
    expect(r is AiRerankBackend,isFalse);
    r.clearAuthorization();await until(()=>f.releases==1);
    expect(permitsAuthorizedPrivateRole(entry,ModelTask.read,r.adapters[engineExternal]),isFalse);
  });
  test('budget and identity refusal stop before sending or never approve changed identity',()async{
    final f=Fixture();await f.start();addTearDown(f.close);
    final r=await f.runtime();addTearDown(r.stop);
    r.authorizeSend(mode:'free',documentIds:null,ownerApproved:true);await r.prepareChatRuntime(includeRetrieval:false);
    f.tokens=4070;
    await expectLater(r.complete(prompt,maxTokens:128),throwsA(isA<ExecutionBudgetFailure>()));
    expect(f.tasks,isEmpty);f.tokens=10;f.wrongResultIdentity=true;
    await expectLater(r.complete(prompt),throwsA(isA<AlgomaryRoleFailure>()));await until(()=>f.releases==1);
    final before=f.tasks.length;await expectLater(r.complete(prompt),throwsA(isA<AlgomaryRoleFailure>()));expect(f.tasks.length,before);
  });
  test('model pin change before lease, redirect and embedding index changes fail closed',()async{
    final f=Fixture();await f.start();addTearDown(f.close);
    final r=await f.runtime();addTearDown(r.stop);
    f.chatPin=hex('d');r.authorizeSend(mode:'analysis',documentIds:['A'],ownerApproved:true);
    await expectLater(r.prepareChatRuntime(),throwsA(isA<AlgomaryRoleFailure>()));expect(f.calls.where((x)=>x.endsWith('/lease')),isEmpty);
    r.clearAuthorization();f.chatPin=hex('a');r.authorizeSend(mode:'analysis',documentIds:['A'],ownerApproved:true);
    await r.prepareChatRuntime();f.wrongEmbedding=true;
    await expectLater(r.embedMany(['a','b']),throwsA(isA<AlgomaryRoleFailure>()));
    f.redirect=true;final c=AlgomaryRoleConnection(f.url,bearer);
    await expectLater(c.discover(),throwsA(isA<AlgomaryRoleFailure>()));expect(f.calls, isNot(contains('/unexpected')));
  });
  test('length-limited remote completion is incomplete and cannot reach evidence review as a completed role',()async{
    final f=Fixture();await f.start();addTearDown(f.close);
    final r=await f.runtime();addTearDown(r.stop);
    r.authorizeSend(mode:'free',documentIds:null,ownerApproved:true);
    await r.prepareChatRuntime(includeRetrieval:false);
    f.finishReason='length';
    final visible=<String>[];
    await expectLater(r.generateTask(ModelTask.chat,GenerationRequest(prompt,maxTokens:128,onText:visible.add)),
      throwsA(isA<AlgomaryRoleFailure>().having((e)=>e.code,'code','generation_incomplete')));
    expect(visible,isEmpty);
    await until(()=>f.releases==1);
    expect(r.hasLiveLease,isFalse);
  });
  test('cancelled in-flight response discarded, lease released',()async{
    final f=Fixture();await f.start();addTearDown(f.close);
    final r=await f.runtime();addTearDown(r.stop);
    r.authorizeSend(mode:'free',documentIds:null,ownerApproved:true);await r.prepareChatRuntime(includeRetrieval:false);
    f.holdCompletion=Completer<void>();
    final pending=r.complete(prompt);final assertion=expectLater(pending,throwsA(isA<AiCancelled>()));
    await until(()=>f.tasks.isNotEmpty);r.cancel();f.holdCompletion!.complete();
    await assertion;await until(()=>f.releases==1);
  });
  testWidgets('Arabic settings require explicit endpoint confirmation and tested identities',(tester)async{
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:AlgomaryRoleSettingsDialog(
      initialEndpoint:'http://127.0.0.1:19001',discoverForTest:(_)async=>AlgomaryRoleCapabilities.parse(capabilities())))));
    final testButton=find.byKey(const Key('algomary-role-test'));
    final apply=find.byKey(const Key('algomary-role-apply'));
    expect(tester.widget<OutlinedButton>(testButton).onPressed,isNull);
    expect(tester.widget<FilledButton>(apply).onPressed,isNull);
    await tester.enterText(find.byKey(const Key('algomary-role-token')),bearer);
    await tester.ensureVisible(find.byKey(const Key('algomary-role-trust')));
    await tester.tap(find.byKey(const Key('algomary-role-trust')));await tester.pump();
    await tester.ensureVisible(testButton);await tester.tap(testButton);await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(apply).onPressed,isNotNull);
    expect(find.text('إعادة الترتيب'),findsOneWidget);
  });
  test('existing LocalAiChat entry point persists distinct runtime, and refuses scope mismatch before sending',()async{
    final f=Fixture();await f.start();addTearDown(f.close);
    final root=await Directory.systemTemp.createTemp('basair_algomary_fixture_');addTearDown(()=>root.delete(recursive:true));
    final library=await LibraryDatabase.open(supportDirectory:root);addTearDown(library.close);
    final store=LocalAiStore(library);await store.initialize();addTearDown(store.closeSearch);
    final runtime=await f.runtime();addTearDown(runtime.stop);
    final svc=LocalAiService(store,runtime,options:const AiOptions(),structuredAnswers:true);
    final chat=LocalAiChat(store,svc);
    runtime.authorizeSend(mode:'analysis',documentIds:['A'],ownerApproved:true);
    final before=f.calls.length;
    await expectLater(chat.send('رفض نطاق',mode:'analysis',documentIds:['B']),throwsA(isA<AlgomaryRoleFailure>()));
    await expectLater(svc.answer('رفض نطاق',mode:'analysis',documentIds:['B']),throwsA(isA<AlgomaryRoleFailure>()));
    await expectLater(svc.indexLibrary(),throwsA(isA<AlgomaryRoleFailure>()));
    expect(f.calls.length,before);runtime.clearAuthorization();
    runtime.authorizeSend(mode:'free',documentIds:null,ownerApproved:true);
    int? session;await chat.send('مرحبًا',mode:'free',onAccepted:(id){session=id;});
    expect(session,isNotNull);
    final context=await store.sessionContext(session!);
    expect(context[chatRuntimeContextKey],startsWith('basair-chat-algomary-runtime-v1:'));
    expect((await store.messages(session!)).map((x)=>x['role']),contains('assistant'));
    runtime.clearAuthorization();
  });
  test('reopen existing lexical index with reads only; missing readiness requires explicit preparation',()async{
    final root=await Directory.systemTemp.createTemp('basair_lexical_reuse_');addTearDown(()=>root.delete(recursive:true));
    final library=await LibraryDatabase.open(supportDirectory:root);addTearDown(library.close);
    final original=LocalAiStore(library);await original.initialize();addTearDown(original.closeSearch);
    await seed(library);
    expect(await original.inspectBridgeLexicalReadiness(),BridgeLexicalReadiness.needsPreparation);
    expect(await storeMarker(library),isEmpty);
    await original.ensureLexicalIndex();
    await EvidenceIdentityStore(original.db).libraryId();
    final revisions=await original.db.rawQuery('SELECT value FROM ai_corpus_revision');
    final searchRevision=await original.db.rawQuery('SELECT value FROM ai_search_revision');
    final rows=await original.db.rawQuery('SELECT rowid FROM ai_fts_v1 ORDER BY rowid');
    final reopened=LocalAiStore(library);await reopened.initialize();addTearDown(reopened.closeSearch);
    expect(reopened.ftsAvailable,isNull);
    expect(await reopened.inspectBridgeLexicalReadiness(),BridgeLexicalReadiness.ready);
    expect(reopened.ftsAvailable,isTrue);
    expect(await reopened.db.rawQuery('SELECT value FROM ai_corpus_revision'),revisions);
    expect(await reopened.db.rawQuery('SELECT value FROM ai_search_revision'),searchRevision);
    expect(await reopened.db.rawQuery('SELECT rowid FROM ai_fts_v1 ORDER BY rowid'),rows);
    // Simulated interrupted/corrupt schema is refused; no marker-based rebuild.
    await reopened.db.execute('DROP TRIGGER ai_fts_delete');
    expect(await reopened.inspectBridgeLexicalReadiness(),BridgeLexicalReadiness.unavailable);
    expect(await storeMarker(library),isNotEmpty);
  });
  test('native bridge stays v1 without new metadata; private bridge requires separate consent and returns capability metadata only',()async{
    final f=Fixture();await f.start();addTearDown(f.close);
    final root=await Directory.systemTemp.createTemp('basair_bridge_fixture_');addTearDown(()=>root.delete(recursive:true));
    final library=await LibraryDatabase.open(supportDirectory:root);addTearDown(library.close);
    final store=LocalAiStore(library);await store.initialize();await store.ensureLexicalIndex();
    await EvidenceIdentityStore(store.db).libraryId();addTearDown(store.closeSearch);
    const pipeline=PipelineSettings();
    LocalAiService service(AiBackend backend)=>LocalAiService(store,backend,structuredAnswers:true,
      readerSetup:()async=>const EvidenceReaderSetup(),supplementary:pipeline.supplementaryConfig,
      synthesis:pipeline.synthesisConfig,review:pipeline.reviewConfig);
    Future<AiLocalResearchBridge> grant(LocalAiService svc,{bool transfer=false})=>AiLocalResearchBridge.start(service:svc,
      chat:LocalAiChat(store,svc),activeScope:()async=>['A'],ownerLease:(action)=>action(),
      authorizedDocumentIds:['A'],ownerAcceptedExistingJournalAndChatWrites:true,ownerAcceptedPrivateRoleTransfer:transfer);
    Future<Map<String,dynamic>> read(AiLocalResearchBridge b)async{
      final c=HttpClient();try{final req=await c.getUrl(Uri.parse('${b.endpoint}/v1/basair/research/capabilities'));
        req.headers.set('Authorization','Bearer ${b.bearerToken}');final res=await req.close();
        expect(res.statusCode,200);return jsonDecode(await utf8.decoder.bind(res).join()) as Map<String,dynamic>;
      }finally{c.close(force:true);}
    }
    final native=AiRoleRuntime(store:store,primary:LocalAiEngine(directory:root));addTearDown(native.stop);
    final old=await grant(service(native));try{final info=await read(old);expect(info['contract'],'basair-research/v1');expect(info.containsKey('runtime'),isFalse);}finally{await old.close();}
    final runtime=await f.runtime();addTearDown(runtime.stop);
    final svc=service(runtime);
    await expectLater(grant(svc),throwsStateError);
    final bridge=await grant(svc,transfer:true);
    try{
      final info=await read(bridge);expect(info['contract'],'basair-research/v1');expect(info['documentIds'],['A']);
      final meta=info['runtime'] as Map;expect(meta['backend'],algomaryRoleProvider);expect(meta['transport'],'loopback');
      expect((meta['roles'] as Map)['reranker']['available'],isFalse);
      expect(jsonEncode(info),isNot(contains(bearer)));expect(jsonEncode(info),isNot(contains(root.path)));
      expect(f.tasks,isEmpty);expect(f.posted,isEmpty);
    }finally{await bridge.close();}
  });
  test('authorized research bridge uses private role pipeline and native quote verifier, not generic gateway chat',()async{
    final f=Fixture()..scriptedPipeline=true;await f.start();addTearDown(f.close);
    final root=await Directory.systemTemp.createTemp('basair_private_research_');addTearDown(()=>root.delete(recursive:true));
    final library=await LibraryDatabase.open(supportDirectory:root);addTearDown(library.close);
    final store=LocalAiStore(library);await store.initialize();await seed(library);await store.ensureLexicalIndex();
    await EvidenceIdentityStore(store.db).libraryId();addTearDown(store.closeSearch);
    final runtime=await f.runtime();addTearDown(runtime.stop);
    final progress=PipelineProgress();
    final service=LocalAiService(store,runtime,
      options:const AiOptions(profile:'balanced',runtimeContext:4096,runtimeOutputTokens:384,reranking:false),
      structuredAnswers:true,
      readerSetup:()async=>EvidenceReaderSetup(operation:runtime.operation,adapters:runtime.adapters,
        reviewIdentity:runtime.reviewIdentity,config:small,planModes:const {'analysis','reasoning'}),
      supplementary:const SupplementaryConfig(),synthesis:cfg2,review:const AnswerReviewConfig(),progress:progress);
    final bridge=await AiLocalResearchBridge.start(service:service,chat:LocalAiChat(store,service),
      authorizedDocumentIds:['arabic:sp1'],activeScope:()async=>['arabic:sp1'],
      ownerLease:(action)=>action(),ownerAcceptedExistingJournalAndChatWrites:true,ownerAcceptedPrivateRoleTransfer:true);
    addTearDown(bridge.close);
    final client=HttpClient();addTearDown(()=>client.close(force:true));
    Future<(int, Map<String,dynamic>)> ask(List<String> ids)async{
      final req=await client.postUrl(Uri.parse('${bridge.endpoint}/v1/basair/answer'));
      req.headers.set('Authorization','Bearer ${bridge.bearerToken}');
      req.headers.contentType=ContentType.json;
      req.write(jsonEncode({'query':qc,'documentIds':ids}));
      final response=await req.close();
      return (response.statusCode,jsonDecode(await utf8.decoder.bind(response).join()) as Map<String,dynamic>);
    }
    final blocked=await ask(['not-authorized']);
    expect(blocked.$1,403);expect(f.tasks,isEmpty);
    final result=await ask(['arabic:sp1']);
    expect(result.$1,200,reason:jsonEncode(result.$2));
    expect(result.$2['contract'],'basair-research/v1');
    expect(result.$2['status'],'approved_grounded',reason:service.lastReply?.text);
    final sources=result.$2['sources'] as List;
    expect(sources,isNotEmpty);
    expect(sources.every((x)=>(x as Map)['documentId']=='arabic:sp1'),isTrue);
    expect((result.$2['segments'] as List),isNotEmpty);
    expect(f.tasks,containsAll(['read','write','correct','review']));
    expect(service.lastReply!.structured!.segments.every((x)=>x.quoteMatched),isTrue);
    expect(f.calls, isNot(contains('/v1/chat/completions')));
    expect(progress.assignmentViolations,isEmpty);
  });
}

