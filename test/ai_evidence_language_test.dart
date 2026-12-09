import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_source.dart';
import 'package:albaynat_true_rebuild/ai_evidence_identity.dart';
import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_answer_text_verifier.dart';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'package:albaynat_true_rebuild/ai_library_language.dart';
import 'package:albaynat_true_rebuild/ai_semantic_review.dart';
import 'package:albaynat_true_rebuild/ai_citation_view.dart';

const firstBody = 'لا تجب الصدقة إلا بشرط معتبر، والزكاة فريضة مالية.';
const secondBody = 'الصدقة تطوع في غير الواجب.';
AiSource source(int id, String body) => AiSource(
  segmentId: id,
  documentId: 'd',
  sequence: '1',
  title: 'عنوان للتعريف لا للإثبات',
  date: '2026',
  body: body,
  score: 1,
);
StructuredAnswer answer(
  List<AiSource> sources, {
  String text = firstBody,
  String kind = 'quote',
  List<int> refs = const [1],
}) => parseAnswerSegments(
  jsonEncode({
    'segments': [
      {'kind': kind, 'text': text, 'refs': refs},
    ],
  }),
  sources,
).answer!;
Map<String, dynamic> assessment(
  StructuredAnswer answer, {
  String status = 'supported',
  bool qualifiers = true,
  bool attribution = true,
}) => {
  'version': 1,
  'supports': [
    for (final s in answer.segments)
      for (final r in s.refs)
        {
          'segment': s.index,
          'reference': r.number,
          'status': status,
          'qualifiersPreserved': qualifiers,
          'attributionCorrect': attribution,
          'detail': 'حكم اصطناعي للفحص فقط وليس تقييم نموذج حقيقي',
        },
  ],
  'relations': [],
};
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late EvidenceIdentityStore identities;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT)',
    );
    await db.execute(
      'CREATE TABLE ai_corpus_revision(id INTEGER PRIMARY KEY,value INTEGER)',
    );
    await db.insert('ai_corpus_revision', {'id': 1, 'value': 0});
    await db.execute(
      'CREATE TABLE documents(id TEXT PRIMARY KEY,title TEXT,date_text TEXT)',
    );
    await db.insert('documents', {
      'id': 'd',
      'title': 'عنوان للتعريف لا للإثبات',
      'date_text': '2026',
    });
    await db.execute(
      'CREATE TABLE segments(id INTEGER PRIMARY KEY,document_id TEXT,sequence TEXT,body TEXT)',
    );
    for (final s in [source(1, firstBody), source(2, secondBody)]) {
      await db.insert('segments', {
        'id': s.segmentId,
        'document_id': s.documentId,
        'sequence': s.sequence,
        'body': s.body,
      });
    }
    identities = EvidenceIdentityStore(db);
  });
  tearDown(() async => db.close());
  test(
    'duplicate document/sequence rows keep exact row and body identities, no sequence substitution',
    () async {
      final captured = await identities.capture([
        source(2, secondBody),
        source(1, firstBody),
      ]);
      expect(captured[0].segmentId, 2);
      expect(captured[0].bodySha256, paragraphDigest(secondBody));
      expect(
        (await identities.resolve(captured[0])).status,
        CitationStatus.current,
      );
      final ref = SegmentRef.fromSource(1, captured[0]);
      expect(ref.resolve(captured.reversed.toList()).segmentId, 2);
      final ambiguous = AiSource(
        documentId: 'd',
        sequence: '1',
        title: '',
        body: '',
        score: 0,
      );
      expect(
        (await identities.resolve(ambiguous)).status,
        CitationStatus.ambiguous,
      );
      await expectLater(identities.capture([ambiguous]), throwsFormatException);
    },
  );
  test(
    'changed, deleted and other-library references never bind to a twin',
    () async {
      final captured = (await identities.capture([
        source(1, firstBody),
      ])).single;
      await db.update('segments', {'body': 'متن متغير'}, where: 'id=1');
      expect(
        (await identities.resolve(captured)).status,
        CitationStatus.changed,
      );
      await db.delete('segments', where: 'id=1');
      expect(
        (await identities.resolve(captured)).status,
        CitationStatus.missing,
      );
      final wrong = AiSource.fromJson({
        ...captured.toJson(),
        'libraryId': 'other',
      });
      expect(
        (await identities.resolve(wrong)).status,
        CitationStatus.otherLibrary,
      );
    },
  );
  test(
    'headings and a stale row/body pairing cannot become evidence',
    () async {
      await db.insert('segments', {
        'id': 3,
        'document_id': 'd',
        'sequence': '2',
        'body': '# عنوان فقط',
      });
      await expectLater(
        identities.capture([
          AiSource(
            segmentId: 3,
            documentId: 'd',
            sequence: '2',
            title: '',
            body: '# عنوان فقط',
            score: 0,
          ),
        ]),
        throwsFormatException,
      );
      await expectLater(
        identities.capture([source(2, firstBody)]),
        throwsFormatException,
      );
    },
  );
  test(
    'literal quotes retain exact UTF16 ranges and identity across persistence',
    () async {
      final sources = await identities.capture([source(1, firstBody)]);
      const quote = 'والزكاة فريضة مالية.';
      final checked = verifyAnswerText(answer(sources, text: quote), sources);
      expect(checked.failures, isEmpty);
      final ref = checked.answer.segments.single.refs.single;
      expect(
        sources.single.body.substring(ref.quoteStart!, ref.quoteEnd!),
        quote,
      );
      final stored = StructuredAnswer.decode(
        jsonEncode(checked.answer.toJson()),
      )!;
      final recovered = AiSource.fromJson(
        jsonDecode(jsonEncode(sources.single.toJson())) as Map<String, dynamic>,
      );
      expect(
        stored.segments.single.refs.single.resolve([recovered]).segmentId,
        1,
      );
      expect(stored.segments.single.refs.single.quoteStart, ref.quoteStart);
      expect(
        verifyAnswerText(
          answer(sources, text: 'الزكاة ليست فريضة'),
          sources,
        ).failures.single.code,
        SegmentFailureCode.quoteMismatch,
      );
    },
  );
  test(
    'legacy records never acquire identity or quote-match proof on decode',
    () async {
      const old = AiSource(
        documentId: 'd',
        sequence: '7',
        title: 'قديم',
        body: 'متن قديم',
        score: 0,
      );
      final decoded = AiSource.fromJson(old.toJson());
      expect(decoded.segmentId, isNull);
      expect(decoded.libraryId, isNull);
      final oldAnswer = StructuredAnswer.decode(
        jsonEncode(answer([old], text: old.body).toJson()),
      )!;
      expect(oldAnswer.segments.single.refs.single.segmentId, isNull);
      expect(oldAnswer.segments.single.quoteMatched, false);
    },
  );
  test(
    'programmatic checks reject wrong paragraph identity despite a valid citation number',
    () async {
      final sources = await identities.capture([
        source(1, firstBody),
        source(2, secondBody),
      ]);
      final structured = answer([sources[1]], text: secondBody);
      expect(
        verifyAnswerText(structured, [sources[0]]).failures.single.code,
        SegmentFailureCode.unknownRef,
      );
    },
  );
  test(
    'semantic review distinguishes unsupported/partial/unknown and never certifies meaning',
    () async {
      final sources = await identities.capture([source(1, firstBody)]);
      final draft = answer(sources, kind: 'paraphrase', text: firstBody);
      final good = parseSemanticAssessment(assessment(draft), draft);
      expect(good.passed, true);
      expect(good.data['semanticFidelityCertified'], false);
      for (final status in ['unsupported', 'partial', 'uncertain']) {
        final bad = parseSemanticAssessment(
          assessment(draft, status: status),
          draft,
        );
        expect(bad.passed, false);
        expect(bad.findings.single.reference, 1);
        expect(bad.findings.single.segment, 0);
      }
      expect(
        parseSemanticAssessment(
          assessment(draft, qualifiers: false),
          draft,
        ).findings.single.code,
        SegmentFailureCode.qualifierLost,
      );
      expect(
        parseSemanticAssessment(
          assessment(draft, attribution: false),
          draft,
        ).findings.single.code,
        SegmentFailureCode.attributionMismatch,
      );
      expect(
        () => parseSemanticAssessment({
          'version': 1,
          'supports': [],
          'relations': [],
        }, draft),
        throwsFormatException,
      );
      expect(
        () => parseReviewVerdict(
          '{"approved":true,"issues":[],"missingAxes":[]}',
          0,
          answer: draft,
          requireDetailed: true,
        ),
        throwsFormatException,
      );
    },
  );
  test(
    'conflicting and complementary evidence receive different explicit judgments',
    () async {
      final sources = await identities.capture([
        source(1, firstBody),
        source(2, secondBody),
      ]);
      final draft = answer(
        sources,
        kind: 'bridge',
        text: 'ربط تحليلي من بصائر',
        refs: [1, 2],
      );
      final data = assessment(draft);
      expect(() => parseSemanticAssessment(data, draft), throwsFormatException);
      data['relations'] = [
        {
          'left': 1,
          'right': 2,
          'type': 'conflicting',
          'handled': false,
          'detail': 'تعارض غير معالج في التجربة المبرمجة',
        },
      ];
      expect(
        parseSemanticAssessment(data, draft).findings.single.code,
        SegmentFailureCode.unresolvedConflict,
      );
      (data['relations'] as List).single['type'] = 'complementary';
      (data['relations'] as List).single['handled'] = true;
      expect(parseSemanticAssessment(data, draft).passed, true);
    },
  );
  test(
    'policy versions change only relevant projections and retain rollback history',
    () async {
      final store = LibraryLanguageStore(db);
      final base = await store.load();
      final text = 'الصدقة تطوع';
      final h = base.fingerprint(text);
      final unrelated = await store.save(
        LibraryLanguagePolicy(
          terms: [
            LibraryTerm(
              id: 'other',
              preferred: 'الزراعة',
              discouraged: ['لفظ زراعي'],
            ),
          ],
        ),
        expectedVersion: 0,
      );
      expect(unrelated.fingerprint(text), h);
      final relevant = await store.save(
        LibraryLanguagePolicy(
          terms: [
            ...unrelated.terms,
            LibraryTerm(
              id: 'charity',
              preferred: 'الصدقة',
              discouraged: ['لفظ قديم'],
            ),
          ],
        ),
        expectedVersion: unrelated.version,
      );
      expect(relevant.fingerprint(text), isNot(h));
      await store.activate(unrelated.version);
      expect((await store.load()).version, unrelated.version);
      await expectLater(store.save(base, expectedVersion: 0), throwsStateError);
    },
  );
  test(
    'language checks preserve quote wording and allow necessary attribution questions',
    () {
      final p = LibraryLanguagePolicy(
        terms: [
          LibraryTerm(
            id: 't',
            preferred: 'اللفظ المعتمد',
            discouraged: ['لفظ قديم'],
          ),
        ],
      );
      const sources = [
        AiSource(
          documentId: 'd',
          sequence: '1',
          title: '',
          body: 'لفظ قديم',
          score: 0,
        ),
      ];
      final quote = answer(sources, text: 'لفظ قديم');
      expect(p.check(quote, 'اشرح'), isEmpty);
      expect(quote.segments.single.text, 'لفظ قديم');
      expect(
        p
            .check(
              answer(sources, text: 'لفظ قديم', kind: 'paraphrase'),
              'اشرح',
            )
            .single
            .code,
        SegmentFailureCode.languagePolicy,
      );
      final external = answer(
        sources,
        text: 'النص يقول إن الصدقة تطوع',
        kind: 'paraphrase',
      );
      expect(p.check(external, 'اشرح'), isNotEmpty);
      expect(p.check(external, 'قارن مواقف المتحدثين'), isEmpty);
      final inference = answer(
        sources,
        text: 'قال المصدر إن الصدقة تطوع',
        kind: 'inference',
      );
      expect(
        verifyAnswerText(
          inference,
          sources,
        ).failures.any((f) => f.code == SegmentFailureCode.attributedAnalysis),
        true,
      );
    },
  );
  test(
    'body-derived candidates require explicit human acceptance with current evidence',
    () async {
      final store = LibraryLanguageStore(db);
      final before = await db.query('segments');
      final page = await store.propose();
      expect(page.rows, 2);
      expect((await store.load()).terms, isEmpty);
      final candidate = (await store.candidates()).first;
      final approved = await store.acceptCandidate(
        candidate['id'] as String,
        preferred: candidate['term'] as String,
      );
      expect(approved.terms.single.evidence.single.hasEvidenceIdentity, true);
      expect(await db.query('segments'), before);
    },
  );
  testWidgets(
    'citation UI opens the exact row and highlights the saved quote range',
    (t) async {
      final sources = await t.runAsync(
        () => identities.capture([source(2, secondBody)]),
      );
      final checked = verifyAnswerText(answer(sources!, text: 'تطوع'), sources);
      final cited = checked.answer.segments.single.refs.single.resolve(sources);
      final resolved = await t.runAsync(() => identities.resolve(cited));
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CitationParagraphView(resolution: resolved!, snapshot: cited),
          ),
        ),
      );
      expect(find.textContaining('صف الفقرة: 2'), findsOneWidget);
      final rich = t.widget<SelectableText>(
        find.byKey(const Key('citation-body')),
      );
      expect(rich.textSpan!.toPlainText(), secondBody);
      expect(
        rich.textSpan!.children!.whereType<TextSpan>().any(
          (s) => s.text == 'تطوع' && s.style?.backgroundColor != null,
        ),
        true,
      );
    },
  );
  test(
    'an uncited analytical transition still requires an explicit model assessment',
    () {
      final draft = answer(
        [source(1, firstBody)],
        kind: 'bridge',
        text: 'انتقال تحليلي',
        refs: [],
      );
      expect(
        () => parseSemanticAssessment({
          'version': 1,
          'supports': [],
          'relations': [],
        }, draft),
        throwsFormatException,
      );
      final data = {
        'version': 1,
        'supports': [
          {
            'segment': 0,
            'reference': 0,
            'status': 'supported',
            'qualifiersPreserved': true,
            'attributionCorrect': true,
            'detail': 'انتقال دون نسبة قول أو دعوى مصدرية',
          },
        ],
        'relations': [],
      };
      expect(parseSemanticAssessment(data, draft).passed, true);
    },
  );
  test(
    'quote ranges cannot cut a surrogate or highlight a different excerpt',
    () async {
      const body = 'مقدمة 😀 عبارة موثقة';
      await db.insert('segments', {
        'id': 3,
        'document_id': 'd',
        'sequence': '3',
        'body': body,
      });
      final captured = (await identities.capture([
        const AiSource(
          segmentId: 3,
          documentId: 'd',
          sequence: '3',
          title: '',
          body: body,
          score: 0,
        ),
      ])).single;
      final start = body.indexOf('عبارة');
      final good = AiSource.fromJson({
        ...captured.toJson(),
        'quoteStart': start,
        'quoteEnd': body.length,
        'quoteText': 'عبارة موثقة',
      });
      expect((await identities.resolve(good)).usable, true);
      final wrong = AiSource.fromJson({
        ...good.toJson(),
        'quoteText': 'نص مختلف',
      });
      expect((await identities.resolve(wrong)).status, CitationStatus.invalid);
      final split = AiSource.fromJson({
        ...captured.toJson(),
        'quoteStart': body.indexOf('😀') + 1,
        'quoteEnd': body.length,
      });
      expect((await identities.resolve(split)).status, CitationStatus.invalid);
    },
  );
  test('repeated identical quotes are matched but never assigned an invented occurrence',()async {
    const body='عبارة موثقة. عبارة موثقة.';await db.insert('segments',{'id':3,'document_id':'d','sequence':'3','body':body});
    final sources=await identities.capture([const AiSource(segmentId:3,documentId:'d',sequence:'3',title:'',body:body,score:0)]);
    final checked=verifyAnswerText(answer(sources,text:'عبارة موثقة.'),sources);
    expect(checked.failures,isEmpty);expect(checked.answer.segments.single.quoteMatched,true);
    expect(checked.answer.segments.single.refs.single.quoteStart,isNull);
    expect(literalQuoteRanges('عبارة موثقة.',body),hasLength(2));
  });

  test('legacy research excerpts retain the full parent digest and open the exact original row',()async {
    final parent=(await identities.capture([source(2,secondBody)])).single;
    final excerpt=AiSource.fromJson({...parent.toJson(),'body':'الصدقة تطوع','bodyIsExcerpt':true});
    expect(excerpt.bodySha256,paragraphDigest(secondBody));
    final resolved=await identities.resolve(excerpt);expect(resolved.usable,true);expect(resolved.source!.body,secondBody);
    expect(excerpt.referenceDescription,contains('مقتطف'));expect(excerpt.referenceDescription,contains(parent.bodySha256!));
    final altered=AiSource.fromJson({...excerpt.toJson(),'body':'مقتطف من فقرة أخرى'});expect((await identities.resolve(altered)).usable,false);
  });

}
