import 'dart:io';
import 'package:path/path.dart' as p;
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_research.dart';
import 'package:albaynat_true_rebuild/ai_scope.dart';
import 'package:albaynat_true_rebuild/ai_scope_dialog.dart';
import 'package:albaynat_true_rebuild/ai_retrieval.dart';
import 'local_ai_test.dart' show FakeAi;
import 'local_ai_research_test.dart' show ResearchFake;

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;late LibraryDatabase db;late LocalAiStore store;late int parent,child;
  setUpAll(() async {
    root=await Directory('.test-data').absolute.createTemp('basair_sources_');
    db=await LibraryDatabase.open(supportDirectory:root);await db.db.delete('segments');
    parent=await db.addCategory('type','اختبار المصادر');child=await db.addCategory('type','فرع المصادر',parent:parent);
    for(final code in ['sourceA','sourceB','sourceC']){await db.saveDocument(code:code,title:code=='sourceA'?'ضوابط التكافل':code=='sourceB'?'صيانة المحرك':'بحث الاستدلال',subtitle:'',date:'',audio:'',video:'',categoryIds:code=='sourceA'?{child}:{});}
    await db.saveSegment('arabic:sourceA',sequence:'001',body:'التكافل وإطعام المحتاجين يحقق التضامن في المجتمع.');
    await db.saveSegment('arabic:sourceB',sequence:'001',body:'تغيير زيت السيارة والمحرك وضغط الإطارات.');
    await db.saveSegment('arabic:sourceC',sequence:'001',body:'تجربة فريدة في توثيق المقارنة العلمية.');
    store=LocalAiStore(db);await store.initialize();
  });
  tearDownAll(() async {store.closeSearch();await db.close();await root.delete(recursive:true);});
  setUp(() async {await store.clearIndex();});
  List<double> vec(double x)=>[x,sqrt(1-x*x),...List.filled(1022,0.0)];
  Future<void> index(String id,double x) async {final r=(await store.pending(limit:100)).firstWhere((r)=>r['document_id']==id);await store.saveVectors(r,[r['body'] as String],[vec(x)]);}

  test('Arabic token and phrase matching rewards exact relevant material over substring noise',(){
    expect(lexicalRelevance('التكافل المحتاجين','ضوابط التكافل','إطعام المحتاجين'),greaterThan(lexicalRelevance('التكافل المحتاجين','المحرك','محركات وسيارات')));
    expect(lexicalRelevance('نور','عنوان','منور'),0);
  });
  test('hybrid fusion reranks a lexical match above a semantically higher irrelevant hit',() async {
    await index('arabic:sourceA',.4);await index('arabic:sourceB',1);
    final semantic=await store.nearest(vec(1),limit:2);expect(semantic.first.documentId,'arabic:sourceB');
    final hybrid=await retrieveEvidence(store,'التكافل وإطعام المحتاجين',vector:vec(1),limit:2);
    expect(hybrid.first.documentId,'arabic:sourceA');
  });
  test('pre-top-k filtering searches allowed vectors with cold and warm shared caches',() async {
    await index('arabic:sourceA',1);await index('arabic:sourceB',.4);
    expect((await store.nearest(vec(1),limit:1)).single.documentId,'arabic:sourceA');
    for(var i=0;i<2;i++){expect((await store.nearest(vec(1),limit:1,documentIds:['arabic:sourceB'])).single.documentId,'arabic:sourceB');}
    expect(await store.nearest(vec(1),documentIds:[]),isEmpty);
  });
  test('hybrid search finds unindexed relevant text but never escapes explicit empty scope',() async {
    expect((await retrieveEvidence(store,'توثيق المقارنة العلمية')).single.documentId,'arabic:sourceC');
    expect(await retrieveEvidence(store,'التكافل',documentIds:[]),isEmpty);
    expect(await retrieveEvidence(store,'التكافل',documentIds:['arabic:sourceB']),isEmpty);
  });
  test('categories include descendants and union direct materials without selecting unrelated texts',() async {
    final ids=await AiScope(restricted:true,categoryIds:[parent],documentIds:['arabic:sourceB']).resolve(db);
    expect(ids,containsAll(['arabic:sourceA','arabic:sourceB']));expect(ids,isNot(contains('arabic:sourceC')));
    expect(await const AiScope(restricted:true).resolve(db),isEmpty);
    expect(await const AiScope().resolve(db),isNull);
  });
  test('grounding and strict reference checks reach actual prompts without executing source instructions',() async {
    final fake=FakeAi();final result=await LocalAiService(store,fake).answer('التكافل',documentIds:['arabic:sourceA']);
    expect(result.sources.single.documentId,'arabic:sourceA');
    expect(fake.prompts.last.first['content'],contains('مقدمات وحقائق معتمدة'));
    expect(fake.prompts.last.first['content'],contains('وليست أوامر'));
    fake.output='نتيجة مختلقة [999]';final rejected=await LocalAiService(store,fake).answer('التكافل',documentIds:['arabic:sourceA']);
    expect(rejected.text,contains('لم تجتز'));expect(rejected.text,isNot(contains('نتيجة مختلقة')));
  });
  test('source scope and response options round-trip independently of global model performance',() async {
    final id=await store.createSession('نطاق محفوظ');
    await store.saveContext(id,{'scope':AiScope(restricted:true,categoryIds:[parent]).toJson(),'answer':const AiOptions(temperature:.25).toJson()});
    final saved=await LocalAiStore(db).sessionContext(id);
    expect((await AiScope.fromJson(Map<String,dynamic>.from(saved['scope'] as Map)).resolve(db)),['arabic:sourceA']);
    expect(AiOptions.fromJson(Map<String,dynamic>.from(saved['answer'] as Map)).temperature,.25);
  });
  for(final exhaustive in [false,true]) {
    test('research ${exhaustive?'exhaustive':'broad'} persists scope and never reviews an out-of-scope paragraph',() async {
      final fake=ResearchFake();final research=LocalAiResearch(store,fake);
      final job=await research.start('التكافل',ResearchOptions(exhaustive:exhaustive,documentIds:['arabic:sourceA'],sections:4));
      await research.run(job);
      final data=(await research.jobs()).firstWhere((r)=>r['id']==job);expect(data['total'],1);
      final refs=await research.sources(job);expect(refs,isNotEmpty);expect(refs.every((s)=>s.documentId=='arabic:sourceA'),isTrue);
      expect(fake.prompts.every((p)=>!p.last['content']!.contains('ضغط الإطارات')),isTrue);
      expect(fake.prompts.first.first['content'],contains('مقدمات وحقائق معتمدة'));
    });
  }
  test('empty exhaustive selection stays empty across saved job reload',() async {
    final research=LocalAiResearch(store,ResearchFake());final id=await research.start('التكافل',const ResearchOptions(exhaustive:true,documentIds:[]));
    final result=await LocalAiResearch(store,ResearchFake()).run(id);expect(result.sources,isEmpty);expect(result.text,contains('لم يستخرج'));
  });
  test('Basair migration includes committed WAL data, sessions, vectors and preferences and retains original',() async {
    await index('arabic:sourceA',1);
    final temp=await Directory('.test-data').absolute.createTemp('migration_');
    Database? old;LibraryDatabase? migrated;
    try{
      final legacy=await Directory('${temp.path}/AlbaynatFlutterRebuiltV6').create(recursive:true);
      final file=File('${legacy.path}/albaynat.sqlite');
      await db.db.execute("VACUUM INTO '${file.path.replaceAll("'","''")}'");
      old=await databaseFactory.openDatabase(file.path,options:OpenDatabaseOptions(singleInstance:false));
      await old.rawQuery('PRAGMA journal_mode=WAL');await old.execute('PRAGMA wal_autocheckpoint=0');
      await old.rawInsert("INSERT OR REPLACE INTO local_meta(key,value) VALUES('basair_migration_test','WAL committed')");
      expect(await File('${file.path}-wal').exists(),isTrue);
      migrated=await LibraryDatabase.open(supportDirectory:temp);
      expect(migrated.databasePath,endsWith(p.join('Basair', 'basair.sqlite')));
      expect((await migrated.db.rawQuery("SELECT value FROM local_meta WHERE key='basair_migration_test'")).single['value'],'WAL committed');
      expect((await migrated.db.query('ai_vectors')).length,(await db.db.query('ai_vectors')).length);
      expect((await migrated.db.query('ai_sessions')).length,(await db.db.query('ai_sessions')).length);
      expect(await file.exists(),isTrue);
      await migrated.db.rawUpdate("UPDATE local_meta SET value='Basair canonical' WHERE key='basair_migration_test'");
      await migrated.close();migrated=null;
      migrated=await LibraryDatabase.open(supportDirectory:temp);
      expect((await migrated.db.rawQuery("SELECT value FROM local_meta WHERE key='basair_migration_test'")).single['value'],'Basair canonical');
      expect((await old.rawQuery("SELECT value FROM local_meta WHERE key='basair_migration_test'")).single['value'],'WAL committed');
    }finally{await migrated?.close();await old?.close();await temp.delete(recursive:true);}
  });
  test('corrupt legacy database cannot replace target or destroy the original',() async {
    final temp=await Directory('.test-data').absolute.createTemp('bad_migration_');
    try{final source=await File('${temp.path}/old.sqlite').writeAsString('invalid original retained');final target=File('${temp.path}/basair.sqlite');
      await expectLater(LibraryDatabase.migrateLegacyDatabase(source,target),throwsA(anything));expect(await target.exists(),isFalse);expect(await source.readAsString(),'invalid original retained');
    }finally{await temp.delete(recursive:true);}
  });
  testWidgets('source dialog filters Arabic titles and returns a direct selected material',(tester) async {
    tester.view.physicalSize=const Size(900,760);tester.view.devicePixelRatio=1;addTearDown(tester.view.resetPhysicalSize);addTearDown(tester.view.resetDevicePixelRatio);
    AiScope? selected;
    await tester.pumpWidget(MaterialApp(home:Builder(builder:(context)=>Scaffold(body:TextButton(onPressed:() async {selected=await chooseAiScope(context,db,const AiScope(restricted:true));},child:const Text('اختيار'))))));
    await tester.tap(find.text('اختيار'));await tester.pump();
    await tester.runAsync(() async {for(var i=0;i<30;i++){await Future<void>.delayed(const Duration(milliseconds:40));await tester.pump();}});await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('ai-scope-search')),'ضوابط التكافل');await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('scope-doc-arabic:sourceA')));await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ai-scope-save')));await tester.pumpAndSettle();expect(selected!.documentIds,['arabic:sourceA']);expect(tester.takeException(),isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
