import 'support/semantic_review_fixture.dart';
import 'dart:async';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;
import 'package:albaynat_true_rebuild/ai_engine_adapter.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_setup.dart';
import 'package:albaynat_true_rebuild/ai_supplementary_search.dart';
import 'package:albaynat_true_rebuild/ai_synthesis.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_chat.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_page.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'ai_evidence_reader_test.dart' show verdictsFor, localOp, readerModel, RealHttp;
import 'ai_memory_recovery_test.dart' show FakeProcess;
import 'ai_supplementary_search_test.dart' show seed, qc, small, attributed, isGapPrompt;
import 'ai_synthesis_test.dart' show defaultMap, defaultReduce, Script, cfg2;
import 'local_ai_test.dart' show FakeAi;

/// IA-27 integration tests.
///
/// EVERYTHING model-like here is SIMULATED: a scripted backend or a fake llama HTTP server.
/// They prove that the page/service wiring passes the reader, supplementary and synthesis
/// settings to the right modes, reports real stage states, keeps the evidence when a stage
/// fails or is cancelled, and never sends library text to an external provider. They are NOT
/// evidence that a real Jais, a real GGUF reranker or a real library behaves well.

class PipeAi extends FakeAi implements AiResearchBackend, AiAnalysisBackend {
  PipeAi({this.map, this.reduce, this.failRead = false, this.failGap = false, this.failFinal = false, this.finalText = 'تحليل موثق [1]', this.onResearch, this.onGap, this.gate, this.gapGate});
  final Script? map, reduce;
  final bool failRead, failGap, failFinal;
  final String finalText;
  final FutureOr<void> Function(int call)? onResearch, onGap;
  Completer<void>? gate, gapGate;
  int researchCalls = 0, mapCalls = 0, reduceCalls = 0, gapCalls = 0, planCalls = 0, finals = 0;
  final finalPrompts = <List<Map<String, String>>>[];
  final allPrompts = <List<Map<String, String>>>[];

  @override
  Future<String> complete(List<Map<String, String>> messages, {int maxTokens = 700}) async {
    allPrompts.add(messages);
    if (isGapPrompt(messages)) {
      gapCalls++;
      await onGap?.call(gapCalls);
      if (gapGate != null) await gapGate!.future;
      if (failGap) throw StateError('gap model down');
      return attributed('الإنفاق التطوعي');
    }
    if (messages.last['content']!.contains('<question>')) {
      planCalls++;
      return 'ليس JSON';
    }
    return super.complete(messages, maxTokens: maxTokens);
  }

  @override
  Future<String> completeResearch(List<Map<String, String>> messages, {int maxTokens = 768, void Function(String text)? onText}) async {
    allPrompts.add(messages);
    researchCalls++;
    await onResearch?.call(researchCalls);
    if (gate != null) await gate!.future;
    if (failRead) throw StateError('reader down');
    return verdictsFor(messages);
  }

  @override
  Future<String> completeAnalysis(List<Map<String, String>> messages, {int maxTokens = 1024, void Function(String)? onText}) async {
    allPrompts.add(messages);
    final user = messages.last['content']!;
    if (user.contains('<answer_review_data>')) {
      return semanticReviewFixture(messages);
    }
    if (user.contains('<passages>')) {
      mapCalls++;
      return await (map ?? defaultMap)(messages, mapCalls);
    }
    if (user.contains('<notes>')) {
      reduceCalls++;
      return await (reduce ?? defaultReduce)(messages, reduceCalls);
    }
    finals++;
    finalPrompts.add(messages);
    if (failFinal) throw StateError('final model down');
    return finalText;
  }

  @override
  void cancel() {
    super.cancel();
    if (gate != null && !gate!.isCompleted) gate!.complete();
    if (gapGate != null && !gapGate!.isCompleted) gapGate!.complete();
  }
}

/// A backend whose exact prompt token count is broken for the synthesis steps (or, with [breakReader], for the reading steps too).
class BudgetAi extends PipeAi implements AiTokenBudgetBackend {
  BudgetAi({this.breakReader = false});
  final bool breakReader;
  @override
  Future<int> contextTokens() async => 4096;
  @override
  Future<int> countPromptTokens(List<Map<String, String>> messages) async {
    final user = messages.last['content']!;
    final synthesisStep = user.contains('\nالتاريخ: ') && (user.contains('<passages>') || user.contains('<notes>'));
    if (breakReader || synthesisStep) throw StateError('tokenizer down');
    return (user.length / 2).ceil();
  }
  @override
  Future<int> countText(String text) async => (text.length / 2).ceil();
}

class Spy implements EngineAdapter {
  final requests = <GenerationRequest>[];
  @override
  String get engineId => engineExternal;
  @override
  Set<EngineCapability> get capabilities => {EngineCapability.generate, EngineCapability.research, EngineCapability.analyze};
  @override
  bool get selectsModel => false;
  @override
  Future<GenerationOutput> generate(GenerationRequest r) async {
    requests.add(r);
    return GenerationOutput('{}', streamed: false);
  }

  @override
  Future<List<List<double>>> embed(List<String> texts) => throw StateError('no');
  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) => throw StateError('no');
  @override
  void cancel() {}
  @override
  Future<void> stop() async {}
}

OperationPlan allExternalOp() {
  var reg = ModelRegistry().add(ModelEntry(
    id: 'x',
    name: 'x',
    origin: ModelOrigin.externalProvider,
    providerRef: 'p',
    engine: engineExternal,
    kind: ModelKind.llm,
    tasks: {ModelTask.read, ModelTask.classify, ModelTask.analyze},
    enabled: true,
  ));
  for (final t in [ModelTask.read, ModelTask.classify, ModelTask.analyze]) {
    reg = reg.setDefault('x', t);
  }
  return resolveOperation(reg, OperationSettings());
}

/// IA-28: the page asks analysis / reasoning for the structured segment format, so page tests that expect an APPROVED
/// analysis script a valid structured output (the service-level tests keep `structuredAnswers` off and the old free text).
final structuredFinal = jsonEncode({
  'segments': [
    {'kind': 'paraphrase', 'text': 'تحليل موثق', 'refs': [1]},
    {'kind': 'inference', 'text': 'استنتاج من الأدلة', 'refs': [1, 2, 3, 4, 5, 6]},
  ]
});

Map<StageId, StageState> states(PipelineProgress p) => {for (final s in p.stages) s.id: s.state};

Future<void> saveRegistry(LibraryDatabase db) async {
  final base = await ModelRegistryStore(db.db).load();
  await ModelRegistryStore(db.db).save(base.add(readerModel()), base: base);
}

Future<void> clearMeta(LibraryDatabase db) async {
  for (final k in [registryMetaKey, operationModeMetaKey, pipelineSettingsMetaKey]) {
    await db.db.delete('local_meta', where: 'key=?', whereArgs: [k]);
  }
}

class ScriptedLlama extends FakeProcess {
  ScriptedLlama(super.arguments);
  final chats = <Map<String, dynamic>>[];
  @override
  Future<void> begin() async {
    final port = int.parse(arguments[arguments.indexOf('--port') + 1]);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server!.listen((r) async {
      final raw = await utf8.decoder.bind(r).join();
      if (r.headers.value(HttpHeaders.authorizationHeader) != 'Bearer $secret') {
        r.response.statusCode = 401;
        await r.response.close();
        return;
      }
      r.response.headers.contentType = ContentType.json;
      final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
      switch (r.uri.path) {
        case '/health':
          r.response.write('{}');
        case '/apply-template':
          r.response.write(jsonEncode({'prompt': [for (final m in body['messages'] as List) (m as Map)['content']].join('\n')}));
        case '/tokenize':
          r.response.write(jsonEncode({'tokens': List.filled(((body['content'] as String).length / 2).ceil(), 1)}));
        case '/v1/chat/completions':
          chats.add(body);
          final msgs = [
            for (final m in body['messages'] as List) {'role': (m as Map)['role'] as String, 'content': m['content'] as String}
          ];
          final user = msgs.last['content']!;
          r.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
          final String text;
          if (user.contains('<answer_review_data>')) {
            text = semanticReviewFixture(msgs);
          } else if (user.contains('<answer_correction_data>')) {
            final data = jsonDecode(user.split('<answer_correction_data>\n').last.split('\n</answer_correction_data>').first) as Map;
            final sources = data['sources'] as List;
            text = jsonEncode({'segments': [for(var i=0;i<sources.length;i++)
              {'kind':'quote','text':(sources[i] as Map)['body'],'refs':[i+1]}]});
          } else if (isGapPrompt(msgs)) {
            text = attributed('الإنفاق التطوعي');
          } else if (user.contains('<library_data>')) {
            text = msgs.first['content']!.contains('"segments"')
              ? '{"segments":[{"kind":"quote","text":"اقتباس مخترع للفحص","refs":[1]}]}'
              : 'تحليل موثق [1]';
          } else if (user.contains('<notes>')) {
            text = defaultReduce(msgs, 0);
          } else if (user.contains('<passages>') && user.contains('\nالتاريخ: ')) {
            text = defaultMap(msgs, 0);
          } else {
            text = verdictsFor(msgs);
          }
          r.response.write('data: ${jsonEncode({
                'choices': [
                  {'delta': {'content': text}},
                ],
              })}\n\ndata: [DONE]\n\n');
        default:
          r.response.statusCode = 404;
      }
      await r.response.close();
    });
  }
}

/// Simulates a verify stage whose REAL outcome is worse than what the service's own answer-state logic computed:
/// the stage the service ends as «done» is recorded as [forced] (partial / failed). It is the only way to put a
/// «complete» answer next to a partial/failed verify stage and prove the defensive rule cannot create a mismatch.
class ForcedVerifyProgress extends PipelineProgress {
  ForcedVerifyProgress(this.forced);
  final StageState forced;
  @override
  void end(StageId id, StageState state, [String detail = '']) =>
      super.end(id, id == StageId.verify && state == StageState.done ? forced : state, detail);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LocalAiService wired like the page (scripted backend, real database)', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('pipe_svc_');
      db = await LibraryDatabase.open(supportDirectory: root);
      store = LocalAiStore(db);
      await store.initialize();
      await seed(db);
      await store.ensureLexicalIndex();
    });
    setUp(() async {
      await seed(db);
      await clearMeta(db);
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });

    EvidenceReaderSetup setup([OperationPlan? op]) => EvidenceReaderSetup(operation: op ?? localOp(), planQuestion: false, config: small);
    LocalAiService svc(PipeAi ai,
            {SupplementaryConfig? supp, SynthesisConfig? synth = cfg2, OperationPlan? op, PipelineProgress? progress, Future<EvidenceReaderSetup> Function()? readerSetup, bool noSetup = false}) =>
        LocalAiService(store, ai,
            readerSetup: noSetup ? null : (readerSetup ?? () async => setup(op)), supplementary: supp, synthesis: synth, progress: progress);
    Future<int> segmentCount() async => (await db.db.rawQuery('SELECT COUNT(*) n FROM segments')).single['n'] as int;
    PipelineProgress started(String mode) => PipelineProgress()..start(mode);

    // ------------------------------------------------------------------ 1
    test('1 analysis: reader + synthesis (no supplementary): every stage reports its real state; the answer keeps the evidence and says the «الصدقة» axis is incomplete', () async {
      final before = await segmentCount();
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, progress: p).answer(qc, mode: 'analysis');
      final s = states(p);
      expect(s[StageId.understand], StageState.done);
      expect(s[StageId.search], StageState.done);
      expect(s[StageId.read], StageState.done);
      expect(s[StageId.gaps], StageState.done);
      expect(s[StageId.supplementary], StageState.skipped, reason: 'not wired → reported as skipped, never as done');
      expect(s[StageId.synthesis], StageState.partial, reason: 'an axis has only irrelevant matches');
      expect(s[StageId.answer], StageState.done);
      expect(s[StageId.verify], StageState.partial);
      expect(s[StageId.result], StageState.partial, reason: "partial coverage: the result stage is never done");
      expect(reply.state, AnswerState.partial);
      expect(p.stage(StageId.read)!.detail, contains('فقرة في سجل الأدلة'));
      expect(p.stage(StageId.verify)!.detail, contains('لا فحص صحة دلالة'));
      expect(reply.synthesis!.complete, isFalse);
      expect(reply.coverage, contains('إجابة ناقصة'));
      expect(reply.coverage, contains('«الصدقة»: كل المطابقات غير ذات صلة'));
      expect(reply.coverage, contains('لا أن المكتبة تخلو من الدليل'));
      expect(reply.reading!.ledger.length, 6);
      expect(reply.reading!.ledger.irrelevant.length, 2, reason: 'irrelevant passages stay in the ledger');
      expect(reply.sources.length, 4);
      expect(ai.gapCalls, 0);
      expect(await segmentCount(), before);
    });

    // ------------------------------------------------------------------ 2
    test('2 reasoning: supplementary + synthesis: the supplementary evidence joins the earlier evidence (nothing replaced) and the axes are covered', () async {
      final ai = PipeAi();
      final p = started('reasoning');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'reasoning');
      final s = states(p);
      expect(s[StageId.supplementary], isIn([StageState.done, StageState.partial]));
      expect(p.stage(StageId.supplementary)!.detail, isNotEmpty);
      expect(s[StageId.synthesis], StageState.done);
      expect(ai.gapCalls, 1);
      expect(reply.supplementary, isNotNull);
      expect(reply.synthesis!.complete, isTrue);
      expect(reply.reading!.ledger.length, 8, reason: '6 first-pass + 2 new, none removed');
      expect(reply.reading!.ledger.irrelevant.length, 2);
      expect(reply.sources.length, 6);
      expect(reply.sources.any((x) => x.body.contains('ضوضاء')), isFalse);
      expect(reply.coverage, contains('«الصدقة»: مغطى'));
      expect(reply.coverage, contains('لا يعني شمول المكتبة'));
      expect(reply.state, AnswerState.partial, reason: 'raw research without semantic review is preserved but never approved');
      expect(jsonEncode(p.report()),contains('semantic_review_missing'));
      expect(p.stateOf(StageId.verify), StageState.partial);
      expect(p.stateOf(StageId.result), StageState.partial);
    });

    // ------------------------------------------------------------------ 3
    test('3 quick chat: no model plan, no gap/supplementary/synthesis stage and no such call, even when everything is configured', () async {
      final ai = PipeAi(map: (m, c) => fail('must not be called'), reduce: (m, c) => fail('must not be called'));
      final p = started('chat');
      await saveRegistry(db);
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p, readerSetup: () => loadReaderSetup(db.db, config: small)).answer(qc);
      expect(p.stages.map((e) => e.id), [StageId.understand, StageId.search, StageId.read, StageId.answer, StageId.verify, StageId.result]);
      expect(ai.planCalls, 0, reason: 'quick chat stays a single generation');
      expect(ai.gapCalls + ai.mapCalls + ai.reduceCalls, 0);
      expect(reply.synthesis, isNull);
      expect(reply.supplementary, isNull);
      expect(p.stateOf(StageId.result), StageState.done);
    });

    // ------------------------------------------------------------------ 4
    test('4 supplementary disabled: the rest continues from the first reading, the stage says it was skipped and why', () async {
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, supp: null, progress: p).answer(qc, mode: 'analysis');
      expect(ai.gapCalls, 0);
      expect(reply.supplementary, isNull);
      expect(p.stateOf(StageId.supplementary), StageState.skipped);
      expect(p.stage(StageId.supplementary)!.detail, contains('غير مفعّل'));
      expect(ai.mapCalls, greaterThan(0), reason: 'synthesis still runs');
      expect(reply.sources, isNotEmpty);
    });

    // ------------------------------------------------------------------ 5
    test('5 synthesis disabled: no synthesis call, the reading and supplementary evidence are kept, the answer is declared unverified for coverage', () async {
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, supp: const SupplementaryConfig(), synth: const SynthesisConfig(enabled: false), progress: p).answer(qc, mode: 'analysis');
      expect(ai.mapCalls + ai.reduceCalls, 0);
      expect(reply.synthesis, isNull);
      expect(p.stateOf(StageId.synthesis), StageState.skipped);
      expect(p.stateOf(StageId.supplementary), isIn([StageState.done, StageState.partial]));
      expect(reply.reading!.ledger.length, 8);
      expect(reply.sources.length, 6);
      expect(reply.coverage, contains('التركيب التحليلي غير مفعّل'));
      expect(reply.coverage, contains('إجابة ناقصة التحقق'));
      expect(p.stateOf(StageId.verify), StageState.partial, reason: 'coverage was never verified');
      expect(reply.state, AnswerState.partial, reason: 'a disabled synthesis is never a passed coverage check');
      expect(reply.incomplete, isTrue);
      expect(p.stateOf(StageId.result), StageState.partial);
    });

    // ------------------------------------------------------------------ 6
    test('6 absent readerSetup: the evidence is read without a model; a failing readerSetup (corrupt registry) is shown as a notice and changes nothing', () async {
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, noSetup: true, progress: p).answer(qc, mode: 'analysis');
      expect(ai.researchCalls + ai.mapCalls, 0);
      expect(reply.reading!.ledger.length, greaterThan(0));
      expect(reply.sources, isNotEmpty);
      expect(p.stateOf(StageId.synthesis), StageState.skipped);
      expect(reply.coverage, contains('لم تُجرَ مرحلة التركيب التحليلي'));

      await db.db.insert('local_meta', {'key': registryMetaKey, 'value': 'not json'}, conflictAlgorithm: ConflictAlgorithm.replace);
      final ai2 = PipeAi();
      final p2 = started('analysis');
      final reply2 = await svc(ai2, progress: p2, readerSetup: () => loadReaderSetup(db.db, config: small)).answer(qc, mode: 'analysis');
      expect(p2.notices.single, contains('تعذّرت قراءة إسناد النماذج'));
      expect(reply2.coverage, contains('تنبيه: تعذّرت قراءة إسناد النماذج'));
      expect(reply2.sources, isNotEmpty);
      expect(ai2.researchCalls, 0);
      final stored = await db.db.query('local_meta', where: 'key=?', whereArgs: [registryMetaKey]);
      expect(stored.single['value'], 'not json', reason: 'a corrupt registry is reported, never rewritten');
    });

    // ------------------------------------------------------------------ 7
    test('7 the local model fails during reading: the stage is partial, every passage stays in the ledger unjudged, the answer is still produced', () async {
      final ai = PipeAi(failRead: true);
      final p = started('analysis');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'analysis');
      expect(p.stateOf(StageId.read), StageState.partial);
      expect(p.stage(StageId.read)!.detail, contains('أخفق'));
      expect(reply.reading!.ledger.length, greaterThanOrEqualTo(6));
      expect(reply.reading!.ledger.irrelevant, isEmpty, reason: 'no verdict was invented for the failed batches');
      expect(reply.sources.length, reply.reading!.ledger.length, reason: 'unjudged passages are not dropped');
      expect(p.stateOf(StageId.answer), StageState.done);
      expect(reply.text, isNotEmpty);
    });

    // ------------------------------------------------------------------ 8
    test('8 the local model fails during supplementary: rule queries replace it, the user is told the model part did not complete, earlier evidence is intact', () async {
      final ai = PipeAi(failGap: true);
      final p = started('analysis');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'analysis');
      expect(ai.gapCalls, greaterThan(0));
      expect(p.stateOf(StageId.supplementary), StageState.partial, reason: 'never «done» when the model part failed');
      expect(reply.coverage, contains('تنبيه: تعذّر اقتراح الاستعلامات بالنموذج المحلي'));
      expect(reply.reading!.ledger.length, greaterThanOrEqualTo(6));
      expect(reply.reading!.ledger.irrelevant.length, 2);
      expect(reply.text, isNotEmpty);
    });

    // ------------------------------------------------------------------ 9
    test('9 the local model fails during synthesis: failed stage or incomplete axes, never «complete»; evidence and supplementary result are kept', () async {
      final ai = PipeAi(map: (m, c) => throw StateError('map down'));
      final p = started('analysis');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'analysis');
      expect(p.stateOf(StageId.synthesis), isIn([StageState.partial, StageState.failed]));
      expect(reply.coverage, contains('إجابة ناقصة'));
      expect(reply.synthesis?.complete ?? false, isFalse);
      expect(reply.reading!.ledger.length, 8);
      expect(reply.sources.length, 6, reason: 'every usable passage still reaches the answer');
      expect(ai.finals, 1);
      expect(ai.finalPrompts.single.last['content']!.contains('<axis_syntheses>'), isFalse, reason: 'no axis text without a grounded note');
      expect(reply.state, AnswerState.partial);
      expect(p.stateOf(StageId.result), StageState.partial);
    });

    test('9b a hard error inside the synthesis step (broken tokenizer): the stage is reported, the run goes on from the evidence, nothing is lost', () async {
      final ai = BudgetAi();
      final p = started('analysis');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'analysis');
      expect(p.stateOf(StageId.synthesis), isIn([StageState.failed, StageState.partial]));
      expect(reply.coverage, contains('إجابة ناقصة'));
      expect(reply.reading!.ledger.length, 8);
      expect(reply.sources, isNotEmpty);
      expect(p.stateOf(StageId.answer), isIn([StageState.done, StageState.failed]));
    });

    test('9d a broken tokenizer in the READING stage: the run stops with a visible error, the stage is failed, nothing later claims to have run, no library row changes', () async {
      final before = await segmentCount();
      final ai = BudgetAi(breakReader: true);
      final p = started('analysis');
      await expectLater(svc(ai, progress: p).answer(qc, mode: 'analysis'), throwsStateError);
      expect(p.stateOf(StageId.read), StageState.failed);
      expect(p.stateOf(StageId.synthesis), StageState.pending);
      expect(p.stateOf(StageId.answer), StageState.pending);
      expect(p.stateOf(StageId.result), StageState.pending);
      expect(ai.finals, 0);
      expect(await segmentCount(), before);
    });

    test('9c the FINAL generation fails: the reply is flagged incomplete, keeps the evidence and the verified axis texts, the stage is failed', () async {
      final ai = PipeAi(failFinal: true);
      final p = started('analysis');
      final svcRun = svc(ai, supp: const SupplementaryConfig(), progress: p);
      final reply = await svcRun.answer(qc, mode: 'analysis');
      expect(reply.incomplete, isTrue);
      expect(reply.state, AnswerState.interrupted);
      expect(reply.sources.length, 6);
      expect(reply.text, contains('هذه ليست إجابة مكتملة'));
      expect(reply.text, contains('ملخصات المحاور'));
      expect(p.stateOf(StageId.answer), StageState.failed);
      expect(p.stateOf(StageId.verify), StageState.skipped);
      expect(p.stateOf(StageId.result), StageState.partial);
      expect(svcRun.lastReading!.ledger.length, 8);
    });

    // ---------------------------------------------------------- answer-state correction (one state everywhere)
    test('S1 synthesis failure (a step throws): evidence and supplementary result kept, the answer is PARTIAL, verify and result agree', () async {
      final ai = PipeAi(map: (m, c) => throw StateError('map down'));
      final p = started('analysis');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'analysis');
      expect(reply.state, AnswerState.partial);
      expect(reply.incomplete, isTrue);
      expect(reply.sources.length, 6, reason: 'the evidence is preserved and reviewable');
      expect(reply.reading!.ledger.length, 8);
      expect(reply.supplementary, isNotNull);
      expect(p.stateOf(StageId.verify), StageState.partial);
      expect(p.stateOf(StageId.result), StageState.partial);
      expect(p.stage(StageId.result)!.detail, contains('جزئية'));
    });

    test('S2 partial axis completion (the «الخمس» axis has no evidence): never declared complete, evidence kept', () async {
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, progress: p).answer('قارن بين الزكاة والخمس', mode: 'analysis');
      expect(reply.synthesis!.complete, isFalse);
      expect(reply.state, AnswerState.partial);
      expect(p.stateOf(StageId.verify), StageState.partial);
      expect(p.stateOf(StageId.result), StageState.partial);
      expect(reply.sources, isNotEmpty);
    });

    test('S3 citation check failure (no valid reference in the text): UNVERIFIED, verify failed, result not done, evidence kept', () async {
      final ai = PipeAi(finalText: 'تحليل بلا أي مرجع');
      final p = started('reasoning');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'reasoning');
      expect(reply.synthesis!.complete, isTrue, reason: 'coverage passed; only the reference check failed');
      expect(reply.state, AnswerState.unverified);
      expect(reply.incomplete, isTrue);
      expect(reply.text, contains('لم تجتز'));
      expect(reply.text, isNot(contains('تحليل بلا أي مرجع')), reason: 'the unapproved text is not presented as the answer');
      expect(reply.sources.length, 6);
      expect(p.stateOf(StageId.verify), StageState.failed);
      expect(p.stateOf(StageId.result), StageState.partial);
      expect(p.stage(StageId.result)!.detail, contains('غير معتمدة'));
    });

    test('S3b an out-of-range reference number [99] with complete coverage: UNVERIFIED, never complete', () async {
      final ai = PipeAi(finalText: 'تحليل مع مرجع مختلق [99]');
      final p = started('reasoning');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p).answer(qc, mode: 'reasoning');
      expect(reply.state, AnswerState.unverified);
      expect(p.stateOf(StageId.verify), StageState.failed);
      expect(p.stateOf(StageId.result), isNot(StageState.done));
    });

    test('S3c the reference check is only advisory when strictCitations is off: a bad number still never gives a complete answer', () async {
      final ai = PipeAi(finalText: 'تحليل مع مرجع مختلق [99]');
      final p = started('reasoning');
      final lenient = LocalAiService(store, ai,
          options: const AiOptions(strictCitations: false),
          readerSetup: () async => setup(),
          supplementary: const SupplementaryConfig(),
          synthesis: cfg2,
          progress: p);
      final reply = await lenient.answer(qc, mode: 'reasoning');
      expect(reply.text, contains('رقم استشهاد غير صالح'));
      expect(reply.state, AnswerState.unverified);
      expect(p.stateOf(StageId.verify), StageState.partial);
      expect(p.stateOf(StageId.result), StageState.partial);
    });

    test('S4 no evidence at all in a deep mode: the reply is not an approved answer (partial), nothing generated', () async {
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, progress: p).answer('اشرح الفيزياء الكمومية والنسبية', mode: 'analysis');
      expect(reply.sources, isEmpty);
      expect(reply.state, AnswerState.partial);
      expect(p.stateOf(StageId.result), StageState.partial);
      expect(ai.finals, 0);
    });

    test('S5 quick chat is unaffected: a valid reference is complete; a failed reference check is unverified with the old wording', () async {
      final ok = PipeAi(map: (m, c) => fail('no synthesis in quick chat'))..output = 'جواب [1]';
      final p1 = started('chat');
      final r1 = await svc(ok, progress: p1).answer(qc);
      expect(r1.state, AnswerState.complete);
      expect(r1.incomplete, isFalse);
      expect(p1.stateOf(StageId.verify), StageState.done);
      expect(p1.stateOf(StageId.result), StageState.done);
      final bad = PipeAi()..output = 'جواب بلا مرجع';
      final p2 = started('chat');
      final r2 = await svc(bad, progress: p2).answer(qc);
      expect(r2.state, AnswerState.unverified);
      expect(r2.text, contains('لم تجتز'));
      expect(p2.stateOf(StageId.verify), StageState.failed);
      expect(p2.stateOf(StageId.result), StageState.partial);
    });

    test('S6 free chat and the semantic list are not deep answers: they stay complete and are never labelled partial', () async {
      final ai = PipeAi();
      final free = await svc(ai).answer('مرحبا', mode: 'free');
      expect(free.state, AnswerState.complete);
      final sem = await svc(ai).answer(qc, mode: 'semantic');
      expect(sem.state, AnswerState.complete);
    });

    test('S7 the result stage can never be «done» next to a partial or failed verify stage (defensive rule of finishRun)', () {
      for (final v in [StageState.partial, StageState.failed]) {
        final p = started('analysis');
        p.begin(StageId.verify);
        p.end(StageId.verify, v, 'x');
        p.finishRun(sources: 3, state: AnswerState.complete);
        expect(p.stateOf(StageId.result), StageState.partial, reason: '$v');
      }
      final ok = started('analysis');
      ok.begin(StageId.verify);
      ok.end(StageId.verify, StageState.done, 'x');
      ok.finishRun(sources: 3, state: AnswerState.complete);
      expect(ok.stateOf(StageId.result), StageState.done);
      for (final st in [AnswerState.partial, AnswerState.unverified, AnswerState.interrupted]) {
        final q = started('analysis');
        q.finishRun(sources: 3, state: st);
        expect(q.stateOf(StageId.result), StageState.partial, reason: '$st');
        expect(st.approved, isFalse);
        expect(st.pageStatus, isNot(contains('اكتملت الإجابة محليًا')));
        expect(st.chatPrefix, isNotNull);
      }
      expect(AnswerState.complete.approved, isTrue);
      expect(AnswerState.complete.chatPrefix, isNull);
    });

    test('S8 finishRun RETURNS the state it rendered (so the service re-adopts it) and reconcileAnswerState is the only normaliser: only «complete» can be lowered', () {
      for (final (v, lowered) in [(StageState.partial, AnswerState.partial), (StageState.failed, AnswerState.unverified)]) {
        final p = started('analysis');
        p.begin(StageId.verify);
        p.end(StageId.verify, v, 'x');
        final rendered = p.finishRun(sources: 2, state: AnswerState.complete);
        expect(rendered, lowered, reason: '$v');
        expect(p.stateOf(StageId.result), StageState.partial);
        expect(reconcileAnswerState(AnswerState.complete, v), lowered);
      }
      for (final st in AnswerState.values) {
        for (final v in [null, ...StageState.values]) {
          final out = reconcileAnswerState(st, v);
          if (st != AnswerState.complete) {
            expect(out, st, reason: '$st/$v: a non-complete state is never changed');
          } else if (v == StageState.partial) {
            expect(out, AnswerState.partial);
          } else if (v == StageState.failed) {
            expect(out, AnswerState.unverified);
          } else {
            expect(out, AnswerState.complete, reason: 'a missing/skipped/done/pending verify stage does not downgrade (free chat, semantic list, quick chat)');
          }
        }
      }
      // a stage list without a result stage (free chat) still returns the state and never throws
      final free = started('free');
      expect(free.finishRun(sources: 0, state: AnswerState.complete), AnswerState.complete);
      final sem = started('semantic');
      expect(sem.finishRun(sources: 3, state: AnswerState.complete), AnswerState.complete);
      expect(sem.stateOf(StageId.result), StageState.done, reason: 'the semantic list is not made partial because gap/synthesis stages do not exist');
    });

    group('chat record: only a complete reply is an approved assistant turn; every state agrees across reply, stages and the stored row', () {
      Future<({AiReply reply, PipelineProgress p, List<Map<String, Object?>> rows, int id, PipeAi ai})> run(PipeAi ai, String mode,
          {SupplementaryConfig? supp, SynthesisConfig? synth = cfg2, String q = '', PipelineProgress? progress}) async {
        final p = progress ?? started(mode);
        if (progress != null) p.start(mode);
        final service = svc(ai, supp: supp, synth: synth, progress: p);
        int? id;
        await LocalAiChat(store, service).send(q.isEmpty ? qc : q, mode: mode, onAccepted: (v) => id = v);
        final rows = await store.messages(id!);
        return (reply: service.lastReply!, p: p, rows: rows, id: id!, ai: ai);
      }

      test('C1 raw research without semantic review is stored as assistant_partial and cannot be approved', () async {
        final r = await run(PipeAi(), 'reasoning', supp: const SupplementaryConfig());
        expect(r.reply.state, AnswerState.partial);
        expect(r.rows.map((e) => e['role']), ['user', 'assistant_partial']);
        expect(r.rows.last['content'], startsWith(AnswerState.partial.chatPrefix!));
        expect(jsonEncode(r.p.report()),contains('semantic_review_missing'));
        expect(r.p.stateOf(StageId.result), StageState.partial);
        expect(r.p.stateOf(StageId.verify), StageState.partial);
      });

      test('C2 synthesis disabled: stored as «assistant_partial» with the partial marker and its sources', () async {
        final r = await run(PipeAi(), 'analysis', supp: const SupplementaryConfig(), synth: const SynthesisConfig(enabled: false));
        expect(r.reply.state, AnswerState.partial);
        expect(r.rows.map((e) => e['role']), ['user', 'assistant_partial']);
        expect(r.rows.last['content'], startsWith(AnswerState.partial.chatPrefix!));
        expect(r.rows.last['content'], contains('التركيب التحليلي غير مفعّل'));
        expect((r.rows.last['sources'] as String?) ?? '', isNotEmpty);
        expect(r.reply.sources, isNotEmpty);
        expect(r.p.stateOf(StageId.result), StageState.partial);
      });

      test('C3 synthesis failure: partial row, evidence saved', () async {
        final r = await run(PipeAi(map: (m, c) => throw StateError('map down')), 'analysis', supp: const SupplementaryConfig());
        expect(r.reply.state, AnswerState.partial);
        expect(r.rows.last['role'], 'assistant_partial');
        expect(r.rows.last['content'], startsWith(AnswerState.partial.chatPrefix!));
        expect(r.reply.sources.length, 6);
      });

      test('C4 partial axes: partial row', () async {
        final r = await run(PipeAi(), 'analysis', q: 'قارن بين الزكاة والخمس');
        expect(r.reply.state, AnswerState.partial);
        expect(r.rows.last['role'], 'assistant_partial');
      });

      test('C5 citation check failure: stored as «assistant_partial» with the «not approved» marker, never as approved', () async {
        final r = await run(PipeAi(finalText: 'بلا مرجع'), 'reasoning', supp: const SupplementaryConfig());
        expect(r.reply.state, AnswerState.unverified);
        expect(r.rows.last['role'], 'assistant_partial');
        expect(r.rows.last['content'], startsWith(AnswerState.unverified.chatPrefix!));
        expect(r.rows.last['content'], contains('لم تجتز'));
        expect(r.p.stateOf(StageId.verify), StageState.failed);
        expect(r.p.stateOf(StageId.result), StageState.partial);
        expect(r.reply.sources.length, 6, reason: 'references stay reviewable');
      });

      test('C6 final generation failure: current behaviour kept (assistant_partial, evidence saved, own marker)', () async {
        final r = await run(PipeAi(failFinal: true), 'analysis', supp: const SupplementaryConfig());
        expect(r.reply.state, AnswerState.interrupted);
        expect(r.rows.map((e) => e['role']), ['user', 'assistant_partial']);
        expect(r.rows.last['content'], startsWith(AnswerState.interrupted.chatPrefix!));
        expect(r.rows.last['content'], contains('هذه ليست إجابة مكتملة'));
        expect(r.reply.sources.length, 6);
        expect(r.p.stateOf(StageId.result), StageState.partial);
      });

      test('C7 quick chat: complete → «assistant»; failed reference check → «assistant_partial»; neither touches the pipeline stages', () async {
        final ok = await run(PipeAi()..output = 'جواب [1]', 'chat');
        expect(ok.rows.map((e) => e['role']), ['user', 'assistant']);
        expect(ok.reply.state, AnswerState.complete);
        final bad = await run(PipeAi()..output = 'جواب بلا مرجع', 'chat');
        expect(bad.rows.map((e) => e['role']), ['user', 'assistant_partial']);
        expect(bad.rows.last['content'], startsWith(AnswerState.unverified.chatPrefix!));
      });

      for (final forced in [StageState.partial, StageState.failed]) {
        final expected = forced == StageState.failed ? AnswerState.unverified : AnswerState.partial;
        test('D1 [$forced] a «complete» answer next to a $forced verify stage: ONE final state for the reply, lastReply, the stored row and the result stage', () async {
          final ai = PipeAi()..output = 'جواب [1]';
          final p = ForcedVerifyProgress(forced);
          final r = await run(ai, 'chat', progress: p);
          // The service logic alone would say «complete» (valid reference, no coverage check required in quick chat).
          expect(p.stateOf(StageId.verify), forced);
          // reply (what the service returned / what the chat saved from)
          expect(r.reply.state, expected);
          expect(r.reply.incomplete, isTrue);
          expect(r.reply.state.approved, isFalse);
          // the stored message: role and marker come from that same state
          expect(r.rows.map((e) => e['role']), ['user', 'assistant_partial']);
          expect(r.rows.last['content'], startsWith(expected.chatPrefix!));
          expect(r.rows.last['content'], isNot(startsWith(AnswerState.complete.pageStatus)));
          // the result stage renders that same state
          expect(p.stateOf(StageId.result), StageState.partial);
          expect(p.stage(StageId.result)!.detail, contains(expected == AnswerState.unverified ? 'غير معتمدة' : 'جزئية'));
          // sources and evidence are untouched by the reconciliation
          expect(r.reply.sources, isNotEmpty);
          // not reused as approved history
          final snap = await store.chatSnapshot(r.id);
          expect(snap.messages.where((m) => m['role'] == 'assistant'), isEmpty);
        });
      }

      test('D2 the state is FIXED before the reply is returned: the reply the service returns, lastReply and the result stage agree and never change afterwards', () async {
        for (final forced in [StageState.partial, StageState.failed, StageState.done]) {
          final ai = PipeAi()..output = 'جواب [1]';
          final p = ForcedVerifyProgress(forced);
          p.start('chat');
          final service = svc(ai, progress: p);
          final returned = await service.answer(qc);
          final last = service.lastReply!;
          expect(identical(returned, last), isTrue, reason: 'lastReply is the very reply that was returned');
          final expected = switch (forced) { StageState.failed => AnswerState.unverified, StageState.partial => AnswerState.partial, _ => AnswerState.complete };
          expect(returned.state, expected, reason: '$forced');
          expect(returned.incomplete, expected != AnswerState.complete);
          expect(p.stateOf(StageId.result), expected == AnswerState.complete ? StageState.done : StageState.partial);
          // calling the shared normaliser again on the final reply is a no-op (idempotent): nothing can drift later
          expect(reconcileAnswerState(returned.state, p.stateOf(StageId.verify)), returned.state);
          expect(returned.withState(returned.state), same(returned));
        }
      });

      test('D3 matrix: for every real scenario the reply state, the stored role/marker and the result stage always agree', () async {
        final scenarios = <(String, Future<({AiReply reply, PipelineProgress p, List<Map<String, Object?>> rows, int id, PipeAi ai})> Function())>[
          ('complete', () => run(PipeAi(), 'reasoning', supp: const SupplementaryConfig())),
          ('partial (synthesis disabled)', () => run(PipeAi(), 'analysis', supp: const SupplementaryConfig(), synth: const SynthesisConfig(enabled: false))),
          ('partial (axes)', () => run(PipeAi(), 'analysis', q: 'قارن بين الزكاة والخمس')),
          ('unverified', () => run(PipeAi(finalText: 'بلا مرجع'), 'reasoning', supp: const SupplementaryConfig())),
          ('interrupted', () => run(PipeAi(failFinal: true), 'analysis', supp: const SupplementaryConfig())),
          ('quick chat ok', () => run(PipeAi()..output = 'جواب [1]', 'chat')),
          ('quick chat bad reference', () => run(PipeAi()..output = 'جواب بلا مرجع', 'chat')),
          ('free chat', () => run(PipeAi(), 'free', q: 'مرحبا')),
        ];
        for (final (name, go) in scenarios) {
          final r = await go();
          final st = r.reply.state;
          expect(r.reply.incomplete, st != AnswerState.complete, reason: name);
          expect(r.rows.last['role'], st.approved ? 'assistant' : 'assistant_partial', reason: name);
          final content = r.rows.last['content'] as String;
          if (st.approved) {
            expect(content, isNot(startsWith('[إجابة')), reason: name);
          } else {
            expect(content, startsWith(st.chatPrefix!), reason: name);
          }
          if (r.p.stage(StageId.result) != null) {
            expect(r.p.stateOf(StageId.result), st.approved ? StageState.done : StageState.partial, reason: name);
          }
          final v = r.p.stateOf(StageId.verify);
          if (st.approved) expect(v, isNot(anyOf(StageState.partial, StageState.failed)), reason: '$name: complete never sits next to a bad verify');
          expect(reconcileAnswerState(st, v), st, reason: '$name: the state is already reconciled');
        }
      });

      test('C8 a non-approved reply is never reused as assistant history; an approved one is', () async {
        final first = await run(PipeAi(finalText: 'MARKER_PARTIAL [1]'), 'analysis', supp: const SupplementaryConfig(), synth: const SynthesisConfig(enabled: false));
        expect(first.rows.last['role'], 'assistant_partial');
        final ai2 = PipeAi(finalText: 'ثاني [1]');
        int? id;
        await LocalAiChat(store, svc(ai2, supp: const SupplementaryConfig(), synth: const SynthesisConfig(enabled: false)))
            .send(qc, session: first.id, mode: 'analysis', onAccepted: (v) => id = v);
        expect(id, first.id);
        expect(ai2.finalPrompts.single.any((m) => m['content']!.contains('MARKER_PARTIAL')), isFalse);

        // An approved turn is stored as «assistant» (the role the chat history reads); a partial one is not.
        final ok = await run(PipeAi(finalText: 'MARKER_APPROVED [1]'), 'chat', supp: const SupplementaryConfig());
        expect(ok.rows.last['role'], 'assistant');
        final snap = await store.chatSnapshot(ok.id);
        expect([for (final m in snap.messages) if (m['role'] == 'user' || m['role'] == 'assistant') m['role']], ['user', 'assistant']);
        final snapPartial = await store.chatSnapshot(first.id);
        expect(snapPartial.messages.where((m) => m['role'] == 'assistant'), isEmpty, reason: 'no approved assistant turn exists in the partial session');
      });
    });

    // ------------------------------------------------------------------ 10
    test('10 an axis with no evidence: no text is invented for it, the status says «لا أدلة مطابقة», and the wording separates «not found» from «absent from the library»', () async {
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, progress: p).answer('قارن بين الزكاة والخمس', mode: 'analysis');
      final axis = reply.synthesis!.all.firstWhere((a) => a.title == 'الخمس');
      expect(axis.grounded, isFalse);
      expect(axis.ids, isEmpty);
      expect(axis.status, AxisStatus.noEvidence);
      expect(reply.coverage, contains('«الخمس»: لا أدلة مطابقة'));
      expect(reply.coverage, contains('لا أن المكتبة تخلو من الدليل'));
      expect(reply.coverage, contains('إجابة ناقصة'));
      expect(reply.coverage, contains('المحور «الخمس»'));
      expect(reply.synthesis!.complete, isFalse);
      expect(ai.finalPrompts.single.last['content']!.contains('المحور «الخمس»'), isFalse, reason: 'an ungrounded axis has no text in the answer prompt');
    });

    test('10b no evidence at all: the reply says «not found by this search», not «not in the library»', () async {
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, progress: p).answer('اشرح الفيزياء الكمومية والنسبية', mode: 'analysis');
      expect(reply.sources, isEmpty);
      expect(reply.text, contains('لم نعثر على أي فقرة مرشحة'));
      expect(reply.text, contains('لا يعني أن الدليل غير موجود في المكتبة'));
      expect(p.stateOf(StageId.answer), StageState.skipped);
      expect(p.stateOf(StageId.verify), StageState.skipped);
      expect(ai.finals, 0, reason: 'no invented answer');
    });

    // ------------------------------------------------------------------ 11
    test('11 evidence irrelevant to the axes: kept in the ledger (never deleted), absent from the answer sources, the axis status says so', () async {
      final before = await segmentCount();
      final ai = PipeAi();
      final reply = await svc(ai).answer(qc, mode: 'analysis');
      final sadaqa = reply.synthesis!.all.firstWhere((a) => a.title == 'الصدقة');
      expect(sadaqa.status, AxisStatus.allIrrelevant);
      expect(sadaqa.grounded, isFalse);
      expect(reply.reading!.ledger.irrelevant.length, 2);
      expect(reply.sources.any((x) => x.body.contains('ضوضاء')), isFalse);
      expect(reply.coverage, contains('صُنّف غير ذي صلة وبقي محفوظًا'));
      expect(await segmentCount(), before);
    });

    // ------------------------------------------------------------------ 12
    test('12 a reference/id lost or invented during synthesis: the app drops it, the axis is not «covered», no passage leaves the answer', () async {
      for (final text in ['ملاحظة بلا أي مرجع', 'ملاحظة مختلقة [999]']) {
        final ai = PipeAi(map: (m, c) => text);
        final p = started('analysis');
        final reply = await svc(ai, progress: p).answer(qc, mode: 'analysis');
        final syn = reply.synthesis!;
        expect(syn.all.where((a) => a.status == AxisStatus.covered), isEmpty, reason: text);
        expect(syn.complete, isFalse);
        expect(reply.coverage, contains('لم يُركَّب بمراجع موثقة'));
        expect(reply.coverage, contains('إجابة ناقصة'));
        final prompts = ai.finalPrompts.single.last['content']!;
        expect(prompts.contains('[999]'), isFalse, reason: 'an unknown number never reaches the axis block');
        expect(reply.sources.length, reply.reading!.ledger.length - reply.reading!.ledger.irrelevant.length);
        expect(p.stateOf(StageId.synthesis), StageState.partial);
      }
    });

    // ------------------------------------------------------------------ 13-17
    test('13 cancel in the middle of reading: the reading stage is cancelled, later stages never start, nothing is deleted, the reading is kept for resume', () async {
      final base = PipeAi();
      await svc(base).answer(qc, mode: 'analysis');
      final full = base.researchCalls;
      expect(full, greaterThan(1), reason: 'the test needs more than one reading batch');
      late LocalAiService service;
      final ai = PipeAi(onResearch: (c) {
        if (c == 1) service.cancel();
      });
      final p = started('analysis');
      service = svc(ai, supp: const SupplementaryConfig(), progress: p);
      final before = await segmentCount();
      await expectLater(service.answer(qc, mode: 'analysis'), throwsA(isA<AiCancelled>()));
      final s = states(p);
      expect(s[StageId.read], StageState.cancelled);
      for (final id in [StageId.gaps, StageId.supplementary, StageId.synthesis, StageId.answer, StageId.verify, StageId.result]) {
        expect(s[id], StageState.pending, reason: '$id must not claim to have run');
      }
      expect(s[StageId.understand], StageState.done);
      expect(s[StageId.search], StageState.done);
      expect(service.lastReading, isNotNull);
      expect(service.lastReading!.runId, isNotEmpty);
      expect(ai.researchCalls, 1);
      expect(await segmentCount(), before);
    });

    test('14 cancel in the middle of supplementary: reading stays done, supplementary is cancelled, synthesis never starts, the reading is kept', () async {
      late LocalAiService service;
      final ai = PipeAi(onGap: (c) => service.cancel());
      final p = started('analysis');
      service = svc(ai, supp: const SupplementaryConfig(), progress: p);
      await expectLater(service.answer(qc, mode: 'analysis'), throwsA(isA<AiCancelled>()));
      final s = states(p);
      expect(s[StageId.read], StageState.done);
      expect(s[StageId.gaps], StageState.done);
      expect(s[StageId.supplementary], StageState.cancelled);
      expect(s[StageId.synthesis], StageState.pending);
      expect(s[StageId.answer], StageState.pending);
      expect(ai.mapCalls, 0);
      expect(service.lastReading!.ledger.length, greaterThanOrEqualTo(6));
    });

    test('15 cancel in the middle of synthesis: earlier stages keep their state, the synthesis is cancelled, the answer is never generated, the evidence is kept', () async {
      late LocalAiService service;
      final ai = PipeAi(map: (m, c) {
        if (c == 2) service.cancel();
        return defaultMap(m, c);
      });
      final p = started('analysis');
      service = svc(ai, supp: const SupplementaryConfig(), synth: const SynthesisConfig(maxItemsPerBatch: 1), progress: p);
      await expectLater(service.answer(qc, mode: 'analysis'), throwsA(isA<AiCancelled>()));
      final s = states(p);
      expect(s[StageId.read], StageState.done);
      expect(s[StageId.supplementary], isIn([StageState.done, StageState.partial]));
      expect(s[StageId.synthesis], StageState.cancelled);
      expect(s[StageId.answer], StageState.pending);
      expect(ai.finals, 0);
      expect(service.lastSynthesis!.cancelled, isTrue);
      expect(service.lastReading!.ledger.length, 8);
    });

    test('16 resume after a cancel in synthesis: reading, supplementary queries and finished synthesis steps are NOT re-run', () async {
      late LocalAiService service;
      final ai = PipeAi(map: (m, c) {
        if (c == 2) service.cancel();
        return defaultMap(m, c);
      });
      service = svc(ai, supp: const SupplementaryConfig(), synth: const SynthesisConfig(maxItemsPerBatch: 1));
      await expectLater(service.answer(qc, mode: 'analysis',executionIdentity:'simulated-pipe-v1'), throwsA(isA<AiCancelled>()));
      final first = service.lastReading!;
      final ai2 = PipeAi();
      final p2 = started('analysis');
      final reply = await svc(ai2, supp: const SupplementaryConfig(), synth: const SynthesisConfig(maxItemsPerBatch: 1), progress: p2)
          .answer(qc, mode: 'analysis', resumeReadingRun: first.runId,executionIdentity:'simulated-pipe-v1');
      expect(ai2.researchCalls, 0, reason: 'every batch was already read');
      expect(ai2.gapCalls, 0, reason: 'the earlier supplementary queries were replayed, not re-asked');
      expect(reply.synthesis!.reusedStages, greaterThanOrEqualTo(1));
      expect(ai2.mapCalls, lessThan(8));
      expect(reply.synthesis!.cancelled, isFalse);
      expect(reply.reading!.ledger.length, 8);
      expect(p2.stateOf(StageId.result), StageState.partial);
      expect(jsonEncode(p2.report()),contains('semantic_review_missing'));
      expect(p2.stage(StageId.read)!.detail, contains('دون إعادة قراءتها'));
    });

    test('16b resume after a cancel in reading: only the batches that were not finished are read', () async {
      final base = PipeAi();
      await svc(base).answer(qc, mode: 'analysis');
      final full = base.researchCalls;
      late LocalAiService service;
      final ai = PipeAi(onResearch: (c) {
        if (c == 1) service.cancel();
      });
      service = svc(ai);
      await expectLater(service.answer(qc, mode: 'analysis'), throwsA(isA<AiCancelled>()));
      final ai2 = PipeAi();
      final reply = await svc(ai2).answer(qc, mode: 'analysis', resumeReadingRun: service.lastReading!.runId);
      expect(ai2.researchCalls, lessThan(full), reason: 'the batch finished before the cancel is not read again');
      expect(reply.reading!.ledger.length, 6);
      expect(reply.sources, isNotEmpty);
    });

    test('16c central resume rebuilds an interrupted supplementary pool without rereading completed paragraphs', () async {
      final baseline=PipeAi();
      await svc(baseline).answer(qc,mode:'analysis');
      final initialCalls=baseline.researchCalls;
      late LocalAiService service;
      final first=PipeAi(onResearch:(call){if(call==initialCalls+1)service.cancel();});
      service=svc(first,supp:const SupplementaryConfig());
      await expectLater(service.answer(qc,mode:'analysis',executionIdentity:'supp-resume-fixture'),throwsA(isA<AiCancelled>()));
      final task=service.lastTaskId!;
      expect(service.lastReading!.pool.length,8);
      final second=PipeAi();
      final resumed=svc(second,supp:const SupplementaryConfig());
      final result=await resumed.answer(qc,mode:'analysis',resumeTaskId:task,executionIdentity:'supp-resume-fixture');
      expect(result.reading!.pool.length,8);
      expect(result.reading!.ledger.length,8);
      expect(second.researchCalls,lessThan(first.researchCalls));
      expect(second.gapCalls,0,reason:'completed supplementary queries are replayed rather than proposed again');
      expect(result.state,AnswerState.partial);
      expect(jsonEncode(resumed.executionReport),contains('semantic_review_missing'));
    });

    test('17 the library changed after the cancel: the stale resume is refused with an error, nothing is silently reused', () async {
      late LocalAiService service;
      final ai = PipeAi(onResearch: (c) {
        if (c == 1) service.cancel();
      });
      service = svc(ai);
      await expectLater(service.answer(qc, mode: 'analysis'), throwsA(isA<AiCancelled>()));
      final runId = service.lastReading!.runId;
      await db.db.rawUpdate("UPDATE segments SET body=body||' ' WHERE document_id='arabic:sp1' AND sequence='002'");
      final ai2 = PipeAi();
      final p = started('analysis');
      await expectLater(svc(ai2, progress: p).answer(qc, mode: 'analysis', resumeReadingRun: runId), throwsStateError);
      expect(p.stateOf(StageId.read), StageState.pending,reason:'IA-11 rejects the changed task before any reading executes');
      expect(p.events.where((e)=>e.type=='resume_rejected'),hasLength(1));
      expect(p.stateOf(StageId.answer), StageState.pending);
      expect(ai2.finals, 0);
    });

    test('17b a library edit while the answer is being prepared refuses the answer (no stale evidence shown)', () async {
      final ai = PipeAi(map: (m, c) {
        db.db.rawUpdate("UPDATE segments SET body=body||' ' WHERE document_id='arabic:sp1' AND sequence='001'");
        return defaultMap(m, c);
      });
      await expectLater(svc(ai).answer(qc, mode: 'analysis'), throwsStateError);
    });

    // ------------------------------------------------------------------ 18 + D
    test('18 external provider: no library text and not even the question is sent; the reader and synthesis report why they were skipped', () async {
      final spy = Spy();
      final ai = PipeAi();
      final p = started('analysis');
      final service = svc(ai,
          supp: const SupplementaryConfig(),
          progress: p,
          readerSetup: () async => EvidenceReaderSetup(operation: allExternalOp(), adapters: {engineExternal: spy}, planQuestion: true, config: small));
      final reply = await service.answer(qc, mode: 'analysis');
      expect(spy.requests, isEmpty, reason: 'an external provider received nothing');
      expect(ai.researchCalls + ai.mapCalls + ai.reduceCalls + ai.gapCalls + ai.planCalls, 0, reason: 'nothing was routed to the local model in the external provider\'s name either');
      expect(reply.reading!.report.skip, ReaderSkipReason.externalNotSent);
      expect(reply.reading!.ledger.length, greaterThan(0));
      expect(p.stateOf(StageId.synthesis), StageState.skipped);
      expect(p.stateOf(StageId.understand), isIn([StageState.done, StageState.partial]));
      expect(reply.sources, isNotEmpty);
    });

    test('D auto / single / manual: each operation mode reaches the pipeline through loadReaderSetup; same work, no double execution; plan asked once', () async {
      Future<PipeAi> runWith(OperationSettings settings) async {
        await clearMeta(db);
        await saveRegistry(db);
        await OperationSettingsStore(db.db).save(settings);
        final ai = PipeAi();
        final p = started('analysis');
        final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p, readerSetup: () => loadReaderSetup(db.db, config: small)).answer(qc, mode: 'analysis');
        expect(ai.planCalls, 1, reason: 'the question plan is asked exactly once');
        expect(p.stateOf(StageId.understand), StageState.partial, reason: 'the scripted model did not return a plan → rule plan, said so');
        expect(p.stage(StageId.understand)!.detail, contains('خطة قاعدية'));
        expect(reply.synthesis!.complete, isTrue);
        expect(reply.reading!.ledger.irrelevant.length, 2);
        expect(ai.gapCalls, 1);
        return ai;
      }

      final auto = await runWith(OperationSettings());
      final single = await runWith(OperationSettings(mode: AiOperationMode.single, singleModelId: 'reader'));
      final manual = await runWith(OperationSettings(mode: AiOperationMode.manual, manual: {
        ModelTask.chat: 'reader',
        ModelTask.read: 'reader',
        ModelTask.analyze: 'reader',
        ModelTask.classify: 'reader',
        ModelTask.review: 'reader',
      }));
      for (final x in [single, manual]) {
        expect(x.researchCalls, auto.researchCalls);
        expect(x.mapCalls, auto.mapCalls);
        expect(x.reduceCalls, auto.reduceCalls);
        expect(x.finals, 1);
      }
      expect(auto.finals, 1);
    });

    test('D2 a single-model setting that points at a missing model: reading/synthesis are skipped with the reason, the evidence is still listed, nothing is rewritten', () async {
      await clearMeta(db);
      await saveRegistry(db);
      await OperationSettingsStore(db.db).save(OperationSettings(mode: AiOperationMode.single, singleModelId: 'ghost'));
      final ai = PipeAi();
      final p = started('analysis');
      final reply = await svc(ai, supp: const SupplementaryConfig(), progress: p, readerSetup: () => loadReaderSetup(db.db, config: small)).answer(qc, mode: 'analysis');
      expect(ai.researchCalls + ai.mapCalls + ai.reduceCalls, 0);
      expect(reply.reading!.ledger.length, greaterThan(0));
      expect(reply.sources, isNotEmpty);
      expect(p.stateOf(StageId.synthesis), StageState.skipped);
      expect(reply.coverage, contains('لم تُجرَ مرحلة التركيب التحليلي'));
      final reg = await ModelRegistryStore(db.db).load();
      expect(reg.entries.single.id, 'reader');
    });

    test('pipeline settings: defaults are both on, round-trip through their own meta key, and an unreadable value falls back to the defaults', () async {
      final store = PipelineSettingsStore(db.db);
      expect((await store.load()).supplementary, isTrue);
      expect((await store.load()).synthesis, isTrue);
      await store.save(const PipelineSettings(supplementary: false, synthesis: true));
      final loaded = await store.load();
      expect(loaded.supplementary, isFalse);
      expect(loaded.synthesis, isTrue);
      expect(loaded.supplementaryConfig, isNull);
      expect(loaded.synthesisConfig!.enabled, isTrue);
      expect(const PipelineSettings(synthesis: false).synthesisConfig!.enabled, isFalse);
      await db.db.insert('local_meta', {'key': pipelineSettingsMetaKey, 'value': '{{{'}, conflictAlgorithm: ConflictAlgorithm.replace);
      expect((await store.load()).supplementary, isTrue);
    });
  });

  group('real LocalAiEngine over a fake llama HTTP server, wired through loadReaderSetup', () {
    late Directory dir;
    final procs = <ScriptedLlama>[];
    setUp(() async {
      dir = await Directory('.test-data').absolute.createTemp('pipe_engine_');
      for (final f in [
        'models/chat-00001-of-00002.gguf',
        'engine/cpu/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
        'engine-modern/cpu/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
      ]) {
        final file = File('${dir.path}/$f');
        await file.parent.create(recursive: true);
        await file.writeAsString('placeholder');
      }
    });
    tearDown(() async {
      for (final p in procs) {
        p.kill();
        p.finish(0);
      }
      procs.clear();
      await dir.delete(recursive: true);
    });
    LocalAiEngine engineFor() => LocalAiEngine(
          directory: dir,
          acceleration: 'cpu',
          inferenceCoordinator: AiInferenceCoordinator(),
          options: const AiOptions(prefillSeconds: 15),
          launchProcess: (exe, args, cwd, env) async {
            final p = ScriptedLlama(args)..secret = env['LLAMA_API_KEY'];
            procs.add(p);
            await p.begin();
            return p;
          },
        );

    test('original IA-27 review and repair use real engine tokenize/template/chat entry points over the fake server', () => HttpOverrides.runWithHttpOverrides(() async {
      final engine = engineFor();
      LibraryDatabase? db;
      LocalAiStore? store;
      try {
        db = await LibraryDatabase.open(supportDirectory: dir);
        await seed(db);
        await saveRegistry(db);
        store = LocalAiStore(db);
        await store.initialize();
        await store.ensureLexicalIndex();
        final progress = PipelineProgress()..start('analysis');
        final service = LocalAiService(store, engine, options: const AiOptions(profile:'thorough'),
          readerSetup:()=>loadReaderSetup(db!.db,config:small), synthesis:cfg2,
          supplementary:const SupplementaryConfig(),review:const AnswerReviewConfig(),progress:progress);
        final streamed = <String>[];
        final reply = await service.answer(qc,mode:'analysis',onText:streamed.add);
        expect(reply.state,AnswerState.complete,reason:reply.text);
        expect(service.lastReview!.corrections,1);
        expect(reply.structured!.segments.every((s)=>s.quoteMatched),isTrue);
        expect(streamed,isEmpty);
        expect(progress.stateOf(StageId.review),StageState.done);
        expect(progress.stateOf(StageId.correct),StageState.done);
        final requests=[for(final process in procs)...process.chats];
        expect(requests.where((r)=>jsonEncode(r['messages']).contains('answer_review_data')).length,2);
        expect(requests.where((r)=>jsonEncode(r['messages']).contains('answer_correction_data')).length,1);
      } finally {
        await engine.stop();
        store?.closeSearch();
        await db?.close();
      }
    },RealHttp()));

    test('analysis through the real engine path: plan → read → supplementary → synthesis → answer, every stage reported; only loopback requests; plan falls back honestly', () => HttpOverrides.runWithHttpOverrides(() async {
          final e = engineFor();
          LibraryDatabase? db;
          LocalAiStore? store;
          try {
            db = await LibraryDatabase.open(supportDirectory: dir);
            await seed(db);
            await saveRegistry(db);
            store = LocalAiStore(db);
            await store.initialize();
            await store.ensureLexicalIndex();
            final p = PipelineProgress()..start('analysis');
            final service = LocalAiService(store, e,
                options: const AiOptions(strictCitations: false, prefillSeconds: 15),
                readerSetup: () => loadReaderSetup(db!.db, config: small),
                supplementary: const SupplementaryConfig(),
                synthesis: cfg2,
                progress: p);
            final reply = await service.answer(qc, mode: 'analysis');
            final chats = [for (final x in procs) ...x.chats];
            String last(Map<String, dynamic> b) => (b['messages'] as List).last['content'].toString();
            expect(chats.where((b) => last(b).contains('<question>') && !last(b).contains('<gaps>')).length, 1, reason: 'one plan request');
            expect(chats.where((b) => last(b).contains('<gaps>')).length, 1);
            expect(chats.where((b) => last(b).contains('<passages>') && last(b).contains('\nالتاريخ: ')).length, greaterThan(0));
            expect(chats.where((b) => last(b).contains('<notes>')).length, greaterThan(0));
            expect(chats.where((b) => last(b).contains('<library_data>')).length, 1);
            expect(reply.synthesis!.complete, isTrue);
            expect(reply.sources.length, 6);
            expect(p.stateOf(StageId.understand), StageState.partial);
            expect([for (final s in p.stages) s.state].where((s) => s == StageState.pending), isEmpty, reason: 'every stage reached an outcome');
            expect(p.stateOf(StageId.result), StageState.partial);
            expect(p.stateOf(StageId.verify),StageState.partial);
            expect(jsonEncode(p.report()),contains('semantic_review_missing'));
          } finally {
            store?.closeSearch();
            await db?.close();
            await e.stop();
          }
        }, RealHttp()));

    test('quick chat through the real engine: one generation, no plan/read/gap/map/reduce request', () => HttpOverrides.runWithHttpOverrides(() async {
          final e = engineFor();
          LibraryDatabase? db;
          LocalAiStore? store;
          try {
            db = await LibraryDatabase.open(supportDirectory: dir);
            await seed(db);
            await saveRegistry(db);
            store = LocalAiStore(db);
            await store.initialize();
            await store.ensureLexicalIndex();
            final service = LocalAiService(store, e,
                options: const AiOptions(strictCitations: false, prefillSeconds: 15),
                readerSetup: () => loadReaderSetup(db!.db, config: small),
                supplementary: const SupplementaryConfig(),
                synthesis: cfg2,
                progress: PipelineProgress()..start('chat'));
            await service.answer(qc);
            final chats = [for (final x in procs) ...x.chats];
            String last(Map<String, dynamic> b) => (b['messages'] as List).last['content'].toString();
            expect(chats.length, 1);
            expect(last(chats.single), contains('<library_data>'));
          } finally {
            store?.closeSearch();
            await db?.close();
            await e.stop();
          }
        }, RealHttp()));
  });


  group('LocalAiPage: real stage panel, settings and failure handling (scripted backend)', () {
    late Directory root;
    late LibraryDatabase lib;
    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('pipe_ui_');
      lib = await LibraryDatabase.open(supportDirectory: root);
      await seed(lib);
      await saveRegistry(lib);
    });
    tearDownAll(() async {
      await lib.close();
      await root.delete(recursive: true);
    });

    Future<void> tick(WidgetTester t, [int n = 30]) async {
      await t.runAsync(() async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 60));
          await t.pump();
        }
      });
      await t.pump();
    }

    Future<void> open(WidgetTester t, PipeAi ai, {PipelineSettings? settings, PipelineProgress? progress}) async {
      t.view.physicalSize = const Size(1024, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.runAsync(() => lib.db.delete('local_meta', where: 'key=?', whereArgs: [pipelineSettingsMetaKey]));
      if (settings != null) await t.runAsync(() => PipelineSettingsStore(lib.db).save(settings));
      await t.pumpWidget(MaterialApp(home: Directionality(textDirection: TextDirection.rtl, child: LocalAiPage(library: lib, backend: ai, progress: progress, onOpenSource: (_) async {}))));
      await tick(t);
    }

    Future<void> ask(WidgetTester t, String mode, String text) async {
      t.widget<DropdownButton<String>>(find.byKey(const Key('ai-mode'))).onChanged!(mode);
      await t.pump();
      await t.enterText(find.byKey(const Key('ai-question')), text);
      await t.tap(find.byKey(const Key('ai-send')));
    }

    String summaryText(WidgetTester t) => t.widget<Text>(find.byKey(const Key('ai-stages-summary'))).data ?? '';

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    }

    String stageText(WidgetTester t, StageId id) => [
          for (final w in t.widgetList<Text>(find.descendant(of: find.byKey(Key('ai-stage-${id.name}')), matching: find.byType(Text))))
            w.textSpan?.toPlainText() ?? w.data ?? ''
        ].join(' ');

    Future<void> openStages(WidgetTester t) async {
      if (find.byKey(const Key('ai-stage-read')).evaluate().isEmpty) {
        await t.tap(find.byKey(const Key('ai-stages-toggle')));
        await t.pump();
      }
    }

    testWidgets('19 analysis from the page: the panel lists the real stages with the outcome each one reported; no percentage anywhere', (t) async {
      final ai = PipeAi(finalText: structuredFinal);
      await open(t, ai);
      expect(find.byKey(const Key('ai-stages')), findsNothing, reason: 'nothing is shown before a run');
      await ask(t, 'analysis', qc);
      await tick(t, 60);
      await t.pumpAndSettle();
      await openStages(t);
      expect(find.byKey(const Key('ai-stages')), findsOneWidget);
      for (final id in StageId.values) {
        expect(find.byKey(Key('ai-stage-${id.name}')), findsOneWidget, reason: id.name);
      }
      expect(stageText(t, StageId.read), contains('اكتملت'));
      expect(stageText(t, StageId.read), contains('فقرة في سجل الأدلة'));
      expect(stageText(t, StageId.supplementary), anyOf(contains('اكتملت'), contains('جزئيًا')));
      expect(stageText(t, StageId.synthesis), contains('مغطاة بمراجع موثقة'));
      expect(stageText(t, StageId.verify), contains('لا يثبت الأمانة الدلالية'));
      expect(stageText(t, StageId.result), contains('مقطعًا في قائمة المراجع'));
      expect(summaryText(t), contains('اكتملت'));
      final all = [for (final id in StageId.values) stageText(t, id)].join(' ') + summaryText(t);
      expect(RegExp(r'\d+\s*%').hasMatch(all), isFalse, reason: 'no invented percentages');
      expect(ai.finals, 1);
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets('19b quick chat from the page: only the six stages that apply, no gap/supplementary/synthesis row, no such model call', (t) async {
      final ai = PipeAi(map: (m, c) => fail('no synthesis in quick chat'));
      await open(t, ai);
      await ask(t, 'chat', qc);
      await tick(t, 40);
      await t.pumpAndSettle();
      await openStages(t);
      for (final id in [StageId.understand, StageId.search, StageId.read, StageId.answer, StageId.verify, StageId.result]) {
        expect(find.byKey(Key('ai-stage-${id.name}')), findsOneWidget, reason: id.name);
      }
      for (final id in [StageId.gaps, StageId.supplementary, StageId.synthesis]) {
        expect(find.byKey(Key('ai-stage-${id.name}')), findsNothing, reason: id.name);
      }
      expect(ai.gapCalls + ai.mapCalls + ai.reduceCalls + ai.planCalls, 0);
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets('19c the pipeline settings dialog: switching supplementary off is saved under its own key and the next analysis skips that stage and says so', (t) async {
      final ai = PipeAi();
      await open(t, ai);
      final before = (await t.runAsync(() => lib.db.query('local_meta', where: 'key=?', whereArgs: ['ai_performance'])))!;
      await t.tap(find.byTooltip('إعداد محرك الذكاء المحلي'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('ai-pipeline-settings')));
      await t.pumpAndSettle();
      expect(t.widget<SwitchListTile>(find.byKey(const Key('ai-pipe-supp'))).value, isTrue);
      await t.tap(find.byKey(const Key('ai-pipe-supp')));
      await t.pump();
      await t.tap(find.byKey(const Key('ai-pipe-review-corrections')));
      await t.pumpAndSettle();
      await t.tap(find.text('1').last);
      await t.pumpAndSettle();
      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('ai-pipe-save')));
      });
      await tick(t, 10);
      await t.pumpAndSettle();
      final saved = await t.runAsync(() => PipelineSettingsStore(lib.db).load());
      expect(saved!.supplementary, isFalse);
      expect(saved.synthesis, isTrue);
      expect(saved.reviewCorrections, 1);
      final after = (await t.runAsync(() => lib.db.query('local_meta', where: 'key=?', whereArgs: ['ai_performance'])))!;
      expect(after, before, reason: 'AiOptions persistence is untouched');
      await ask(t, 'analysis', qc);
      await tick(t, 60);
      await t.pumpAndSettle();
      await openStages(t);
      expect(stageText(t, StageId.supplementary), contains('تُخطيت'));
      expect(stageText(t, StageId.supplementary), contains('غير مفعّل'));
      expect(ai.gapCalls, 0);
      expect(stageText(t, StageId.synthesis), anyOf(contains('اكتملت'), contains('جزئيًا')));
      await close(t);
    });

    testWidgets('20 a failing final generation: the page does not freeze, the stage says failed, the incomplete answer with its evidence is kept and flagged', (t) async {
      final ai = PipeAi(failFinal: true);
      await open(t, ai);
      await ask(t, 'analysis', qc);
      await tick(t, 60);
      await t.pumpAndSettle();
      await openStages(t);
      expect(stageText(t, StageId.answer), contains('أخفقت'));
      expect(stageText(t, StageId.result), contains('غير مكتمل'));
      expect(find.textContaining('لم تكتمل الإجابة النهائية'), findsWidgets);
      expect(find.textContaining('هذه ليست إجابة مكتملة'), findsWidgets);
      expect(t.widget<FilledButton>(find.byKey(const Key('ai-send'))).onPressed, isNotNull, reason: 'the page is usable again');
      expect(find.byKey(const Key('ai-cancel')), findsNothing);
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets('21 page: a complete answer says «اكتملت الإجابة محليًا», the result stage is done and the stored row is «assistant»', (t) async {
      final ai = PipeAi(finalText: structuredFinal);
      await open(t, ai);
      await ask(t, 'analysis', qc);
      await tick(t, 60);
      await t.pumpAndSettle();
      await openStages(t);
      expect(find.textContaining('اكتملت الإجابة محليًا'), findsWidgets);
      expect(stageText(t, StageId.verify), isNot(contains('جزئيًا')));
      expect(stageText(t, StageId.result), contains('مقطعًا في قائمة المراجع'));
      final rows = (await t.runAsync(() => lib.db.query('ai_messages', orderBy: 'id')))!;
      expect(rows.last['role'], 'assistant');
      await t.runAsync(() => lib.db.delete('ai_sessions'));
      await close(t);
    });

    testWidgets('21b page: synthesis disabled → never «اكتملت الإجابة محليًا»; partial status, partial result stage, «assistant_partial» row, the evidence still listed', (t) async {
      final ai = PipeAi(finalText: structuredFinal);
      await open(t, ai, settings: const PipelineSettings(supplementary: true, synthesis: false));
      await ask(t, 'analysis', qc);
      await tick(t, 60);
      await t.pumpAndSettle();
      await openStages(t);
      expect(find.textContaining('اكتملت الإجابة محليًا'), findsNothing);
      expect(find.textContaining(AnswerState.partial.pageStatus), findsWidgets);
      expect(stageText(t, StageId.verify), contains('جزئيًا'));
      expect(stageText(t, StageId.result), contains('جزئية'));
      expect(ai.mapCalls + ai.reduceCalls, 0);
      final rows = (await t.runAsync(() => lib.db.query('ai_messages', orderBy: 'id')))!;
      expect(rows.last['role'], 'assistant_partial');
      expect(rows.last['content'].toString(), startsWith(AnswerState.partial.chatPrefix!));
      expect(find.textContaining('التركيب التحليلي غير مفعّل'), findsWidgets, reason: 'the reply with its coverage note stays visible');
      await t.runAsync(() => lib.db.delete('ai_sessions'));
      await close(t);
    });

    testWidgets('21c page (IA-28): analysis output without the structured format / without a reference → «غير موثقة» (replaces the IA-27 «غير معتمدة» for this path; quick chat keeps it, see 21d/D4): failed verify stage, partial result, «assistant_partial» row; sources stay', (t) async {
      final ai = PipeAi(finalText: 'تحليل بلا مرجع');
      await open(t, ai);
      await ask(t, 'analysis', qc);
      await tick(t, 60);
      await t.pumpAndSettle();
      await openStages(t);
      expect(find.textContaining('اكتملت الإجابة محليًا'), findsNothing);
      expect(find.textContaining(AnswerState.undocumented.pageStatus), findsWidgets);
      expect(stageText(t, StageId.verify), contains('أخفقت'));
      expect(stageText(t, StageId.result), contains('غير موثقة'));
      final rows = (await t.runAsync(() => lib.db.query('ai_messages', orderBy: 'id')))!;
      expect(rows.last['role'], 'assistant_partial');
      expect(rows.last['content'].toString(), startsWith(AnswerState.undocumented.chatPrefix!));
      expect(find.byKey(const Key('seg-undocumented')), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.runAsync(() => lib.db.delete('ai_sessions'));
      await close(t);
    });

    testWidgets('21d page: quick chat with a valid reference is complete and keeps the old message', (t) async {
      final ai = PipeAi(map: (m, c) => fail('no synthesis in quick chat'))..output = 'جواب [1]';
      await open(t, ai);
      await ask(t, 'chat', qc);
      await tick(t, 40);
      await t.pumpAndSettle();
      expect(find.textContaining('اكتملت الإجابة محليًا'), findsWidgets);
      final rows = (await t.runAsync(() => lib.db.query('ai_messages', orderBy: 'id')))!;
      expect(rows.last['role'], 'assistant');
      await t.runAsync(() => lib.db.delete('ai_sessions'));
      await close(t);
    });

    for (final forced in [StageState.partial, StageState.failed]) {
      final expected = forced == StageState.failed ? AnswerState.unverified : AnswerState.partial;
      testWidgets('D4 [$forced] page: a «complete» answer next to a $forced verify stage shows the reconciled state everywhere (message, result stage, stored role and marker)', (t) async {
        final ai = PipeAi(map: (m, c) => fail('no synthesis in quick chat'))..output = 'جواب [1]';
        final p = ForcedVerifyProgress(forced);
        await open(t, ai, progress: p);
        await ask(t, 'chat', qc);
        await tick(t, 40);
        await t.pumpAndSettle();
        await openStages(t);
        expect(p.stateOf(StageId.verify), forced);
        expect(find.textContaining('اكتملت الإجابة محليًا'), findsNothing);
        expect(find.textContaining(expected.pageStatus), findsWidgets);
        expect(stageText(t, StageId.result), contains(expected == AnswerState.unverified ? 'غير معتمدة' : 'جزئية'));
        expect(p.stateOf(StageId.result), StageState.partial);
        final rows = (await t.runAsync(() => lib.db.query('ai_messages', orderBy: 'id')))!;
        expect(rows.last['role'], 'assistant_partial');
        expect(rows.last['content'].toString(), startsWith(expected.chatPrefix!));
        expect(t.takeException(), isNull);
        await t.runAsync(() => lib.db.delete('ai_sessions'));
        await close(t);
      });
    }

    testWidgets('20b cancel from the page during the supplementary search: safe stop, finished stages keep their state, later stages stay «لم تبدأ», the question stays, and sending it again resumes without re-reading', (t) async {
      final ai = PipeAi(gapGate: Completer<void>(), finalText: structuredFinal);
      await open(t, ai);
      await ask(t, 'analysis', qc);
      // SQLite checkpoints and model calls can take longer on CI. Wait for
      // the actual blocked supplementary call before cancelling it.
      for (var tries = 0; tries < 5 && ai.gapCalls == 0; tries++) {
        await tick(t, 30);
      }
      expect(find.byKey(const Key('ai-cancel')), findsOneWidget);
      expect(ai.gapCalls, 1, reason: 'the run is inside the supplementary search');
      expect(ai.researchCalls, greaterThan(0));
      final reads = ai.researchCalls;
      await t.tap(find.byKey(const Key('ai-cancel')));
      await tick(t, 30);
      await t.pumpAndSettle();
      await openStages(t);
      expect(stageText(t, StageId.read), contains('اكتملت'));
      expect(stageText(t, StageId.gaps), contains('اكتملت'));
      expect(stageText(t, StageId.supplementary), contains('أُوقفت'));
      for (final id in [StageId.synthesis, StageId.answer, StageId.verify, StageId.result]) {
        expect(stageText(t, id), contains('لم تبدأ'), reason: id.name);
      }
      expect(find.textContaining('أُوقفت العملية'), findsWidgets);
      expect(find.textContaining('أعد إرسال السؤال نفسه'), findsWidgets);
      expect(t.widget<TextField>(find.byKey(const Key('ai-question'))).controller!.text, qc);
      expect(t.widget<FilledButton>(find.byKey(const Key('ai-send'))).onPressed, isNotNull);
      expect(ai.finals, 0);
      // Same question again: resumes from the saved reading (the gate is open now).
      await t.tap(find.byKey(const Key('ai-send')));
      await tick(t, 80);
      await t.pumpAndSettle();
      await openStages(t);
      expect(find.textContaining('استئناف من نقطة حفظ سابقة'), findsWidgets);
      // The page reads the first pool in ONE batch (default config). That batch is restored from its
      // checkpoint; the only new reading call is the supplementary candidates, which did not exist before.
      expect(ai.researchCalls, reads + 1, reason: 'the first batch was not re-read; only the new supplementary candidates were');
      expect(stageText(t, StageId.read), contains('دون إعادة قراءتها'));
      expect(stageText(t, StageId.result), contains('مقطعًا'));
      expect(ai.finals, 1);
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets('20c a failing reader model does not freeze the page and does not lose the evidence list', (t) async {
      final ai = PipeAi(failRead: true);
      await open(t, ai);
      await ask(t, 'analysis', qc);
      await tick(t, 60);
      await t.pumpAndSettle();
      await openStages(t);
      expect(stageText(t, StageId.read), contains('جزئيًا'));
      expect(stageText(t, StageId.answer), contains('اكتملت'));
      expect(t.widget<FilledButton>(find.byKey(const Key('ai-send'))).onPressed, isNotNull);
      expect(t.takeException(), isNull);
      await close(t);
    });
  });

  group('boundaries', () {
    test('the new IA-27 modules have no Ollama, network, process or deletion; the embedding id and index are not touched', () {
      for (final f in ['lib/ai_pipeline_progress.dart', 'lib/ai_pipeline_setup.dart']) {
        final r = File(f).readAsStringSync();
        for (final bad in ["import 'ollama_", 'HttpClient', 'Process.', 'dart:io', 'sendOllama', 'DELETE', 'DROP ', 'clearIndex', 'rebuild']) {
          expect(r.contains(bad), isFalse, reason: '$f: $bad');
        }
      }
      final setup = File('lib/ai_pipeline_setup.dart').readAsStringSync();
      final code = [for (final l in setup.split('\n')) if (!l.trimLeft().startsWith('//')) l].join('\n');
      expect(RegExp('semanticModelId').allMatches(code).length, 2, reason: 'import + the default active index only; never assigned or compared');
      expect(code.contains(RegExp(r'semanticModelId\s*(=[^=]|==|!=)')), isFalse);
      final page = File('lib/local_ai_page.dart').readAsStringSync();
      expect(page.contains('sendOllamaTextGeneration'), isFalse);
      final service = File('lib/local_ai_service.dart').readAsStringSync();
      expect(service.contains('sendOllamaTextGeneration'), isFalse);
      expect(semanticModelId, 'qwen3-embedding-0.6b-q8_0-1024-chunk650-v1');
    });
  });
}
