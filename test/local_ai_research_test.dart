import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_research.dart';
import 'package:albaynat_true_rebuild/local_ai_research_page.dart';
import 'package:albaynat_true_rebuild/research_export.dart';

class ResearchFake implements AiBackend, AiResearchBackend {
  int maps = 0, embeds = 0, writes=0;
  int? failAt,failWritingAt;
  bool irrelevant = false;
  String note = 'دليل من النص يقتضي مراجعة المقارنة.';
  final prompts = <List<Map<String, String>>>[];
  final budgets = <int>[];
  Completer<String>? blocked;
  @override
  Future<List<double>> embed(String text) async {
    embeds++;
    return [1.0, ...List.filled(1023, 0.0)];
  }

  @override
  Future<String> complete(
    List<Map<String, String>> messages, {
    int maxTokens = 700,
  }) => throw StateError('Must use the independent research budget');
  @override
  Future<String> completeResearch(
    List<Map<String, String>> messages, {
    int maxTokens = 768,
    void Function(String)? onText,
  }) async {
    prompts.add(messages);
    budgets.add(maxTokens);
    final system = messages.first['content']!;
    String result;
    if (system.startsWith('استخرج')) {
      maps++;
      if (maps == failAt) throw AiCancelled();
      if (blocked != null) return blocked!.future;
      result = jsonEncode({
        'relevant': !irrelevant,
        'note': irrelevant ? '' : note,
      });
    } else if (system.startsWith('اختزل')) {
      result = 'مقارنة محفوظة [1] مع حدود الاستنتاج.';
    } else if(system.startsWith('اقترح')) {
      result=jsonEncode(List.generate(8,(i)=>'فصل مخصص $i'));
    } else {
      writes++;if(writes==failWritingAt)throw AiCancelled();
      result = '${'تفصيل وتحليل مطول يستند إلى الأدلة. ' * 60} [1] [999]';
    }
    onText?.call(result);
    return result;
  }

  @override
  void cancel() {}
  @override
  Future<void> stop() async {}
}

class RuntimeResearchFake extends ResearchFake implements AiResearchRuntimeBackend {
  String identity='basair-research-runtime-v1:${'a'*64}';
  bool active=false, changed=false;
  int preparations=0, releases=0;
  @override Future<String> prepareResearchRuntime({bool includeRetrieval=true,bool includeReranker=false}) async {
    if(active)throw StateError('another runtime owner');
    active=true;preparations++;return identity;
  }
  @override Future<void> validateResearchRuntime() async { if(active&&changed)throw StateError('runtime changed'); }
  @override void releaseResearchRuntime(){active=false;releases++;}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory support;
  late LibraryDatabase library;
  late LocalAiStore store;
  Future<void> paragraph(String seq, String body) =>
      library.saveSegment('arabic:research', sequence: seq, body: body);
  setUpAll(() async {
    support = await Directory('.test-data').absolute.createTemp('research_');
    library = await LibraryDatabase.open(supportDirectory: support);
    await library.db.delete('segments');
    await library.saveDocument(
      code: 'research',
      title: 'التكافل والمقارنة',
      subtitle: '',
      date: '1448',
      audio: '',
      video: '',
      categoryIds: {},
    );
    store = LocalAiStore(library);
    await store.initialize();
    await LocalAiResearch(store, ResearchFake()).initialize();
  });
  setUp(() async {
    await library.db.delete('ai_research_jobs');
    await library.db.delete('segments');
    await paragraph('001', 'التكافل ومساعدة الفقراء.');
  });
  tearDownAll(() async {
    store.closeSearch();
    await library.close();
    await support.delete(recursive: true);
  });
  test('runtime binding persists, rejects changed runtime without altering checkpoints, then resumes same environment',() async {
    await paragraph('002','دليل ثان');
    final fake=RuntimeResearchFake()..failAt=2;
    final r=LocalAiResearch(store,fake);
    final job=await r.start('التكافل',const ResearchOptions(exhaustive:true,sections:4));
    final initial=(await library.db.query('ai_research_jobs',where:'id=?',whereArgs:[job])).single;
    expect(jsonDecode(initial['options'] as String)['runtimeIdentity'],fake.identity);
    expect(fake.active,isFalse);
    await expectLater(r.run(job),throwsA(isA<AiCancelled>()));
    final saved=await library.db.query('ai_research_items');expect(saved.length,1);
    final identity=fake.identity;fake.identity='basair-research-runtime-v1:${'b'*64}';
    await expectLater(r.run(job),throwsStateError);
    expect(await library.db.query('ai_research_items'),saved);expect(fake.maps,2);expect(fake.active,isFalse);
    fake.identity=identity;fake.failAt=null;
    expect((await r.run(job)).sources.length,2);expect(fake.maps,3);
    final preparations=fake.preparations;fake.identity='basair-research-runtime-v1:${'c'*64}';
    await r.run(job);expect(fake.preparations,preparations,reason:'Completed report is readable without reloading or rebinding');
  });
  test('legacy unbound drafts remain readable but cannot be silently stamped as verified',() async {
    final old=LocalAiResearch(store,ResearchFake());
    final job=await old.start('التكافل',const ResearchOptions(exhaustive:true));
    final fake=RuntimeResearchFake();
    final current=LocalAiResearch(store,fake);
    expect((await current.draft(job)).text,contains('غير مكتمل'));
    await expectLater(current.run(job),throwsStateError);
    final row=(await library.db.query('ai_research_jobs',where:'id=?',whereArgs:[job])).single;
    expect(jsonDecode(row['options'] as String).containsKey('runtimeIdentity'),isFalse);
    expect(fake.preparations,0);
  });
  test('bound checkpoints cannot resume through a backend that omits runtime verification',() async {
    final fake=RuntimeResearchFake()..failAt=1;
    final r=LocalAiResearch(store,fake),plain=ResearchFake();
    final job=await r.start('التكافل',const ResearchOptions(exhaustive:true));
    await expectLater(r.run(job),throwsA(isA<AiCancelled>()));
    await expectLater(LocalAiResearch(store,plain).run(job),throwsStateError);expect(plain.maps,0);
  });
  test('runtime change during generation rejects the in-flight note',() async {
    final fake=RuntimeResearchFake()..blocked=Completer<String>();
    final r=LocalAiResearch(store,fake);
    final job=await r.start('التكافل',const ResearchOptions(exhaustive:true));
    final running=r.run(job);final assertion=expectLater(running,throwsStateError);
    while(fake.maps==0){await Future<void>.delayed(const Duration(milliseconds:1));}
    fake.changed=true;fake.blocked!.complete('{"relevant":true,"note":"must not persist"}');
    await assertion;expect(await library.db.query('ai_research_items'),isEmpty);expect(fake.active,isFalse);
  });
  test('a rejected second operation never releases the first runtime lease',() async {
    final fake=RuntimeResearchFake()..blocked=Completer<String>();
    final first=LocalAiResearch(store,fake);
    final job=await first.start('التكافل',const ResearchOptions(exhaustive:true,sections:4));
    final running=first.run(job);
    while(fake.maps==0){await Future<void>.delayed(const Duration(milliseconds:1));}
    await expectLater(first.run(job),throwsStateError);
    await expectLater(LocalAiResearch(store,fake).run(job),throwsStateError);
    expect(fake.active,isTrue);
    fake.blocked!.complete('{"relevant":true,"note":"safe"}');fake.blocked=null;
    await running;expect(fake.active,isFalse);
  });
  test('malformed saved runtime identity is rejected instead of discarded',() {
    expect(()=>ResearchOptions.fromJson({'runtimeIdentity':'renamed-model'}),throwsFormatException);
    final opts=ResearchOptions(runtimeIdentity:'basair-research-runtime-v1:${'a'*64}');
    expect(ResearchOptions.fromJson(opts.toJson()).runtimeIdentity,opts.runtimeIdentity);
    expect(opts.copyWith(clearRuntimeIdentity:true).runtimeIdentity,isNull);
  });
  test(
    'exhaustive review covers unindexed paragraphs and every last chunk with long independent sections',
    () async {
      final body = '${'نص طويل للمقارنة ' * 140}نهايةفريدة';
      await paragraph('002', body);
      final fake = ResearchFake();
      final research = LocalAiResearch(store, fake);
      final job = await research.start(
        'التكافل',
        const ResearchOptions(
          exhaustive: true,
          sections: 4,
          sectionTokens: 1024,
        ),
      );
      final result = await research.run(job);
      expect((await store.counts()).indexed, 0);
      expect(fake.embeds, 0);
      expect(fake.maps, 1 + semanticChunks(body, size: 900, overlap: 0).length);
      expect(
        fake.prompts.any((p) => p.last['content']!.contains('نهايةفريدة')),
        isTrue,
      );
      expect(fake.budgets.where((n) => n == 1024).length, 4);
      expect(result.sources.length, fake.maps);
      expect(result.text, contains('اكتملت زيارة جميع فقرات'));
      expect(result.text, contains('المقارنة والاستنتاج'));
      expect(result.text, contains('مرجع غير صالح حُذف'));
      expect(
        result.text,
        isNot(contains('[999]')),
        reason: 'All generated invalid citations are sanitized',
      );
    },
  );
  test(
    'completed extraction checkpoints resume after failure without redoing successful chunks',
    () async {
      await paragraph('002', 'دليل ثان');
      final fake = ResearchFake()..failAt = 2;
      final r = LocalAiResearch(store, fake);
      final job = await r.start(
        'التكافل',
        const ResearchOptions(exhaustive: true, sections: 4),
      );
      await expectLater(r.run(job), throwsA(isA<AiCancelled>()));
      expect((await library.db.query('ai_research_items')).length, 1);
      final draft = await r.draft(job);
      expect(draft.text, contains('غير مكتمل'));
      final next = ResearchFake();
      final reopened = LocalAiResearch(store, next);
      final result = await reopened.run(job);
      expect(next.maps, 1);
      expect(result.sources.length, 2);
      final calls = next.prompts.length;
      await reopened.run(job);
      expect(next.prompts.length, calls);
      await reopened.delete(job);
      expect(await library.db.query('ai_research_items'), isEmpty);
      expect((await store.counts()).total, 2);
    },
  );
  test(
    'edits invalidate resumptions rather than mix old and new library evidence',
    () async {
      final fake = ResearchFake()..failAt = 1;
      final r = LocalAiResearch(store, fake);
      final job = await r.start(
        'التكافل',
        const ResearchOptions(exhaustive: true),
      );
      await expectLater(r.run(job), throwsA(isA<AiCancelled>()));
      await paragraph('001', 'نص معدّل');
      fake.failAt = null;
      await expectLater(r.run(job), throwsStateError);
      expect(fake.maps, 1);
    },
  );
  test(
    'cancellation rejects an in-flight note and never marks incomplete review complete',
    () async {
      final fake = ResearchFake()..blocked = Completer<String>();
      var cancel = false;
      final r = LocalAiResearch(
        store,
        fake,
        checkCancelled: () {
          if (cancel) throw AiCancelled();
        },
      );
      final job = await r.start(
        'التكافل',
        const ResearchOptions(exhaustive: true),
      );
      final run = r.run(job);
      while (fake.maps == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      cancel = true;
      fake.blocked!.complete('{"relevant":true,"note":"قديمة"}');
      await expectLater(run, throwsA(isA<AiCancelled>()));
      expect(await library.db.query('ai_research_items'), isEmpty);
      expect((await r.draft(job)).text, contains('غير مكتمل'));
    },
  );
  test(
    'broad retrieval scans beyond first SQLite page even without any semantic index',
    () async {
      for (var i = 2; i <= 140; i++) {
        await paragraph(
          '$i',
          i == 140 ? 'مؤشرنادر في آخر المكتبة' : 'فقرة غير متعلقة',
        );
      }
      final fake = ResearchFake();
      final r = LocalAiResearch(store, fake);
      final job = await r.start(
        'مؤشرنادر',
        const ResearchOptions(sections: 4, candidates: 24),
      );
      final result = await r.run(job);
      expect(fake.maps, 1);
      expect(result.sources.single.sequence, '140');
      expect(result.coverage, contains('وليس كل النصوص'));
      expect(result.coverage, contains('140 فقرة'));
    },
  );
  test(
    'broad multi-query retrieval reviews more than quick-chat top-k and retains existing index',
    () async {
      for (var i = 2; i <= 30; i++) {
        await paragraph('$i', 'التكافل ومساعدة الفقراء دليل $i');
      }
      final pending = await store.pending(limit: 100);
      for (final row in pending) {
        final chunks = semanticChunks(row['body'] as String);
        await store.saveVectors(row, chunks, [
          for (final _ in chunks) [1.0, ...List.filled(1023, 0.0)],
        ]);
      }
      final fake = ResearchFake();
      final r = LocalAiResearch(store, fake);
      final job = await r.start(
        'التكافل',
        const ResearchOptions(candidates: 24, sections: 4),
      );
      final result = await r.run(job);
      expect(result.sources.length, 24);
      expect(fake.maps, 24);
      expect(fake.embeds, 3);
      expect((await store.counts()).indexed, 30);
      expect(result.coverage, contains('وليس كل النصوص'));
    },
  );
  test(
    'all extracted notes participate in section-specific hierarchical comparisons',
    () async {
      for (var i = 2; i <= 14; i++) {
        await paragraph('$i', 'مساعدة الفقراء من زوايا مختلفة $i');
      }
      final fake = ResearchFake()
        ..note = '${'مقارنة وآثار وأدلة مختلفة ' * 18}نهايةدليل';
      final r = LocalAiResearch(store, fake);
      final job = await r.start(
        'مساعدة',
        const ResearchOptions(exhaustive: true, sections: 4),
      );
      await r.run(job);
      final reductions = fake.prompts
          .where((p) => p.first['content']!.startsWith('اختزل'))
          .toList();
      expect(
        reductions.any((p) => p.last['content']!.contains('[14]')),
        isTrue,
      );
      expect(
        reductions.any(
          (p) => p.first['content']!.contains('المقارنة والاستنتاج'),
        ),
        isTrue,
      );
      expect(fake.maps, 14);
    },
  );
  test(
    'irrelevant-only evidence cannot produce an invented research paper',
    () async {
      final fake = ResearchFake()..irrelevant = true;
      final r = LocalAiResearch(store, fake);
      final job = await r.start(
        'موضوع مختلف',
        const ResearchOptions(exhaustive: true),
      );
      final result = await r.run(job);
      expect(result.sources, isEmpty);
      expect(result.text, contains('لم يستخرج'));
      expect(fake.prompts.length, 1);
    },
  );
  test('long-form installments survive interruption inside a chapter and retain custom plans',() async {
    final fake=ResearchFake()..failWritingAt=2;final r=LocalAiResearch(store,fake);
    final job=await r.start('التكافل',const ResearchOptions(exhaustive:true,targetPages:30,passes:3,sections:4,sectionTokens:1024,plan:['أصول الموضوع','مقارنة النصوص','مناقشة نقدية','نتائج وحدود']));
    await expectLater(r.run(job),throwsA(isA<AiCancelled>()));
    final draft=await r.draft(job);expect(draft.text,contains('تفصيل وتحليل'));expect(draft.text,contains('غير مكتمل'));
    expect((await library.db.query('ai_research_outputs',where:"stage='part_0_0'")).length,1);
    final next=ResearchFake();final result=await LocalAiResearch(store,next).run(job);
    expect(next.maps,0);expect(next.writes,11);expect(result.text,contains('أصول الموضوع'));expect(result.text,contains('تنبيه حجمي'));
    expect(result.text,contains('9000'));expect(result.text,contains('مؤشرات مراجعة بنيوية'));
  });
  test('local plan suggestion is reviewed separately from researching evidence',() async {
    final fake=ResearchFake();final plan=await LocalAiResearch(store,fake).suggestPlan('التكافل');
    expect(plan.length,8);expect(fake.maps,0);expect(await library.db.query('ai_research_jobs'),isEmpty);
  });
  test('print export escapes executable markup and does not inflate body counts with sources',(){
    const body='عنوان\nمنهجية طويلة\n\n## 1. الفصل\nهذا نص عربي [1]\n\n## سجل الأدلة\n[1] مصدر طويل جدا جدا جدا';
    expect(researchWordCount(body),5);
    final html=researchHtml('<script>alert(1)</script>','$body\n<img src=x onerror=alert(1)>',targetPages:30);
    expect(html,contains('&lt;script&gt;'));expect(html,isNot(contains('<script>')));expect(html,isNot(contains('<img')));
    expect(html,contains('size:A4'));expect(html,contains('default-src'));expect(html,contains('9000'));expect(html,contains('ref-1'));
    final safe=ResearchOptions.fromJson({'passes':900,'plan':List.filled(40,'عنوان'),'targetPages':900});expect(safe.passes,6);expect(safe.plan.length,24);expect(safe.targetPages,120);
  });
  testWidgets(
    'research controls render in a small desktop window without overflowing',
    (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: LocalAiResearchPage(
              store: store,
              backend: ResearchFake(),
              onOpenSource: (_) async {},
            ),
          ),
        ),
      );
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump();
      }
      expect(find.byKey(const Key('research-scope')), findsOneWidget);
      expect(find.byKey(const Key('research-length')), findsOneWidget);
      expect(tester.takeException(), isNull);
      final length = tester.widget<DropdownButtonFormField<int>>(
        find.byKey(const Key('research-length')),
      );
      length.onChanged!(1024);
      await tester.pump();
      final sections = tester.widget<DropdownButtonFormField<int>>(
        find.byKey(const Key('research-sections')),
      );
      sections.onChanged!(12);
      await tester.pump();
      expect(tester.takeException(), isNull);
      tester.widget<DropdownButtonFormField<int>>(find.byKey(const Key('research-page-goal'))).onChanged!(30);await tester.pump();
      expect(tester.widget<DropdownButtonFormField<int>>(find.byKey(const Key('research-passes'))).initialValue,3);
      expect(tester.widget<DropdownButtonFormField<int>>(find.byKey(const Key('research-length'))).initialValue,1024);
      expect(tester.takeException(),isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
