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
        'lexicalScore': lexicalScore,
        'duplicates': duplicateSegmentIds.toList()..sort(),
        'findings': [for (final f in findings) f.toJson()],
      };
}

String _identity(String documentId, String sequence, String body) =>
    '$documentId\u0000$sequence\u0000${normalizeArabic(body).trim()}';

class CandidatePool {
  final _items = <String, Candidate>{};
  final _bySegment = <int, Candidate>{};
  final notes = <String>[];

  /// Heading-class rows that matched but were set aside as organisational text.
  int excludedHeadings = 0;

  /// True when a method hit its explicit per-query cap, so more matches may exist.
  bool truncated = false;

  /// Real duplicates folded into an existing candidate.
  int duplicatesMerged = 0;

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
    final known = _bySegment[segmentId];
    if (known != null) {
      known.findings.add(finding);
      return known;
    }
    final identity = _identity(documentId, sequence, body);
    final twin = _items[identity];
    if (twin != null) {
      duplicatesMerged++;
      twin.duplicateSegmentIds.add(segmentId);
      _bySegment[segmentId] = twin;
      twin.findings.add(finding);
      return twin;
    }
    final c = Candidate(
        segmentId: segmentId, documentId: documentId, sequence: sequence, title: title, date: date, body: body, lexicalScore: lexicalScore)
      ..findings.add(finding);
    _items[identity] = c;
    _bySegment[segmentId] = c;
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
  List<List<PoolReadItem>> readingBatches(int budget, {int Function(String)? measure}) {
    if (budget < 16) throw ArgumentError('ميزانية الدفعة صغيرة جدًا');
    final size = measure ?? (String s) => s.length;
    final batches = <List<PoolReadItem>>[];
    var current = <PoolReadItem>[], used = 0;
    void flush() {
      if (current.isNotEmpty) batches.add(current);
      current = [];
      used = 0;
    }

    for (final c in ranked()) {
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
    for (final v in [t, 'ال$t', 'وال$t', 'بال$t', 'وبال$t', 'فال$t', 'كال$t', 'وكال$t', 'لل$t', 'ولل$t', 'و$t', 'ف$t', 'ب$t', 'ل$t']) {
      clauses.add('"$v"*');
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
      [match, ...args, limit.clamp(1, 5000)]);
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

/// Builds the pool for [query]: body-only lexical candidates plus, when a query
/// vector is supplied, exact semantic candidates resolved to their full body
/// paragraphs. Heading-class results are counted, not returned.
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
  final pool = CandidatePool();
  if (documentIds != null && documentIds.isEmpty) return pool;
  Future<int> revision() async => (await store.db.rawQuery('SELECT value FROM ai_corpus_revision WHERE id=1')).single['value'] as int;
  void check() {
    if (cancelled?.call() == true) throw AiCancelled();
  }

  final before = await revision();
  await addLexicalBody(pool, store, query, documentIds: documentIds, limit: lexicalLimit);
  check();
  if (store.ftsAvailable != true) pool.notes.add('FTS5 غير متاح؛ لا مرشحون لفظيون');
  if (vector != null) {
    final semantic = await store.nearest(vector, limit: semanticLimit, documentIds: documentIds, cancelled: cancelled, cacheMegabytes: cacheMegabytes);
    check();
    await addSemantic(pool, store, query, semantic, documentIds: documentIds, limit: semanticLimit);
  } else {
    pool.notes.add('بلا متجه استعلام؛ لا مرشحون دلاليون');
  }
  check();
  if (await revision() != before) throw StateError('تغيرت المكتبة أثناء جمع المرشحين؛ أعد المحاولة');
  return pool;
}

/// Adds body-only lexical candidates for [query] to [pool] (also the entry point
/// IA-20 uses once per query variant).
Future<void> addLexicalBody(CandidatePool pool, LocalAiStore store, String query,
    {List<String>? documentIds, int limit = 400, String method = 'lexical-body'}) async {
  final found = await bodyLexicalRows(store, query, documentIds: documentIds, limit: limit);
  pool.excludedHeadings += found.excludedHeadings;
  if (found.rows.length >= limit.clamp(1, 5000)) pool.truncated = true;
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
}

/// Adds semantic hits to [pool]. A semantic hit is a chunk; the candidate is the
/// full stored paragraph it came from. Hits on heading-class rows are counted in
/// `excludedHeadings`. Cosine is kept as cosine (never a probability).
Future<void> addSemantic(CandidatePool pool, LocalAiStore store, String query, List<AiSource> hits,
    {List<String>? documentIds, int limit = 400, String method = 'semantic'}) async {
  if (hits.length >= limit) pool.truncated = true;
  if (hits.isEmpty) return;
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
  final cosineByKey = <String, double>{};
  for (var rank = 0; rank < hits.length; rank++) {
    final h = hits[rank];
    final key = '${h.documentId}\u0000${h.sequence}';
    final group = byKey[key] ?? const [];
    final body = group.where((r) => (r['is_heading'] as int) == 0).toList();
    if (body.isEmpty) {
      if (group.isNotEmpty) pool.excludedHeadings++;
      continue;
    }
    if (cosineByKey[key] == null || h.score > cosineByKey[key]!) cosineByKey[key] = h.score;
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
