import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:albaynat_true_rebuild/ai_eval.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:flutter_test/flutter_test.dart';

AiSource src(String d, String s, {String title = 't', String body = 'b'}) =>
    AiSource(documentId: d, sequence: s, title: title, body: body, score: 0);

String k(String d, String s) => evalKey(d, s);

String question({String id = 'q1', String review = 'needs_owner_review', String origin = 'owner', String extra = ''}) =>
    '{"id":"$id","question":"سؤال","review":"$review","origin":"$origin",$extra"expected":[{"documentId":"arabic:1","sequence":"002"}]}';
String file(List<String> qs) => '{"schema":"$evalSchema","about":"x","questions":[${qs.join(',')}]}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('retrieval metrics', () {
    final rel = {k('d', '1'), k('d', '2')};
    test('perfect, partial and absent rankings give exact values', () {
      final perfect = computeRetrievalMetrics([k('d', '1'), k('d', '2'), k('d', '9')], rel);
      expect(perfect.recallAt[1], .5);
      expect(perfect.recallAt[3], 1);
      expect(perfect.mrr, 1);
      expect(perfect.ndcg10, closeTo(1, 1e-9));
      expect(perfect.missingRate, 0);
      expect(perfect.precisionAt[3], closeTo(2 / 3, 1e-9));
      final late = computeRetrievalMetrics([k('d', '9'), k('d', '8'), k('d', '2')], rel);
      expect(late.mrr, closeTo(1 / 3, 1e-9));
      expect(late.hitAt[1], 0);
      expect(late.hitAt[3], 1);
      expect(late.missingRate, .5);
      expect(late.ndcg10, lessThan(.5));
      final none = computeRetrievalMetrics([k('d', '9')], rel);
      expect(none.recallAt[50], 0);
      expect(none.mrr, 0);
      expect(none.missingRate, 1);
      expect(computeRetrievalMetrics([], rel).precisionAt[5], 0);
    });
    test('duplicate keys do not inflate recall or precision, and list length is not the score', () {
      final m = computeRetrievalMetrics([k('d', '1'), k('d', '1'), k('d', '1'), k('d', '2')], rel);
      expect(m.returned, 2);
      expect(m.recallAt[10], 1);
      // Returning 200 irrelevant passages around the evidence keeps recall but wrecks precision.
      final noisy = computeRetrievalMetrics([for (var i = 0; i < 200; i++) k('x', '$i'), k('d', '1'), k('d', '2')], rel);
      expect(noisy.recallAt[50], 0, reason: 'evidence beyond K is not credited');
      expect(noisy.missingRate, 0, reason: 'but it is not lost: it exists in the returned pool');
    });
    test('heading share and empty expectations', () {
      final m = computeRetrievalMetrics([k('h', '1'), k('d', '1')], rel, headingKeys: {k('h', '1')});
      expect(m.headingShareAt10, .5);
      expect(() => computeRetrievalMetrics([], {}), throwsArgumentError);
    });
  });

  group('reader and citation metrics', () {
    final rel = {'a', 'b', 'c'};
    test('reader loss is measured against what retrieval delivered', () {
      final m = computeReaderMetrics({'a', 'b', 'x', 'y'}, {'a', 'x'}, rel);
      expect(m.poolRecall, closeTo(2 / 3, 1e-9));
      expect(m.selectedRecall, closeTo(1 / 3, 1e-9));
      expect(m.lostByReader, 1);
      expect(m.selectedPrecision, .5);
      expect(m.f1, closeTo(.4, 1e-9));
      expect(computeReaderMetrics({'a'}, {}, rel).f1, 0);
    });
    test('citations: fabricated vs unsupported vs correct', () {
      final m = computeCitationMetrics(cited: {'a', 'x', 'zz'}, provided: {'a', 'b', 'x'}, relevant: rel);
      expect(m.fabricated, 1);
      expect(m.unsupported, 1);
      expect(m.precision, closeTo(1 / 3, 1e-9));
      expect(m.recall, closeTo(1 / 3, 1e-9));
      expect(m.clean, isFalse);
      final none = computeCitationMetrics(cited: {}, provided: {'a'}, relevant: rel);
      expect(none.precision, isNull, reason: 'no citations is not 100% precise');
      expect(none.clean, isTrue);
    });
  });

  group('question file rules', () {
    test('a model-suggested or auto draft cannot be approved without a named human reviewer', () {
      expect(() => EvalSet.parse(file([question(review: 'approved', origin: 'model_suggested')])), throwsFormatException);
      expect(() => EvalSet.parse(file([question(review: 'approved', origin: 'auto_from_heading')])), throwsFormatException);
      final ok = EvalSet.parse(file([question(review: 'approved', origin: 'auto_from_heading', extra: '"reviewedBy":"owner",')]));
      expect(ok.approved, hasLength(1));
      expect(EvalSet.parse(file([question(review: 'approved')])).approved, hasLength(1), reason: 'owner-written');
    });
    test('strict validation rejects malformed files', () {
      expect(() => EvalSet.parse('{"schema":"x","questions":[]}'), throwsFormatException);
      expect(() => EvalSet.parse(file([question(), question()])), throwsFormatException);
      expect(() => EvalSet.parse(file([question(review: 'maybe')])), throwsFormatException);
      expect(() => EvalSet.parse(file([question(origin: 'robot')])), throwsFormatException);
      expect(() => EvalSet.parse(file([question(extra: '"tags":["cat99"],')])), throwsFormatException);
      expect(() => EvalSet.parse(file(['{"id":"q","question":"س","expected":[]}'])), throwsFormatException);
      expect(() => EvalSet.parse(file(['{"id":"q","question":" ","expected":[{"documentId":"a","sequence":"1"}]}'])), throwsFormatException);
      expect(
          () => EvalSet.parse(file([
                '{"id":"q","question":"س","expected":[{"documentId":"a","sequence":"1"},{"documentId":"a","sequence":"1"}]}'
              ])),
          throwsFormatException);
    });
    test('round trip keeps ids, review state and human variants; coverage shows gaps', () {
      final set = EvalSet.parse(file([question(extra: '"tags":["cat02"],"variants":["صيغة أخرى"],')]));
      final again = EvalSet.parse(set.toJsonString());
      expect(again.questions.single.variants, ['صيغة أخرى']);
      expect(again.questions.single.review, 'needs_owner_review');
      expect(again.coverage()['cat02']!.drafts, 1);
      expect(again.coverage()['cat07']!.drafts + again.coverage()['cat07']!.approved, 0);
    });
  });

  group('identified human evidence', () {
    test('rejects incomplete identity and preserves a complete reviewed reference', () {
      final digest = 'a' * 64;
      final approved = file([
        '{"id":"verified","question":"س","review":"approved",'
        '"expectedKind":"identified_paragraphs","expected":[{"documentId":"d",'
        '"sequence":"1","segmentId":7,"bodySha256":"$digest",'
        '"libraryId":"library-A","libraryRevision":2,"evidenceVersion":1}]}',
      ]);
      final set = EvalSet.parse(approved);
      expect(EvalSet.parse(set.toJsonString()).approved.single.expected.single.segmentId, 7);
      expect(() => EvalSet.parse(approved.replaceFirst('"segmentId":7,', '')),
        throwsFormatException);
      expect(() => EvalSet.parse(approved.replaceFirst(digest, 'bad')),
        throwsFormatException);
    });

    test('human variants keep distinct rows with the same paragraph number', () async {
      final digest = 'a' * 64;
      final q = EvalQuestion(id:'q',question:'س',expectedKind:'identified_paragraphs',
        variants:const ['صيغة أخرى'], expected:[
          EvalExpected('d','1',segmentId:7,bodySha256:digest,
            libraryId:'library-A',libraryRevision:2,evidenceVersion:1),
        ]);
      final combined = evalWithVariants(EvalMethod('m','m',(question) async => [
        AiSource(documentId:'d',sequence:'1',title:'x',body:'x',score:1,
          segmentId: question.question == 'س' ? 7 : 8,
          bodySha256:digest,libraryId:'library-A',
          libraryRevision:2,evidenceVersion:1),
      ]));
      final found = await combined.run(q);
      expect(found.map((s) => s.segmentId), [7,8]);
    });

    test('same document and sequence with changed body or library gets no credit', () async {
      final digest = 'a' * 64;
      final set = EvalSet.parse(file([
        '{"id":"verified","question":"س","review":"approved",'
        '"expectedKind":"identified_paragraphs","expected":[{"documentId":"d",'
        '"sequence":"1","segmentId":7,"bodySha256":"$digest",'
        '"libraryId":"library-A","libraryRevision":2,"evidenceVersion":1}]}',
      ]));
      AiSource source(String bodyDigest, String libraryId) => AiSource(
        documentId:'d',sequence:'1',title:'x',body:'x',score:1,
        segmentId:7,bodySha256:bodyDigest,libraryId:libraryId,
        libraryRevision:2,evidenceVersion:1,
      );
      final reports = await EvalLab().compare(set.approved, [
        EvalMethod('match','هوية مطابقة', (_) async => [source(digest,'library-A')]),
        EvalMethod('changed','متن متغير', (_) async => [source('b' * 64,'library-A')]),
        EvalMethod('other','مكتبة أخرى', (_) async => [source(digest,'library-B')]),
      ]);
      expect(reports[0].recall(1), 1);
      expect(reports[1].recall(1), 0);
      expect(reports[2].recall(1), 0);
    });
  });

  group('lab runner', () {
    test('compares methods, records failures instead of hiding them, and labels simulated ones', () async {
      final set = EvalSet.parse(file([question(id: 'a'), question(id: 'b')]));
      final lab = EvalLab();
      final reports = await lab.compare(set.questions, [
        EvalMethod('good', 'جيد', (q) async => [src('arabic:1', '002')]),
        EvalMethod('bad', 'ضعيف', (q) async => [src('arabic:1', '009')], simulated: true),
        EvalMethod('boom', 'يفشل', (q) async => q.id == 'a' ? throw StateError('x') : [src('arabic:1', '002')]),
      ]);
      expect(reports[0].recall(1), 1);
      expect(reports[1].recall(10), 0);
      expect(reports[2].failed, 1);
      expect(reports[2].ok, hasLength(1));
      final md = evalReportMarkdown(set, reports);
      expect(md, contains('محاكاة'));
      expect(md, contains('لم يعتمدها المالك'), reason: 'drafts must be labelled as drafts');
      expect(md, contains('cat07'));
    });
    test('reader evaluation rejects a selection outside the pool it was given', () async {
      final set = EvalSet.parse(file([question()]));
      final lab = EvalLab();
      pool(EvalQuestion q) async => [src('arabic:1', '002'), src('arabic:1', '003')];
      final ok = await lab.evaluateReader(set.questions, pool, (q, p) async => {k('arabic:1', '002')});
      expect(ok['q1']!.selectedRecall, 1);
      expect(ok['q1']!.lostByReader, 0);
      expect(lab.evaluateReader(set.questions, pool, (q, p) async => {k('arabic:9', '001')}), throwsStateError);
    });
  });

  group('draft questions on the packaged library', () {
    late Directory support;
    late LibraryDatabase library;
    late LocalAiStore store;
    late EvalSet set;
    late Set<String> headingKeys;
    setUpAll(() async {
      support = await Directory('.test-data').absolute.createTemp('eval_');
      library = await LibraryDatabase.open(supportDirectory: support);
      store = LocalAiStore(library);
      await store.initialize();
      await store.ensureLexicalIndex();
      set = EvalSet.parse(await File('docs/eval/basair_eval_questions_draft.json').readAsString());
      headingKeys = await loadHeadingKeys(store);
    });
    tearDownAll(() async {
      store.closeSearch();
      await library.close();
      await support.delete(recursive: true);
    });

    test('file is a pure draft: nothing approved, nothing from a model, every category listed', () {
      expect(set.questions.length, greaterThanOrEqualTo(40));
      expect(set.approved, isEmpty);
      expect(set.questions.every((q) => q.review == 'needs_owner_review'), isTrue);
      expect(set.questions.every((q) => q.origin == 'auto_from_heading' || q.origin == 'hand_paraphrase_draft'), isTrue);
      expect(set.coverage().length, 16);
      expect(set.coverage()['cat02']!.drafts, greaterThan(0));
      expect(set.coverage()['cat03']!.drafts, greaterThan(0));
    });

    test('every expected passage exists in the library and is body text, never a heading', () async {
      for (final q in set.questions) {
        for (final e in q.expected) {
          final rows = await library.db.rawQuery(
              'SELECT body FROM segments WHERE document_id=? AND sequence=?', [e.documentId, e.sequence]);
          expect(rows, isNotEmpty, reason: '${q.id} ${e.key}');
          expect(headingKeys.contains(e.key), isFalse, reason: '${q.id} points at a heading: ${e.key}');
          expect(rows.every((r) => !(r['body'] as String).trimLeft().startsWith('#')), isTrue);
        }
      }
    });

    test('baseline: FTS-only retrieval on the packaged library (draft questions, no embeddings)', () async {
      final lab = EvalLab(headingKeys: headingKeys);
      final reports = await lab.compare(set.questions, [
        EvalMethod('fts', 'نصي FTS5 الحالي (bm25 عنوان×2)', (q) async {
          final rows = await store.lexicalCandidates(q.question, limit: 384);
          return [
            for (final r in rows)
              AiSource(
                  documentId: r['document_id'] as String,
                  sequence: r['sequence'] as String,
                  title: r['title'] as String,
                  body: r['body'] as String,
                  score: 0)
          ];
        }),
      ]);
      final r = reports.single;
      expect(r.failed, 0);
      expect(r.results, hasLength(set.questions.length));
      // Plumbing sanity only: the measured numbers are recorded, not asserted as quality.
      expect(r.recall(50), inInclusiveRange(0, 1));
      expect(r.meanReturned(), greaterThan(0));
      final out = Directory('build/eval')..createSync(recursive: true);
      File('${out.path}/baseline_fts.md').writeAsStringSync(evalReportMarkdown(set, reports, title: 'خط أساس IA-01: FTS5 فقط'));
      File('${out.path}/baseline_fts.json').writeAsStringSync(jsonEncode(r.toJson()));
    });
  });

  group('ready-made methods on a small scripted library (simulated vectors)', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    List<double> vec(double x) => [x, math.sqrt(1 - x * x), ...List.filled(1022, 0.0)];
    Future<void> index(String id, double x) async {
      final r = (await store.pending(limit: 100)).firstWhere((r) => r['document_id'] == id);
      await store.saveVectors(r, [r['body'] as String], [vec(x)]);
    }

    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('eval_methods_');
      db = await LibraryDatabase.open(supportDirectory: root);
      await db.db.delete('segments');
      for (final c in ['mA', 'mB', 'mC']) {
        await db.saveDocument(code: c, title: c == 'mA' ? 'ضوابط التكافل' : c == 'mB' ? 'صيانة المحرك' : 'بحث الاستدلال', subtitle: '', date: '', audio: '', video: '', categoryIds: {});
      }
      await db.saveSegment('arabic:mA', sequence: '001', body: 'التكافل وإطعام المحتاجين يحقق التضامن في المجتمع.');
      await db.saveSegment('arabic:mB', sequence: '001', body: 'تغيير زيت السيارة والمحرك وضغط الإطارات.');
      await db.saveSegment('arabic:mC', sequence: '001', body: 'تجربة فريدة في توثيق المقارنة العلمية.');
      store = LocalAiStore(db);
      await store.initialize();
      await index('arabic:mA', .4);
      await index('arabic:mB', 1);
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });

    EvalQuestion q(String text, String doc, {List<String> variants = const []}) => EvalQuestion(
        id: 'm', question: text, expected: [EvalExpected(doc, '001')], variants: variants);
    Future<List<double>?> v(String _) async => vec(1);

    test('lexical-only, semantic-only and hybrid expose different strengths', () async {
      final question = q('التكافل وإطعام المحتاجين', 'arabic:mA');
      final lab = EvalLab();
      final r = await lab.compare([question], [
        evalFtsMethod(store),
        evalSemanticMethod(store, v, simulated: true),
        evalHybridMethod(store, v, limit: 3, simulated: true),
      ]);
      expect(r[0].recall(1), 1, reason: 'lexical match is first');
      expect(r[1].recall(1), 0, reason: 'scripted vector prefers the irrelevant document');
      expect(r[2].recall(1), 1, reason: 'hybrid lifts the lexical match above the semantic distractor');
      expect(r[1].method.simulated, isTrue);
    });

    test('query variants (human-written) recover a passage the original wording misses', () async {
      final question = q('مساعدة الفقراء', 'arabic:mA', variants: ['إطعام المحتاجين']);
      final base = evalFtsMethod(store);
      final r = await EvalLab().compare([question], [base, evalWithVariants(base)]);
      expect(r[0].recall(10), 0);
      expect(r[1].recall(10), 1);
      expect(r[1].method.label, contains('صيغ بديلة'));
    });

    test('reranker as a gate loses evidence that the advisory mode keeps', () async {
      final backend = _ScriptedRerank({'التكافل': 0.1, 'السيارة': 0.9, 'فريدة': 0.5});
      final base = EvalMethod('pool', 'مجموعة', (q) async => [
            src('arabic:mB', '001', body: 'تغيير زيت السيارة'),
            src('arabic:mC', '001', body: 'تجربة فريدة'),
            src('arabic:mA', '001', body: 'التكافل وإطعام المحتاجين'),
          ]);
      final question = q('التكافل', 'arabic:mA');
      final r = await EvalLab().compare([question], [
        base,
        evalRerankedMethod(base, backend, keep: 1, simulated: true),
        evalRerankedMethod(base, backend, simulated: true),
      ]);
      expect(r[0].recall(1), 0, reason: 'the evidence sits last in the raw pool');
      expect(r[1].missingRate(), 1, reason: 'gate keeps 1 passage and discards the evidence');
      expect(r[2].missingRate(), 0, reason: 'advisory mode keeps the whole pool');
      expect(r[2].recall(3), 1);
    });
  });
}

class _ScriptedRerank implements AiBackend, AiRerankBackend {
  _ScriptedRerank(this.scores);
  final Map<String, double> scores;
  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) async => [
        for (var i = 0; i < documents.length; i++)
          AiRank(i, scores.entries.firstWhere((e) => documents[i].contains(e.key), orElse: () => const MapEntry('', 0)).value)
      ];
  @override
  Future<List<double>> embed(String text) => throw UnimplementedError();
  @override
  Future<String> complete(List<Map<String, String>> messages, {int maxTokens = 700}) => throw UnimplementedError();
  @override
  void cancel() {}
  @override
  Future<void> stop() async {}
}
