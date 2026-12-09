// Synthetic, batch-dependent scores. No real model quality/latency claim.
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/ai_pool_rerank.dart';
import 'package:albaynat_true_rebuild/ai_rerank_cache.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';

class CachedRanks implements AiBackend, AiRerankBackend, RerankCacheBackend {
  CachedRanks(this.rerankBatchCache);
  @override
  final RerankBatchCache rerankBatchCache;
  final identity = <String, Object?>{
    'verifiedWeightsIdentity': 'basair-weights-v1:${'a' * 64}',
    'engineFilesIdentity': 'runtime-fixture-1',
    'settingsActual': {'context': 4096, 'pooling': 'rank'},
  };
  @override
  bool get rerankAllowed => true;
  int calls = 0;
  bool interrupted = false;
  final events = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> prepareRerankCacheIdentity() async => identity;
  @override
  void recordRerankCache(Map<String, Object?> value) => events.add(value);
  @override
  Future<List<AiRank>> rerank(String q, List<String> docs) async {
    calls++;
    if (interrupted && calls == 2) throw AiCancelled();
    return [
      for (var i = 0; i < docs.length; i++)
        AiRank(i, docs.fold<int>(0, (s, d) => s + d.length) + i.toDouble()),
    ];
  }

  @override
  Future<List<double>> embed(String t) => throw UnimplementedError();
  @override
  Future<String> complete(List<Map<String, String>> m, {int maxTokens = 700}) =>
      throw UnimplementedError();
  @override
  void cancel() {}
  @override
  Future<void> stop() async {}
}

CandidatePool pool(int count, {String Function(int)? body}) {
  final p = CandidatePool();
  for (var i = 0; i < count; i++) {
    p.add(
      segmentId: i + 1,
      documentId: 'd',
      sequence: '$i',
      title: 'عنوان غير دليل',
      date: '',
      body: body?.call(i) ?? 'نص الفقرة $i',
      lexicalScore: 0,
      finding: CandidateFinding(method: 'lexical-body', query: 'q', rank: i),
    );
  }
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late CachedRanks backend;
  setUp(() async {
    sqfliteFfiInit();
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    backend = CachedRanks(RerankBatchCache(db));
  });
  tearDown(() async {
    await db.close();
  });
  test(
    'identical batches restore exact scores; added evidence alone scores a new identical-sized batch',
    () async {
      final p = pool(4);
      await applyRerankHints(p, backend, 'q', batchSize: 2);
      final scores = [for (final c in p.candidates) c.hint!.score];
      final repeat = await applyRerankHints(p, backend, 'q', batchSize: 2);
      expect(backend.calls, 2);
      expect(repeat.restoredScores, 4);
      expect(repeat.newScores, 0);
      expect([for (final c in p.candidates) c.hint!.score], scores);
      final larger = pool(6);
      final r = await applyRerankHints(larger, backend, 'q', batchSize: 2);
      expect(backend.calls, 3);
      expect(r.restoredScores, 4);
      expect(r.newScores, 2);
      expect(larger.length, 6);
      expect(larger.hinted, 6);
    },
  );
  test(
    'changed last partial batch is rescored as a whole; independence is never invented',
    () async {
      await applyRerankHints(pool(3), backend, 'q', batchSize: 2);
      final r = await applyRerankHints(pool(4), backend, 'q', batchSize: 2);
      expect(r.restoredScores, 2);
      expect(r.newScores, 2);
      expect(backend.calls, 3);
      expect(backend.events.last['batchIndependenceProven'], false);
    },
  );
  test(
    'full body change beyond the reranker head invalidates its batch',
    () async {
      String text(int i) => 'نص $i ${'كلمات ' * 80}';
      await applyRerankHints(
        pool(4, body: text),
        backend,
        'q',
        batchSize: 2,
        maxDocumentChars: 64,
      );
      final r = await applyRerankHints(
        pool(4, body: (i) => text(i) + (i == 1 ? ' تغيّر لاحق' : '')),
        backend,
        'q',
        batchSize: 2,
        maxDocumentChars: 64,
      );
      expect(r.restoredScores, 2);
      expect(r.newScores, 2);
      expect(backend.calls, 3);
    },
  );
  test(
    'query, verified weights, engine, configuration and batch policy all invalidate stale scores',
    () async {
      Future<RerankReport> run(String q, {int size = 2}) =>
          applyRerankHints(pool(4), backend, q, batchSize: size);
      await run('q');
      expect((await run('different')).restoredScores, 0);
      backend.identity['verifiedWeightsIdentity'] =
          'basair-weights-v1:${'b' * 64}';
      expect((await run('q')).restoredScores, 0);
      backend.identity['engineFilesIdentity'] = 'changed';
      expect((await run('q')).restoredScores, 0);
      backend.identity['settingsActual'] = {'context': 2048};
      expect((await run('q')).restoredScores, 0);
      expect((await run('q', size: 4)).restoredScores, 0);
    },
  );
  test(
    'cancel preserves completed batch cache but never applies half-finished pool hints',
    () async {
      backend.interrupted = true;
      final p = pool(6);
      await expectLater(
        applyRerankHints(p, backend, 'q', batchSize: 2),
        throwsA(isA<AiCancelled>()),
      );
      expect(p.hinted, 0);
      expect(p.length, 6);
      backend.interrupted = false;
      final r = await applyRerankHints(p, backend, 'q', batchSize: 2);
      expect(r.restoredScores, 2);
      expect(r.newScores, 4);
      expect(p.hinted, 6);
    },
  );
  test(
    'corrupt cached outputs and unproved identities cannot supply an advisory score',
    () async {
      await applyRerankHints(pool(2), backend, 'q', batchSize: 2);
      await db.update('ai_rerank_batches', {'output': '{"results":[]}'});
      expect(
        (await applyRerankHints(
          pool(2),
          backend,
          'q',
          batchSize: 2,
        )).restoredScores,
        0,
      );
      expect(backend.calls, 2);
      backend.identity['verifiedWeightsIdentity'] = null;
      await applyRerankHints(pool(2), backend, 'q', batchSize: 2);
      await applyRerankHints(pool(2), backend, 'q', batchSize: 2);
      expect(backend.calls, 4);
    },
  );
}
