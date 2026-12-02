import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/ai_eval.dart';
import 'package:albaynat_true_rebuild/ai_pool_rerank.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart' show AiSource;

/// Scripted reranker: score = first matching key's value (simulated; proves plumbing only).
class _Rerank implements AiBackend, AiRerankBackend {
  _Rerank(this.scores, {this.failBatch, this.badCount = false});
  final Map<String, double> scores;
  final int? failBatch;
  final bool badCount;
  int calls = 0;
  final seen = <String>[];
  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) async {
    final call = calls++;
    seen.addAll(documents);
    if (call == failBatch) throw StateError('فشل المرتّب');
    final ranks = [
      for (var i = 0; i < documents.length; i++)
        AiRank(i, scores.entries.firstWhere((e) => documents[i].contains(e.key), orElse: () => const MapEntry('', 0)).value)
    ];
    return badCount ? ranks.take(documents.length - 1).toList() : ranks;
  }

  @override
  Future<List<double>> embed(String text) => throw UnimplementedError();
  @override
  Future<String> complete(List<Map<String, String>> messages, {int maxTokens = 700}) => throw UnimplementedError();
  @override
  void cancel() {}
  @override
  Future<void> stop() async {}
}

class _NoRerank implements AiBackend {
  @override
  Future<List<double>> embed(String text) => throw UnimplementedError();
  @override
  Future<String> complete(List<Map<String, String>> messages, {int maxTokens = 700}) => throw UnimplementedError();
  @override
  void cancel() {}
  @override
  Future<void> stop() async {}
}

CandidatePool _pool(int n, {String Function(int)? body}) {
  final pool = CandidatePool();
  for (var i = 0; i < n; i++) {
    pool.add(
      segmentId: i + 1,
      documentId: 'arabic:d${i % 4}',
      sequence: '${100 + i}',
      title: 'عنوان',
      date: '',
      body: body?.call(i) ?? 'فقرة رقم $i نص',
      lexicalScore: 0,
      finding: CandidateFinding(method: 'lexical-body', query: 'q', rank: i),
    );
  }
  return pool;
}

void main() {
  group('IA-21 reranker advisory hints', () {
    test('hints are attached to every candidate, ranks are 1-based, nobody is removed or changed', () async {
      final pool = _pool(10);
      final bodies = {for (final c in pool.candidates) c.segmentId: c.body};
      final backend = _Rerank({'رقم 7': 0.9, 'رقم 2': 0.5});
      final report = await applyRerankHints(pool, backend, 'سؤال', batchSize: 4);
      expect(pool.length, 10);
      expect(report.ok, isTrue);
      expect(report.scored, 10);
      expect(report.unscored, 0);
      expect(report.batches, 3);
      expect(pool.hinted, 10);
      for (final c in pool.candidates) {
        expect(c.body, bodies[c.segmentId]);
        expect(c.hint, isNotNull);
        expect(c.hint!.query, 'سؤال');
      }
      final top = pool.candidates.firstWhere((c) => c.hint!.rank == 1);
      expect(top.sequence, '107');
      expect(pool.candidates.map((c) => c.hint!.rank).toSet(), {for (var i = 1; i <= 10; i++) i});
      expect(report.toJson()['scored'], 10);
    });

    test('the low-scored evidence stays in the pool and in the reading plan (no gate)', () async {
      final pool = _pool(30);
      final victim = pool.candidates.last; // worst RRF position, worst reranker score
      final backend = _Rerank({'رقم 29': -5.0, 'رقم 1 ': 3.0});
      await applyRerankHints(pool, backend, 'سؤال', batchSize: 8);
      expect(victim.hint!.rank, 30);
      final order = pool.hintOrdered();
      expect(order.length, 30);
      expect(order.last.segmentId, victim.segmentId); // read last, never skipped
      final batches = pool.readingBatches(120, order: order);
      final read = batches.expand((b) => b).map((i) => i.candidate.segmentId).toSet();
      expect(read, pool.candidates.map((c) => c.segmentId).toSet());
      expect(batches.first.first.candidate.hint!.rank, 1);
    });

    test('a failing batch leaves only its candidates unscored; they stay and are read after the scored ones', () async {
      final pool = _pool(9);
      final backend = _Rerank({'رقم 8': 0.9}, failBatch: 1);
      final report = await applyRerankHints(pool, backend, 'سؤال', batchSize: 3);
      expect(pool.length, 9);
      expect(report.failedBatches, 1);
      expect(report.scored, 6);
      expect(report.unscored, 3);
      expect(report.ok, isFalse);
      expect(report.errors.single, contains('فشل المرتّب'));
      expect(pool.notes.any((n) => n.contains('فشلت 1 من 3')), isTrue);
      final order = pool.hintOrdered();
      expect(order.length, 9);
      expect(order.take(6).every((c) => c.hint != null), isTrue);
      expect(order.skip(6).every((c) => c.hint == null), isTrue);
      // unscored candidates keep their RRF order among themselves
      expect(order.skip(6).map((c) => c.segmentId).toList(), [for (final c in pool.ranked()) if (c.hint == null) c.segmentId]);
    });

    test('an invalid reply (wrong count) is not trusted: no hint, no crash, nothing removed', () async {
      final pool = _pool(5);
      final report = await applyRerankHints(pool, _Rerank({}, badCount: true), 'سؤال', batchSize: 5);
      expect(report.failedBatches, 1);
      expect(pool.hinted, 0);
      expect(pool.length, 5);
      expect(pool.hintOrdered().map((c) => c.segmentId).toList(), pool.ranked().map((c) => c.segmentId).toList());
    });

    test('a backend without reranking is reported and the pool is untouched', () async {
      final pool = _pool(4);
      final report = await applyRerankHints(pool, _NoRerank(), 'سؤال');
      expect(report.unsupported, isTrue);
      expect(report.ok, isFalse);
      expect(report.unscored, 4);
      expect(pool.hinted, 0);
      expect(pool.length, 4);
      expect(pool.notes.any((n) => n.contains('لا يدعم')), isTrue);
    });

    test('an empty pool is a clean no-op', () async {
      final r = await applyRerankHints(CandidatePool(), _Rerank({}), 'سؤال');
      expect(r.attempted, 0);
      expect(r.ok, isTrue);
    });

    test('cancellation propagates; the pool keeps every candidate and no half-finished hints', () async {
      final pool = _pool(12);
      var polls = 0;
      await expectLater(
          applyRerankHints(pool, _Rerank({'رقم 3': 1.0}), 'سؤال', batchSize: 4, cancelled: () => ++polls > 4),
          throwsA(isA<AiCancelled>()));
      expect(pool.length, 12);
      expect(pool.candidates.every((c) => c.hint == null), isTrue, reason: 'hints are applied only after the scoring loop');
    });

    test('a new run replaces old hints (they belong to the previous query)', () async {
      final pool = _pool(6);
      await applyRerankHints(pool, _Rerank({'رقم 1 ': 1.0}), 'سؤال أول');
      await applyRerankHints(pool, _Rerank({'رقم 4': 1.0}), 'سؤال ثان');
      expect(pool.candidates.every((c) => c.hint!.query == 'سؤال ثان'), isTrue);
      expect(pool.candidates.firstWhere((c) => c.hint!.rank == 1).sequence, '104');
    });

    test('the reranker sees the body only, long paragraphs are cut at a word and flagged partial; the stored body is whole', () async {
      final long = List.generate(400, (i) => 'كلمة$i').join(' ');
      final pool = _pool(3, body: (i) => i == 1 ? long : 'قصيرة $i');
      final backend = _Rerank({});
      final report = await applyRerankHints(pool, backend, 'سؤال', maxDocumentChars: 200);
      expect(report.partialDocuments, 1);
      final cut = backend.seen.firstWhere((d) => d.startsWith('كلمة0'));
      expect(cut.length, lessThanOrEqualTo(200));
      expect(cut.endsWith(' ') || long.startsWith(cut), isTrue);
      expect(long.startsWith(cut), isTrue);
      final c = pool.candidates.firstWhere((c) => c.body == long);
      expect(c.hint!.partial, isTrue);
      expect(c.body.length, long.length);
      expect(backend.seen.any((d) => d.contains('عنوان')), isFalse, reason: 'titles/headings are not shown to the reranker');
      expect(() => applyRerankHints(pool, backend, 'سؤال', maxDocumentChars: 10), throwsArgumentError);
    });

    test('reading order must be a permutation of the whole pool', () {
      final pool = _pool(5);
      final all = pool.ranked();
      expect(() => pool.readingBatches(100, order: all.take(4).toList()), throwsArgumentError);
      expect(() => pool.readingBatches(100, order: [...all.take(4), all.first]), throwsArgumentError);
      expect(pool.readingBatches(100, order: all.reversed.toList()).expand((b) => b).length, 5);
    });

    test('tied scores keep the RRF order (deterministic)', () async {
      final pool = _pool(6);
      await applyRerankHints(pool, _Rerank({}), 'سؤال'); // all zero
      expect(pool.hintOrdered().map((c) => c.segmentId).toList(), pool.ranked().map((c) => c.segmentId).toList());
    });

    test('lab comparison on the same pool: the old gate (keep N) loses evidence, advisory hints lose none', () async {
      // 40 candidates; the two expected passages are ranked last by RRF and the scripted
      // reranker is deliberately wrong about them (simulated: plumbing, not model quality).
      final pool = _pool(40);
      final wanted = {for (final c in pool.candidates.where((c) => c.sequence == '137' || c.sequence == '138')) '${c.documentId}\u0000${c.sequence}'};
      final backend = _Rerank({'رقم 37': -2.0, 'رقم 38': -3.0, 'رقم 5 ': 2.0});
      final q = EvalQuestion(
          id: 'g1',
          question: 'سؤال',
          expected: [for (final c in pool.candidates.where((c) => c.sequence == '137' || c.sequence == '138')) EvalExpected(c.documentId, c.sequence)]);
      expect(wanted.length, 2);
      Future<List<AiSource>> run(bool gate) async {
        await applyRerankHints(pool, backend, q.question, batchSize: 16);
        final order = pool.hintOrdered();
        return [for (final c in (gate ? order.take(8) : order)) c.toSource()];
      }

      final reports = await EvalLab().compare([q], [
        EvalMethod('gate8', 'بوابة 8 (السلوك الحالي)', (_) => run(true), simulated: true),
        EvalMethod('advisory', 'استرشادي (IA-21)', (_) => run(false), simulated: true),
      ]);
      expect(reports[0].missingRate(), 1, reason: 'gate throws both pieces of evidence away');
      expect(reports[1].missingRate(), 0, reason: 'advisory keeps the whole pool');
      expect(reports[1].recall(50), 1);
    });
  });
}
