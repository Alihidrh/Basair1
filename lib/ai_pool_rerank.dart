import 'ai_rerank_cache.dart';
import 'ai_candidate_pool.dart';
import 'local_ai_engine.dart' show AiBackend, AiCancelled, AiRerankBackend, parseAiRanks;

/// IA-21: the reranker as an ADVISOR over the [CandidatePool].
///
/// Owner rules (2026-12-02): a reranker, like any model, must not be the final
/// decider that removes evidence before Jais reads it. Here it only attaches a
/// [RerankHint] (score + rank) to candidates. Nothing is removed, a failure never
/// blocks the pipeline, and the stored paragraph is never changed.
///
/// The current chat path (`rerankEvidence` + `take(wanted)` in
/// `local_ai_service.dart`) is deliberately left as it is until the reader
/// (IA-24) consumes the pool.
class RerankReport {
  RerankReport({
    required this.attempted,
    required this.scored,
    required this.unscored,
    required this.batches,
    required this.failedBatches,
    required this.partialDocuments,
    required this.errors,
    this.unsupported = false,
    this.restoredScores=0,this.newScores=0,this.cacheHits=0,this.elapsedMs=0,this.inferenceMs=0,
  });

  /// Candidates the run tried to score (the whole pool).
  final int attempted;
  final int restoredScores,newScores,cacheHits,elapsedMs,inferenceMs;
  final int scored, unscored, batches, failedBatches;

  /// Scored candidates whose paragraph was longer than the document budget, so the
  /// reranker saw only its head.
  final int partialDocuments;
  final List<String> errors;

  /// The backend has no reranker capability: no hints, pipeline unaffected.
  final bool unsupported;

  /// Every batch produced valid scores.
  bool get ok => !unsupported && failedBatches == 0 && unscored == 0;
  Map<String, Object?> toJson() => {
        'attempted': attempted,
        'restoredScores':restoredScores,'newScores':newScores,'cacheHits':cacheHits,
        'elapsedMs':elapsedMs,'inferenceMs':inferenceMs,'reuseContract':'identical_ordered_batches_only',
        'scored': scored,
        'unscored': unscored,
        'batches': batches,
        'failedBatches': failedBatches,
        'partialDocuments': partialDocuments,
        'unsupported': unsupported,
        'errors': errors,
      };
}

/// Scores every candidate of [pool] for [query] and stores the result in
/// `Candidate.hint`. Hints from an earlier run are cleared first (they belong to
/// another query).
///
/// * Only a valid batch result is accepted (`parseAiRanks` checks count, indices,
///   finite scores); an invalid or failing batch leaves its candidates unscored.
/// * [AiCancelled] propagates before any hint is written: the pool is left intact
///   (every candidate, no half-finished hints).
/// * The reranker sees the BODY only (headings are organisational), cut to
///   [maxDocumentChars] at a word boundary; such candidates are marked `partial`.
Future<RerankReport> applyRerankHints(
  CandidatePool pool,
  AiBackend backend,
  String query, {
  int batchSize = 32,
  int maxDocumentChars = 1200,
  bool Function()? cancelled,
}) async {
  if (maxDocumentChars < 64) throw ArgumentError('حد نص المرتّب صغير جدًا');
  final watch=Stopwatch()..start();
  // Stable batch structure independent of earlier advisory scores.
  final all = pool.candidates.toList()..sort((a,b)=>a.segmentId.compareTo(b.segmentId));
  for (final c in all) {
    c.hint = null;
  }
  if (all.isEmpty) {
    return RerankReport(attempted: 0, scored: 0, unscored: 0, batches: 0, failedBatches: 0, partialDocuments: 0, errors: const []);
  }
  if(backend is RerankCacheBackend&&!(backend as RerankCacheBackend).rerankAllowed){(backend as RerankCacheBackend).recordRerankCache({'bypassed':true,'scored':0,'candidatesPreserved':all.length});return RerankReport(attempted:0,scored:0,unscored:all.length,batches:0,failedBatches:0,partialDocuments:0,errors:const [],unsupported:true);}
  if (backend is! AiRerankBackend) {
    pool.notes.add('المحرك لا يدعم إعادة الترتيب؛ لا تلميحات (المسار لم يتأثر)');
    return RerankReport(
        attempted: all.length, scored: 0, unscored: all.length, batches: 0, failedBatches: 0, partialDocuments: 0, errors: const [], unsupported: true);
  }
  final size = batchSize.clamp(1, 64);
  final scores = <int, double>{};
  final partial = <int>{};
  final errors = <String>[];
  var batches = 0, failed = 0, restored=0, fresh=0, hits=0, inferenceMs=0;
  final authority=backend is RerankCacheBackend?backend as RerankCacheBackend:null;
  Map<String,Object?>? identity;
  if(authority!=null) {
    try {final observed=await authority.prepareRerankCacheIdentity();if(RerankBatchCache.authoritative(observed))identity=observed;}
    on AiCancelled {rethrow;}
    catch(e){errors.add('تعذرت سلطة cache؛ لا إعادة استعمال لدرجات قديمة: $e');}
  }
  for (var start = 0; start < all.length; start += size) {
    if (cancelled?.call() == true) throw AiCancelled();
    final batch = all.skip(start).take(size).toList();
    batches++;
    final documents = <String>[];
    for (final c in batch) {
      final doc = _head(c.body, maxDocumentChars);
      if (doc.length < c.body.length) partial.add(c.segmentId);
      documents.add(doc);
    }
    try {
      final cacheKey=identity==null?null:authority!.rerankBatchCache.key(identity:identity,query:query,
        fullBodies:[for(final c in batch)c.body],modelInputs:documents,
        policy:{'batchSize':size,'maxDocumentChars':maxDocumentChars,'order':'segmentId','headVersion':1});
      final cached=cacheKey==null?null:await authority!.rerankBatchCache.read(cacheKey,batch.length);
      final timer=Stopwatch()..start();
      final result = cached??await (backend as AiRerankBackend).rerank(query, documents);
      if(cached==null)inferenceMs+=timer.elapsedMilliseconds;
      if (cancelled?.call() == true) throw AiCancelled();
      final checked = parseAiRanks({
        'results': [for (final r in result) {'index': r.index, 'relevance_score': r.score}]
      }, batch.length);
      if(cached!=null){restored+=checked.length;hits++;}else {
        fresh+=checked.length;
        if(cacheKey!=null)await authority!.rerankBatchCache.save(cacheKey,checked,batch.length);
      }
      for (final r in checked) {
        scores[batch[r.index].segmentId] = r.score;
      }
    } on AiCancelled {
      rethrow;
    } catch (e) {
      failed++;
      final text = e.toString();
      errors.add(text.length > 160 ? '${text.substring(0, 160)}…' : text);
    }
  }
  final order = scores.keys.toList()
    ..sort((a, b) {
      final c = scores[b]!.compareTo(scores[a]!);
      return c == 0 ? a.compareTo(b) : c;
    });
  var shown = 0;
  for (var i = 0; i < order.length; i++) {
    final c = pool.bySegment(order[i])!;
    c.hint = RerankHint(score: scores[order[i]]!, rank: i + 1, query: query, partial: partial.contains(order[i]));
    if (partial.contains(order[i])) shown++;
  }
  if (failed > 0) {
    pool.notes.add('فشلت $failed من $batches دفعة إعادة ترتيب؛ مرشحوها بلا تلميح وبقوا في المجمّع');
  }
  authority?.recordRerankCache({'restoredScores':restored,'newScores':fresh,'cacheHits':hits,
    'batches':batches,'failedBatches':failed,'elapsedMs':watch.elapsedMilliseconds,'inferenceMs':inferenceMs,
    'batchIndependenceProven':false,'cacheIdentityProven':identity!=null});
  return RerankReport(
    restoredScores:restored,newScores:fresh,cacheHits:hits,elapsedMs:watch.elapsedMilliseconds,inferenceMs:inferenceMs,
    attempted: all.length,
    scored: order.length,
    unscored: all.length - order.length,
    batches: batches,
    failedBatches: failed,
    partialDocuments: shown,
    errors: errors,
  );
}

/// Head of [body] within [max] UTF-16 units, cut at the last space/newline of the
/// second half when possible, never inside a surrogate pair.
String _head(String body, int max) {
  if (body.length <= max) return body;
  var end = max;
  final floor = max ~/ 2;
  for (var i = max; i > floor; i--) {
    final ch = body.codeUnitAt(i - 1);
    if (ch == 10 || ch == 32) {
      end = i;
      break;
    }
  }
  final last = body.codeUnitAt(end - 1);
  if (last >= 0xD800 && last <= 0xDBFF) end--;
  return body.substring(0, end);
}
