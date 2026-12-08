// Relative imports let this test run with the standalone Dart SDK.
// ignore_for_file: avoid_relative_lib_imports

import 'dart:io' show stdout;

import '../lib/ai_answer_segments.dart';
import '../lib/ai_fidelity_policy.dart';
import '../lib/local_ai_options.dart';

const _ref = SegmentRef(
  number: 1,
  documentId: 'chapter',
  sequence: '2',
  title: 'عنوان',
);
const _paraphrase = AnswerSegment(
  index: 0,
  kind: SegmentKind.paraphrase,
  text: 'مضمون له مرجع',
  refs: [_ref],
);
const _inference = AnswerSegment(
  index: 1,
  kind: SegmentKind.inference,
  text: 'نتيجة',
  refs: [_ref],
);
const _unverifiedQuote = AnswerSegment(
  index: 0,
  kind: SegmentKind.quote,
  text: 'ألفاظ',
  refs: [_ref],
);
const _verifiedQuote = AnswerSegment(
  index: 0,
  kind: SegmentKind.quote,
  text: 'ألفاظ',
  refs: [_ref],
  quoteMatched: true,
);

void _expect(bool condition, String message) {
  if (!condition) throw StateError(message);
}

final ia29Cases = <String, void Function()>{
  'older and unknown preferences stay disabled and grounding round-trips': () {
    _expect(
      AiOptions.fromJson({}).fidelity == FidelityPolicy.off,
      'legacy data unexpectedly enabled mode',
    );
    _expect(
      FidelityPolicy.parse('future') == FidelityPolicy.off,
      'unknown data unexpectedly enabled mode',
    );
    final roundTrip = AiOptions.fromJson(
      const AiOptions(
        grounding: 'evidence',
        fidelity: FidelityPolicy.faithful,
      ).toJson(),
    );
    _expect(
      roundTrip.fidelity == FidelityPolicy.faithful &&
          roundTrip.grounding == 'evidence',
      'independent preferences did not round-trip',
    );
  },
  'quick chat, semantic search and free chat are unaffected': () {
    for (final mode in ['chat', 'semantic', 'free']) {
      _expect(
        FidelityPolicy.expandedQuotes.forMode(mode) == FidelityPolicy.off,
        mode,
      );
    }
    _expect(
      FidelityPolicy.expandedQuotes.forMode('reasoning') ==
          FidelityPolicy.expandedQuotes,
      'deep mode missing',
    );
  },
  'same structured output is accepted in organized and rejected in faithful':
      () {
        const answer = StructuredAnswer(segments: [_paraphrase, _inference]);
        _expect(
          FidelityPolicy.organized.verify(answer) == null,
          'organized supported inference rejected',
        );
        final issue = FidelityPolicy.faithful.verify(answer);
        _expect(
          issue?.code == SegmentFailureCode.fidelityPolicy &&
              issue?.segment == 1,
          'faithful allowed a new inference',
        );
        _expect(
          FidelityPolicy.faithful.verify(
                const StructuredAnswer(segments: [_paraphrase]),
              ) ==
              null,
          'faithful rejected a documented paraphrase',
        );
      },
  'expanded only accepts an IA-30 verified quote as fulfillment': () {
    final expanded = FidelityPolicy.expandedQuotes;
    _expect(
      expanded.verify(
            const StructuredAnswer(segments: [_paraphrase, _unverifiedQuote]),
          ) !=
          null,
      'unverified quote fulfilled the policy',
    );
    _expect(
      expanded.verify(const StructuredAnswer(segments: [_verifiedQuote])) ==
          null,
      'verified quote rejected',
    );
  },
  'context allocation, reading priority and checkpoint identity change, not search scope':
      () {
        _expect(
          FidelityPolicy.expandedQuotes.readerBatchItems(20) == 8 &&
              FidelityPolicy.expandedQuotes.readerBatchItems(4) == 4 &&
              FidelityPolicy.off.readerBatchItems(20) == 20,
          'policy should repack reading without raising user budgets',
        );
        _expect(
          FidelityPolicy.expandedQuotes.reserveForOriginal(100) == 50 &&
              FidelityPolicy.organized.reserveForOriginal(100) == 0,
          'unexpected context budget',
        );
        _expect(
          FidelityPolicy.expandedQuotes.evidencePriority('example', 5) <
              FidelityPolicy.expandedQuotes.evidencePriority('interpretive', 3),
          'example did not move forward',
        );
        _expect(
          FidelityPolicy.off.scope('docs') == 'docs' &&
              FidelityPolicy.faithful.scope('docs') !=
                  FidelityPolicy.organized.scope('docs'),
          'checkpoint collision',
        );
      },
};

void main() {
  for (final entry in ia29Cases.entries) {
    entry.value();
    stdout.writeln('PASS ${entry.key}');
  }
}
