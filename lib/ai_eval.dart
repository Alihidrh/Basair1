import 'dart:convert';
import 'dart:math' as math;
import 'ai_retrieval.dart' show sourceKey, retrieveEvidence, rerankEvidence;
import 'ai_evidence_identity.dart' show EvidenceIdentityStore;
import 'local_ai_engine.dart' show AiBackend;
import 'local_ai_options.dart';
import 'local_ai_store.dart';

/// IA-01: evaluation lab for retrieval, evidence reading and citations.
///
/// Rules (owner directive 2026-12-02):
///  * Reference answers are NEVER produced by a model. A question counts for
///    official metrics only when its [EvalQuestion.review] is `approved` by the
///    owner; drafts are measured separately and labelled as drafts.
///  * Passage identity is `(documentId, sequence)` and is never rewritten.
///  * Numbers measured with scripted/simulated components are reported as such
///    and are not evidence of real-model quality.

const evalSchema = 'basair-eval-questions/1';

const evalReviewStates = {'needs_owner_review', 'approved', 'revised', 'rejected'};
const evalOrigins = {'auto_from_heading', 'hand_paraphrase_draft', 'owner', 'model_suggested'};

/// The 16 acceptance categories of the owner directive (X3-9).
const evalCategories = <String, String>{
  'cat01': 'ألفاظ مختلفة عن ألفاظ النص',
  'cat02': 'سؤال متعدد المحاور',
  'cat03': 'أدلة موزعة على عدة محاضرات',
  'cat04': 'فقرة مهمة منخفضة الترتيب الأولي',
  'cat05': 'حاجة إلى سياق الفقرات المجاورة',
  'cat06': 'تمييز المباشر من المكمل',
  'cat07': 'نصوص متعارضة',
  'cat08': 'حاجة إلى بحث تكميلي',
  'cat09': 'مادة أكبر من سياق النموذج (دفعات)',
  'cat10': 'وضع الالتزام بنصوص المكتبة',
  'cat11': 'الاقتباس الحرفي',
  'cat12': 'أمانة الصياغة',
  'cat13': 'عبارات الربط والاستنتاج',
  'cat14': 'المرجع وفتح الفقرة الأصلية',
  'cat15': 'مقارنة النماذج',
  'cat16': 'مقارنة أوضاع التشغيل',
};

String evalKey(String documentId, String sequence) => '$documentId\u0000$sequence';

class EvalExpected {
  const EvalExpected(this.documentId, this.sequence,
      {this.segmentId, this.bodySha256, this.libraryId,
      this.libraryRevision, this.evidenceVersion});
  final String documentId, sequence;
  final int? segmentId, libraryRevision, evidenceVersion;
  final String? bodySha256, libraryId;
  String get key => evalKey(documentId, sequence);
  bool get identified => segmentId != null && bodySha256 != null &&
      libraryId != null && libraryRevision != null && evidenceVersion != null;
  String get identityKey => jsonEncode([
    documentId, sequence, segmentId, bodySha256, libraryId,
    libraryRevision, evidenceVersion,
  ]);
  Map<String, Object?> toJson() => {
    'documentId': documentId, 'sequence': sequence,
    if (segmentId != null) 'segmentId': segmentId,
    if (bodySha256 != null) 'bodySha256': bodySha256,
    if (libraryId != null) 'libraryId': libraryId,
    if (libraryRevision != null) 'libraryRevision': libraryRevision,
    if (evidenceVersion != null) 'evidenceVersion': evidenceVersion,
  };
  static EvalExpected parse(Map e) => EvalExpected(
    e['documentId'].toString(), e['sequence'].toString(),
    segmentId: e['segmentId'] as int?, bodySha256: e['bodySha256'] as String?,
    libraryId: e['libraryId'] as String?,
    libraryRevision: e['libraryRevision'] as int?,
    evidenceVersion: e['evidenceVersion'] as int?,
  );
}

class EvalQuestion {
  const EvalQuestion({
    required this.id,
    required this.question,
    required this.expected,
    this.tags = const [],
    this.origin = 'owner',
    this.review = 'needs_owner_review',
    this.reviewedBy = '',
    this.ownerNotes = '',
    this.expectedKind = 'paragraphs',
    this.variants = const [],
  });
  final String id, question, origin, review, reviewedBy, ownerNotes, expectedKind;

  /// Human-written alternative phrasings of the same question, used to measure
  /// the effect of query expansion without a model (IA-20). Never model output.
  final List<String> variants;
  final List<EvalExpected> expected;
  final List<String> tags;
  bool get approved => review == 'approved';
  Set<String> get relevantKeys => {for (final e in expected) e.key};
  bool get identified => expectedKind == 'identified_paragraphs';
  Set<String> get scoringKeys => {
    for (final e in expected) identified ? e.identityKey : e.key,
  };

  factory EvalQuestion.fromJson(Map<String, dynamic> j) {
    String text(String k, [String d = '']) {
      final v = j[k];
      return v == null ? d : v.toString();
    }

    final raw = j['expected'];
    if (raw is! List) throw FormatException('سؤال بلا قائمة أدلة متوقعة: ${j['id']}');
    return EvalQuestion(
      id: text('id'),
      question: text('question'),
      expected: [
        for (final e in raw)
          if (e is Map) EvalExpected.parse(e)
          else throw FormatException('دليل متوقع غير صالح في ${j['id']}'),
      ],
      tags: [for (final t in (j['tags'] as List? ?? const [])) t.toString()],
      origin: text('origin', 'owner'),
      review: text('review', 'needs_owner_review'),
      reviewedBy: text('reviewedBy'),
      ownerNotes: text('ownerNotes'),
      expectedKind: text('expectedKind', 'paragraphs'),
      variants: [for (final v in (j['variants'] as List? ?? const [])) v.toString()],
    );
  }
  Map<String, dynamic> toJson() => {
        'id': id,
        'question': question,
        'tags': tags,
        'origin': origin,
        'review': review,
        if (reviewedBy.isNotEmpty) 'reviewedBy': reviewedBy,
        if (ownerNotes.isNotEmpty) 'ownerNotes': ownerNotes,
        'expectedKind': expectedKind,
        if (variants.isNotEmpty) 'variants': variants,
        'expected': [for (final e in expected) e.toJson()],
      };
}

class EvalSet {
  EvalSet(this.questions, {this.about = '', this.meta = const {}});
  final List<EvalQuestion> questions;
  final String about;
  final Map<String, dynamic> meta;

  /// Strict parse: duplicate ids, empty text/evidence, unknown states and a
  /// model-suggested or auto-drafted question marked `approved` without a named
  /// human reviewer are all rejected (a model answer is never a reference).
  factory EvalSet.parse(String json) {
    final root = jsonDecode(json);
    if (root is! Map<String, dynamic> || root['schema'] != evalSchema) {
      throw const FormatException('صيغة ملف الأسئلة المرجعية غير مدعومة');
    }
    final rows = root['questions'];
    if (rows is! List) throw const FormatException('قائمة الأسئلة مفقودة');
    final seen = <String>{};
    final questions = <EvalQuestion>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic>) throw const FormatException('سؤال غير صالح');
      final q = EvalQuestion.fromJson(row);
      if (q.id.isEmpty || !seen.add(q.id)) throw FormatException('معرف سؤال فارغ أو مكرر: ${q.id}');
      if (q.question.trim().isEmpty) throw FormatException('نص سؤال فارغ: ${q.id}');
      if (q.expected.isEmpty) throw FormatException('سؤال بلا أدلة متوقعة: ${q.id}');
      if (q.identified && q.expected.any((e) =>
          !e.identified || e.segmentId! <= 0 ||
          e.libraryRevision! < 0 || e.evidenceVersion! <= 0 ||
          e.libraryId!.trim().isEmpty ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(e.bodySha256!))) {
        throw FormatException('هوية دليل مرجعي ناقصة أو غير صالحة: ${q.id}');
      }
      if (q.expected.map((e) => q.identified ? e.identityKey : e.key).toSet().length != q.expected.length) {
        throw FormatException('أدلة متوقعة مكررة: ${q.id}');
      }
      if (!evalReviewStates.contains(q.review)) throw FormatException('حالة مراجعة غير معروفة: ${q.id}');
      if (!evalOrigins.contains(q.origin)) throw FormatException('منشأ غير معروف: ${q.id}');
      if (q.approved && q.origin != 'owner' && q.reviewedBy.trim().isEmpty) {
        throw FormatException('لا يُعتمد سؤال غير مكتوب من المالك دون اسم مراجع بشري: ${q.id}');
      }
      for (final t in q.tags) {
        if (t.startsWith('cat') && !evalCategories.containsKey(t)) throw FormatException('وسم فئة غير معروف: $t في ${q.id}');
      }
      questions.add(q);
    }
    return EvalSet(questions, about: (root['about'] ?? '').toString(), meta: {
      for (final e in root.entries)
        if (e.key != 'questions') e.key: e.value,
    });
  }

  String toJsonString() => const JsonEncoder.withIndent(' ').convert({
        ...meta,
        'schema': evalSchema,
        'about': about,
        'questions': [for (final q in questions) q.toJson()],
      });

  List<EvalQuestion> get approved => [for (final q in questions) if (q.approved) q];
  List<EvalQuestion> get drafts => [for (final q in questions) if (!q.approved && q.review != 'rejected') q];

  /// Categories with at least one approved / draft question. Gaps stay visible.
  Map<String, ({int approved, int drafts})> coverage() => {
        for (final c in evalCategories.keys)
          c: (
            approved: questions.where((q) => q.approved && q.tags.contains(c)).length,
            drafts: questions.where((q) => !q.approved && q.review != 'rejected' && q.tags.contains(c)).length,
          ),
      };
}

// ---------------------------------------------------------------- metrics

class RetrievalMetrics {
  const RetrievalMetrics({
    required this.recallAt,
    required this.precisionAt,
    required this.hitAt,
    required this.mrr,
    required this.ndcg10,
    required this.missingRate,
    required this.returned,
    required this.headingShareAt10,
  });
  final Map<int, double> recallAt, precisionAt, hitAt;
  final double mrr, ndcg10;

  /// Fraction of expected passages absent from the whole returned list
  /// ("lost important passages"); independent of K.
  final double missingRate;
  final int returned;

  /// Share of heading-class passages among the first 10 (organisational text
  /// that must not be evidence); 0 when no heading keys were supplied.
  final double headingShareAt10;
  Map<String, dynamic> toJson() => {
        'recall': {for (final e in recallAt.entries) '${e.key}': e.value},
        'precision': {for (final e in precisionAt.entries) '${e.key}': e.value},
        'hit': {for (final e in hitAt.entries) '${e.key}': e.value},
        'mrr': mrr,
        'ndcg10': ndcg10,
        'missingRate': missingRate,
        'returned': returned,
        'headingShareAt10': headingShareAt10,
      };
}

const evalKs = [1, 3, 5, 10, 20, 50];

List<String> dedupeKeys(Iterable<String> keys) {
  final seen = <String>{};
  return [for (final k in keys) if (seen.add(k)) k];
}

double _log2(num x) => math.log(x) / math.ln2;

RetrievalMetrics computeRetrievalMetrics(List<String> rankedKeys, Set<String> relevant,
    {Set<String> headingKeys = const {}}) {
  if (relevant.isEmpty) throw ArgumentError('لا أدلة متوقعة');
  final ranked = dedupeKeys(rankedKeys);
  double recall(int k) => ranked.take(k).where(relevant.contains).length / relevant.length;
  double precision(int k) {
    final top = ranked.take(k).toList();
    return top.isEmpty ? 0 : top.where(relevant.contains).length / k;
  }

  double hit(int k) => ranked.take(k).any(relevant.contains) ? 1 : 0;
  var mrr = 0.0;
  for (var i = 0; i < ranked.length; i++) {
    if (relevant.contains(ranked[i])) {
      mrr = 1 / (i + 1);
      break;
    }
  }
  var dcg = 0.0;
  final top10 = ranked.take(10).toList();
  for (var i = 0; i < top10.length; i++) {
    if (relevant.contains(top10[i])) dcg += 1 / _log2(i + 2);
  }
  var ideal = 0.0;
  for (var i = 0; i < (relevant.length < 10 ? relevant.length : 10); i++) {
    ideal += 1 / _log2(i + 2);
  }
  final found = relevant.where(ranked.contains).length;
  return RetrievalMetrics(
    recallAt: {for (final k in evalKs) k: recall(k)},
    precisionAt: {for (final k in evalKs) k: precision(k)},
    hitAt: {for (final k in evalKs) k: hit(k)},
    mrr: mrr,
    ndcg10: ideal == 0 ? 0 : dcg / ideal,
    missingRate: 1 - found / relevant.length,
    returned: ranked.length,
    headingShareAt10: top10.isEmpty || headingKeys.isEmpty ? 0 : top10.where(headingKeys.contains).length / top10.length,
  );
}

/// Reader (evidence selection) quality: what the reader kept vs. the expected
/// passages, and what the reader lost although retrieval had delivered it.
class ReaderMetrics {
  const ReaderMetrics({
    required this.poolRecall,
    required this.selectedRecall,
    required this.selectedPrecision,
    required this.f1,
    required this.lostByReader,
    required this.selected,
    required this.pool,
  });
  final double poolRecall, selectedRecall, selectedPrecision, f1;
  final int lostByReader, selected, pool;
  Map<String, dynamic> toJson() => {
        'poolRecall': poolRecall,
        'selectedRecall': selectedRecall,
        'selectedPrecision': selectedPrecision,
        'f1': f1,
        'lostByReader': lostByReader,
        'selected': selected,
        'pool': pool,
      };
}

ReaderMetrics computeReaderMetrics(Set<String> pool, Set<String> selected, Set<String> relevant) {
  if (relevant.isEmpty) throw ArgumentError('لا أدلة متوقعة');
  final inPool = relevant.where(pool.contains).toSet();
  final kept = relevant.where(selected.contains).toSet();
  final recall = kept.length / relevant.length;
  final precision = selected.isEmpty ? 0.0 : selected.where(relevant.contains).length / selected.length;
  return ReaderMetrics(
    poolRecall: inPool.length / relevant.length,
    selectedRecall: recall,
    selectedPrecision: precision,
    f1: recall + precision == 0 ? 0 : 2 * recall * precision / (recall + precision),
    lostByReader: inPool.difference(selected).length,
    selected: selected.length,
    pool: pool.length,
  );
}

/// Citation accuracy. `fabricated` = cited passages that were never provided to
/// the model; `unsupported` = provided but not among the expected evidence.
class CitationMetrics {
  const CitationMetrics({
    required this.cited,
    required this.fabricated,
    required this.unsupported,
    required this.precision,
    required this.recall,
  });
  final int cited, fabricated, unsupported;
  final double? precision;
  final double recall;
  bool get clean => fabricated == 0;
  Map<String, dynamic> toJson() => {
        'cited': cited,
        'fabricated': fabricated,
        'unsupported': unsupported,
        'precision': precision,
        'recall': recall,
      };
}

CitationMetrics computeCitationMetrics({
  required Set<String> cited,
  required Set<String> provided,
  required Set<String> relevant,
}) {
  final right = cited.where(relevant.contains).length;
  return CitationMetrics(
    cited: cited.length,
    fabricated: cited.where((k) => !provided.contains(k)).length,
    unsupported: cited.where((k) => provided.contains(k) && !relevant.contains(k)).length,
    precision: cited.isEmpty ? null : right / cited.length,
    recall: relevant.isEmpty ? 0 : right / relevant.length,
  );
}

// ----------------------------------------------------------------- runner

typedef EvalRetrieval = Future<List<AiSource>> Function(EvalQuestion question);

/// A named retrieval path. `simulated` marks scripted/test-vector components;
/// such numbers prove the plumbing only, never real-model quality.
class EvalMethod {
  const EvalMethod(this.id, this.label, this.run, {this.simulated = false});
  final String id, label;
  final EvalRetrieval run;
  final bool simulated;
}

class EvalQuestionResult {
  const EvalQuestionResult(this.question, this.keys, this.metrics, this.elapsedMs, {this.error});
  final EvalQuestion question;
  final List<String> keys;
  final RetrievalMetrics? metrics;
  final int elapsedMs;
  final String? error;
}

class EvalMethodReport {
  EvalMethodReport(this.method, this.results);
  final EvalMethod method;
  final List<EvalQuestionResult> results;
  List<EvalQuestionResult> get ok => [for (final r in results) if (r.metrics != null) r];
  int get failed => results.length - ok.length;

  double _mean(double Function(RetrievalMetrics) f, [Iterable<EvalQuestionResult>? rows]) {
    final list = (rows ?? ok).toList();
    return list.isEmpty ? 0 : list.map((r) => f(r.metrics!)).reduce((a, b) => a + b) / list.length;
  }

  double recall(int k, [Iterable<EvalQuestionResult>? rows]) => _mean((m) => m.recallAt[k]!, rows);
  double precision(int k, [Iterable<EvalQuestionResult>? rows]) => _mean((m) => m.precisionAt[k]!, rows);
  double hit(int k, [Iterable<EvalQuestionResult>? rows]) => _mean((m) => m.hitAt[k]!, rows);
  double mrr([Iterable<EvalQuestionResult>? rows]) => _mean((m) => m.mrr, rows);
  double ndcg10([Iterable<EvalQuestionResult>? rows]) => _mean((m) => m.ndcg10, rows);
  double missingRate([Iterable<EvalQuestionResult>? rows]) => _mean((m) => m.missingRate, rows);
  double headingShare([Iterable<EvalQuestionResult>? rows]) => _mean((m) => m.headingShareAt10, rows);
  double meanReturned() => _mean((m) => m.returned.toDouble());
  double meanMs() => results.isEmpty ? 0 : results.map((r) => r.elapsedMs).reduce((a, b) => a + b) / results.length;

  Map<String, dynamic> toJson() => {
        'method': method.id,
        'label': method.label,
        'simulated': method.simulated,
        'questions': results.length,
        'failed': failed,
        'recall': {for (final k in evalKs) '$k': recall(k)},
        'precision': {for (final k in evalKs) '$k': precision(k)},
        'hit': {for (final k in evalKs) '$k': hit(k)},
        'mrr': mrr(),
        'ndcg10': ndcg10(),
        'missingRate': missingRate(),
        'headingShareAt10': headingShare(),
        'meanReturned': meanReturned(),
        'meanMs': meanMs(),
      };
}

String evalSourceIdentity(AiSource source) => jsonEncode([
  source.documentId, source.sequence, source.segmentId, source.bodySha256,
  source.libraryId, source.libraryRevision, source.evidenceVersion,
]);

class EvalLab {
  EvalLab({this.headingKeys = const {}});
  final Set<String> headingKeys;

  /// Runs every method over [questions]. A failing question is recorded with
  /// its error and counted, never skipped silently or scored as success.
  Future<List<EvalMethodReport>> compare(List<EvalQuestion> questions, List<EvalMethod> methods) async {
    final reports = <EvalMethodReport>[];
    for (final method in methods) {
      final rows = <EvalQuestionResult>[];
      for (final q in questions) {
        final timer = Stopwatch()..start();
        try {
          final found = await method.run(q);
          final keys = dedupeKeys(found.map(q.identified
              ? evalSourceIdentity : sourceKey).map(_normalizeKey));
          rows.add(EvalQuestionResult(q, keys,
              computeRetrievalMetrics(keys, q.scoringKeys.map(_normalizeKey).toSet(),
                headingKeys: q.identified ? const {} : headingKeys),
              timer.elapsedMilliseconds));
        } catch (e) {
          rows.add(EvalQuestionResult(q, const [], null, timer.elapsedMilliseconds, error: e.runtimeType.toString()));
        }
      }
      reports.add(EvalMethodReport(method, rows));
    }
    return reports;
  }

  /// Reader comparison: for each question retrieve a pool, let [selector] choose
  /// passages (a scripted selector in tests; real Jais only on the owner's device).
  Future<Map<String, ReaderMetrics>> evaluateReader(
    List<EvalQuestion> questions,
    EvalRetrieval pool,
    Future<Set<String>> Function(EvalQuestion question, List<AiSource> pool) selector,
  ) async {
    final out = <String, ReaderMetrics>{};
    for (final q in questions) {
      final found = await pool(q);
      final poolKeys = found.map(q.identified ? evalSourceIdentity : sourceKey).toSet();
      final chosen = await selector(q, found);
      if (!chosen.every(poolKeys.contains)) {
        throw StateError('القارئ اختار فقرة خارج المجموعة المقدمة له: ${q.id}');
      }
      out[q.id] = computeReaderMetrics(poolKeys, chosen, q.scoringKeys);
    }
    return out;
  }
}

// ------------------------------------------------- ready-made methods
//
// The lab compares: lexical only, semantic only, hybrid, hybrid with query
// variants, and the reranker before/after it stops being a gate (IA-21). The
// builders only wrap existing retrieval; they change no retrieval behaviour.

/// Query vector provider. In tests this is a scripted function (simulated); on
/// the owner's device it wraps the real embedding model.
typedef EvalVectorFor = Future<List<double>?> Function(String query);

/// Current FTS5 candidate path (`bm25(title*2, body*1)`), no embeddings.
EvalMethod evalFtsMethod(LocalAiStore store, {int limit = 384}) => EvalMethod('fts', 'نصي FTS5 فقط', (q) async {
      final rows = await store.lexicalCandidates(q.question, limit: limit);
      return [
        for (final r in rows)
          AiSource(
              documentId: r['document_id'] as String,
              sequence: r['sequence'] as String,
              title: r['title'] as String,
              body: r['body'] as String,
              score: 0)
      ];
    });

/// Use for approved identity-scored evaluations. A stale, duplicate, heading
/// or otherwise ambiguous paragraph fails this question; it cannot score as
/// a matching (document, sequence) merely because those two fields agree.
EvalMethod evalWithEvidenceIdentity(EvalMethod base, EvidenceIdentityStore identities) =>
    EvalMethod('${base.id}+identity', '${base.label} — هوية الفقرة', (q) async =>
      identities.capture(await base.run(q)), simulated: base.simulated);

/// Exact semantic search only (vectors required; no lexical contribution).
EvalMethod evalSemanticMethod(LocalAiStore store, EvalVectorFor vectorFor,
        {int limit = 50, bool simulated = false}) =>
    EvalMethod('semantic', 'دلالي فقط', (q) async {
      final v = await vectorFor(q.question);
      if (v == null) throw StateError('لا متجه للسؤال');
      return store.nearest(v, limit: limit);
    }, simulated: simulated);

/// Today's hybrid path (`retrieveEvidence`). `limit` is the size of the list the
/// current pipeline would hand on; use a large limit to measure the pool.
EvalMethod evalHybridMethod(LocalAiStore store, EvalVectorFor vectorFor,
        {int limit = 50, AiOptions options = const AiOptions(), bool simulated = false, String id = 'hybrid', String? label}) =>
    EvalMethod(id, label ?? 'هجين (الحالي) حد $limit', (q) async {
      final v = await vectorFor(q.question);
      return retrieveEvidence(store, q.question, vector: v, limit: limit, options: options);
    }, simulated: simulated);

/// Runs [base] for the question and for each human-written variant, then fuses
/// with reciprocal rank (k=60). Variants come from the question file (never from
/// a model). IA-20 replaces this stand-in with the product implementation.
EvalMethod evalWithVariants(EvalMethod base, {String? label}) => EvalMethod('${base.id}+variants', label ?? '${base.label} + صيغ بديلة', (q) async {
      final lists = <List<AiSource>>[await base.run(q)];
      for (final v in q.variants) {
        lists.add(await base.run(EvalQuestion(id: q.id, question: v, expected: q.expected,
          expectedKind: q.expectedKind, origin: q.origin, review: q.review,
          reviewedBy: q.reviewedBy, tags: q.tags)));
      }
      final score = <String, double>{}, first = <String, AiSource>{};
      for (final l in lists) {
        for (var i = 0; i < l.length; i++) {
          final key = q.identified ? evalSourceIdentity(l[i]) : sourceKey(l[i]);
          first.putIfAbsent(key, () => l[i]);
          score[key] = (score[key] ?? 0) + 1 / (60 + i);
        }
      }
      final keys = score.keys.toList()..sort((a, b) {
        final c = score[b]!.compareTo(score[a]!);
        return c == 0 ? a.compareTo(b) : c;
      });
      return [for (final k in keys) first[k]!];
    }, simulated: base.simulated);

/// The reranker as it behaves today: reorder, then keep only the first [keep]
/// (the gate). Measuring it against [base] shows what the gate discards.
/// With `keep == null` it only reorders (the advisory behaviour planned in IA-21).
EvalMethod evalRerankedMethod(EvalMethod base, AiBackend rerankBackend, {int? keep, String? label, bool simulated = false}) =>
    EvalMethod('${base.id}+rerank${keep == null ? '-advisory' : '-gate$keep'}',
        label ?? '${base.label} + Reranker ${keep == null ? 'استرشادي' : 'بوابة $keep'}', (q) async {
      final found = await base.run(q);
      final ranked = await rerankEvidence(rerankBackend, q.question, found);
      return keep == null ? ranked : ranked.take(keep).toList();
    }, simulated: simulated || base.simulated);

// `sourceKey` and `evalKey` use the same format; kept as a seam in case the
// identity of a passage ever gains another component.
String _normalizeKey(String k) => k;

/// Heading-class passages: bodies that start with `#` and every passage that
/// shares a `(document, sequence)` with such a row (the library stores a plain
/// twin of each heading under the same number).
Future<Set<String>> loadHeadingKeys(LocalAiStore store) async {
  final rows = await store.db.rawQuery(
      "SELECT DISTINCT document_id,sequence FROM segments WHERE ltrim(body) LIKE '#%'");
  return {for (final r in rows) evalKey(r['document_id'] as String, r['sequence'] as String)};
}

// ----------------------------------------------------------------- report

String evalReportMarkdown(EvalSet set, List<EvalMethodReport> reports, {String title = 'تقرير مختبر التقييم'}) {
  final b = StringBuffer('# $title\n\n');
  final approved = set.approved.length, drafts = set.drafts.length;
  b.writeln('- الأسئلة المعتمدة من المالك: **$approved**، المسودات غير المعتمدة: **$drafts**.');
  if (approved == 0) {
    b.writeln('- **كل الأرقام أدناه مقاسة على مسودات لم يعتمدها المالك؛ هي خط أساس تشغيلي وليست حكم جودة.**');
  }
  if (reports.any((r) => r.method.simulated)) {
    b.writeln('- الطرق الموسومة «محاكاة» تستخدم مكونات مبرمجة/متجهات اختبارية؛ تثبت سلامة القياس فقط.');
  }
  b.writeln('\n| الطريقة | Recall@10 | Recall@50 | Hit@10 | MRR | NDCG@10 | فقد% | عناوين@10 | متوسط المرجَع | ms | فشل |');
  b.writeln('|---|---|---|---|---|---|---|---|---|---|---|');
  String f(double v) => v.toStringAsFixed(3);
  for (final r in reports) {
    b.writeln('| ${r.method.label}${r.method.simulated ? ' (محاكاة)' : ''} | ${f(r.recall(10))} | ${f(r.recall(50))} | ${f(r.hit(10))} | ${f(r.mrr())} | ${f(r.ndcg10())} | ${(r.missingRate() * 100).toStringAsFixed(1)} | ${f(r.headingShare())} | ${r.meanReturned().toStringAsFixed(1)} | ${r.meanMs().toStringAsFixed(0)} | ${r.failed} |');
  }
  final gaps = [for (final e in set.coverage().entries) if (e.value.approved + e.value.drafts == 0) e.key];
  if (gaps.isNotEmpty) b.writeln('\nفئات قبول بلا أي سؤال بعد: ${gaps.join('، ')}');
  return b.toString();
}