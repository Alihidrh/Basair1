import 'dart:convert';

import 'ai_answer_segments.dart';
import 'ai_source.dart';
import 'ai_synthesis.dart';

/// IA-12: a call-sized part of one answer. References remain numbered against
/// the complete answer's evidence list, even when an axis uses the same paragraph
/// as another axis. This is a drafting schedule, not a semantic coverage verdict.
class AnswerDraftBatch {
  AnswerDraftBatch(this.axis, Iterable<int> numbers, {this.checkpointPath = ''})
    : numbers = List.unmodifiable(numbers);

  final String axis;
  final List<int> numbers;
  final String checkpointPath;

  /// Split only between original paragraphs. A singleton cannot be safely
  /// subdivided by pretending a partial paragraph is a full source.
  List<AnswerDraftBatch> split() {
    if (numbers.length <= 1) return const [];
    final middle = numbers.length ~/ 2;
    return [
      AnswerDraftBatch(axis, numbers.take(middle), checkpointPath: '$checkpointPath-L'),
      AnswerDraftBatch(axis, numbers.skip(middle), checkpointPath: '$checkpointPath-R'),
    ];
  }
}

/// Split the evidence already selected by IA-24/26. Every selected paragraph
/// appears in at least one call; axes may share paragraphs. The per-call limit
/// bounds a prompt, never the length of the assembled answer.
List<AnswerDraftBatch> planAnswerBatches(
  List<AiSource> sources,
  SynthesisResult? synthesis, {
  int sourcesPerCall = 4,
}) {
  if (sourcesPerCall < 1) throw ArgumentError.value(sourcesPerCall);
  final batches = <AnswerDraftBatch>[];
  final used = <int>{};

  void add(String axis, List<int> numbers) {
    for (var i = 0; i < numbers.length; i += sourcesPerCall) {
      batches.add(AnswerDraftBatch(axis, numbers.skip(i).take(sourcesPerCall),
        checkpointPath: '${batches.length}'));
    }
    used.addAll(numbers);
  }

  if (synthesis != null && synthesis.ran) {
    for (final axis in synthesis.axes) {
      final numbers = <int>[];
      for (var i = 0; i < sources.length; i++) {
        final s = sources[i];
        if (axis.entries.any(
          (e) =>
              e.candidate.segmentId == s.segmentId &&
              e.candidate.documentId == s.documentId &&
              e.candidate.body == s.body,
        )) {
          numbers.add(i + 1);
        }
      }
      if (numbers.isNotEmpty) add(axis.title, numbers);
    }
  }
  add('سائر الأدلة', [
    for (var i = 0; i < sources.length; i++)
      if (!used.contains(i + 1)) i + 1,
  ]);
  return batches;
}

class AnswerBatchFailure implements Exception {
  AnswerBatchFailure(this.batch, this.detail);
  final int batch;
  final String detail;
  @override
  String toString() => 'دفعة الصياغة ${batch + 1}: $detail';
}

/// Every batch must be valid IA-28 JSON with references to paragraphs it saw.
/// IA-30, IA-29, library identity and IA-27 still check the combined draft.
/// No failed or truncated batch is turned into a partially approved answer.
String assembleAnswerBatches(
  List<String> raws,
  List<AnswerDraftBatch> batches,
  List<AiSource> sources,
) {
  if (raws.length != batches.length || raws.isEmpty) {
    throw StateError('دفعات الإجابة غير مكتملة');
  }
  final segments = <Map<String, Object?>>[];
  for (var i = 0; i < raws.length; i++) {
    final parsed = parseAnswerSegments(raws[i], sources, requireCitation: true);
    if (!parsed.ok) throw AnswerBatchFailure(i, parsed.failure!.message);
    final allowed = batches[i].numbers.toSet();
    final cited = <int>{};
    for (final segment in parsed.answer!.segments) {
      if (segment.refs.any((ref) => !allowed.contains(ref.number))) {
        throw AnswerBatchFailure(
          i,
          'استشهدت المسودة بفقرة لم تُعرض لهذه الدفعة',
        );
      }
      cited.addAll(segment.refs.map((ref) => ref.number));
      segments.add({
        'kind': segment.kind.wire,
        'text': segment.text,
        'refs': [for (final ref in segment.refs) ref.number],
      });
    }
    final missing = allowed.difference(cited);
    if (missing.isNotEmpty) {
      throw AnswerBatchFailure(
        i,
        'لم تُستعمل الفقرات المعروضة لهذه الدفعة: ${missing.toList()..sort()}؛ هذا فحص إحالات لا يثبت اكتمال المضامين',
      );
    }
  }
  return jsonEncode({'segments': segments});
}
