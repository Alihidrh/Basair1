import 'dart:convert' show jsonEncode;

import 'ai_answer_review.dart';
import 'ai_execution.dart';
import 'ai_pipeline_progress.dart' show StageId;
import 'ai_retrieval.dart' show retrievalTerms;
import 'ai_supplementary_search.dart' show parseGapQueries;

/// Diagnostic feedback for the same-task synthesis retry. Only a review row
/// with the exact source identity of the directed return is attached. Model
/// judgments remain data; the synthesis must re-read original evidence.
Map<String, Object?> synthesisReturnFeedback(
  ExecutionReturn request,
  AnswerReviewResult? previousReview,
) {
  final result = <String, Object?>{...request.toJson()};
  if (!{StageId.synthesis, StageId.supplementary}.contains(request.target) ||
      request.sourceIdentity == null ||
      ['segmentId','bodySha256','libraryId','libraryRevision'].any(
        (key) => request.sourceIdentity![key] == null)) {
    return result;
  }
  final assessment = previousReview?.check.answer?.assessment;
  final rows = assessment?['coverageAssessments'];
  if (rows is! List) {
    return result;
  }
  for (final raw in rows.reversed) {
    if (raw is! Map || raw['reference'] != request.reference ||
        raw['approved'] != false || raw['sourceIdentity'] is! Map) {
      continue;
    }
    final identity = raw['sourceIdentity'] as Map;
    if (!request.sourceIdentity!.entries.every(
          (e) => identity[e.key] == e.value)) {
      continue;
    }
    result['coverageFinding'] = {
      'method': raw['method'],
      'issues': raw['issues'],
      if (raw['obligations'] is List) 'obligations': raw['obligations'],
      if (raw['extractionApproved'] is bool)
        'extractionApproved': raw['extractionApproved'],
    };
    break;
  }
  return result;
}

/// Search hints from an identity-bound rejected coverage obligation. These are
/// advisory queries, never evidence. Invalid, duplicate or oversized queries
/// are discarded by the same parser used for ordinary supplementary search.
List<String> reviewDirectedQueries(
  ExecutionReturn request,
  AnswerReviewResult? previousReview,
) {
  if (request.code != 'semanticUncertain') {
    return const [];
  }
  final finding = synthesisReturnFeedback(request, previousReview)['coverageFinding'];
  if (finding is! Map || finding['method'] != 'bounded_obligations' ||
      finding['obligations'] is! List) {
    return const [];
  }
  final out = <String>[];
  final done = <String>{};
  for (final raw in finding['obligations'] as List) {
    if (raw is! Map || raw['modelApproved'] != false || raw['text'] is! String) {
      continue;
    }
    final query = retrievalTerms(raw['text'] as String).take(8).join(' ');
    final parsed = parseGapQueries(
      jsonEncode({'queries': [{'gap': 1, 'query': query}]}),
      max: 1, gapCount: 1, done: done,
    );
    if (parsed.ok && parsed.queries.isNotEmpty) {
      out.add(parsed.queries.single.text);
      done.add(parsed.queries.single.text);
    }
    if (out.length == 2) {
      break;
    }
  }
  return out;
}
