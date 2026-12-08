// Relative imports let Dart run this tool before Flutter dependencies are set up.
// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';
import 'dart:io' show stdout;

import '../lib/ai_answer_segments.dart';
import '../lib/ai_answer_text_verifier.dart';
import '../lib/ai_source.dart';

const _sources = [
  AiSource(
    documentId: 'd',
    sequence: '01',
    title: 'عنوان لا يصلح دليلًا',
    body: 'تَجِبُ الزكاة في أموال مخصوصة [٣]؛ والصدقة تطوع.',
    score: 1,
  ),
  AiSource(
    documentId: 'd',
    sequence: '02',
    title: 'العنوان نفسه',
    body: 'الإنفاق التطوعي نفع للفقراء والمحتاجين.',
    score: .7,
  ),
];

void _expect(bool value, String label) {
  if (!value) throw StateError(label);
}

Map<String, Object?> _segment(
  String kind,
  String text, [
  List<int> refs = const [],
]) => {'kind': kind, 'text': text, 'refs': refs};

AnswerTextCheck _check(
  List<Map<String, Object?>> xs, [
  List<AiSource> sources = _sources,
]) {
  final parsed = parseAnswerSegments(jsonEncode({'segments': xs}), sources);
  if (!parsed.ok) {
    throw StateError('invalid test fixture: ${parsed.failure!.message}');
  }
  return verifyAnswerText(parsed.answer!, sources);
}

final ia30CoreCases = <String, void Function()>{
  'literal text and source brackets are kept, with a verified quote marker':
      () {
        final r = _check([
          _segment('quote', 'تَجِبُ الزكاة في أموال مخصوصة [٣]', [1]),
        ]);
        _expect(
          r.failures.isEmpty && r.answer.segments.single.quoteMatched,
          'exact quote did not pass',
        );
        _expect(
          r.answer.plainText.contains('مطابق حرفيًا'),
          'copy label is missing',
        );
        final restored = StructuredAnswer.decode(
          jsonEncode(r.answer.toJson()),
        )!;
        _expect(
          restored.segments.single.quoteMatched,
          'quote marker was lost on reload',
        );
      },
  'diacritics, punctuation and whole word boundary must match': () {
    for (final text in [
      'تجب الزكاة',
      'الزكاة في أموال مخصوصة،',
      'زكاة',
      'الصدقة تطوع. نص مخترع',
    ]) {
      final r = _check([
        _segment('quote', text, [1]),
      ]);
      _expect(
        r.failures.single.code == SegmentFailureCode.quoteMismatch,
        'false quote passed: $text',
      );
    }
  },
  'the exact cited paragraph is checked, not another paragraph or title': () {
    for (final pair in [
      ('عنوان لا يصلح دليلًا', 1),
      ('الإنفاق التطوعي', 1),
      ('الصدقة تطوع.', 2),
    ]) {
      _expect(
        _check([
              _segment('quote', pair.$1, [pair.$2]),
            ]).failures.single.code ==
            SegmentFailureCode.quoteMismatch,
        'matched another source',
      );
    }
    final parsed = parseAnswerSegments(
      jsonEncode({
        'segments': [
          _segment('quote', 'الصدقة تطوع.', [1]),
        ],
      }),
      _sources,
    );
    final wrong = verifyAnswerText(parsed.answer!, _sources.reversed.toList());
    _expect(
      wrong.failures.single.code == SegmentFailureCode.unknownRef,
      'reordered identities were accepted',
    );
  },
  'headings and missing paragraph bodies are rejected as evidence': () {
    for (final body in ['', '# عنوان']) {
      final r = _check(
        [
          _segment('quote', 'عنوان', [1]),
        ],
        [
          AiSource(
            documentId: 'd',
            sequence: '01',
            title: 'عنوان',
            body: body,
            score: 1,
          ),
        ],
      );
      _expect(
        r.failures.single.code == SegmentFailureCode.unknownRef,
        'non-body was accepted',
      );
    }
  },
  'many occurrences and longer quotes have no arbitrary verifier limit': () {
    const span = 'أموال مخصوصة والصدقة تطوع';
    final quote = List.filled(400, span).join('؛ ');
    final r = _check(
      [
        _segment('quote', quote, [1]),
      ],
      [
        AiSource(
          documentId: 'l',
          sequence: '01',
          title: 'لا دليل',
          body: 'تمهيد. $quote.',
          score: 1,
        ),
      ],
    );
    _expect(
      r.failures.isEmpty && r.answer.segments.single.quoteMatched,
      'long exact quote was rejected',
    );
  },
  'bridge and inference cannot assert the source said the analysis': () {
    for (final pair in [
      ('bridge', 'وأكد السيد القائد أن ذلك نتيجة قاطعة.'),
      ('inference', 'قال المصدر ما يلي.'),
      ('bridge', 'وبحسب المحاضرة فهذا الربط صحيح.'),
    ]) {
      final r = _check([
        _segment(pair.$1, pair.$2, [1]),
      ]);
      _expect(
        r.failures.single.code == SegmentFailureCode.attributedAnalysis,
        'attributed analysis passed',
      );
    }
    _expect(
      _check([
        _segment('bridge', 'الربط التحليلي يؤكد وجود فرق.'),
      ]).failures.isEmpty,
      'neutral analysis was rejected',
    );
  },
  'inference needs sources and numeric citations cannot be hidden in prose':
      () {
        _expect(
          _check([
                _segment('inference', 'فرق في الإلزام'),
              ]).failures.single.code ==
              SegmentFailureCode.missingInferenceRefs,
          'unsourced inference passed',
        );
        _expect(
          _check([
            _segment('inference', 'يظهر فرق في الإلزام', [1, 2]),
          ]).failures.isEmpty,
          'referenced inference was rejected',
        );
        _expect(
          _check([_segment('bridge', 'انظر [٩٩]')]).failures.single.code ==
              SegmentFailureCode.inlineCitation,
          'inline reference passed',
        );
      },
  'low lexical coverage is a warning and sources are combined': () {
    final weak = _check([
      _segment('paraphrase', 'هاجرت الطيور فوق الأنهار البعيدة.', [1]),
    ]);
    _expect(
      weak.failures.isEmpty && weak.lowCoverage.single == 0,
      'no low-coverage warning',
    );
    for (final citation in ['[٩٩،١٠٠]', '[1–3]']) {
      final r = _check([_segment('bridge', 'انظر $citation')]);
      _expect(
        r.failures.single.code == SegmentFailureCode.inlineCitation,
        'compound inline citation was accepted',
      );
    }
    final good = _check([
      _segment(
        'paraphrase',
        'الزكاة أموال مخصوصة والإنفاق التطوعي نفع للفقراء.',
        [1, 2],
      ),
    ]);
    _expect(
      good.failures.isEmpty && good.lowCoverage.isEmpty,
      'multi-source coverage warning is unexpected',
    );
  },
  'model cannot set verification and old saved records stay unverified': () {
    final fake = parseAnswerSegments(
      '{"segments":[{"kind":"quote","text":"الزكاة","refs":[1],"quoteMatched":true}]}',
      _sources,
    );
    _expect(
      fake.failure?.code == SegmentFailureCode.unknownField,
      'model set internal status',
    );
    final old = parseAnswerSegments(
      '{"segments":[{"kind":"quote","text":"الزكاة","refs":[1]}]}',
      _sources,
    ).answer!;
    final restored = StructuredAnswer.decode(jsonEncode(old.toJson()))!;
    _expect(
      !restored.segments.single.quoteMatched,
      'old quote was silently trusted',
    );
  },
};

void main() {
  for (final entry in ia30CoreCases.entries) {
    entry.value();
    stdout.writeln('PASS ${entry.key}');
  }
  stdout.writeln('${ia30CoreCases.length} IA-30 core checks passed.');
}
