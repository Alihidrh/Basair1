import 'dart:io';
import 'dart:math' as math;
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart' show AiCancelled;
import 'package:albaynat_true_rebuild/local_ai_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('passageParts / readingBatches', () {
    test('parts rebuild the paragraph exactly, respect the budget and never split a surrogate pair', () {
      final body = List.generate(60, (i) => 'كلمة$i 😀 نص').join(' ');
      for (final budget in [1, 2, 7, 33, 100, body.length, body.length + 5]) {
        final parts = passageParts(body, budget);
        expect(parts.map((p) => p.text).join(), body, reason: 'budget $budget');
        expect(parts.first.start, 0);
        expect(parts.last.end, body.length);
        for (var i = 0; i < parts.length; i++) {
          expect(parts[i].index, i);
          expect(parts[i].count, parts.length);
          expect(parts[i].text, body.substring(parts[i].start, parts[i].end));
          if (i > 0) expect(parts[i].start, parts[i - 1].end);
          if (budget >= 2) expect(parts[i].text.length, lessThanOrEqualTo(budget), reason: 'budget $budget part $i');
          final t = parts[i].text;
          if (budget >= 2 && t.isNotEmpty) {
            expect(t.codeUnitAt(t.length - 1) >= 0xD800 && t.codeUnitAt(t.length - 1) <= 0xDBFF, isFalse);
          }
        }
      }
      expect(passageParts('', 10).single.text, '');
    });

    test('custom measure (token-like) is honoured', () {
      final body = 'a b c d e f g h i j k l m n o p';
      int words(String s) => s.trim().isEmpty ? 0 : s.trim().split(RegExp(r'\s+')).length;
      final parts = passageParts(body, 5, measure: words);
      expect(parts.map((p) => p.text).join(), body);
      expect(parts.every((p) => words(p.text) <= 5), isTrue);
    });

    test('batches cover the whole pool, stay within budget, and keep ids and paragraph numbers', () {
      final pool = CandidatePool();
      for (var i = 0; i < 25; i++) {
        pool.add(
          segmentId: i + 1,
          documentId: 'arabic:d${i % 3}',
          sequence: '${100 + i}',
          title: 't',
          date: '',
          body: 'فقرة رقم $i ${'نص ' * (i == 7 ? 400 : i * 3)}',
          lexicalScore: 0,
          finding: CandidateFinding(method: 'lexical-body', query: 'q', rank: i),
        );
      }
      final batches = pool.readingBatches(200);
      final seen = <int, StringBuffer>{};
      for (final b in batches) {
        expect(b.fold<int>(0, (a, x) => a + x.part.text.length), lessThanOrEqualTo(200));
        for (final item in b) {
          seen.putIfAbsent(item.candidate.segmentId, () => StringBuffer()).write(item.part.text);
          expect(item.candidate.sequence, '${100 + item.candidate.segmentId - 1}');
        }
      }
      expect(seen.length, 25);
      for (final c in pool.candidates) {
        expect(seen[c.segmentId].toString(), c.body, reason: 'segment ${c.segmentId} lost text');
      }
      expect(() => pool.readingBatches(3), throwsArgumentError);
    });

    test('identical text under the same paragraph number is merged, different text is not', () {
      final pool = CandidatePool();
      CandidateFinding f(int r) => CandidateFinding(method: 'lexical-body', query: 'q', rank: r);
      pool.add(segmentId: 1, documentId: 'a', sequence: '1', title: '', date: '', body: 'نصٌّ  واحد', lexicalScore: 0, finding: f(0));
      pool.add(segmentId: 2, documentId: 'a', sequence: '1', title: '', date: '', body: 'نص واحد', lexicalScore: 0, finding: f(1));
      pool.add(segmentId: 3, documentId: 'a', sequence: '1', title: '', date: '', body: 'نص مختلف تمامًا', lexicalScore: 0, finding: f(2));
      pool.add(segmentId: 3, documentId: 'a', sequence: '1', title: '', date: '', body: 'نص مختلف تمامًا', lexicalScore: 0, finding: f(3));
      expect(pool.length, 2);
      expect(pool.duplicatesMerged, 1);
      expect(pool.bySegment(2), same(pool.bySegment(1)));
      expect(pool.bySegment(1)!.duplicateSegmentIds, {2});
      // the same list (method+query) counts once in the merge and keeps its best rank
      expect(pool.bySegment(3)!.findings.length, 1);
      expect(pool.bySegment(3)!.findings.single.rank, 2);
      expect(pool.byPassage('a', '1').length, 2);
    });

    test('ranked is a reciprocal-rank order that removes nobody', () {
      final pool = CandidatePool();
      for (var i = 0; i < 5; i++) {
        pool.add(segmentId: i + 1, documentId: 'a', sequence: '$i', title: '', date: '', body: 'p$i', lexicalScore: 0,
            finding: CandidateFinding(method: 'lexical-body', query: 'q', rank: i));
      }
      pool.bySegment(5)!.findings.add(const CandidateFinding(method: 'semantic', query: 'q', rank: 0));
      final order = pool.ranked().map((c) => c.segmentId).toList();
      expect(order.length, 5);
      expect(order.first, 5); // found by two methods: 1/64+1/60 beats 1/60
      expect(order.sublist(1), [1, 2, 3, 4]);
    });

    test('heading predicate and match expression', () {
      expect(isHeadingText('#عنوان'), isTrue);
      expect(isHeadingText('\u200f  # عنوان'), isTrue);
      expect(isHeadingText('نص\n## عنوان فرعي'), isTrue);
      expect(isHeadingText('نص عادي فيه # في الوسط'), isFalse);
      expect(headingText('#باب الصلاة\nنص'), 'باب الصلاة');
      final m = bodyMatchExpression('ما هو الظلم؟')!;
      expect(m.startsWith('{body} : ('), isTrue);
      expect(m, contains('"ظلم"*'));
      // a conjunction/preposition glued to the question word does not hide the body spelling
      expect(bodyMatchExpression('والتمكين')!, contains('"تمكين"*'));
      expect(bodyMatchExpression('للمحتاجين')!, contains('"محتاجين"*'));
      expect(bodyMatchExpression('؟؟ !!'), isNull);
      expect(bodyMatchExpression('"; DROP TABLE x -- الظلم')!.contains(';'), isFalse);
    });
  });

  group('small scripted library', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    List<double> vec(double x) => [x, math.sqrt(1 - x * x), ...List.filled(1022, 0.0)];

    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('pool_');
      db = await LibraryDatabase.open(supportDirectory: root);
      await db.db.delete('segments');
      for (final c in ['pA', 'pB', 'pC']) {
        await db.saveDocument(code: c, title: c == 'pA' ? 'كتاب الرحمة والتكافل' : c == 'pB' ? 'صيانة المحرك' : 'العدل', subtitle: '', date: '', audio: '', video: '', categoryIds: {});
      }
      // Heading stored twice (#title + plain twin), as in the packaged library.
      await db.saveSegment('arabic:pA', sequence: '001', body: '#باب التكافل');
      await db.saveSegment('arabic:pA', sequence: '001', body: 'باب التكافل');
      await db.saveSegment('arabic:pA', sequence: '002', body: 'إطعام المحتاجين يحقق التضامن في المجتمع.');
      await db.saveSegment('arabic:pA', sequence: '003', body: 'وللمحتاجين حق في المال، والتكافل واجب.');
      await db.saveSegment('arabic:pA', sequence: '004', body: 'فقرة لا علاقة لها بالسؤال أبدًا.');
      await db.saveSegment('arabic:pB', sequence: '001', body: 'تغيير زيت السيارة والمحرك وضغط الإطارات.');
      await db.saveSegment('arabic:pC', sequence: '001', body: '#الظلم محرم');
      await db.saveSegment('arabic:pC', sequence: '001', body: 'الظلم محرم');
      await db.saveSegment('arabic:pC', sequence: '002', body: 'ومن ظلم الناس فقد ظلم نفسه.');
      store = LocalAiStore(db);
      await store.initialize();
      await store.ensureLexicalIndex();
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });

    Future<void> index(String id, String seq, double x) async {
      final r = (await store.pending(limit: 100)).firstWhere((r) => r['document_id'] == id && r['sequence'] == seq);
      await store.saveVectors(r, [r['body'] as String], [vec(x)]);
    }

    test('a word in the body finds the paragraph, inflected forms included', () async {
      final pool = await buildCandidatePool(store, 'المحتاجين');
      final seqs = pool.candidates.map((c) => c.sequence).toSet();
      expect(seqs, containsAll(['002', '003']));
      expect(pool.candidates.every((c) => c.foundBy('lexical-body')), isTrue);
      expect(pool.candidates.any((c) => c.body.startsWith('#')), isFalse);
      expect(pool.notes, contains('بلا متجه استعلام؛ لا مرشحون دلاليون'));
    });

    test('a word only in a heading is not evidence; it is counted, never returned', () async {
      final pool = await buildCandidatePool(store, 'باب');
      expect(pool.candidates, isEmpty);
      expect(pool.excludedHeadings, greaterThanOrEqualTo(2)); // heading row and its twin
      final pool2 = await buildCandidatePool(store, 'الظلم');
      expect(pool2.candidates.map((c) => c.sequence), ['002']); // 'ظلم' in body of 002 only
      expect(pool2.excludedHeadings, greaterThanOrEqualTo(2));
    });

    test('SQL heading class agrees with the Dart rule on every row of the small library', () async {
      final rows = await db.db.rawQuery(
          "SELECT s.id,s.document_id,s.sequence,s.body,CASE WHEN ${headingClassSql('s', 't')} THEN 1 ELSE 0 END h FROM segments s");
      final twins = <String, bool>{};
      for (final r in rows) {
        final k = '${r['document_id']}|${r['sequence']}';
        twins[k] = (twins[k] ?? false) || isHeadingText(r['body'] as String);
      }
      for (final r in rows) {
        expect(r['h'], twins['${r['document_id']}|${r['sequence']}']! ? 1 : 0, reason: '${r['id']} ${r['body']}');
      }
    });

    test('no candidate is dropped for low similarity or low rank; nothing is cut below the cap', () async {
      await index('arabic:pA', '002', 1);
      await index('arabic:pA', '003', .05);
      await index('arabic:pB', '001', .01); // nearly orthogonal: still must be reachable
      final hits = await store.nearest(vec(1), limit: 50);
      final pool = await buildCandidatePool(store, 'المحتاجين', vector: vec(1));
      for (final h in hits) {
        expect(pool.byPassage(h.documentId, h.sequence), isNotEmpty, reason: 'semantic hit ${h.documentId}/${h.sequence} dropped');
      }
      expect(pool.candidates.map((c) => c.sequence), containsAll(['001', '002', '003']));
      expect(pool.truncated, isFalse);
      final low = pool.byPassage('arabic:pB', '001').single;
      expect(low.cosine, lessThan(.25));
      expect(low.body, 'تغيير زيت السيارة والمحرك وضغط الإطارات.');
      final both = pool.byPassage('arabic:pA', '002').single;
      expect(both.foundBy('lexical-body') && both.foundBy('semantic'), isTrue);
      expect(both.cosine, closeTo(1, 1e-6));
      expect(pool.summary()['both'], greaterThanOrEqualTo(1));
      await store.clearIndex();
    });

    test('a semantic hit is resolved to the full body paragraph, headings are set aside', () async {
      await index('arabic:pC', '001', 1); // heading row (and twin text) get vectors
      final pool = await buildCandidatePool(store, 'سؤال بلا كلمات مطابقة zzz', vector: vec(1));
      expect(pool.candidates.any((c) => c.sequence == '001' && c.documentId == 'arabic:pC'), isFalse);
      expect(pool.excludedHeadings, greaterThanOrEqualTo(1));
      await store.clearIndex();
    });

    test('explicit empty scope gives an empty pool; a scope restricts both methods', () async {
      expect((await buildCandidatePool(store, 'المحتاجين', documentIds: [])).candidates, isEmpty);
      expect((await buildCandidatePool(store, 'المحتاجين', documentIds: ['arabic:pB'])).candidates, isEmpty);
      expect((await buildCandidatePool(store, 'المحتاجين', documentIds: ['arabic:pA'])).candidates, isNotEmpty);
    });

    test('the per-query cap is visible, not silent', () async {
      final pool = await buildCandidatePool(store, 'المحتاجين', lexicalLimit: 1);
      expect(pool.length, 1);
      expect(pool.truncated, isTrue);
      final wide = await buildCandidatePool(store, 'المحتاجين', lexicalLimit: 1000);
      expect(wide.truncated, isFalse);
      expect(wide.length, greaterThan(1));
    });

    test('context returns heading and body neighbours only', () async {
      final pool = await buildCandidatePool(store, 'المحتاجين');
      final c = pool.byPassage('arabic:pA', '002').single;
      final ctx = await passageContext(store, c);
      expect(ctx.heading, 'باب التكافل');
      expect(ctx.neighbors.map((n) => n.sequence), ['003']); // previous is the heading paragraph, skipped
      expect(ctx.neighbors.every((n) => !isHeadingText(n.body)), isTrue);
    });

    test('cancellation and library change are reported, the old FTS table is untouched', () async {
      await expectLater(buildCandidatePool(store, 'المحتاجين', cancelled: () => true), throwsA(isA<AiCancelled>()));
      final before = (await db.db.rawQuery('SELECT COUNT(*) n FROM ai_fts_v1')).single['n'];
      await buildCandidatePool(store, 'المحتاجين');
      expect((await db.db.rawQuery('SELECT COUNT(*) n FROM ai_fts_v1')).single['n'], before);
      expect((await db.db.rawQuery("SELECT value FROM local_meta WHERE key='ai_fts_v1_ready'")).single['value'], '1');
    });
  });

  group('IA-20 multi-query, RRF merge, widen (small scripted library)', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    List<double> vec(double x) => [x, math.sqrt(1 - x * x), ...List.filled(1022, 0.0)];

    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('pool_mq_');
      db = await LibraryDatabase.open(supportDirectory: root);
      await db.db.delete('segments');
      await db.saveDocument(code: 'mqA', title: 'كتاب', subtitle: '', date: '', audio: '', video: '', categoryIds: {});
      await db.saveDocument(code: 'mqB', title: 'كتاب آخر', subtitle: '', date: '', audio: '', video: '', categoryIds: {});
      // 30 paragraphs repeat the common word "العدل"; one paragraph holds a rare word only.
      for (var i = 1; i <= 30; i++) {
        await db.saveSegment('arabic:mqA', sequence: '${100 + i}', body: 'العدل أساس الملك وقيمة عليا رقم $i في المجتمع.');
      }
      await db.saveSegment('arabic:mqB', sequence: '001', body: 'القسط ميزان الحياة والإنصاف طريق السلامة.');
      await db.saveSegment('arabic:mqB', sequence: '002', body: 'العدل يمنع الاستبداد، وغرابة الصيغة هنا: التمكين.');
      await db.saveSegment('arabic:mqB', sequence: '003', body: '#العدل في عنوان');
      await db.saveSegment('arabic:mqB', sequence: '003', body: 'العدل في عنوان');
      store = LocalAiStore(db);
      await store.initialize();
      await store.ensureLexicalIndex();
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });
    setUp(() async => store.clearIndex());

    Future<void> index(String id, String seq, double x) async {
      final r = (await store.pending(limit: 100)).firstWhere((r) => r['document_id'] == id && r['sequence'] == seq);
      await store.saveVectors(r, [r['body'] as String], [vec(x)]);
    }

    test('a variant finds a paragraph the question alone does not reach, and nothing is lost', () async {
      final single = await buildCandidatePool(store, 'العدل', lexicalLimit: 5);
      expect(single.byPassage('arabic:mqB', '001'), isEmpty);
      final multi = await buildMultiQueryPool(store, 'العدل', variants: ['القسط والإنصاف'], lexicalLimit: 5);
      expect(multi.pool.byPassage('arabic:mqB', '001'), isNotEmpty);
      // every candidate the single-query pool had is still there
      for (final c in single.candidates) {
        expect(multi.pool.byPassage(c.documentId, c.sequence), isNotEmpty);
      }
      expect(multi.queries, ['العدل', 'القسط والإنصاف']);
      expect(multi.pool.runs.length, 2);
      expect(multi.pool.rawHits, greaterThanOrEqualTo(multi.pool.length));
    });

    test('provenance: a passage found by two queries has one candidate with two findings and keeps ids', () async {
      final s = await buildMultiQueryPool(store, 'العدل الاستبداد', variants: ['الاستبداد والتمكين'], lexicalLimit: 50);
      final c = s.pool.byPassage('arabic:mqB', '002').single;
      expect(c.findings.map((f) => f.query).toSet(), {'العدل الاستبداد', 'الاستبداد والتمكين'});
      expect(c.segmentId, greaterThan(0));
      expect(c.documentId, 'arabic:mqB');
      expect(c.sequence, '002');
      expect(c.body, 'العدل يمنع الاستبداد، وغرابة الصيغة هنا: التمكين.');
      // two lists agree -> the RRF merge ranks it above single-list paragraphs
      expect(s.pool.ranked().first.segmentId, c.segmentId);
      expect(s.pool.runs.every((r) => r.returned > 0), isTrue);
    });

    test('headings never enter through any query and are counted per list', () async {
      final s = await buildMultiQueryPool(store, 'العدل', variants: ['عنوان'], lexicalLimit: 500);
      expect(s.pool.candidates.any((c) => c.documentId == 'arabic:mqB' && c.sequence == '003'), isFalse);
      expect(s.pool.excludedHeadings, greaterThanOrEqualTo(2));
      expect(s.pool.run('lexical-body', 'عنوان')!.excludedHeadings, greaterThanOrEqualTo(2));
    });

    test('repeated or empty queries do not run twice; the query cap is reported', () async {
      final s = PoolSearch(store, maxQueries: 2);
      await s.addQueries(['العدل', 'العَدْلُ', '   ', 'القسط', 'الإنصاف']);
      expect(s.queries, ['العدل', 'القسط']);
      expect(s.pool.notes.any((n) => n.contains('مكرر')), isTrue);
      expect(s.pool.notes.any((n) => n.contains('بلغ عدد الاستعلامات')), isTrue);
    });

    test('semantic lists of several queries merge by paragraph; cosine keeps the highest, rank counts the paragraph once', () async {
      await index('arabic:mqB', '001', 1);
      await index('arabic:mqB', '002', .5);
      final vectors = {'سؤال أول': vec(1), 'سؤال ثان': vec(.5)};
      final s = await buildMultiQueryPool(store, 'سؤال أول', variants: ['سؤال ثان'], vectorFor: (q) async => vectors[q], semanticLimit: 50);
      final a = s.pool.byPassage('arabic:mqB', '001').single, b = s.pool.byPassage('arabic:mqB', '002').single;
      expect(a.findings.where((f) => f.method == 'semantic').length, 2);
      expect(a.cosine, closeTo(1, 1e-6));
      expect(b.cosine, greaterThan(.8));
      expect(s.pool.runs.where((r) => r.method == 'semantic').length, 2);
      for (final r in s.pool.runs.where((r) => r.method == 'semantic')) {
        expect(r.truncated, isFalse);
      }
    });

    test('a query without a vector still gets its lexical list and says so', () async {
      final s = await buildMultiQueryPool(store, 'العدل', vectorFor: (q) async => null, lexicalLimit: 5);
      expect(s.pool.length, 5);
      expect(s.pool.notes, contains('بلا متجه استعلام؛ لا مرشحون دلاليون'));
    });

    test('widen only adds: capped lists are re-run larger, old candidates and findings stay', () async {
      await index('arabic:mqB', '001', 1);
      final s = await buildMultiQueryPool(store, 'العدل', vectorFor: (q) async => vec(1), lexicalLimit: 4, semanticLimit: 1);
      expect(s.pool.truncated, isTrue);
      final beforeIds = s.pool.candidates.map((c) => c.segmentId).toSet();
      final beforeFindings = {for (final c in s.pool.candidates) c.segmentId: c.findings.length};
      final before = s.pool.length;
      final report = await s.widen(factor: 10);
      expect(s.pool.length, greaterThan(before));
      expect(report.added, s.pool.length - before);
      expect(report.listsWidened, greaterThanOrEqualTo(1));
      final afterIds = s.pool.candidates.map((c) => c.segmentId).toSet();
      expect(afterIds.containsAll(beforeIds), isTrue);
      for (final c in s.pool.candidates) {
        if (beforeFindings.containsKey(c.segmentId)) expect(c.findings.length, greaterThanOrEqualTo(beforeFindings[c.segmentId]!));
        // never the same list twice
        expect(c.findings.map((f) => '${f.method}|${f.query}').toSet().length, c.findings.length);
      }
      expect(s.pool.run('lexical-body', 'العدل')!.limit, 40);
      expect(report.stillTruncated, isEmpty);
      // nothing left capped: a second widen is a no-op
      final again = await s.widen();
      expect(again.rounds, 0);
      expect(again.added, 0);
    });

    test('widen stops at the hard ceiling and says which lists are still capped', () async {
      final s = PoolSearch(store, lexicalLimit: 1);
      await s.addQuery('العدل', semantic: false);
      final r = await s.widen(factor: 2, maxRounds: 3);
      expect(r.rounds, lessThanOrEqualTo(3));
      expect(s.pool.run('lexical-body', 'العدل')!.limit, lessThanOrEqualTo(maxListLimit));
      expect(() => s.widen(factor: 1), throwsArgumentError);
    });

    test('focusQueries picks the rarest question terms from body text only and never invents words', () async {
      final f = await focusQueries(store, 'ما العدل وما الاستبداد والتمكين؟', maxQueries: 2);
      expect(f.length, 2);
      expect(f.first, anyOf('تمكين', 'استبداد'));
      expect(f, isNot(contains('عدل'))); // common word ranks last
      expect(await focusQueries(store, 'العدل', documentIds: []), isEmpty);
      final s = PoolSearch(store);
      await s.addQuery('ما العدل وما الاستبداد والتمكين؟');
      for (final t in f) {
        await s.addQuery(t, semantic: false);
      }
      expect(s.pool.byPassage('arabic:mqB', '002'), isNotEmpty);
    });

    test('cancellation inside multi-query, a library change and an explicit empty scope', () async {
      var n = 0;
      await expectLater(buildMultiQueryPool(store, 'العدل', variants: ['القسط'], cancelled: () => ++n > 2), throwsA(isA<AiCancelled>()));
      final s = PoolSearch(store);
      await s.addQuery('العدل', semantic: false);
      await db.db.rawUpdate("UPDATE ai_corpus_revision SET value=value+1 WHERE id=1");
      await expectLater(s.addQuery('القسط', semantic: false), throwsStateError);
      await db.db.rawUpdate("UPDATE ai_corpus_revision SET value=value-1 WHERE id=1");
      final empty = await buildMultiQueryPool(store, 'العدل', variants: ['القسط'], documentIds: []);
      expect(empty.pool.length, 0);
      expect(empty.queries, isEmpty);
    });
  });

  group('packaged library', () {
    late Directory support;
    late LibraryDatabase library;
    late LocalAiStore store;
    setUpAll(() async {
      support = await Directory('.test-data').absolute.createTemp('pool_packaged_');
      library = await LibraryDatabase.open(supportDirectory: support);
      store = LocalAiStore(library);
      await store.initialize();
      await store.ensureLexicalIndex();
    });
    tearDownAll(() async {
      store.closeSearch();
      await library.close();
      await support.delete(recursive: true);
    });

    test('SQL heading class equals the Dart rule on every row', () async {
      final rows = await library.db.rawQuery(
          "SELECT s.document_id d,s.sequence q,s.body b,CASE WHEN ${headingClassSql('s', 't')} THEN 1 ELSE 0 END h FROM segments s");
      expect(rows.length, greaterThan(40000));
      final twins = <String, bool>{};
      for (final r in rows) {
        final k = '${r['d']}|${r['q']}';
        twins[k] = (twins[k] ?? false) || isHeadingText(r['b'] as String);
      }
      var wrong = 0, headings = 0;
      for (final r in rows) {
        final expected = twins['${r['d']}|${r['q']}']! ? 1 : 0;
        headings += r['h'] as int;
        if (r['h'] != expected) wrong++;
      }
      expect(wrong, 0);
      expect(headings, inInclusiveRange(10000, 11500));
    });

    test('pool for a real question holds only body paragraphs with full text and traceable ids', () async {
      final pool = await buildCandidatePool(store, 'حكم الظلم وتحريمه', lexicalLimit: 300);
      expect(pool.length, greaterThan(20));
      for (final c in pool.candidates) {
        expect(isHeadingText(c.body), isFalse, reason: '${c.documentId}/${c.sequence}');
        expect(c.segmentId, greaterThan(0));
        expect(c.findings, isNotEmpty);
      }
      final batches = pool.readingBatches(3000);
      expect(batches.expand((b) => b).map((i) => i.candidate.segmentId).toSet().length, pool.length);
    });
  });
}
