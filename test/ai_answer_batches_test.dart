import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_answer_batches.dart';
import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/ai_source.dart';
import 'package:albaynat_true_rebuild/ai_synthesis.dart';

final paragraphs = [
  for (var i = 1; i <= 9; i++)
    AiSource(
      documentId: 'doc',
      sequence: '$i',
      title: 'بيانات تعريفية',
      body: 'مضمون الفقرة $i.',
      score: 1,
      segmentId: i,
    ),
];

String part(int n) => jsonEncode({
  'segments': [
    {
      'kind': 'paraphrase',
      'text': 'مضمون الفقرة $n.',
      'refs': [n],
    },
  ],
});

void main() {
  test(
    'adaptive split retains every paragraph and stable checkpoint paths',
    () {
      final batches = planAnswerBatches(paragraphs, null);
      final untouched = batches[1];
      final children = batches[0].split();
      expect(children.map((b) => b.numbers), [
        [1, 2],
        [3, 4],
      ]);
      expect(children.map((b) => b.checkpointPath), ['0-L', '0-R']);
      final leaves = children[0].split();
      expect(leaves.map((b) => b.checkpointPath), ['0-L-L', '0-L-R']);
      expect(leaves.first.split(), isEmpty);
      batches.replaceRange(0, 1, [...leaves, children[1]]);
      expect(batches.expand((b) => b.numbers), List.generate(9, (i) => i + 1));
      expect(batches[3], same(untouched));
      expect(batches[3].checkpointPath, '1');
    },
  );

  test(
    'singleton splits cover exact Unicode text and keep the original number',
    () {
      final source = paragraphs.first.copyBody('ب📘ت');
      final batch = AnswerDraftBatch('محور', [1], checkpointPath: '0');
      final leaves = batch.split(singletonBody: source.body);
      expect(leaves.map((x) => x.numbers.single), [1, 1]);
      expect(leaves.map((x) => x.textFor(1, [source])).join(), source.body);
      expect(leaves.map((x) => x.span), [
        (start: 0, end: 1),
        (start: 1, end: 4),
      ]);
      expect(leaves.first.split(singletonBody: source.body), isEmpty);
    },
  );

  test(
    'window cannot cite a quote from a different window of the same reference',
    () {
      final source = paragraphs.first.copyBody(
        'هذا الشاهد الأول. هذا الشاهد الثاني.',
      );
      final left = AnswerDraftBatch('محور', [1], span: (start: 0, end: 18));
      final right = AnswerDraftBatch(
        'محور',
        [1],
        span: (start: 18, end: source.body.length),
      );
      String quote(String text) => jsonEncode({
        'segments': [
          {
            'kind': 'quote',
            'text': text,
            'refs': [1],
          },
        ],
      });
      const empty = '{"segments":[]}';
      final assembled = assembleAnswerBatches(
        [quote('هذا الشاهد الأول.'), empty],
        [left, right],
        [source],
      );
      expect(
        parseAnswerSegments(assembled, [
          source,
        ]).answer!.segments.single.refs.single.number,
        1,
      );
      expect(
        () => assembleAnswerBatches(
          [empty, quote('هذا الشاهد الأول.')],
          [left, right],
          [source],
        ),
        throwsA(isA<AnswerBatchFailure>()),
      );
      expect(
        () => assembleAnswerBatches([empty, empty], [left, right], [source]),
        throwsA(isA<AnswerBatchFailure>()),
      );
      expect(emptyAnswerWindow(empty, AnswerDraftBatch('محور', [1])), isFalse);
    },
  );

  test(
    'window coverage survives a checkpoint and rejects a gap or overlap',
    () {
      final source = paragraphs.first.copyBody('شاهد أول واضح. شاهد ثان واضح.');
      final batch = AnswerDraftBatch('محور', [1], checkpointPath: '0');
      final windows = batch.split(singletonBody: source.body);
      final audit = measureAnswerWindows(
        windows,
        [part(1), '{"segments":[]}'],
        [source],
      );
      final saved = jsonDecode(jsonEncode(audit.toJson()));
      final resumed = AnswerWindowAudit.fromJson(saved, [source]);
      expect(resumed.windows, audit.windows);
      expect(resumed.contributing, 1);
      expect(resumed.withoutEvidence, 1);
      expect(jsonEncode(saved), isNot(contains(source.body)));
      final first = audit.toJson().first;
      final second = audit.toJson().last;
      for (final shift in [-1, 1]) {
        expect(
          () => AnswerWindowAudit.fromJson(
            [
              first,
              {...second, 'start': (second['start']! as int) + shift},
            ],
            [source],
          ),
          throwsFormatException,
        );
      }
      expect(
        () => AnswerWindowAudit.fromJson([first], [source]),
        throwsFormatException,
      );
      expect(
        () => AnswerWindowAudit.fromJson([first, first], [source]),
        throwsFormatException,
      );
    },
  );

  test('IA-12 visits all selected paragraphs without a final segment cap', () {
    final batches = planAnswerBatches(paragraphs, null);
    expect(batches.map((b) => b.numbers), [
      [1, 2, 3, 4],
      [5, 6, 7, 8],
      [9],
    ]);
    final raw = [
      for (final b in batches)
        jsonEncode({
          'segments': [
            for (final n in b.numbers)
              {
                'kind': 'paraphrase',
                'text': 'مضمون الفقرة $n.',
                'refs': [n],
              },
          ],
        }),
    ];
    final assembled = assembleAnswerBatches(raw, batches, paragraphs);
    final parsed = parseAnswerSegments(
      assembled,
      paragraphs,
      requireCitation: true,
    );
    expect(parsed.ok, isTrue);
    expect(parsed.answer!.segments.length, 9);
    expect(parsed.answer!.segments.last.refs.single.number, 9);
  });

  test(
    'IA-12 keeps shared evidence for each axis and the unassigned remainder',
    () {
      EvidenceEntry entry(int i) => EvidenceEntry(
        Candidate(
          segmentId: i,
          documentId: 'doc',
          sequence: '$i',
          title: 'تعريف',
          date: '',
          body: paragraphs[i - 1].body,
          lexicalScore: 1,
        ),
      );
      final first = AxisSynthesis('الأول')
        ..entries.addAll([entry(1), entry(2)])
        ..ids.add(1);
      final second = AxisSynthesis('الثاني')
        ..entries.addAll([entry(2), entry(3)])
        ..ids.add(2);
      final result = SynthesisResult(
        skip: null,
        skipDetail: '',
        axes: [first, second],
        general: null,
        usable: [entry(1), entry(2), entry(3)],
        globalOf: const {},
        reasons: const [],
        notes: const [],
        modelCalls: 1,
        reusedStages: 0,
        cancelled: false,
        callLimitHit: false,
      );
      final batches = planAnswerBatches(paragraphs.take(4).toList(), result);
      expect(batches.map((b) => b.numbers), [
        [1, 2],
        [2, 3],
        [4],
      ]);
    },
  );

  test('IA-12 rejects an unseen reference and an incomplete batch', () {
    final batches = planAnswerBatches(paragraphs.take(5).toList(), null);
    expect(
      () => assembleAnswerBatches([part(5), part(5)], batches, paragraphs),
      throwsA(isA<AnswerBatchFailure>()),
    );
    expect(
      () => assembleAnswerBatches([part(1)], batches, paragraphs),
      throwsStateError,
    );
    expect(
      () => assembleAnswerBatches(
        ['{"segments":[', part(5)],
        batches,
        paragraphs,
      ),
      throwsA(isA<AnswerBatchFailure>()),
    );
    expect(
      () => assembleAnswerBatches([part(1), part(5)], batches, paragraphs),
      throwsA(
        predicate(
          (e) =>
              e is AnswerBatchFailure &&
              e.detail.contains('لم تُستعمل الفقرات'),
        ),
      ),
    );
  });
}
