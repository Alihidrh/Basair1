import 'dart:convert' show jsonEncode;

import 'ai_retrieval.dart' show retrievalTerms;
import 'ai_scope.dart';
import 'local_ai_engine.dart' show AiCancelled;
import 'local_ai_store.dart';
import 'reader_store.dart' show normalizeArabic;

/// IA-19: a candidate pool built from paragraph BODIES only.
///
/// Owner rules (2026-12-02) implemented here:
///  * Retrieval looks at paragraph bodies; headings are organisational context
///    only (never evidence, never a citation target).
///  * Nothing is dropped because of a low rank or a low similarity. The only
///    cuts are explicit and visible: [CandidatePool.truncated] (a per-query cap
///    that `IA-20 widen()` can lift) and [CandidatePool.excludedHeadings].
///  * Every candidate keeps its segment id, document id, paragraph number, full
///    stored body and a trace of how it was found.
///  * No new index, no change to `semanticModelId`, no change to `ai_fts_v1`.
///  * The pool is not wired into the chat yet; the reader (IA-24) consumes it.

/// A row is heading-class when it, or a twin row under the same
/// `(document, sequence)`, has a line that starts with `#`. The packaged library
/// stores every heading twice (`#title` and a plain copy).
final _headingLine = RegExp(r'(^|\n)[\s\u200b-\u200f\ufeff]*#');
bool isHeadingText(String body) => _headingLine.hasMatch(body);

/// Same predicate in SQL for alias [alias] (kept in sync by a test on the real library).
String headingRowSql(String alias) =>
    "(ltrim($alias.body,' '||char(9,10,13,8203,8204,8205,8206,8207,65279)) LIKE '#%' OR $alias.body LIKE '%'||char(10)||'#%')";
String headingClassSql(String alias, String twin) =>
    '(${headingRowSql(alias)} OR EXISTS(SELECT 1 FROM segments $twin WHERE $twin.document_id=$alias.document_id AND $twin.sequence=$alias.sequence AND $twin.id<>$alias.id AND ${headingRowSql(twin)}))';

String headingText(String body) => body
    .split('\n')
    .map((l) => l.trim())
    .where((l) => l.startsWith('#'))
    .map((l) => l.replaceFirst(RegExp(r'^#+\s*'), ''))
    .join(' ')
    .trim();

/// How a candidate was found. Ranks are 0-based positions in that method's list.
class CandidateFinding {
  const CandidateFinding({required this.method, required this.query, required this.rank, this.score});
  final String method;
  final String query;
  final int rank;
  final double? score;
  Map<String, Object?> toJson() => {'method': method, 'query': query, 'rank': rank, if (score != null) 'score': score};
}

/// IA-21: what a reranker thought of a candidate. A hint is advisory metadata: it
/// can reorder the reading plan, it can never remove a candidate. Without a hint
/// (no reranker, a failed batch) the candidate is simply "unscored".
class RerankHint {
  const RerankHint({required this.score, required this.rank, required this.query, this.partial = false});

  /// Reranker relevance score (model-defined scale, comparable only within one run).
  final double score;

  /// 1-based position among the scored candidates of the run (1 = most relevant).
  final int rank;

  /// The query the hint was computed for.
  final String query;

  /// Only the head of a long paragraph was shown to the reranker (the stored body is unchanged).
  final bool partial;
  Map<String, Object?> toJson() => {'score': score, 'rank': rank, 'query': query, 'partial': partial};
}

class Candidate {
  Candidate({
    required this.segmentId,
    required this.documentId,
    required this.sequence,
    required this.title,
    required this.date,
    required this.body,
    required this.lexicalScore,
  });
  final int segmentId;
  final String documentId, sequence, title, date;

  /// The full stored paragraph, unmodified (needed later to verify literal quotes).
  final String body;

  /// Body-only lexical coverage of the query (no title bonus). Advisory, never a filter.
  final double lexicalScore;
  double? cosine;

  /// Advisory reranker hint (IA-21); null = unscored. Never a filter.
  RerankHint? hint;
  final List<CandidateFinding> findings = [];

  /// Other rows with the same document, paragraph number and normalised text.
  final Set<int> duplicateSegmentIds = {};
  String get key => '$documentId\u0000$sequence';
  bool foundBy(String method) => findings.any((f) => f.method == method);

  AiSource toSource() => AiSource(documentId: documentId, sequence: sequence, title: title, body: body, score: cosine ?? 0, date: date);
  Map<String, Object?> toJson() => {
        'segmentId': segmentId,
        'documentId': documentId,
        'sequence': sequence,
        'chars': body.length,
        'cosine': cosine,
        if (hint != null) 'hint': hint!.toJson(),
        'lexicalScore': lexicalScore,
        'duplicates': duplicateSegmentIds.toList()..sort(),
        'findings': [for (final f in findings) f.toJson()],
      };
}

String _identity(String documentId, String sequence, String body) =>
    '$documentId\u0000$sequence\u0000${normalizeArabic(body).trim()}';

/// One executed list: a retrieval [method] run for one [query]. Replaced (never
/// duplicated) when the same list is re-run with a wider limit by `widen`.
class PoolRun {
  PoolRun({
    required this.method,
    required this.query,
    required this.limit,
    required this.returned,
    required this.truncated,
    this.excludedHeadings = 0,
    this.added = 0,
  });
  final String method, query;
  final int limit;

  /// Rows this list returned before any merge or de-duplication.
  final int returned;

  /// The list reached its cap, so more matches may exist.
  final bool truncated;
  final int excludedHeadings;

  /// Candidates this list introduced that no earlier list had found.
  int added;
  Map<String, Object?> toJson() => {
        'method': method,
        'query': query,
        'limit': limit,
        'returned': returned,
        'truncated': truncated,
        'excludedHeadings': excludedHeadings,
        'added': added,
      };
}

class CandidatePool {
  final _items = <String, Candidate>{};
  final _bySegment = <int, Candidate>{};
  final _passages = <String>{};
  final _runs = <String, PoolRun>{};
  final notes = <String>[];

  /// Real duplicates folded into an existing candidate.
  int duplicatesMerged = 0;

  /// Every list that contributed, in execution order (latest run per method+query).
  List<PoolRun> get runs => _runs.values.toList(growable: false);

  /// Heading-class rows that matched but were set aside as organisational text
  /// (summed over the latest run of every list).
  int get excludedHeadings => _runs.values.fold(0, (a, r) => a + r.excludedHeadings);

  /// True when any list hit its explicit per-query cap, so more matches may exist
  /// (`widen()` lifts the cap list by list).
  bool get truncated => _runs.values.any((r) => r.truncated);

  /// Rows returned by all lists before merging: the "before" of the merge.
  int get rawHits => _runs.values.fold(0, (a, r) => a + r.returned);

  PoolRun? run(String method, String query) => _runs[_runKey(method, query)];
  static String _runKey(String method, String query) => '$method\u0000$query';

  /// Registers a finished list. [added] is computed by the caller from the pool size.
  void recordRun(PoolRun run) {
    final old = _runs[_runKey(run.method, run.query)];
    if (old != null) run.added += old.added;
    _runs[_runKey(run.method, run.query)] = run;
  }

  bool hasPassage(String documentId, String sequence) => _passages.contains('$documentId\u0000$sequence');

  List<Candidate> get candidates => _items.values.toList(growable: false);
  int get length => _items.length;
  Candidate? bySegment(int id) => _bySegment[id];
  List<Candidate> byPassage(String documentId, String sequence) =>
      [for (final c in _items.values) if (c.documentId == documentId && c.sequence == sequence) c];

  /// Adds or merges a candidate. Identical text under the same paragraph number is
  /// merged (the lowest segment id stays the representative); nothing is scored out.
  Candidate add({
    required int segmentId,
    required String documentId,
    required String sequence,
    required String title,
    required String date,
    required String body,
    required double lexicalScore,
    required CandidateFinding finding,
  }) {
    Candidate attach(Candidate c) {
      // One finding per (method, query): re-running a list (widen) or reading two
      // twin rows must not count the same list twice in the RRF merge.
      final i = c.findings.indexWhere((f) => f.method == finding.method && f.query == finding.query);
      if (i < 0) {
        c.findings.add(finding);
      } else if (finding.rank < c.findings[i].rank) {
        c.findings[i] = finding;
      }
      if (c.cosine == null && finding.score != null) c.cosine = finding.score;
      return c;
    }

    final known = _bySegment[segmentId];
    if (known != null) return attach(known);
    final identity = _identity(documentId, sequence, body);
    final twin = _items[identity];
    if (twin != null) {
      duplicatesMerged++;
      twin.duplicateSegmentIds.add(segmentId);
      _bySegment[segmentId] = twin;
      return attach(twin);
    }
    final c = Candidate(
        segmentId: segmentId, documentId: documentId, sequence: sequence, title: title, date: date, body: body, lexicalScore: lexicalScore)
      ..findings.add(finding);
    _items[identity] = c;
    _bySegment[segmentId] = c;
    _passages.add('$documentId\u0000$sequence');
    return c;
  }

  /// Reciprocal-rank order across every finding. Advisory ordering only: reading
  /// batches follow it but never skip a candidate.
  List<Candidate> ranked({int k = 60}) {
    double score(Candidate c) => c.findings.fold(0.0, (a, f) => a + 1 / (k + f.rank));
    final list = candidates..sort((a, b) {
      final c = score(b).compareTo(score(a));
      return c == 0 ? a.segmentId.compareTo(b.segmentId) : c;
    });
    return list;
  }

  /// Reading batches over the WHOLE pool in ranked order. [measure] is the unit
  /// of the budget (characters by default; IA-24 passes the model tokenizer).
  /// A paragraph larger than [budget] is split into consecutive parts, so full
  /// text is always reachable and no candidate is lost.
  /// Reading order that follows the reranker hints: scored candidates by hint score
  /// (ties keep the RRF order), then every unscored candidate in RRF order. It is a
  /// permutation of the whole pool: nobody is dropped, with or without hints.
  List<Candidate> hintOrdered({int k = 60}) {
    final base = ranked(k: k);
    final position = {for (var i = 0; i < base.length; i++) base[i].segmentId: i};
    final scored = [for (final c in base) if (c.hint != null) c]
      ..sort((a, b) {
        final c = b.hint!.score.compareTo(a.hint!.score);
        return c == 0 ? position[a.segmentId]!.compareTo(position[b.segmentId]!) : c;
      });
    return [...scored, for (final c in base) if (c.hint == null) c];
  }

  /// Number of candidates that carry a hint.
  int get hinted => _items.values.where((c) => c.hint != null).length;

  List<List<PoolReadItem>> readingBatches(int budget, {int Function(String)? measure, List<Candidate>? order}) {
    if (budget < 16) throw ArgumentError('ميزانية الدفعة صغيرة جدًا');
    if (order != null) {
      final ids = order.map((c) => c.segmentId).toList();
      if (ids.length != _items.length || ids.toSet().length != ids.length || !ids.every((id) => _items.values.any((c) => c.segmentId == id))) {
        throw ArgumentError('ترتيب القراءة يجب أن يضم كل مرشحي المجمّع مرة واحدة بالضبط');
      }
    }
    final size = measure ?? (String s) => s.length;
    final batches = <List<PoolReadItem>>[];
    var current = <PoolReadItem>[], used = 0;
    void flush() {
      if (current.isNotEmpty) batches.add(current);
      current = [];
      used = 0;
    }

    for (final c in order ?? ranked()) {
      final parts = size(c.body) <= budget ? [PassagePart(0, 1, 0, c.body.length, c.body)] : passageParts(c.body, budget, measure: size);
      for (final part in parts) {
        final cost = size(part.text);
        if (used > 0 && used + cost > budget) flush();
        current.add(PoolReadItem(c, part));
        used += cost;
      }
    }
    flush();
    return batches;
  }

  Map<String, Object?> summary() => {
        'candidates': length,
        'lexical': _items.values.where((c) => c.foundBy('lexical-body')).length,
        'semantic': _items.values.where((c) => c.foundBy('semantic')).length,
        'both': _items.values.where((c) => c.foundBy('lexical-body') && c.foundBy('semantic')).length,
        'rawHits': rawHits,
        'lists': _runs.length,
        'excludedHeadings': excludedHeadings,
        'duplicatesMerged': duplicatesMerged,
        'truncated': truncated,
        'notes': notes,
      };
}

class PoolReadItem {
  const PoolReadItem(this.candidate, this.part);
  final Candidate candidate;
  final PassagePart part;
}

/// A contiguous slice of a paragraph; `text` is exactly `body.substring(start,end)`.
class PassagePart {
  const PassagePart(this.index, this.count, this.start, this.end, this.text);
  final int index, count, start, end;
  final String text;
  bool get whole => count == 1;
}

/// Splits [body] into consecutive parts of at most [budget] units without losing
/// or duplicating a character; cuts prefer a newline or space. UTF-16 surrogate
/// pairs are never split.
List<PassagePart> passageParts(String body, int budget, {int Function(String)? measure}) {
  if (budget < 1) throw ArgumentError('ميزانية غير صالحة');
  final size = measure ?? (String s) => s.length;
  if (body.isEmpty) return [const PassagePart(0, 1, 0, 0, '')];
  final cuts = <int>[0];
  var start = 0;
  while (start < body.length) {
    // Largest end whose slice still fits the budget (binary search; at least one unit).
    var lo = start + 1, hi = body.length;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (size(body.substring(start, mid)) <= budget) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    var end = lo;
    if (end < body.length) {
      // Prefer a newline or space in the second half of the slice.
      final floor = start + (end - start) ~/ 2;
      for (var i = end; i > floor; i--) {
        final ch = body.codeUnitAt(i - 1);
        if (ch == 10 || ch == 32) {
          end = i;
          break;
        }
      }
      final last = body.codeUnitAt(end - 1);
      if (last >= 0xD800 && last <= 0xDBFF) end = end - 1 > start ? end - 1 : end + 1;
    }
    cuts.add(end);
    start = end;
  }
  return [
    for (var i = 0; i < cuts.length - 1; i++) PassagePart(i, cuts.length - 1, cuts[i], cuts[i + 1], body.substring(cuts[i], cuts[i + 1])),
  ];
}

// ------------------------------------------------------------------ lexical

/// FTS5 expression restricted to the body column, with prefix forms so Arabic
/// inflections ("الظلم", "والظلم", "ظلمهم") reach the paragraph. Only characters
/// in the normaliser's alphabet reach the expression, so user text can never
/// become FTS syntax.
String? bodyMatchExpression(String query, {int maxTerms = 24}) {
  final terms = retrievalTerms(query).take(maxTerms).toList();
  if (terms.isEmpty) return null;
  final clauses = <String>{};
  for (final t in terms) {
    // A question word may carry a one-letter conjunction/preposition ("والتمكين",
    // "للمحتاجين") that the body spells differently, so its bare forms are tried too.
    final bases = <String>{t};
    void strip(String w) {
      // "لل" is ل + ال ("للمحتاجين" = ل + المحتاجين): drop both together.
      if (w.startsWith('لل') && w.length > 4) bases.add(w.substring(2));
      if (w.length > 3 && 'وبلفك'.contains(w[0])) {
        final rest = w.substring(1);
        bases.add(rest);
        if (rest.startsWith('ال') && rest.length > 4) bases.add(rest.substring(2));
        if (rest.startsWith('لل') && rest.length > 4) bases.add(rest.substring(2));
      }
    }

    strip(t);
    for (final b in bases) {
      for (final v in [b, 'ال$b', 'وال$b', 'بال$b', 'وبال$b', 'فال$b', 'كال$b', 'وكال$b', 'لل$b', 'ولل$b', 'و$b', 'ف$b', 'ب$b', 'ل$b']) {
        clauses.add('"$v"*');
      }
    }
  }
  return '{body} : (${clauses.join(' OR ')})';
}

/// Body-only lexical coverage: share of query terms present in the body, plus a
/// bonus for the whole phrase. No title term anywhere.
double bodyLexicalScore(String query, String body) {
  final terms = retrievalTerms(query);
  if (terms.isEmpty) return 0;
  String strip(String w) => w.startsWith('ال') && w.length > 4 ? w.substring(2) : w;
  final words = normalizeArabic(body).split(RegExp(r'[^\u0621-\u064Aa-z0-9]+')).map(strip).toSet();
  final matched = terms.where(words.contains).length;
  if (matched == 0) return 0;
  final phrase = normalizeArabic(query).trim();
  return matched / terms.length * 2 + (phrase.length > 3 && normalizeArabic(body).contains(phrase) ? 1 : 0);
}

const _sqlColumns = 's.id,s.document_id,s.sequence,s.body,d.title,d.date_text';

/// Body-class FTS matches ordered by bm25 over the body column only (title weight 0).
Future<({List<Map<String, Object?>> rows, int excludedHeadings})> bodyLexicalRows(
  LocalAiStore store,
  String query, {
  List<String>? documentIds,
  int limit = 400,
}) async {
  await store.ensureLexicalIndex();
  if (store.ftsAvailable != true || limit <= 0 || documentIds != null && documentIds.isEmpty) return (rows: <Map<String, Object?>>[], excludedHeadings: 0);
  final match = bodyMatchExpression(query);
  if (match == null) return (rows: <Map<String, Object?>>[], excludedHeadings: 0);
  final scope = scopeSql(documentIds), args = scopeArgs(documentIds);
  final heading = headingClassSql('s', 't');
  final rows = await store.db.rawQuery(
      'SELECT $_sqlColumns FROM ai_fts_v1 JOIN segments s ON s.id=ai_fts_v1.rowid JOIN documents d ON d.id=s.document_id '
      'WHERE ai_fts_v1 MATCH ? AND NOT $heading$scope ORDER BY bm25(ai_fts_v1,0.0,1.0),s.id LIMIT ?',
      [match, ...args, limit.clamp(1, maxListLimit)]);
  final skipped = await store.db.rawQuery(
      'SELECT COUNT(*) n FROM ai_fts_v1 JOIN segments s ON s.id=ai_fts_v1.rowid '
      'WHERE ai_fts_v1 MATCH ? AND $heading$scope',
      [match, ...args]);
  return (rows: rows, excludedHeadings: skipped.single['n'] as int);
}

/// Paragraph rows (full stored body) for `(document, sequence)` keys, with the
/// heading-class flag computed by the same SQL predicate as the lexical path.
Future<List<Map<String, Object?>>> paragraphRows(LocalAiStore store, Iterable<({String documentId, String sequence})> keys,
    {List<String>? documentIds}) async {
  final list = keys.toList();
  if (list.isEmpty) return [];
  final out = <Map<String, Object?>>[];
  for (var i = 0; i < list.length; i += 400) {
    final chunk = list.sublist(i, i + 400 > list.length ? list.length : i + 400);
    final json = jsonEncode([for (final k in chunk) [k.documentId, k.sequence]]);
    out.addAll(await store.db.rawQuery(
        'SELECT $_sqlColumns,CASE WHEN ${headingClassSql('s', 't')} THEN 1 ELSE 0 END is_heading '
        'FROM json_each(?) j JOIN segments s ON s.document_id=json_extract(j.value,\'\$[0]\') AND s.sequence=json_extract(j.value,\'\$[1]\') '
        'JOIN documents d ON d.id=s.document_id WHERE 1=1${scopeSql(documentIds)} ORDER BY s.id',
        [json, ...scopeArgs(documentIds)]));
  }
  return out;
}

// ------------------------------------------------------------------- build

/// Hard ceiling of one list. Below it `widen()` can still raise a list; at it the
/// list is reported as `atLimit` rather than silently stopping.
const maxListLimit = 20000;

/// Supplies the query vector for a query text (the real embedding model on the
/// owner's device; a scripted function in tests). May return null: no vector.
typedef QueryVector = Future<List<double>?> Function(String query);

/// Adds body-only lexical candidates for [query] to [pool] and records the list.
Future<PoolRun> addLexicalBody(CandidatePool pool, LocalAiStore store, String query,
    {List<String>? documentIds, int limit = 400, String method = 'lexical-body'}) async {
  if (limit <= 0) {
    final empty = PoolRun(method: method, query: query, limit: 0, returned: 0, truncated: false);
    pool.recordRun(empty);
    return empty;
  }
  final cap = limit.clamp(1, maxListLimit);
  final found = await bodyLexicalRows(store, query, documentIds: documentIds, limit: cap);
  final before = pool.length;
  for (var i = 0; i < found.rows.length; i++) {
    final r = found.rows[i];
    final body = r['body'] as String;
    pool.add(
      segmentId: r['id'] as int,
      documentId: r['document_id'] as String,
      sequence: r['sequence'] as String,
      title: r['title'] as String,
      date: r['date_text'] as String,
      body: body,
      lexicalScore: bodyLexicalScore(query, body),
      finding: CandidateFinding(method: method, query: query, rank: i),
    );
  }
  final run = PoolRun(
      method: method,
      query: query,
      limit: cap,
      returned: found.rows.length,
      truncated: found.rows.length >= cap,
      excludedHeadings: found.excludedHeadings,
      added: pool.length - before);
  pool.recordRun(run);
  return run;
}

/// Adds semantic hits to [pool]. A semantic hit is a chunk; the candidate is the
/// full stored paragraph it came from, and its rank is the paragraph's position in
/// the hit list (several chunks of one paragraph count once). Hits on heading-class
/// rows are counted, never returned. Cosine is kept as cosine (never a probability);
/// a candidate found by several queries keeps its highest cosine.
Future<PoolRun> addSemantic(CandidatePool pool, LocalAiStore store, String query, List<AiSource> hits,
    {List<String>? documentIds, int limit = 400, String method = 'semantic'}) async {
  final before = pool.length;
  var excluded = 0;
  if (hits.isNotEmpty) {
    final seen = <String>{};
    final keys = [
      for (final h in hits)
        if (seen.add('${h.documentId}\u0000${h.sequence}')) (documentId: h.documentId, sequence: h.sequence)
    ];
    final rows = await paragraphRows(store, keys, documentIds: documentIds);
    final byKey = <String, List<Map<String, Object?>>>{};
    for (final r in rows) {
      byKey.putIfAbsent('${r['document_id']}\u0000${r['sequence']}', () => []).add(r);
    }
    final ranked = <String>{};
    for (final h in hits) {
      final key = '${h.documentId}\u0000${h.sequence}';
      final firstTime = ranked.add(key);
      final group = byKey[key] ?? const [];
      final body = group.where((r) => (r['is_heading'] as int) == 0).toList();
      if (body.isEmpty) {
        if (firstTime && group.isNotEmpty) excluded++;
        continue;
      }
      final rank = ranked.length - 1;
      for (final r in body) {
        final text = r['body'] as String;
        final c = pool.add(
          segmentId: r['id'] as int,
          documentId: r['document_id'] as String,
          sequence: r['sequence'] as String,
          title: r['title'] as String,
          date: r['date_text'] as String,
          body: text,
          lexicalScore: bodyLexicalScore(query, text),
          finding: CandidateFinding(method: method, query: query, rank: rank, score: h.score),
        );
        if (c.cosine == null || h.score > c.cosine!) c.cosine = h.score;
      }
    }
  }
  final run = PoolRun(
      method: method,
      query: query,
      limit: limit,
      returned: hits.length,
      truncated: limit > 0 && hits.length >= limit,
      excludedHeadings: excluded,
      added: pool.length - before);
  pool.recordRun(run);
  return run;
}

/// What one `widen()` call did. Widening only ever adds candidates.
class WidenReport {
  WidenReport({required this.rounds, required this.listsWidened, required this.added, required this.stillTruncated, required this.atLimit});
  final int rounds, listsWidened, added;

  /// Lists that still hit their (new) cap after widening.
  final List<String> stillTruncated;

  /// Lists already at [maxListLimit]; they cannot be widened further.
  final List<String> atLimit;
  Map<String, Object?> toJson() => {
        'rounds': rounds,
        'listsWidened': listsWidened,
        'added': added,
        'stillTruncated': stillTruncated,
        'atLimit': atLimit,
      };
}

/// Multi-query search over one [CandidatePool] (IA-20).
///
/// Every query runs a body-only lexical list and, when a vector is available, an
/// exact semantic list. All lists merge into the same pool (reciprocal-rank order
/// is computed by `CandidatePool.ranked`); no list and no candidate is dropped by
/// score. `widen()` re-runs capped lists with a larger limit and only adds.
class PoolSearch {
  PoolSearch(
    this.store, {
    this.documentIds,
    this.vectorFor,
    this.lexicalLimit = 400,
    this.semanticLimit = 400,
    this.cacheMegabytes = 64,
    this.cancelled,
    this.maxQueries = 16,
    CandidatePool? pool,
  }) : pool = pool ?? CandidatePool();

  final LocalAiStore store;
  final CandidatePool pool;
  final List<String>? documentIds;
  final QueryVector? vectorFor;
  final int lexicalLimit, semanticLimit, cacheMegabytes, maxQueries;
  final bool Function()? cancelled;

  final _queries = <String>[];
  final _vectors = <String, List<double>>{};
  int? _revision;

  /// Application-owned execution checkpoint metadata (not model input).
  Map<String,Object?> executionCheckpoint() => {
    'queries':_queries,'vectors':_vectors,'revision':_revision,
  };
  void restoreExecutionCheckpoint(Map<String,dynamic> j) {
    if(_queries.isNotEmpty)throw StateError('لا تستبدل بحثًا جاريًا');
    _queries.addAll(List<String>.from(j['queries'] as List));
    for(final e in (j['vectors'] as Map).entries) {
      _vectors[e.key as String]=[for(final n in e.value as List)(n as num).toDouble()];
    }
    _revision=j['revision'] as int?;
  }
  /// Query texts that ran, in order.
  List<String> get queries => List.unmodifiable(_queries);

  Future<int> _currentRevision() async =>
      (await store.db.rawQuery('SELECT value FROM ai_corpus_revision WHERE id=1')).single['value'] as int;

  void _check() {
    if (cancelled?.call() == true) throw AiCancelled();
  }

  Future<void> _verifyRevision() async {
    if (_revision != null && await _currentRevision() != _revision) {
      throw StateError('تغيرت المكتبة أثناء جمع المرشحين؛ أعد المحاولة');
    }
  }

  /// Runs [query] (lexical, and semantic unless [semantic] is false). Repeating a
  /// query that already ran (same normalised text) is ignored and noted.
  Future<void> addQuery(String query, {bool semantic = true}) async {
    if (documentIds != null && documentIds!.isEmpty) return;
    _check();
    final norm = normalizeArabic(query).trim();
    if (norm.isEmpty) return;
    if (_queries.any((q) => normalizeArabic(q).trim() == norm)) {
      pool.notes.add('استعلام مكرر لم يُنفَّذ: $query');
      return;
    }
    if (_queries.length >= maxQueries) {
      pool.notes.add('بلغ عدد الاستعلامات الحد $maxQueries؛ لم يُنفَّذ: $query');
      return;
    }
    _revision ??= await _currentRevision();
    await _verifyRevision();
    _queries.add(query);
    await addLexicalBody(pool, store, query, documentIds: documentIds, limit: lexicalLimit);
    _check();
    if (store.ftsAvailable != true) {
      final note = 'FTS5 غير متاح؛ لا مرشحون لفظيون';
      if (!pool.notes.contains(note)) pool.notes.add(note);
    }
    if (!semantic) {
      await _verifyRevision();
      return;
    }
    final vector = vectorFor == null ? null : await vectorFor!(query);
    _check();
    if (vector == null) {
      final note = 'بلا متجه استعلام؛ لا مرشحون دلاليون';
      if (!pool.notes.contains(note)) pool.notes.add(note);
      return;
    }
    _vectors[query] = vector;
    final hits = await store.nearest(vector, limit: semanticLimit, documentIds: documentIds, cancelled: cancelled, cacheMegabytes: cacheMegabytes);
    _check();
    await addSemantic(pool, store, query, hits, documentIds: documentIds, limit: semanticLimit);
    _check();
    await _verifyRevision();
  }

  Future<void> addQueries(Iterable<String> texts, {bool semantic = true}) async {
    for (final q in texts) {
      await addQuery(q, semantic: semantic);
    }
    _check();
    await _verifyRevision();
  }

  /// Widens every list that reached its cap: limit × [factor] (never above
  /// [maxListLimit]), repeated up to [maxRounds] rounds, stopping early when a
  /// round adds no candidate or nothing is capped. Existing candidates and their
  /// findings are kept; the report says what is still capped.
  Future<WidenReport> widen({int factor = 4, int maxRounds = 1}) async {
    if (factor < 2) throw ArgumentError('معامل التوسيع يجب أن يكون 2 فأكثر');
    var rounds = 0, widened = 0;
    final startSize = pool.length;
    while (rounds < maxRounds) {
      final capped = [for (final r in pool.runs) if (r.truncated && r.limit < maxListLimit) r];
      if (capped.isEmpty) break;
      rounds++;
      final before = pool.length;
      for (final r in capped) {
        _check();
        final next = (r.limit * factor).clamp(r.limit + 1, maxListLimit);
        if (r.method == 'lexical-body') {
          await addLexicalBody(pool, store, r.query, documentIds: documentIds, limit: next, method: r.method);
        } else {
          final vector = _vectors[r.query];
          if (vector == null) continue;
          final hits = await store.nearest(vector, limit: next, documentIds: documentIds, cancelled: cancelled, cacheMegabytes: cacheMegabytes);
          _check();
          await addSemantic(pool, store, r.query, hits, documentIds: documentIds, limit: next, method: r.method);
        }
        widened++;
      }
      if (pool.length == before) break;
    }
    final added = pool.length - startSize;
    await _verifyRevision();
    String label(PoolRun r) => '${r.method}: ${r.query}';
    return WidenReport(
      rounds: rounds,
      listsWidened: widened,
      added: added,
      stillTruncated: [for (final r in pool.runs) if (r.truncated) label(r)],
      atLimit: [for (final r in pool.runs) if (r.truncated && r.limit >= maxListLimit) label(r)],
    );
  }
}

/// Single-question pool (IA-19 entry point, now a one-query [PoolSearch]).
Future<CandidatePool> buildCandidatePool(
  LocalAiStore store,
  String query, {
  List<double>? vector,
  List<String>? documentIds,
  int lexicalLimit = 400,
  int semanticLimit = 400,
  int cacheMegabytes = 64,
  bool Function()? cancelled,
}) async {
  final search = PoolSearch(store,
      documentIds: documentIds,
      vectorFor: vector == null ? null : (_) async => vector,
      lexicalLimit: lexicalLimit,
      semanticLimit: semanticLimit,
      cacheMegabytes: cacheMegabytes,
      cancelled: cancelled);
  await search.addQuery(query);
  return search.pool;
}

/// Multi-query pool: the question plus [variants] (human-written, scripted, or
/// from [focusQueries]); never headings, never model output unless the caller
/// supplies it. Returns the search so `widen()` can be called afterwards.
Future<PoolSearch> buildMultiQueryPool(
  LocalAiStore store,
  String question, {
  List<String> variants = const [],
  QueryVector? vectorFor,
  List<String>? documentIds,
  int lexicalLimit = 400,
  int semanticLimit = 400,
  int cacheMegabytes = 64,
  bool Function()? cancelled,
  int maxQueries = 16,
}) async {
  final search = PoolSearch(store,
      documentIds: documentIds,
      vectorFor: vectorFor,
      lexicalLimit: lexicalLimit,
      semanticLimit: semanticLimit,
      cacheMegabytes: cacheMegabytes,
      cancelled: cancelled,
      maxQueries: maxQueries);
  await search.addQueries([question, ...variants]);
  return search;
}

/// Deterministic, model-free query variants: the [maxQueries] rarest terms of the
/// question (by body document frequency in the FTS table), one per query, so a
/// paragraph that holds a rare word is not buried under paragraphs that repeat the
/// common words. Terms come from the question only, never from headings. Use with
/// `addQuery(term, semantic: false)`: a single word is a poor embedding query.
Future<List<String>> focusQueries(LocalAiStore store, String question, {int maxQueries = 3, List<String>? documentIds}) async {
  if (documentIds != null && documentIds.isEmpty) return const [];
  await store.ensureLexicalIndex();
  if (store.ftsAvailable != true) return const [];
  final scored = <({String term, int df})>[];
  for (final t in retrievalTerms(question)) {
    final match = bodyMatchExpression(t);
    if (match == null) continue;
    final n = (await store.db.rawQuery(
        'SELECT COUNT(*) n FROM ai_fts_v1 JOIN segments s ON s.id=ai_fts_v1.rowid WHERE ai_fts_v1 MATCH ? AND NOT ${headingClassSql('s', 't')}${scopeSql(documentIds)}',
        [match, ...scopeArgs(documentIds)])).single['n'] as int;
    if (n > 0) scored.add((term: t, df: n));
  }
  scored.sort((a, b) {
    final c = a.df.compareTo(b.df);
    return c == 0 ? a.term.compareTo(b.term) : c;
  });
  return [for (final e in scored.take(maxQueries)) e.term];
}

// ------------------------------------------------------------------ context

class NeighborParagraph {
  const NeighborParagraph(this.offset, this.segmentId, this.documentId, this.sequence, this.body);
  final int offset; // -1 previous, +1 next ...
  final int segmentId;
  final String documentId, sequence, body;
}

class PassageContext {
  const PassageContext({required this.heading, required this.neighbors});

  /// The nearest preceding heading of the same document: navigation context only.
  final String heading;
  final List<NeighborParagraph> neighbors;
}

/// Neighbouring body paragraphs (previous and next in reading order) and the
/// section heading, for passages whose meaning depends on their surroundings.
/// Heading-class rows are never returned as neighbours.
Future<PassageContext> passageContext(LocalAiStore store, Candidate candidate, {int radius = 1}) async {
  final rows = await store.db.rawQuery(
      'SELECT s.id,s.document_id,s.sequence,s.body,CASE WHEN ${headingClassSql('s', 't')} THEN 1 ELSE 0 END is_heading '
      'FROM segments s WHERE s.document_id=? ORDER BY CAST(s.sequence AS INTEGER),s.id',
      [candidate.documentId]);
  final bodies = <Map<String, Object?>>[];
  final seenSeq = <String>{};
  var heading = '', at = -1;
  for (final r in rows) {
    final seq = r['sequence'] as String;
    if ((r['is_heading'] as int) == 1) {
      if (at < 0) {
        final h = headingText(r['body'] as String);
        if (h.isNotEmpty) heading = h;
      }
      continue;
    }
    if (!seenSeq.add(seq)) continue;
    if (seq == candidate.sequence) at = bodies.length;
    bodies.add(r);
  }
  if (at < 0) return PassageContext(heading: heading, neighbors: const []);
  final out = <NeighborParagraph>[];
  for (var o = -radius; o <= radius; o++) {
    final i = at + o;
    if (o == 0 || i < 0 || i >= bodies.length) continue;
    final r = bodies[i];
    out.add(NeighborParagraph(o, r['id'] as int, r['document_id'] as String, r['sequence'] as String, r['body'] as String));
  }
  return PassageContext(heading: heading, neighbors: out);
}
