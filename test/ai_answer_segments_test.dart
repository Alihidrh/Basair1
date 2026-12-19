import 'dart:convert';
import 'dart:io';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';

import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_fidelity_policy.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart';
import 'package:albaynat_true_rebuild/answer_segments_view.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_chat.dart';
import 'package:albaynat_true_rebuild/local_ai_page.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart' show AiTokenBudgetBackend;
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_pipeline_integration_test.dart' show PipeAi, saveRegistry, clearMeta;
import 'ai_evidence_reader_test.dart' show localOp;
import 'ai_supplementary_search_test.dart' show seed, qc, small;
import 'ai_synthesis_test.dart' show cfg2;
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart' show EvidenceReaderSetup;
import 'package:albaynat_true_rebuild/ai_supplementary_search.dart';

/// IA-28 tests: the structured answer (AnswerSegment), the strict parser, the «غير موثقة» failure path, storage and the
/// rendering with the reference right after each segment.
///
/// Every model output here is SCRIPTED. These tests prove the structure, the parser, the state and the display; they do
/// NOT prove that a real Jais produces this format, that a «quote» segment is really verbatim (IA-30) or that a citation
/// is semantically right.

List<AiSource> three() => [
      const AiSource(documentId: 'arabic:d1', sequence: '003', title: 'مادة الزكاة', body: 'الزكاة فريضة مالية.', score: .9, date: '1448'),
      const AiSource(documentId: 'arabic:d2', sequence: '010', title: 'مادة الصدقة', body: 'الصدقة تطوع.', score: 0, date: '1447'),
      const AiSource(documentId: 'arabic:d1', sequence: '004', title: 'مادة الزكاة', body: 'تجب في أموال مخصوصة.', score: .8, date: '1448'),
    ];

String json(List<Map<String, Object?>> segments) => jsonEncode({'segments': segments});

class ChangingCorpusAi extends PipeAi {
  ChangingCorpusAi({required super.finalText, required this.change});
  final Future<void> Function() change;

  @override
  Future<String> completeAnalysis(List<Map<String, String>> messages, {int maxTokens = 1024, void Function(String)? onText}) async {
    final text = await super.completeAnalysis(messages, maxTokens: maxTokens, onText: onText);
    if (messages.last['content']!.contains('<library_data>')) await change();
    return text;
  }
}

class _BatchAnswerAi extends PipeAi {
  int batchCalls = 0;
  @override
  Future<String> completeAnalysis(List<Map<String, String>> messages,
      {int maxTokens = 1024, void Function(String)? onText}) async {
    final user = messages.last['content']!;
    if (!user.contains('اكتب مضامين هذا المحور')) {
      return super.completeAnalysis(messages, maxTokens: maxTokens, onText: onText);
    }
    batchCalls++;
    final matches = RegExp(r'^\[(\d+)\] (.+)$', multiLine: true).allMatches(user);
    return json([
      for (final match in matches)
        {'kind': 'paraphrase', 'text': match.group(2)!, 'refs': [int.parse(match.group(1)!)]},
    ]);
  }
}

class _WindowAnswerAi extends _BatchAnswerAi implements AiTokenBudgetBackend {
  final windows = <String>[];
  int oversized = 0;

  @override
  Future<int> contextTokens() async => 4096;

  @override
  Future<int> countText(String text) async => (text.length / 2).ceil();

  @override
  Future<int> countPromptTokens(List<Map<String, String>> messages) async {
    final user = messages.last['content']!;
    if (user.contains('اكتب مضامين هذا المحور') &&
        !user.contains('هذه نافذة من فقرة واحدة') &&
        RegExp(r'مخصوصة رقم 1$', multiLine: true).hasMatch(user)) {
      oversized++;
      return 4096;
    }
    return countText(messages.map((item) => item['content']!).join('\n'));
  }

  @override
  Future<String> completeAnalysis(List<Map<String, String>> messages,
      {int maxTokens = 1024, void Function(String)? onText}) async {
    final user = messages.last['content']!;
    if (user.contains('هذه نافذة من فقرة واحدة')) {
      windows.add(RegExp(r'<library_data>\n\[\d+\] (.*)\n</library_data>',
        dotAll: true).firstMatch(user)!.group(1)!);
    }
    return super.completeAnalysis(messages, maxTokens: maxTokens, onText: onText);
  }
}

class _CorrectingBatchAi extends _BatchAnswerAi {
  bool firstBroken = false;
  int repairs = 0;
  @override
  Future<String> completeAnalysis(List<Map<String, String>> messages,
      {int maxTokens = 1024, void Function(String)? onText}) async {
    final user = messages.last['content']!;
    if (user.contains('اكتب مضامين هذا المحور') && !firstBroken) {
      firstBroken = true;
      return '{"segments":[';
    }
    if (user.startsWith('{') && user.contains('"failure"') && user.contains('"sources"')) {
      repairs++;
      final data = jsonDecode(user) as Map<String, dynamic>;
      return json([
        for (final source in data['sources'] as List)
          {'kind': 'paraphrase', 'text': source['body'] as String, 'refs': [source['number'] as int]},
      ]);
    }
    return super.completeAnalysis(messages, maxTokens: maxTokens, onText: onText);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parser: the four kinds', () {
    test('1 a valid verbatim quote → one quote segment with its source identity copied from the provided source', () {
      final r = parseAnswerSegments(json([{'kind': 'quote', 'text': 'الزكاة فريضة مالية.', 'refs': [1]}]), three());
      expect(r.ok, isTrue);
      final s = r.answer!.segments.single;
      expect(s.kind, SegmentKind.quote);
      expect(s.plain, contains('لم تُفحص حرفيته'));
      expect(s.text, 'الزكاة فريضة مالية.');
      expect(s.index, 0);
      expect(s.refs.single.documentId, 'arabic:d1');
      expect(s.refs.single.sequence, '003');
      expect(s.refs.single.title, 'مادة الزكاة');
      expect(s.refs.single.number, 1);
      expect(r.answer!.documented, isTrue);
    });

    test('2 a valid paraphrase', () {
      final r = parseAnswerSegments(json([{'kind': 'paraphrase', 'text': 'تُفرض الزكاة على أموال معينة.', 'refs': [1]}]), three());
      expect(r.answer!.segments.single.kind, SegmentKind.paraphrase);
      expect(r.answer!.segments.single.kind.isQuotation, isFalse);
    });

    test('3 a bridge (no reference needed)', () {
      final r = parseAnswerSegments(json([{'kind': 'bridge', 'text': 'ومن هنا ننتقل إلى الصدقة.'}]), three());
      expect(r.ok, isTrue);
      final s = r.answer!.segments.single;
      expect(s.kind, SegmentKind.bridge);
      expect(s.refs, isEmpty);
      expect(s.kind.isQuotation, isFalse);
    });

    test('4 an inference (with or without a reference)', () {
      final a = parseAnswerSegments(json([{'kind': 'inference', 'text': 'يظهر أن الفرق في الإلزام.', 'refs': [1, 2]}]), three());
      final b = parseAnswerSegments(json([{'kind': 'inference', 'text': 'استنتاج عام.'}]), three());
      expect(a.answer!.segments.single.kind, SegmentKind.inference);
      expect(a.answer!.segments.single.refs.length, 2);
      expect(b.answer!.segments.single.refs, isEmpty);
      expect(b.answer!.documented, isTrue, reason: 'no citation required unless the caller asks for one');
    });

    test('5 an answer with the four kinds keeps the model order and 0-based indexes', () {
      final r = parseAnswerSegments(
          json([
            {'kind': 'quote', 'text': 'ق', 'refs': [1]},
            {'kind': 'bridge', 'text': 'ب'},
            {'kind': 'paraphrase', 'text': 'ص', 'refs': [2]},
            {'kind': 'inference', 'text': 'ن', 'refs': [1, 2]},
          ]),
          three(),
          requireCitation: true);
      expect(r.ok, isTrue);
      expect(r.answer!.segments.map((s) => s.kind), [SegmentKind.quote, SegmentKind.bridge, SegmentKind.paraphrase, SegmentKind.inference]);
      expect(r.answer!.segments.map((s) => s.index), [0, 1, 2, 3]);
      expect(r.answer!.segments.map((s) => s.text), ['ق', 'ب', 'ص', 'ن']);
    });

    test('6 several references on one segment keep their order and each one its own paragraph identity', () {
      final r = parseAnswerSegments(json([{'kind': 'paraphrase', 'text': 'x', 'refs': [3, 1, 2]}]), three());
      final refs = r.answer!.segments.single.refs;
      expect(refs.map((e) => e.number), [3, 1, 2]);
      expect([for (final e in refs) '${e.documentId}#${e.sequence}'], ['arabic:d1#004', 'arabic:d1#003', 'arabic:d2#010']);
    });

    test('the prompt example uses only references supplied with one source', () {
      final input = [three().first];
      final example = structuredAnswerInstruction(input.length).split('\n')[1];
      final result = parseAnswerSegments(example, input, requireCitation: true);
      expect(result.failure, isNull);
      expect(result.answer!.segments.map((segment) => segment.kind), SegmentKind.values);
      expect(result.answer!.segments.expand((segment) => segment.refs).map((ref) => ref.number), everyElement(1));
    });

    test('a complete answer above the former segment limit is not discarded', () {
      final result = parseAnswerSegments(
        json(List.generate(121, (i) => {'kind': 'paraphrase', 'text': 'مقطع رقم $i', 'refs': [1]})),
        [three().first],
        requireCitation: true,
      );
      expect(result.failure, isNull);
      expect(result.answer!.segments, hasLength(121));
      expect(result.answer!.segments.last.index, 120);
    });

    test('a JSON fence around the WHOLE output is accepted; text around the JSON is not', () {
      final body = json([{'kind': 'bridge', 'text': 'x'}]);
      expect(parseAnswerSegments('```json\n$body\n```', three()).ok, isTrue);
      expect(parseAnswerSegments('هذه إجابتي:\n$body', three()).failure!.code, SegmentFailureCode.notJson);
    });
  });

  group('parser: rejection (no repair, explicit reason)', () {
    SegmentFailureCode? code(String raw, {bool cite = false}) => parseAnswerSegments(raw, three(), requireCitation: cite).failure?.code;

    test('7 a reference that is not among the provided sources (0, 4, negative, non-integer, string) is rejected — never invented, never clamped', () {
      for (final bad in [0, 4, 99, -1]) {
        final r = parseAnswerSegments(json([{'kind': 'quote', 'text': 'x', 'refs': [bad]}]), three());
        expect(r.ok, isFalse, reason: '$bad');
        expect(r.failure!.code, SegmentFailureCode.unknownRef);
        expect(r.failure!.segment, 0);
      }
      expect(code(json([{'kind': 'quote', 'text': 'x', 'refs': [1.5]}])), SegmentFailureCode.badField);
      expect(code(json([{'kind': 'quote', 'text': 'x', 'refs': ['1']}])), SegmentFailureCode.badField);
      // a bad ref in the SECOND segment fails the whole answer and names that segment; the valid first one is not kept
      final r = parseAnswerSegments(json([{'kind': 'bridge', 'text': 'a'}, {'kind': 'paraphrase', 'text': 'b', 'refs': [7]}]), three());
      expect(r.answer, isNull);
      expect(r.failure!.segment, 1);
      expect(r.failure!.message, contains('المقطع 2'));
    });

    test('8 a missing required field (kind / text / refs of a quote or paraphrase) is rejected', () {
      expect(code(json([{'text': 'x', 'refs': [1]}])), SegmentFailureCode.missingField);
      expect(code(json([{'kind': 'bridge'}])), SegmentFailureCode.missingField);
      expect(code(json([{'kind': 'bridge', 'text': '   '}])), SegmentFailureCode.badField);
      expect(code(json([{'kind': 'quote', 'text': 'x'}])), SegmentFailureCode.missingRefs);
      expect(code(json([{'kind': 'paraphrase', 'text': 'x', 'refs': []}])), SegmentFailureCode.missingRefs);
      expect(code(json([{'kind': 'quote', 'text': 'x', 'refs': [1, 2]}])), SegmentFailureCode.badField, reason: 'a verbatim quote comes from ONE paragraph');
      expect(code(json([{'kind': 'bridge', 'text': 'x', 'refs': null}])), SegmentFailureCode.badField);
    });

    test('9 an unknown kind is rejected (case-sensitive; no guessing «Quote»/«اقتباس»/«summary»)', () {
      for (final k in ['summary', 'Quote', 'اقتباس', '', 'quote ']) {
        expect(code(json([{'kind': k, 'text': 'x', 'refs': [1]}])), SegmentFailureCode.unknownKind, reason: '«$k»');
      }
      expect(code(json([{'kind': 3, 'text': 'x'}])), SegmentFailureCode.badField);
      expect(code(json([{'kind': 'bridge', 'text': 'x', 'extra': 1}])), SegmentFailureCode.unknownField);
    });

    test('10 corrupt JSON, truncated JSON, unstructured text, wrong shape, empty → each rejected with its own explicit reason', () {
      expect(code('هذا نص حر وليس JSON [1]'), SegmentFailureCode.notJson);
      expect(code('{"segments":[{"kind":"bridge","text":"x"'), SegmentFailureCode.incomplete);
      expect(code('{"segments": [ {"kind": "bridge", "text": ] }'), SegmentFailureCode.notJson);
      expect(code(''), SegmentFailureCode.empty);
      expect(code('   \n'), SegmentFailureCode.empty);
      expect(code('[]'), SegmentFailureCode.wrongShape);
      expect(code('{"segments":"x"}'), SegmentFailureCode.wrongShape);
      expect(code('{"segments":[]}'), SegmentFailureCode.empty);
      expect(code('{"segments":["x"]}'), SegmentFailureCode.wrongShape);
      expect(code('{"answer":[]}'), SegmentFailureCode.unknownField);
      expect(code('{"segments":[{"kind":"bridge","text":"x"}],"note":1}'), SegmentFailureCode.unknownField);
      for (final raw in ['x', '{"segments":[{"kind":"bridge"', '[]']) {
        final r = parseAnswerSegments(raw, three());
        expect(r.ok, isFalse);
        expect(r.answer, isNull, reason: 'a failure never carries a half-accepted answer');
        expect(r.failure!.message, isNotEmpty);
      }
    });

    test('duplicate reference in one segment and «no citation anywhere» (when required) are rejected', () {
      expect(code(json([{'kind': 'paraphrase', 'text': 'x', 'refs': [1, 1]}])), SegmentFailureCode.duplicateRef);
      expect(code(json([{'kind': 'bridge', 'text': 'x'}, {'kind': 'inference', 'text': 'y'}]), cite: true), SegmentFailureCode.noCitation);
      expect(code(json([{'kind': 'bridge', 'text': 'x'}, {'kind': 'inference', 'text': 'y'}])), isNull);
    });

    test('a number the model writes in the text is only text: it is neither a reference nor checked as one', () {
      final r = parseAnswerSegments(json([{'kind': 'bridge', 'text': 'انظر [99]'}]), three());
      expect(r.ok, isTrue);
      expect(r.answer!.segments.single.refs, isEmpty);
    });
  });

  group('model: storage form', () {
    test('13a JSON round-trip keeps kind, order, text and every reference identity; a corrupt/foreign value decodes to null, never to invented segments', () {
      final a = parseAnswerSegments(
              json([
                {'kind': 'quote', 'text': 'ق', 'refs': [3]},
                {'kind': 'inference', 'text': 'ن', 'refs': [1, 2]},
              ]),
              three(),
              lead: 'تغطية')
          .answer!;
      final back = StructuredAnswer.decode(jsonEncode(a.toJson()))!;
      expect(back.documented, isTrue);
      expect(back.lead, 'تغطية');
      expect(back.segments.map((s) => s.kind), [SegmentKind.quote, SegmentKind.inference]);
      expect([for (final s in back.segments) for (final r in s.refs) '${r.documentId}#${r.sequence}#${r.number}'], ['arabic:d1#004#3', 'arabic:d1#003#1', 'arabic:d2#010#2']);
      for (final bad in [null, '', 'x', '{}', '{"version":2}', '{"version":1,"segments":[{"kind":"zzz","text":"x","refs":[],"i":0}],"status":"documented"}']) {
        expect(StructuredAnswer.decode(bad), isNull, reason: '$bad');
      }
      // a stored «documented» label cannot survive when the stored data says otherwise
      final lie = Map<String, dynamic>.from(a.toJson())..['segments'] = [];
      expect(StructuredAnswer.decode(jsonEncode(lie)), isNull);
    });

    test('13b a reference resolves to the full source by document id + sequence (not by position) and keeps the identity when the source list is gone', () {
      final r = parseAnswerSegments(json([{'kind': 'paraphrase', 'text': 'x', 'refs': [3]}]), three()).answer!.segments.single.refs.single;
      final shuffled = three().reversed.toList();
      expect(r.resolve(shuffled).body, 'تجب في أموال مخصوصة.');
      final orphan = r.resolve(const []);
      expect([orphan.documentId, orphan.sequence, orphan.title], ['arabic:d1', '004', 'مادة الزكاة']);
    });

    test('every kind has its own Arabic label and only the quote is a quotation; bridge and inference say they are not from the source', () {
      expect(SegmentKind.values.map((k) => k.label).toSet().length, 4);
      expect(SegmentKind.values.where((k) => k.isQuotation), [SegmentKind.quote]);
      expect(SegmentKind.bridge.provenance, contains('وليس من المصدر'));
      expect(SegmentKind.inference.provenance, contains('وليس من المصدر'));
      expect(SegmentKind.quote.provenance, contains('لم يُطابق بعد'), reason: 'Unverified and legacy quotes must not claim literal matching');
    });
  });

  group('view: reference right after its own segment', () {
    Future<void> show(WidgetTester t, StructuredAnswer a, List<AiSource> sources, void Function(AiSource)? onOpen) => t.pumpWidget(MaterialApp(
        home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(body: SingleChildScrollView(child: AnswerSegmentsView(answer: a, sources: sources, onOpen: onOpen))))));

    StructuredAnswer four() => parseAnswerSegments(
            json([
              {'kind': 'quote', 'text': 'الزكاة فريضة مالية.', 'refs': [1]},
              {'kind': 'bridge', 'text': 'ننتقل إلى الصدقة.'},
              {'kind': 'paraphrase', 'text': 'الصدقة تطوع.', 'refs': [2]},
              {'kind': 'inference', 'text': 'الفرق في الإلزام.', 'refs': [1, 2]},
            ]),
            three())
        .answer!;

    testWidgets('12 each reference is INSIDE its own segment block, below its text, in the right order; a segment without references has none; there is no detached list', (t) async {
      await show(t, four(), three(), (_) {});
      for (var i = 0; i < 4; i++) {
        expect(find.byKey(Key('seg-$i')), findsOneWidget);
      }
      // inside the right block
      expect(find.descendant(of: find.byKey(const Key('seg-0')), matching: find.byKey(const Key('seg-ref-0-1'))), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('seg-2')), matching: find.byKey(const Key('seg-ref-2-2'))), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('seg-3')), matching: find.byKey(const Key('seg-ref-3-1'))), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('seg-3')), matching: find.byKey(const Key('seg-ref-3-2'))), findsOneWidget);
      // the bridge has no reference chip at all
      expect(find.descendant(of: find.byKey(const Key('seg-1')), matching: find.byType(ActionChip)), findsNothing);
      // never in another segment's block
      expect(find.descendant(of: find.byKey(const Key('seg-0')), matching: find.byKey(const Key('seg-ref-2-2'))), findsNothing);
      expect(find.byType(ActionChip), findsNWidgets(4));
      // vertical order: each segment's text is above its own references and its references are above the next segment
      double top(String k) => t.getTopLeft(find.byKey(Key(k))).dy;
      expect(top('seg-text-0'), lessThan(top('seg-ref-0-1')));
      expect(top('seg-ref-0-1'), lessThan(top('seg-1')));
      expect(top('seg-1'), lessThan(top('seg-text-2')));
      expect(top('seg-text-2'), lessThan(top('seg-ref-2-2')));
      expect(top('seg-ref-2-2'), lessThan(top('seg-3')));
      expect(top('seg-text-3'), lessThan(top('seg-ref-3-1')));
    });

    testWidgets('the four kinds are visibly distinct (own label each); only the quote is wrapped in «» and a bridge/inference is never shown as a quotation', (t) async {
      await show(t, four(), three(), (_) {});
      final labels = [for (var i = 0; i < 4; i++) t.widget<Text>(find.byKey(Key('seg-kind-$i'))).data];
      expect(labels, [SegmentKind.quote.label, SegmentKind.bridge.label, SegmentKind.paraphrase.label, SegmentKind.inference.label]);
      expect(labels.toSet().length, 4);
      String text(int i) => t.widget<SelectableText>(find.byKey(Key('seg-text-$i'))).data!;
      expect(text(0), '«الزكاة فريضة مالية.»');
      expect(text(1), isNot(contains('«')));
      expect(text(2), isNot(contains('«')));
      expect(text(3), isNot(contains('«')));
      expect(find.textContaining('وليس من المصدر'), findsNWidgets(2), reason: 'bridge + inference say so');
      // the block colours differ
      Color? bar(int i) => ((t.widget<Container>(find.byKey(Key('seg-$i'))).decoration as BoxDecoration).border as BorderDirectional).start.color;
      expect({for (var i = 0; i < 4; i++) bar(i)}.length, 4);
    });

    testWidgets('13 tapping a reference opens EXACTLY that paragraph (document id + sequence + body), also for the second reference of one segment', (t) async {
      final opened = <AiSource>[];
      await show(t, four(), three(), opened.add);
      await t.tap(find.byKey(const Key('seg-ref-0-1')));
      await t.tap(find.byKey(const Key('seg-ref-3-2')));
      await t.tap(find.byKey(const Key('seg-ref-3-1')));
      expect([for (final s in opened) '${s.documentId}#${s.sequence}'], ['arabic:d1#003', 'arabic:d2#010', 'arabic:d1#003']);
      expect(opened.first.body, 'الزكاة فريضة مالية.');
    });

    testWidgets('a reference whose source list was lost still opens the paragraph by identity', (t) async {
      final opened = <AiSource>[];
      await show(t, four(), const [], opened.add);
      await t.tap(find.byKey(const Key('seg-ref-2-2')));
      expect([opened.single.documentId, opened.single.sequence], ['arabic:d2', '010']);
    });

    testWidgets('a failed structured answer renders NO segments, only the «غير موثقة» banner with the reason', (t) async {
      final failure = parseAnswerSegments('نص حر', three()).failure!;
      await show(t, StructuredAnswer(failure: failure), three(), (_) {});
      expect(find.byKey(const Key('seg-undocumented')), findsOneWidget);
      expect(find.textContaining('غير موثقة'), findsOneWidget);
      expect(find.textContaining('مخرجات غير منظمة'), findsOneWidget);
      expect(find.byKey(const Key('seg-0')), findsNothing);
      expect(find.byType(ActionChip), findsNothing);
    });
  });

  group('service + chat + page (scripted backend, real database)', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('seg_');
      db = await LibraryDatabase.open(supportDirectory: root);
      store = LocalAiStore(db);
      await store.initialize();
      await seed(db);
      await store.ensureLexicalIndex();
      await saveRegistry(db);
    });
    setUp(() async {
      await seed(db);
      await clearMeta(db);
      await saveRegistry(db); // the page loads the reader setup from the database, like the app
      await db.db.delete('ai_sessions');
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });

    LocalAiService svc(PipeAi ai, {bool structured = true, bool batches = false, int corrections = 0, AiOptions? options, PipelineProgress? progress, bool synth = true, SupplementaryConfig? supp, FidelityPolicy fidelity = FidelityPolicy.off}) => LocalAiService(store, ai,
        options: options ?? AiOptions(fidelity: fidelity),
        readerSetup: () async => EvidenceReaderSetup(operation: localOp(), planQuestion: false, config: small),
        supplementary: supp ?? const SupplementaryConfig(),
        synthesis: synth ? cfg2 : null,
        progress: progress,
        structuredAnswers: structured,enableBatchedAnswers:batches,review:structured?AnswerReviewConfig(maxCorrections:corrections):null);

    String answerJson() => json([
          {'kind': 'quote', 'text': 'الزكاة فريضة مالية مقدرة تجب في أموال مخصوصة', 'refs': [1]},
          {'kind': 'bridge', 'text': 'وبالمقابل نجد الصدقة.'},
          {'kind': 'paraphrase', 'text': 'تجب الزكاة في أموال مخصوصة.', 'refs': [1]},
          {'kind': 'inference', 'text': 'فالفرق في الإلزام.', 'refs': [1, 2, 3, 4, 5, 6]},
        ]);

    test('IA-12 opt-in drafts only shown global references and assembles all batches', () async {
      final ai = _BatchAnswerAi();
      final p = PipelineProgress()..start('analysis');
      final reply = await svc(ai, batches: true, progress: p)
          .answer(qc, mode: 'analysis');
      expect(reply.state, AnswerState.complete, reason: reply.text);
      expect(ai.batchCalls, greaterThan(1));
      expect(reply.structured!.documented, isTrue);
      expect(reply.structured!.segments.length, greaterThan(4));
      expect(p.stateOf(StageId.answer), StageState.done);
    });

    test('X4-07 drafts all windows of a measured oversized paragraph without approving coverage', () async {
      final ai = _WindowAnswerAi();
      final progress = PipelineProgress()..start('analysis');
      final service = svc(ai, batches: true, progress: progress);
      final reply = await service.answer(qc, mode: 'analysis',
          executionIdentity: 'fragment-window-fixture');
      const original = 'الزكاة فريضة مالية مقدرة تجب في أموال مخصوصة رقم 1';
      expect(ai.oversized, greaterThan(0));
      expect(ai.windows, hasLength(2));
      expect(ai.windows.join(), original);
      expect(reply.sources.singleWhere((source) => source.body == original).hasEvidenceIdentity, isTrue);
      expect(reply.state, AnswerState.partial, reason: reply.text);
      expect(reply.text, contains('لم يُتحقق من تغطية مضامينها مجتمعة'));
      final metrics = progress.stage(StageId.answer)!.measurements;
      expect(metrics['draftWindows'], 2);
      expect(metrics['windowsContributingSegments'], 2);
      expect(metrics['windowsWithoutEvidence'], 0);
      expect(metrics['windowSemanticCoverageCertified'], isFalse);
      final execution = await service.exportExecution(includeArtifacts: true);
      final row = (execution['artifacts']! as List).cast<Map>().singleWhere(
        (row) => row['stage'] == 'answer',
      );
      final saved = jsonDecode(row['output'] as String) as Map;
      expect(saved['fragmented'], isTrue);
      final windows = (saved['windowAudit']! as List).cast<Map>();
      expect(windows, hasLength(2));
      expect(windows.first['start'], 0);
      expect(windows.first['end'], windows.last['start']);
      expect(windows.last['end'], original.length);
      expect(jsonEncode(windows), isNot(contains(original)));
    });

    test('IA-12 corrects one malformed batch and preserves the other batch outputs', () async {
      final ai = _CorrectingBatchAi();
      final p = PipelineProgress()..start('analysis');
      final reply = await svc(ai, batches: true, corrections: 1, progress: p)
          .answer(qc, mode: 'analysis');
      expect(reply.state, AnswerState.complete, reason: reply.text);
      expect(ai.repairs, 1);
      expect(ai.batchCalls, greaterThanOrEqualTo(1));
      expect(p.stateOf(StageId.correct), StageState.done);
    });

    test('IA-12 refuses a malformed batch when the correction budget is zero', () async {
      final ai = _CorrectingBatchAi();
      final reply = await svc(ai, batches: true, corrections: 0)
          .answer(qc, mode: 'analysis');
      expect(reply.state.approved, isFalse);
      expect(ai.repairs, 0);
      expect(reply.sources, isNotEmpty);
    });

    test('IA-12 preserves usable evidence outside a single prompt in the batch source list', () async {
      final ai = _BatchAnswerAi();
      final p = PipelineProgress()..start('analysis');
      final reply = await svc(ai, batches: true, progress: p,
          options: const AiOptions(profile: 'fast', runtimeContext: 1600, analysisTokens: 256))
          .answer(qc, mode: 'analysis');
      expect(reply.sources.length, greaterThan(4), reason: reply.coverage);
      expect(reply.coverage, contains('أُضيفت كاملةً إلى خطة الصياغة على دفعات'));
      // Review may approve only when its own budget and gates really pass.
      expect(reply.coverage, contains('قراءة الأدلة'));
    });

    test('service: a valid structured reply is complete, carries the segments with the paragraph identity of the sources the PROMPT numbered, and the prompt asks for the format', () async {
      final ai = PipeAi(finalText: answerJson());
      final p = PipelineProgress()..start('reasoning');
      final reply = await svc(ai, progress: p).answer(qc, mode: 'reasoning');
      expect(reply.state, AnswerState.complete,reason:reply.text);
      expect(reply.structured!.documented, isTrue);
      expect(reply.structured!.segments.map((s) => s.kind), SegmentKind.values.length == 4 ? [SegmentKind.quote, SegmentKind.bridge, SegmentKind.paraphrase, SegmentKind.inference] : []);
      for (final s in reply.structured!.segments) {
        for (final r in s.refs) {
          final src = reply.sources[r.number - 1];
          expect([r.documentId, r.sequence], [src.documentId, src.sequence], reason: 'the reference is the paragraph the prompt called [${r.number}]');
        }
      }
      expect(ai.finalPrompts.single.first['content'], contains('"segments"'));
      expect(ai.finalPrompts.single.first['content'], isNot(contains('استشهد فقط بأرقام')));
      expect(p.stateOf(StageId.verify), StageState.done);
      expect(p.stateOf(StageId.result), StageState.done);
      expect(reply.text, contains('اقتباس مطابق حرفيًا'));
      expect(reply.sources, isNotEmpty);
    });

    test('11 service: unstructured output / corrupt JSON / a reference outside the prompt\'s sources → «غير موثقة»: not complete, verify stage failed, raw text + sources + evidence kept, no segments', () async {
      for (final raw in ['تحليل موثق [1]', '{"segments":[{"kind":"bridge","text":"x"', json([{'kind': 'quote', 'text': 'x', 'refs': [99]}]), json([{'kind': 'zzz', 'text': 'x'}])]) {
        final ai = PipeAi(finalText: raw);
        final p = PipelineProgress()..start('analysis');
        final reply = await svc(ai, progress: p).answer(qc, mode: 'analysis');
        expect(reply.state, AnswerState.undocumented, reason: raw);
        expect(reply.incomplete, isTrue);
        expect(reply.state.approved, isFalse);
        expect(reply.structured!.documented, isFalse);
        expect(reply.structured!.segments, isEmpty);
        expect(reply.structured!.failure, isNotNull);
        expect(reply.text, contains('غير موثقة'));
        expect(reply.text, contains(raw), reason: 'the raw model text is kept for review');
        expect(reply.sources, isNotEmpty, reason: 'evidence and references are kept');
        expect(reply.reading, isNotNull);
        expect(p.stateOf(StageId.verify), StageState.failed);
        expect(p.stateOf(StageId.result), StageState.partial);
        expect(p.stage(StageId.result)!.detail, contains('غير موثقة'));
      }
    });

    test('IA-30 hard text failures are undocumented and preserve evidence', () async {
      for (final sample in <(List<Map<String, Object?>>, SegmentFailureCode)>[
        ([{'kind': 'quote', 'text': 'نص مختلق', 'refs': [1]}], SegmentFailureCode.quoteMismatch),
        ([{'kind': 'bridge', 'text': 'وأكد السيد القائد أن هذا الربط صحيح.', 'refs': [1]}], SegmentFailureCode.attributedAnalysis),
        ([{'kind': 'bridge', 'text': 'ربط محايد', 'refs': [1]}, {'kind': 'inference', 'text': 'استنتاج بلا سند.'}], SegmentFailureCode.missingInferenceRefs),
      ]) {
        final raw = json(sample.$1);
        final p = PipelineProgress()..start('reasoning');
        final reply = await svc(PipeAi(finalText: raw), progress: p).answer(qc, mode: 'reasoning');
        expect(reply.state, AnswerState.undocumented);
        expect(reply.structured!.failure!.code, sample.$2);
        expect(reply.structured!.segments, isEmpty);
        expect(reply.sources, isNotEmpty);
        expect(reply.text, contains(raw));
        expect(p.stateOf(StageId.verify), StageState.failed);
      }
    });

    test('IA-30 does not approve a quote from a corpus changed during generation', () async {
      final ai = ChangingCorpusAi(finalText: answerJson(), change: () async {
        await db.db.rawUpdate('UPDATE ai_corpus_revision SET value=value+1 WHERE id=1');
      });
      final reply = await svc(ai).answer(qc, mode: 'reasoning');
      expect(reply.state, AnswerState.undocumented);
      expect(reply.structured!.failure!.code, SegmentFailureCode.corpusChanged);
      expect(reply.sources, isNotEmpty);
    });

    test('IA-30 low paraphrase coverage is partial, not accepted as complete', () async {
      final p = PipelineProgress()..start('reasoning');
      final body = json([{'kind': 'paraphrase', 'text': 'عبرت الطيور المحيط البعيد.', 'refs': [1]}]);
      final reply = await svc(PipeAi(finalText: body), progress: p).answer(qc, mode: 'reasoning');
      expect(reply.state, AnswerState.partial);
      expect(reply.structured!.lead, contains('التغطية اللفظية'));
      expect(p.stateOf(StageId.verify), StageState.partial);
    });

    test('IA-29 switches verification outcome and reaches reader, map, and final answer', () async {
      final raw = answerJson();
      final organized = PipeAi(finalText: raw);
      final ok = await svc(organized, fidelity: FidelityPolicy.organized).answer(qc, mode: 'reasoning');
      expect(ok.state, AnswerState.complete,reason:ok.text);
      final faithful = PipeAi(finalText: raw);
      final progress = PipelineProgress()..start('reasoning');
      final refused = await svc(faithful, fidelity: FidelityPolicy.faithful, progress: progress).answer(qc, mode: 'reasoning');
      expect(refused.structured!.failure!.code, SegmentFailureCode.fidelityPolicy);
      expect(refused.state, AnswerState.undocumented, reason: 'the same otherwise valid inference is rejected in faithful transfer');
      expect(progress.stateOf(StageId.verify), StageState.failed);
      final systemPrompts = faithful.allPrompts.map((messages) => messages.first['content']!);
      expect(systemPrompts.any((text) => text.contains(FidelityPolicy.faithful.readerRule)), isTrue);
      expect(systemPrompts.any((text) => text.contains(FidelityPolicy.faithful.synthesisRule)), isTrue);
      expect(faithful.finalPrompts.single.first['content'], contains(FidelityPolicy.faithful.answerRule));
    });

    test('IA-29 expanded quotation does not accept paraphrase alone', () async {
      final raw = json([{'kind': 'paraphrase', 'text': 'تجب الزكاة في أموال مخصوصة.', 'refs': [1]}]);
      final refused = await svc(PipeAi(finalText: raw), fidelity: FidelityPolicy.expandedQuotes).answer(qc, mode: 'analysis');
      expect(refused.structured!.failure!.code, SegmentFailureCode.fidelityPolicy);
      final accepted = await svc(PipeAi(finalText: answerJson()), fidelity: FidelityPolicy.expandedQuotes).answer(qc, mode: 'analysis');
      expect(accepted.structured!.segments.first.quoteMatched, isTrue);
    });

    test('a structured answer with a partial synthesis is documented in structure but still «partial», never complete', () async {
      final ai = PipeAi(finalText: answerJson());
      final p = PipelineProgress()..start('analysis');
      final reply = await svc(ai, progress: p, synth: false).answer(qc, mode: 'analysis');
      expect(reply.structured!.documented, isTrue);
      expect(reply.state, AnswerState.partial);
      expect(p.stateOf(StageId.verify), StageState.partial);
    });

    test('14 quick chat, free chat and semantic list never use the structured format, even with structuredAnswers on; the IA-27 numeric-citation rules are unchanged', () async {
      final ai = PipeAi()..output = 'جواب [1]';
      final quick = await svc(ai).answer(qc);
      expect(quick.structured, isNull);
      expect(quick.state, AnswerState.complete);
      expect(quick.text, contains('جواب [1]'));
      expect(ai.allPrompts.any((m) => m.first['content']!.contains('"segments"')), isFalse);
      final bad = await svc(PipeAi()..output = 'جواب [999]').answer(qc);
      expect(bad.state, AnswerState.unverified);
      expect(bad.structured, isNull);
      final free = await svc(PipeAi()..output = 'ردّ').answer('مرحبا', mode: 'free');
      expect(free.structured, isNull);
      expect(free.text, 'ردّ');
      final sem = await svc(PipeAi()).answer(qc, mode: 'semantic');
      expect(sem.structured, isNull);
    });

    test('14b raw analysis preserves its text but remains partial without semantic review', () async {
      final ai = PipeAi(); // 'تحليل موثق [1]'
      final reply = await svc(ai, structured: false, synth: true, supp: const SupplementaryConfig()).answer(qc, mode: 'reasoning');
      expect(reply.structured, isNull);
      expect(reply.state, AnswerState.partial,reason:'numeric checks alone do not approve research');
      expect(reply.text, contains('تحليل موثق [1]'));
      expect(ai.finalPrompts.single.first['content'], contains('استشهد فقط بأرقام'));
    });

    test('chat: a documented structured reply is stored as «assistant» WITH its segments; an «غير موثقة» one as «assistant_partial» with the marker, the failure and the sources; neither loses data', () async {
      final ok = svc(PipeAi(finalText: answerJson()));
      int? id;
      await LocalAiChat(store, ok).send(qc, mode: 'reasoning', onAccepted: (v) => id = v);
      var rows = await store.messages(id!);
      expect(rows.last['role'], 'assistant');
      final stored = StructuredAnswer.decode(rows.last['structured'])!;
      expect(stored.documented, isTrue);
      expect(stored.segments.length, 4);
      expect(LocalAiService.messageSources(rows.last['sources']), isNotEmpty);
      expect(rows.first['structured'], isNull, reason: 'the user row has none');

      final badSvc = svc(PipeAi(finalText: 'نص حر بلا بنية'));
      await LocalAiChat(store, badSvc).send(qc, session: id, mode: 'analysis');
      rows = await store.messages(id!);
      expect(rows.last['role'], 'assistant_partial');
      expect(rows.last['content'].toString(), startsWith(AnswerState.undocumented.chatPrefix!));
      expect(rows.last['content'].toString(), contains('نص حر بلا بنية'));
      final failed = StructuredAnswer.decode(rows.last['structured'])!;
      expect(failed.documented, isFalse);
      expect(failed.failure!.code, SegmentFailureCode.notJson);
      expect(LocalAiService.messageSources(rows.last['sources']), isNotEmpty);
      // the undocumented turn is not reused as assistant history; the documented one is
      final history = [for (final r in rows) if (r['role'] == 'user' || r['role'] == 'assistant') r['role']];
      expect(history, ['user', 'assistant', 'user']);
    });

    test('storage: an existing database without the column is upgraded additively; old rows stay readable with no structured answer', () async {
      await db.db.execute('ALTER TABLE ai_messages RENAME TO ai_messages_new');
      await db.db.execute("CREATE TABLE ai_messages(id INTEGER PRIMARY KEY AUTOINCREMENT,session_id INTEGER NOT NULL REFERENCES ai_sessions(id) ON DELETE CASCADE,role TEXT NOT NULL,content TEXT NOT NULL,sources TEXT NOT NULL DEFAULT '[]',created_at TEXT NOT NULL)");
      await db.db.execute('DROP TABLE ai_messages_new');
      final session = await db.db.insert('ai_sessions', {'title': 't', 'created_at': 'x'});
      await db.db.insert('ai_messages', {'session_id': session, 'role': 'assistant', 'content': 'قديمة', 'created_at': 'x'});
      final fresh = LocalAiStore(db);
      await fresh.initialize();
      final cols = (await db.db.rawQuery('PRAGMA table_info(ai_messages)')).map((r) => r['name']).toSet();
      expect(cols, contains('structured'));
      final rows = await fresh.messages(session);
      expect(rows.single['content'], 'قديمة');
      expect(rows.single['structured'], isNull);
      expect(StructuredAnswer.decode(rows.single['structured']), isNull);
      await fresh.initialize();
      fresh.closeSearch();
    });

    Future<void> tick(WidgetTester t, [int n = 40]) async {
      await t.runAsync(() async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 60));
          await t.pump();
        }
      });
      await t.pump();
    }

    Future<List<AiSource>> pageRun(WidgetTester t, PipeAi ai, String mode, {AiSource? Function()? probe, FidelityPolicy? fidelity}) async {
      final opened = <AiSource>[];
      t.view.physicalSize = const Size(1024, 1100);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(MaterialApp(home: Directionality(textDirection: TextDirection.rtl, child: LocalAiPage(library: db, backend: ai, onOpenSource: (s) async => opened.add(s)))));
      await tick(t);
      t.widget<DropdownButton<String>>(find.byKey(const Key('ai-mode'))).onChanged!(mode);
      await t.pump();
      if (fidelity != null) {
        await t.tap(find.byKey(const Key('ai-fidelity')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(Key('ai-fidelity-${fidelity.wire}')));
        await tick(t);
        await t.pumpAndSettle();
      }
      await t.enterText(find.byKey(const Key('ai-question')), qc);
      await t.tap(find.byKey(const Key('ai-send')));
      await tick(t, 70);
      await t.pumpAndSettle();
      return opened;
    }

    testWidgets('IA-29 page exposes a deep-mode picker and persists its choice separately from grounding', (t) async {
      final ai = PipeAi(finalText: answerJson());
      await pageRun(t, ai, 'reasoning', fidelity: FidelityPolicy.expandedQuotes);
      expect(find.text('الالتزام بنصوص المكتبة: اقتباسات موسعة'), findsOneWidget);
      expect(ai.finalPrompts.single.first['content'], contains(FidelityPolicy.expandedQuotes.answerRule));
      final rows = await t.runAsync(() => db.db.query('local_meta', where: 'key=?', whereArgs: ['ai_performance']));
      final saved = AiOptions.fromJson(jsonDecode(rows!.single['value'] as String) as Map<String, dynamic>);
      expect(saved.fidelity, FidelityPolicy.expandedQuotes);
      expect(saved.grounding, 'library');
      await t.runAsync(() => db.db.delete('local_meta', where: 'key=?', whereArgs: ['ai_performance']));
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });

    testWidgets('page: a documented structured answer shows the four kinds with references under each segment; tapping one opens the exact original paragraph; the stored row keeps the segments', (t) async {
      final opened = await pageRun(t, PipeAi(finalText: answerJson()), 'reasoning');
      expect(find.byKey(const Key('answer-segments')), findsOneWidget);
      expect(find.byKey(const Key('seg-undocumented')), findsNothing);
      for (var i = 0; i < 4; i++) {
        expect(find.byKey(Key('seg-$i')), findsOneWidget);
      }
      expect(find.textContaining('اكتملت الإجابة محليًا'), findsWidgets);
      final chip = find.byKey(const Key('seg-ref-2-1'));
      await Scrollable.ensureVisible(t.element(chip), alignment: .35);
      await t.pumpAndSettle();
      expect(chip.hitTestable(), findsOneWidget);
      await t.tap(chip.hitTestable());
      await t.pump();
      expect(opened.length, 1);
      expect(opened.single.documentId, isNotEmpty);
      expect(opened.single.body, isNotEmpty);
      final rows = await t.runAsync(() => db.db.query('ai_messages', orderBy: 'id'));
      final structured = StructuredAnswer.decode(rows!.last['structured'])!;
      final ref = structured.segments[2].refs.last;
      expect([opened.single.documentId, opened.single.sequence], [ref.documentId, ref.sequence]);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });

    testWidgets('page: an unstructured analysis answer shows «غير موثقة», no segments, the unapproved status, the raw text and the evidence list; the row is «assistant_partial»', (t) async {
      await pageRun(t, PipeAi(finalText: 'تحليل موثق [1]'), 'analysis');
      expect(find.byKey(const Key('seg-undocumented')), findsOneWidget);
      expect(find.byKey(const Key('seg-0')), findsNothing);
      expect(find.textContaining('اكتملت الإجابة محليًا'), findsNothing);
      expect(find.textContaining(AnswerState.undocumented.pageStatus), findsWidgets);
      expect(find.textContaining('تحليل موثق [1]'), findsWidgets, reason: 'raw text kept for review');
      expect(find.textContaining('الأدلة المعروضة'), findsWidgets);
      expect(find.textContaining('حالة الاستشهاد غير محسومة'), findsWidgets);
      final rows = await t.runAsync(() => db.db.query('ai_messages', orderBy: 'id'));
      expect(rows!.last['role'], 'assistant_partial');
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });

    testWidgets('14c page: quick chat is unchanged — plain text message, no segments widgets, «assistant» row without a structured value', (t) async {
      final ai = PipeAi()..output = 'جواب [1]';
      await pageRun(t, ai, 'chat');
      expect(find.byKey(const Key('answer-segments')), findsNothing);
      expect(find.byKey(const Key('seg-undocumented')), findsNothing);
      expect(find.textContaining('جواب [1]'), findsWidgets);
      expect(find.textContaining('اكتملت الإجابة محليًا'), findsWidgets);
      final rows = await t.runAsync(() => db.db.query('ai_messages', orderBy: 'id'));
      expect(rows!.last['role'], 'assistant');
      expect(rows.last['structured'], isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });
  });
}
