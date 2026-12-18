import 'ai_answer_review.dart';
import 'ai_execution.dart';
import 'ai_pipeline_progress.dart' show StageId;

/// Diagnostic feedback for the same-task synthesis retry. Only a review row
/// with the exact source identity of the directed return is attached. Model
/// judgments remain data; the synthesis must re-read original evidence.
Map<String, Object?> synthesisReturnFeedback(
  ExecutionReturn request,
  AnswerReviewResult? previousReview,
) {
  final result = <String, Object?>{...request.toJson()};
  if (request.target != StageId.synthesis ||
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
