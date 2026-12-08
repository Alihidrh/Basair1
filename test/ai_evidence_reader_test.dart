import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/ai_engine_adapter.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_pool_rerank.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'ai_memory_recovery_test.dart' show FakeProcess;
import 'local_ai_test.dart' show FakeAi;

/// EVERYTHING model-like in this file is SIMULATED (scripted adapters, a fake llama
/// HTTP server). These tests prove plumbing, budgets, persistence and the
/// no-deletion rules. They are NOT evidence of the quality of a real Jais or of a
/// real reranker model.

class RealHttp extends HttpOverrides {}

final _item = RegExp(r'^\[(\d+)\] المادة: ([^\n]*)\nالفقرة: ([^\n]*)\nالنص: (.*)$', multiLine: true);

List<({int n, String seq, String text})> passagesIn(List<Map<String, String>> m) => [
      for (final x in _item.allMatches(m.last['content']!)) (n: int.parse(x[1]!), seq: x[3]!, text: x[4]!),
    ];

String _defaultRule(String t) => t.contains('ضوضاء')
    ? 'irrelevant'
    : t.contains('تعارض')
        ? 'conflicting'
        : 'direct';

String verdictsFor(List<Map<String, String>> m, {String Function(String)? rule}) => jsonEncode({
      'items': [
        for (final p in passagesIn(m)) {'n': p.n, 'class': (rule ?? _defaultRule)(p.text), 'note': 'ملاحظة'},
      ],
    });

class _Adapter implements EngineAdapter {
  _Adapter(this.script, {Set<EngineCapability>? caps})
      : capabilities = caps ?? {EngineCapability.generate, EngineCapability.research};
  final FutureOr<String> Function(List<Map<String, String>> messages, int call) script;
  int calls = 0;
  final prompts = <List<Map<String, String>>>[];
  final kinds = <GenerationKind>[];
  final maxTokens = <int?>[];
  @override
  String get engineId => engineLlamaCpp;
  @override
  final Set<EngineCapability> capabilities;
  @override
  bool get selectsModel => false;
  @override
  Future<GenerationOutput> generate(GenerationRequest r) async {
    calls++;
    prompts.add(r.messages);
    kinds.add(r.kind);
    maxTokens.add(r.maxTokens);
    return GenerationOutput(await script(r.messages, calls), streamed: false);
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

class _Tokens implements AiTokenBudgetBackend {
  _Tokens({this.context = 4096, this.promptFactor = 1, this.hugeWithItems = false});
  final int context;
  final double promptFactor;
  /// Any prompt that carries passages measures far above every context.
  final bool hugeWithItems;
  static const double perChar = 0.5;
  int textCalls = 0, promptCalls = 0, maxPrompt = 0;
  @override
  Future<int> contextTokens() async => context;
  @override
  Future<int> countText(String t) async {
    textCalls++;
    return (t.length * perChar).ceil();
  }

  @override
  Future<int> countPromptTokens(List<Map<String, String>> m) async {
    promptCalls++;
    if (hugeWithItems && m.any((x) => x['content']!.contains('\nالنص: '))) {
      if (1 << 20 > maxPrompt) maxPrompt = 1 << 20;
      return 1 << 20;
    }
    final n = (m.fold<int>(0, (a, x) => a + x['content']!.length) * perChar * promptFactor).ceil() + 20;
    if (n > maxPrompt) maxPrompt = n;
    return n;
  }
}

ModelEntry readerModel() => ModelEntry(
      id: 'reader',
      name: 'reader',
      origin: ModelOrigin.localFile,
      catalogId: 'c-reader',
      engine: engineLlamaCpp,
      kind: ModelKind.llm,
      tasks: {ModelTask.chat, ModelTask.classify, ModelTask.read, ModelTask.analyze, ModelTask.review},
    );

OperationPlan localOp() => resolveOperation(ModelRegistry().add(readerModel()), OperationSettings());

OperationPlan externalOp() {
  var reg = ModelRegistry().add(ModelEntry(
    id: 'x',
    name: 'x',
    origin: ModelOrigin.externalProvider,
    providerRef: 'p',
    engine: engineExternal,
    kind: ModelKind.llm,
    tasks: {ModelTask.read},
    enabled: true,
  ));
  reg = reg.setDefault('x', ModelTask.read);
  return resolveOperation(reg, OperationSettings());
}

CandidatePool poolOf(List<String> bodies, {int startId = 1, String doc = 'arabic:d1'}) {
  final pool = CandidatePool();
  for (var i = 0; i < bodies.length; i++) {
    pool.add(
      segmentId: startId + i,
      documentId: doc,
      sequence: '${100 + i}',
      title: 'مادة $doc',
      date: '1448',
      body: bodies[i],
      lexicalScore: 0,
      finding: CandidateFinding(method: 'lexical-body', query: 'q', rank: i),
    );
  }
  return pool;
}

List<String> bodies(int n, {Set<int> noise = const {}, Set<int> clash = const {}, int words = 40}) => [
      for (var i = 0; i < n; i++)
        'فقرة رقم $i ${'كلمة ' * words}${noise.contains(i) ? 'ضوضاء' : ''}${clash.contains(i) ? 'تعارض' : ''}',
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parseReaderOutput (strict, per-passage)', () {
    test('valid rows give verdicts; unknown class / number / duplicates leave that passage unclassified', () {
      final r = parseReaderOutput(
        'تفضل: ${jsonEncode({
              'items': [
                {'n': 1, 'class': 'direct', 'note': 'مباشر'},
                {'n': 2, 'class': 'مجهول'},
                {'n': 99, 'class': 'direct'},
                {'n': 3, 'class': 'irrelevant'},
                {'n': 3, 'class': 'direct'},
                'x',
                {'n': 1.5, 'class': 'direct'},
              ],
            })} انتهى',
        4,
      );
      expect(r.ok, isTrue);
      expect(r.verdicts[0]!.cls, EvidenceClass.direct);
      expect(r.verdicts[1], isNull);
      expect(r.verdicts[2]!.cls, EvidenceClass.irrelevant, reason: 'first valid row wins, later duplicate ignored');
      expect(r.verdicts[3], isNull);
      expect(r.detail, contains('تجوهل'));
    });
    test('no JSON / wrong shape / zero valid rows are failures, never "irrelevant"', () {
      expect(parseReaderOutput('لا شيء', 2).ok, isFalse);
      expect(parseReaderOutput('{"items": 3}', 2).ok, isFalse);
      expect(parseReaderOutput('{"items": []}', 2).ok, isFalse);
      expect(parseReaderOutput('{"items":[{"n":1,"class":"unclassified"}]}', 2).ok, isFalse, reason: 'internal classes are not model verdicts');
      expect(parseReaderOutput('{"items":[{"n":1,"class":"not_read"}]}', 2).ok, isFalse);
      expect(parseReaderOutput('{ broken', 2).ok, isFalse);
    });
    test('a long note is cut to the limit', () {
      final r = parseReaderOutput(jsonEncode({'items': [{'n': 1, 'class': 'example', 'note': 'ن' * 900}]}), 1);
      expect(r.verdicts.single!.note.runes.length, maxReaderNoteRunes);
    });
  });

  group('ledger and classes', () {
    test('irrelevant only when every part was read and judged so; unclassified/notRead stay usable', () {
      final c = poolOf(['x' * 100]).candidates.single;
      final e = EvidenceEntry(c);
      expect(e.cls, EvidenceClass.notRead);
      e.put(const EvidenceMark(0, 50, EvidenceClass.irrelevant));
      expect(e.covered, isFalse);
      expect(e.cls, EvidenceClass.notRead, reason: 'half read: not irrelevant yet');
      e.put(const EvidenceMark(50, 100, EvidenceClass.irrelevant));
      expect(e.cls, EvidenceClass.irrelevant);
      e.put(const EvidenceMark(50, 100, EvidenceClass.example));
      expect(e.cls, EvidenceClass.example, reason: 'one useful part makes the paragraph useful');
      final l = EvidenceLedger(poolOf(bodies(4)).candidates);
      l.entries[0].put(const EvidenceMark(0, 10 << 8, EvidenceClass.irrelevant));
      l.entries[1].put(const EvidenceMark(0, 10 << 8, EvidenceClass.direct));
      l.entries[2].put(const EvidenceMark(0, 10 << 8, EvidenceClass.unclassified));
      expect(l.length, 4);
      expect(l.irrelevant.length, 1);
      expect(l.answerOrder().length, 3, reason: 'irrelevant is out of the answer list only');
      expect(l.answerOrder().first.cls, EvidenceClass.direct);
      expect(l.entries.length, 4, reason: 'ledger keeps all');
    });
  });

  group('resolveReader (IA-22 assignment, IA-03 adapter)', () {
    final a = _Adapter((m, c) => '');
    test('no plan / no assignment / external / no adapter / no research capability', () {
      expect(resolveReader(null, {engineLlamaCpp: a}).skip, ReaderSkipReason.noOperationPlan);
      final none = resolveOperation(ModelRegistry(), OperationSettings());
      expect(resolveReader(none, {engineLlamaCpp: a}).skip, ReaderSkipReason.noAssignment);
      expect(resolveReader(externalOp(), {engineLlamaCpp: a, engineExternal: a}).skip, ReaderSkipReason.externalNotSent);
      expect(resolveReader(localOp(), {}).skip, ReaderSkipReason.noAdapter);
      final noRead = _Adapter((m, c) => '', caps: {EngineCapability.generate});
      expect(resolveReader(localOp(), {engineLlamaCpp: noRead}).skip, ReaderSkipReason.unsupported);
      expect(resolveReader(localOp(), {engineLlamaCpp: a}).ok, isTrue);
    });
  });

  group('readEvidence over a real database', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('reader_');
      db = await LibraryDatabase.open(supportDirectory: root);
      await db.db.delete('segments');
      await db.saveDocument(code: 'r1', title: 'مادة', subtitle: '', date: '', audio: '', video: '', categoryIds: {});
      await db.saveSegment('arabic:r1', sequence: '001', body: 'فقرة أصلية للمكتبة');
      store = LocalAiStore(db);
      await store.initialize();
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });

    Map<String, EngineAdapter> adapters(EngineAdapter a) => {engineLlamaCpp: a};
    const small = EvidenceReaderConfig(maxItemsPerBatch: 4, fallbackContext: 1500);

    test('whole pool is read in several budgeted batches; ids, sequence and full body intact; irrelevant kept', () async {
      final src = bodies(10, noise: {2, 7}, clash: {4});
      final pool = poolOf(src);
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(store: store, pool: pool, question: 'سؤال', operation: localOp(), adapters: adapters(a), config: small);
      expect(r.report.state, 'complete');
      expect(r.report.batchesPlanned, greaterThan(2));
      expect(r.report.budget!.mode, 'estimate');
      expect(r.report.notes.join(' '), contains('تقدير بالأحرف'));
      final sent = [for (final p in a.prompts) ...passagesIn(p)];
      expect(sent.length, 10, reason: 'each candidate read exactly once');
      expect(a.prompts.every((p) => passagesIn(p).first.n == 1 && passagesIn(p).length <= 4), isTrue, reason: 'app-assigned numbers restart per batch');
      expect(a.kinds.toSet(), {GenerationKind.research});
      expect(r.ledger.length, 10);
      for (var i = 0; i < 10; i++) {
        final c = pool.bySegment(i + 1)!;
        expect(c.body, src[i]);
        final e = r.ledger.bySegment(i + 1)!;
        expect(e.covered, isTrue);
        expect(e.candidate.toSource().sequence, '${100 + i}');
      }
      expect(r.ledger.irrelevant.map((e) => e.candidate.segmentId).toSet(), {3, 8});
      expect(r.ledger.bySegment(5)!.cls, EvidenceClass.conflicting);
      expect(r.ledger.answerOrder().length, 8);
      expect(r.ledger.counts()[EvidenceClass.irrelevant], 2);
      final run = await EvidenceCheckpoints(store.db).run(r.runId);
      expect(run!['state'], 'complete');
      expect((await EvidenceCheckpoints(store.db).marks(r.runId)).length, 10);
    });

    test('model gives partial / bad verdicts: those passages stay unclassified and are never called irrelevant', () async {
      final pool = poolOf(bodies(3));
      final a = _Adapter((m, c) => jsonEncode({
            'items': [
              {'n': 1, 'class': 'direct'},
              {'n': 2, 'class': 'مجهول'},
              {'n': 77, 'class': 'irrelevant'},
            ],
          }));
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), config: const EvidenceReaderConfig(fallbackContext: 4096));
      final cls = [for (final e in r.ledger.entries) e.cls];
      expect(cls.where((c) => c == EvidenceClass.direct).length, 1);
      expect(cls.where((c) => c == EvidenceClass.unclassified).length, 2);
      expect(r.ledger.irrelevant, isEmpty);
      expect(r.ledger.length, 3);
    });

    test('model failure and non-JSON output: passages kept as unclassified; repeated failures stop calling', () async {
      final pool = poolOf(bodies(10));
      var n = 0;
      final a = _Adapter((m, c) {
        n++;
        if (n == 1) return 'ليس JSON أبدًا';
        throw StateError('انهار النموذج');
      });
      final r = await readEvidence(
          store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), config: const EvidenceReaderConfig(maxItemsPerBatch: 2, fallbackContext: 4096));
      expect(a.calls, 3, reason: 'stops after maxConsecutiveFailures');
      expect(r.report.state, 'stopped_after_failures');
      expect(r.report.skip, ReaderSkipReason.repeatedFailures);
      expect(r.ledger.length, 10);
      expect(r.ledger.entries.every((e) => e.cls == EvidenceClass.unclassified), isTrue);
      expect(r.ledger.irrelevant, isEmpty);
      expect(r.ledger.entries.first.note, contains('استخراج غير مهيكل'));
      expect(r.ledger.entries.skip(2).first.note, contains('فشل النموذج'));
    });

    test('insufficient evidence: empty pool and a single noise paragraph', () async {
      final a = _Adapter((m, c) => verdictsFor(m));
      final empty = await readEvidence(store: store, pool: CandidatePool(), question: 'س', operation: localOp(), adapters: adapters(a));
      expect(empty.ledger.length, 0);
      expect(empty.report.state, 'complete');
      expect(a.calls, 0);
      final one = await readEvidence(store: store, pool: poolOf(['ضوضاء كاملة']), question: 'س', operation: localOp(), adapters: adapters(a));
      expect(one.ledger.irrelevant.length, 1);
      expect(one.ledger.answerOrder(), isEmpty);
      final sel = selectForAnswer(one.ledger, 1000, (s) => s.length);
      expect(sel.included, isEmpty);
      expect(sel.irrelevant.length, 1, reason: 'still inspectable');
    });

    test('duplicates are merged by the pool; the reader reads the paragraph once and keeps the twin id', () async {
      final pool = poolOf(['نص مكرر تمامًا هنا']);
      pool.add(
        segmentId: 50,
        documentId: 'arabic:d1',
        sequence: '100',
        title: 'مادة arabic:d1',
        date: '1448',
        body: 'نص مكرر تمامًا هنا',
        lexicalScore: 0,
        finding: const CandidateFinding(method: 'semantic', query: 'q', rank: 0),
      );
      expect(pool.length, 1);
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a));
      expect([for (final p in a.prompts) ...passagesIn(p)].length, 1);
      expect(r.ledger.entries.single.candidate.duplicateSegmentIds, contains(50));
      expect(r.ledger.bySegment(50), isNull, reason: 'twin is represented by its candidate, not lost');
      expect(pool.bySegment(50), same(r.ledger.entries.single.candidate));
    });

    test('a paragraph larger than any batch is read in consecutive parts that rebuild it exactly', () async {
      final big = '${'جملة طويلة جدًا تتكرر ' * 400}إبرة';
      final pool = poolOf([big, 'فقرة قصيرة']);
      final tokens = _Tokens(context: 2048);
      final a = _Adapter((m, c) => verdictsFor(m, rule: (t) => t.contains('إبرة') ? 'direct' : 'irrelevant'));
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), tokens: tokens);
      final e = r.ledger.bySegment(1)!;
      expect(e.marks.length, greaterThan(2));
      expect(e.covered, isTrue);
      expect(e.marks.first.start, 0);
      expect(e.marks.last.end, big.length);
      for (var i = 1; i < e.marks.length; i++) {
        expect(e.marks[i].start, e.marks[i - 1].end, reason: 'no gap, no overlap');
      }
      final parts = [for (final p in a.prompts) ...passagesIn(p)].where((p) => p.seq.startsWith('100')).map((p) => p.text).join();
      expect(parts, big, reason: 'the model saw every character of the paragraph');
      expect(e.cls, EvidenceClass.direct, reason: 'one useful part is enough');
      expect(r.report.budget!.mode, 'tokenizer');
      final allNoise = poolOf(['ضوضاء ${'ك ' * 3000}'], startId: 900, doc: 'arabic:big');
      final a2 = _Adapter((m, c) => verdictsFor(m));
      final r2 = await readEvidence(store: store, pool: allNoise, question: 'س', operation: localOp(), adapters: adapters(a2), tokens: _Tokens(context: 2048));
      expect(r2.ledger.entries.single.covered, isTrue);
    });

    test('tokenizer mode: budget from the real context, every exact prompt fits, calls are counted', () async {
      final pool = poolOf(bodies(30));
      final tokens = _Tokens(context: 4096);
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), tokens: tokens);
      expect(r.report.budget!.mode, 'tokenizer');
      expect(r.report.budget!.context, 4096);
      expect(r.report.budget!.batchBudget, lessThan(4096));
      expect(r.report.tokenChecks, greaterThan(r.report.modelCalls));
      expect(tokens.textCalls, greaterThan(0));
      expect(tokens.maxPrompt + 64, lessThanOrEqualTo(4096));
      expect(r.ledger.entries.every((e) => e.covered), isTrue);
      expect(a.maxTokens.every((t) => t != null && t >= 64 && t <= 1024), isTrue);
    });

    test('exact prompt larger than the context: group is split and still fully read', () async {
      final pool = poolOf(bodies(12));
      final tokens = _Tokens(context: 4096, promptFactor: 3);
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), tokens: tokens);
      expect(r.report.splitRounds, greaterThan(0));
      expect([for (final p in a.prompts) ...passagesIn(p)].length, 12);
      expect(r.ledger.entries.every((e) => e.cls == EvidenceClass.direct), isTrue);
    });

    test('instructions alone larger than the context: skipped as too small, nothing sent, all kept unclassified', () async {
      final pool = poolOf(bodies(3));
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(
          store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), tokens: _Tokens(context: 4096, promptFactor: 100000));
      expect(a.calls, 0);
      expect(r.report.state, 'skipped');
      expect(r.report.skip, ReaderSkipReason.tooSmallContext);
      expect(r.ledger.entries.every((e) => e.cls == EvidenceClass.unclassified), isTrue);
    });

    test('a prompt that can never fit is NOT sent and the passages are kept unclassified', () async {
      final pool = poolOf(bodies(4));
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(
          store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), tokens: _Tokens(context: 4096, hugeWithItems: true));
      expect(a.calls, 0);
      expect(r.report.failedGroups, greaterThan(0));
      expect(r.ledger.length, 4);
      expect(r.ledger.entries.every((e) => e.cls == EvidenceClass.unclassified), isTrue);
    });

    test('context too small for the reader instructions: skipped, nothing deleted, no model call', () async {
      final pool = poolOf(bodies(3));
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), tokens: _Tokens(context: 300));
      expect(r.report.skip, ReaderSkipReason.tooSmallContext);
      expect(a.calls, 0);
      expect(r.ledger.length, 3);
      expect(r.ledger.entries.every((e) => e.cls == EvidenceClass.unclassified), isTrue);
    });

    test('external provider assigned to read: library text is never sent, no checkpoint row is written', () async {
      final before = (await EvidenceCheckpoints(store.db).runs()).length;
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(store: store, pool: poolOf(bodies(3)), question: 'س', operation: externalOp(), adapters: {engineLlamaCpp: a, engineExternal: a});
      expect(a.calls, 0);
      expect(r.report.skip, ReaderSkipReason.externalNotSent);
      expect(r.ledger.length, 3);
      expect((await EvidenceCheckpoints(store.db).runs()).length, before);
    });

    test('classify:false and missing operation plan: no model call, pool intact', () async {
      final a = _Adapter((m, c) => verdictsFor(m));
      final x = await readEvidence(store: store, pool: poolOf(bodies(3)), question: 'س', operation: localOp(), adapters: adapters(a), classify: false);
      expect(x.report.skip, ReaderSkipReason.notRequested);
      final y = await readEvidence(store: store, pool: poolOf(bodies(3)), question: 'س');
      expect(y.report.skip, ReaderSkipReason.noOperationPlan);
      expect(a.calls, 0);
      expect(x.ledger.length + y.ledger.length, 6);
    });

    test('batch limit leaves the rest "not read" (kept) and a resume finishes without re-reading', () async {
      final pool = poolOf(bodies(12));
      final a = _Adapter((m, c) => verdictsFor(m));
      final first = await readEvidence(
          store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), config: small.copyWith(maxBatches: 1));
      expect(first.report.stoppedByLimit, isTrue);
      expect(first.report.state, 'partial');
      final unread = first.ledger.entries.where((e) => e.cls == EvidenceClass.notRead).length;
      expect(unread, greaterThan(0));
      expect(first.ledger.length, 12);
      final sentFirst = [for (final p in a.prompts) ...passagesIn(p)].length;
      final b = _Adapter((m, c) => verdictsFor(m));
      final second = await readEvidence(
          store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(b), config: small, resumeRunId: first.runId);
      expect(second.report.state, 'complete');
      expect(second.report.resumedMarks, sentFirst);
      expect([for (final p in b.prompts) ...passagesIn(p)].length, 12 - sentFirst);
      expect(second.runId, first.runId);
    });

    test('cancellation saves progress; resume completes; a library edit makes the checkpoint stale (kept, not resumed)', () async {
      final pool = poolOf(bodies(12));
      var cancel = false;
      final a = _Adapter((m, c) {
        if (c == 2) cancel = true;
        return verdictsFor(m);
      });
      final first = await readEvidence(
          store: store, pool: pool, question: 'سؤال الإلغاء', operation: localOp(), adapters: adapters(a), config: small, cancelled: () => cancel);
      expect(first.report.cancelled, isTrue);
      expect(first.report.state, 'cancelled');
      expect(a.calls, 2);
      final cps = EvidenceCheckpoints(store.db);
      expect((await cps.run(first.runId))!['state'], 'cancelled');
      final saved = (await cps.marks(first.runId)).length;
      expect(saved, greaterThan(0));
      expect(first.ledger.length, 12);

      final b = _Adapter((m, c) => verdictsFor(m));
      final resumed = await readEvidence(
          store: store, pool: pool, question: 'سؤال الإلغاء', operation: localOp(), adapters: adapters(b), config: small, resumeRunId: first.runId);
      expect(resumed.report.state, 'complete');
      expect(resumed.report.resumedMarks, saved);
      expect(resumed.ledger.entries.every((e) => e.covered), isTrue);

      // A different question or scope must not reuse the checkpoint.
      await expectLater(
          readEvidence(store: store, pool: pool, question: 'سؤال آخر', operation: localOp(), adapters: adapters(b), resumeRunId: first.runId), throwsStateError);
      await expectLater(
          readEvidence(store: store, pool: pool, question: 'سؤال الإلغاء', documentIds: ['arabic:r1'], operation: localOp(), adapters: adapters(b), resumeRunId: first.runId),
          throwsStateError);
      await expectLater(readEvidence(store: store, pool: pool, question: 'س', resumeRunId: 'rd-غير-موجود'), throwsStateError);

      await db.saveSegment('arabic:r1', sequence: '002', body: 'فقرة جديدة تغيّر المراجعة');
      await expectLater(
          readEvidence(store: store, pool: pool, question: 'سؤال الإلغاء', operation: localOp(), adapters: adapters(b), config: small, resumeRunId: first.runId),
          throwsStateError);
      expect((await cps.run(first.runId))!['state'], 'stale');
      expect((await cps.marks(first.runId)).length, greaterThanOrEqualTo(saved), reason: 'stale checkpoint is kept, not deleted');
    });

    test('cancellation inside the first model call returns a cancelled reading with every candidate still listed', () async {
      final pool = poolOf(bodies(6));
      final a = _Adapter((m, c) => throw AiCancelled());
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), config: small);
      expect(r.report.state, 'cancelled');
      expect(r.ledger.length, 6);
      expect(r.ledger.entries.every((e) => e.cls == EvidenceClass.notRead), isTrue);
    });

    test('library edited while the model is reading: the run is refused as stale, nothing is deleted', () async {
      final pool = poolOf(bodies(4));
      final a = _Adapter((m, c) async {
        await db.saveSegment('arabic:r1', sequence: '003', body: 'تعديل أثناء القراءة ${DateTime.now().microsecondsSinceEpoch}');
        return verdictsFor(m);
      });
      await expectLater(readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), config: small), throwsStateError);
      final runs = await EvidenceCheckpoints(store.db).runs();
      expect(runs.first['state'], 'stale');
      expect(pool.length, 4);
    });

    test('hint order drives reading order; every candidate appears exactly once', () async {
      final pool = poolOf(bodies(8));
      for (final c in pool.candidates) {
        if (c.segmentId == 6) c.hint = const RerankHint(score: 9, rank: 1, query: 'q');
        if (c.segmentId == 3) c.hint = const RerankHint(score: 5, rank: 2, query: 'q');
      }
      final a = _Adapter((m, c) => verdictsFor(m));
      final r = await readEvidence(store: store, pool: pool, question: 'س', operation: localOp(), adapters: adapters(a), config: const EvidenceReaderConfig(fallbackContext: 8192));
      expect(r.ledger.entries.take(2).map((e) => e.candidate.segmentId), [6, 3]);
      expect(r.ledger.entries.map((e) => e.candidate.segmentId).toSet().length, 8);
      final first = passagesIn(a.prompts.first);
      expect(first.first.seq, '105');
    });
  });

  group('selectForAnswer (the answer prompt share)', () {
    test('best class first, whole paragraphs, real budget; the rest stays in the ledger', () {
      final l = EvidenceLedger(poolOf(bodies(6, words: 10)).candidates);
      final classes = [EvidenceClass.example, EvidenceClass.direct, EvidenceClass.irrelevant, EvidenceClass.conflicting, EvidenceClass.supplementary, EvidenceClass.direct];
      for (var i = 0; i < 6; i++) {
        l.entries[i].put(EvidenceMark(0, l.entries[i].candidate.body.length, classes[i]));
      }
      final sel = selectForAnswer(l, 160, (s) => s.length ~/ 2, perItemOverhead: 10);
      expect(sel.included.map((x) => x.entry.cls).first, EvidenceClass.direct);
      expect(sel.included.every((x) => !x.partial && x.text == x.entry.candidate.body), isTrue);
      expect(sel.included.length + sel.left.length, 5, reason: 'every usable passage is either shown or kept aside');
      expect(sel.irrelevant.length, 1);
      expect(sel.left, isNotEmpty);
      expect(l.length, 6);
    });
    test('a single paragraph bigger than the whole budget is shown as a flagged first part, not dropped', () {
      final l = EvidenceLedger(poolOf(['ك ' * 500]).candidates);
      l.entries.single.put(const EvidenceMark(0, 1000, EvidenceClass.direct));
      final sel = selectForAnswer(l, 100, (s) => s.length, perItemOverhead: 10);
      expect(sel.included.single.partial, isTrue);
      expect(l.entries.single.candidate.body.startsWith(sel.included.single.text), isTrue);
      expect(sel.left, isEmpty);
    });
    test('a small later paragraph can use space a larger one could not', () {
      final p = poolOf(['قصيرة أولى', 'ك ' * 300, 'قصيرة ثانية']);
      final l = EvidenceLedger(p.candidates);
      for (final e in l.entries) {
        e.put(EvidenceMark(0, e.candidate.body.length, EvidenceClass.direct));
      }
      final sel = selectForAnswer(l, 150, (s) => s.length, perItemOverhead: 10);
      expect(sel.included.map((x) => x.entry.candidate.body), ['قصيرة أولى', 'قصيرة ثانية']);
      expect(sel.left.length, 1, reason: 'the big paragraph is kept aside, not deleted');
    });
    test('after a flagged first part the remaining space is still used', () {
      final p = poolOf(['ك ' * 300, 'قصيرة']);
      final l = EvidenceLedger(p.candidates);
      for (final e in l.entries) {
        e.put(EvidenceMark(0, e.candidate.body.length, EvidenceClass.direct));
      }
      final sel = selectForAnswer(l, 150, (s) => s.length, perItemOverhead: 10);
      expect(sel.included.first.partial, isTrue);
      expect(sel.included.length + sel.left.length, 2, reason: 'nothing vanishes');
    });
  });

  group('real LocalAiEngine code path over a fake llama HTTP server', () {
    late Directory dir;
    final procs = <_Llama>[];
    setUp(() async {
      dir = await Directory('.test-data').absolute.createTemp('reader_engine_');
      for (final f in [
        'models/chat-00001-of-00002.gguf',
        'engine/cpu/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
        'engine-modern/cpu/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
      ]) {
        final file = File('${dir.path}/$f');
        await file.parent.create(recursive: true);
        await file.writeAsString('placeholder');
      }
      await File('${dir.path}/models/reranker.gguf').writeAsString('GGUF');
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
            final p = _Llama(args)..secret = env['LLAMA_API_KEY'];
            procs.add(p);
            await p.begin();
            return p;
          },
        );

    test('/tokenize budget API: real context, templated prompt and raw text are measured by the engine', () => HttpOverrides.runWithHttpOverrides(() async {
          final e = engineFor();
          try {
            final ctx = await e.contextTokens();
            final chat = procs.last;
            expect(ctx, int.parse(chat.arguments[chat.arguments.indexOf('--ctx-size') + 1]));
            expect(await e.countText('abcdef'), 3);
            expect(await e.countPromptTokens([
              {'role': 'user', 'content': 'abcdefgh'}
            ]), 4);
            final bodies = chat.tokenize;
            expect(bodies.any((b) => b['add_special'] == false && b['parse_special'] == false && b['content'] == 'abcdef'), isTrue);
            expect(bodies.any((b) => b['add_special'] == true && b['parse_special'] == true), isTrue);
          } finally {
            await e.stop();
          }
        }, RealHttp()));

    test('REAL rerank path (LocalAiEngine.rerank → /v1/rerank): advisory hints only, nothing removed; then the reader uses the real token API', () => HttpOverrides.runWithHttpOverrides(() async {
          final e = engineFor();
          LocalAiStore? rstore;
          try {
            final src = [for (var i = 0; i < 6; i++) 'فقرة $i ${i == 4 ? 'مفتاح' : ''} ${'نص ' * 20}'];
            final pool = poolOf(src);
            final report = await applyRerankHints(pool, e, 'سؤال عن المفتاح');
            expect(report.unsupported, isFalse);
            expect(report.scored, 6);
            expect(report.ok, isTrue);
            final rr = procs.firstWhere((p) => p.reranks.isNotEmpty);
            expect(rr.arguments[rr.arguments.indexOf('--model') + 1], endsWith('reranker.gguf'));
            expect(rr.reranks.single['documents'], src, reason: 'reranker sees the paragraph bodies only');
            expect(rr.reranks.single['top_n'], 6);
            final order = pool.hintOrdered();
            expect(order.first.segmentId, 5, reason: 'the server scored the keyword paragraph highest');
            expect(order.length, 6);
            expect(order.map((c) => c.segmentId).toSet().length, 6, reason: 'permutation of the pool');

            final adapter = LlamaCppAdapter(e);
            expect(adapter.capabilities, contains(EngineCapability.research));
            rstore = LocalAiStore(await LibraryDatabase.open(supportDirectory: dir));
            await rstore.initialize();
            final r = await readEvidence(
                store: rstore,
                pool: pool,
                question: 'سؤال عن المفتاح',
                operation: localOp(),
                adapters: {engineLlamaCpp: adapter},
                tokens: e,
                config: const EvidenceReaderConfig(maxItemsPerBatch: 3));
            expect(r.report.state, 'complete');
            expect(r.report.budget!.mode, 'tokenizer');
            final chat = procs.where((p) => p.chats.isNotEmpty).toList();
            expect(chat, isNotEmpty);
            expect(chat.fold<int>(0, (a, p) => a + p.chats.length), r.report.modelCalls);
            expect(r.report.modelCalls, greaterThanOrEqualTo(2));
            expect(r.ledger.entries.every((x) => x.cls == EvidenceClass.direct), isTrue);
            expect(r.report.budget!.context, await e.contextTokens());
            expect(chat.first.tokenize.length, greaterThan(2), reason: 'exact /tokenize checks ran before sending');
          } finally {
            rstore?.closeSearch();
            await rstore?.library.close();
            await e.stop();
          }
        }, RealHttp()));
  });

  group('LocalAiService.answer: the reading path (replaces take(wanted))', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('reader_svc_');
      db = await LibraryDatabase.open(supportDirectory: root);
      await db.db.delete('segments');
      await db.saveDocument(code: 'sv1', title: 'التكافل', subtitle: '', date: '1448', audio: '', video: '', categoryIds: {});
      for (var i = 0; i < 12; i++) {
        await db.saveSegment('arabic:sv1', sequence: '${i + 1}'.padLeft(3, '0'), body: 'التكافل الاجتماعي فقرة رقم $i نص مساند ${i == 3 ? 'ضوضاء' : 'للمعنى'} ${'كلمة ' * 6}');
      }
      store = LocalAiStore(db);
      await store.initialize();
      await store.ensureLexicalIndex();
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });

    EvidenceReaderSetup setup({bool plan = false, OperationPlan? op, int items = 4}) => EvidenceReaderSetup(
        operation: op ?? localOp(), planQuestion: plan, config: EvidenceReaderConfig(maxItemsPerBatch: items));

    test('quick chat: a fast profile no longer loses evidence to evidenceCount(2); pool of 12 is read, budget decides what is shown', () async {
      final fake = FakeAi();
      const options = AiOptions();
      expect(options.evidenceCount, 2);
      final reply = await LocalAiService(store, fake, options: options).answer('التكافل الاجتماعي');
      expect(reply.reading, isNotNull);
      expect(reply.reading!.ledger.length, 12);
      expect(reply.sources.length, greaterThan(2));
      expect(reply.sources.length, lessThanOrEqualTo(12));
      expect(reply.coverage, contains('قراءة الأدلة: 12 مرشحًا'));
      expect(reply.text, isNot(contains('لم تجتز')));
      final prompt = fake.prompts.last.last['content']!;
      expect(RegExp(r'\[(\d+)\] المادة').allMatches(prompt).length, reply.sources.length);
      expect(reply.sources.map((s) => s.sequence).toSet().length, reply.sources.length);
      expect(reply.sources.every((s) => s.documentId == 'arabic:sv1' && s.body.contains('التكافل الاجتماعي')), isTrue);
      expect(reply.reading!.report.skip, ReaderSkipReason.notRequested);
      expect(reply.reading!.report.notes.join(' '), contains('ميزانية أدلة الإجابة'));
    });

    test('analysis mode: a local model classifies; noise is labelled and kept in the ledger, not shown; labels reach the prompt', () async {
      final ai = _ReadingAi();
      final reply = await LocalAiService(store, ai, readerSetup: () async => setup()).answer('التكافل الاجتماعي', mode: 'analysis');
      expect(ai.research, greaterThanOrEqualTo(3));
      final reading = reply.reading!;
      expect(reading.ledger.length, 12);
      expect(reading.ledger.irrelevant.length, 1);
      expect(reply.sources.any((s) => s.body.contains('ضوضاء')), isFalse);
      expect(reading.ledger.irrelevant.single.candidate.body, contains('ضوضاء'));
      expect(ai.prompts.last.last['content']!, contains('التصنيف: مباشر'));
      expect(reply.coverage, contains('صُنّف غير ذي صلة وبقي محفوظًا'));
      expect(reply.text, contains('تحليل موثق'));
    });

    test('external provider assigned to read: classification is not run, evidence still reaches the answer', () async {
      final ai = _ReadingAi();
      final reply = await LocalAiService(store, ai, readerSetup: () async => setup(op: externalOp())).answer('التكافل الاجتماعي', mode: 'analysis');
      expect(ai.research, 0);
      expect(reply.reading!.report.skip, ReaderSkipReason.externalNotSent);
      expect(reply.sources, isNotEmpty);
      expect(reply.coverage, contains('لم يصنّف نموذج الأدلة'));
    });

    test('cancel keeps progress; a later answer resumes the same run; a stale library is refused', () async {
      final ai = _ReadingAi();
      late LocalAiService service;
      service = LocalAiService(store, ai, readerSetup: () async => setup());
      ai.onResearch = () => service.cancel();
      await expectLater(service.answer('التكافل الاجتماعي', mode: 'analysis'), throwsA(isA<AiCancelled>()));
      final first = service.lastReading!;
      expect(first.report.state, 'cancelled');
      expect(first.ledger.length, 12);
      final done = first.ledger.entries.where((e) => e.covered).length;
      expect(done, greaterThan(0));
      expect(done, lessThan(12));
      ai.onResearch = null;
      final reply = await service.answer('التكافل الاجتماعي', mode: 'analysis', resumeReadingRun: first.runId);
      expect(reply.reading!.report.resumedMarks, done);
      expect(reply.reading!.report.state, 'complete');
      expect(reply.reading!.runId, first.runId);
      await db.saveSegment('arabic:sv1', sequence: '099', body: 'تعديل يغيّر المراجعة');
      await expectLater(service.answer('التكافل الاجتماعي', mode: 'analysis', resumeReadingRun: first.runId), throwsStateError);
    });

    test('library edited while the model reads: the answer is refused (stale), not built on old evidence', () async {
      final ai = _ReadingAi();
      ai.onResearch = () => db.db.rawUpdate("UPDATE segments SET body=body||' ' WHERE document_id='arabic:sv1' AND sequence='002'");
      await expectLater(LocalAiService(store, ai, readerSetup: () async => setup()).answer('التكافل الاجتماعي', mode: 'analysis'), throwsStateError);
    });

    test('semantic list keeps its announced cap and does not use the reader; free chat does not touch retrieval', () async {
      final fake = FakeAi();
      final reply = await LocalAiService(store, fake).answer('التكافل الاجتماعي', mode: 'semantic');
      expect(reply.reading, isNull);
      expect(fake.completions, 0);
    });
  });

  group('boundaries', () {
    test('reader has no Ollama, HTTP, process, file access or index identity; service no longer takes the result limit on the chat path', () {
      final r = File('lib/ai_evidence_reader.dart').readAsStringSync();
      for (final bad in ["import 'ollama_", 'ai_environment', 'HttpClient', 'Process.', 'dart:io', 'semanticModelId', 'sendOllama', 'ai_scope']) {
        expect(r.contains(bad), isFalse, reason: bad);
      }
      final s = File('lib/local_ai_service.dart').readAsStringSync();
      expect(RegExp(r'take\(wanted\)').allMatches(s).length, 1, reason: 'only the explicit semantic list keeps its own cap');
      expect(s.contains('readEvidence('), isTrue);
      expect(s.contains('sendOllamaTextGeneration'), isFalse);
      expect(s.contains('options.evidenceCount'), isFalse);
      final e = File('lib/local_ai_engine.dart').readAsStringSync();
      expect('${RegExp(r"semanticModelId\s*=").allMatches(e).length}', '0');
    });
  });
}

class _ReadingAi extends FakeAi implements AiResearchBackend, AiAnalysisBackend {
  int research = 0;
  void Function()? onResearch;
  @override
  Future<String> completeResearch(List<Map<String, String>> messages, {int maxTokens = 768, void Function(String text)? onText}) async {
    research++;
    onResearch?.call();
    return verdictsFor(messages);
  }

  @override
  Future<String> completeAnalysis(List<Map<String, String>> messages, {int maxTokens = 1024, void Function(String)? onText}) async {
    prompts.add(messages);
    return 'تحليل موثق [1]';
  }
}

class _Llama extends FakeProcess {
  _Llama(super.arguments);
  final reranks = <Map<String, dynamic>>[];
  final chats = <Map<String, dynamic>>[];
  final tokenize = <Map<String, dynamic>>[];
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
          tokenize.add(body);
          r.response.write(jsonEncode({'tokens': List.filled(((body['content'] as String).length / 2).ceil(), 1)}));
        case '/v1/rerank':
          reranks.add(body);
          final docs = (body['documents'] as List).cast<String>();
          r.response.write(jsonEncode({
            'results': [
              for (var i = 0; i < docs.length; i++) {'index': i, 'relevance_score': docs[i].contains('مفتاح') ? .95 : 0.1 + i / 100},
            ],
          }));
        case '/v1/chat/completions':
          chats.add(body);
          final msgs = [
            for (final m in body['messages'] as List) {'role': (m as Map)['role'] as String, 'content': m['content'] as String}
          ];
          r.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
          r.response.write('data: ${jsonEncode({
                'choices': [
                  {'delta': {'content': verdictsFor(msgs)}},
                ],
              })}\n\ndata: [DONE]\n\n');
        default:
          r.response.statusCode = 404;
      }
      await r.response.close();
    });
  }
}
