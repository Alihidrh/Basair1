import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/ai_evidence_projection.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/ai_source.dart';

Candidate candidate(int id) => Candidate(
  segmentId: id, documentId: 'd', sequence: '$id', title: 'title',
  date: '', body: 'body $id', lexicalScore: 1,
);
AiSource source(Candidate c) => AiSource(
  segmentId: c.segmentId, documentId: c.documentId, sequence: c.sequence,
  title: c.title, body: c.body, score: 1, bodySha256: paragraphDigest(c.body),
  libraryId: 'library', libraryRevision: 2, evidenceVersion: 1,
);

void main() {
  test('ledger keeps uncited candidates and ties review rows to exact draft identities', () {
    final a = candidate(9), b = candidate(1);
    final ledger = EvidenceLedger([a, b]);
    ledger.entries.first.put(EvidenceMark(0, a.body.length, EvidenceClass.direct));
    final s = source(a);
    final draft = StructuredAnswer(
      segments: [AnswerSegment(index: 3, kind: SegmentKind.paraphrase,
        text: 'draft', refs: [SegmentRef.fromSource(1, s)])],
      assessment: {
        'localAssessments': [
          {'assessment': {'supports': [
            {'segment': 3, 'reference': 1, 'status': 'uncertain'},
            {'segment': 4, 'reference': 1, 'status': 'supported'},
          ]}},
        ],
        'coverageAssessments': [
          {'reference': 1, 'sourceIdentity': s.toJson(), 'approved': false},
          {'reference': 1, 'sourceIdentity': {...s.toJson(), 'libraryRevision': 3},
            'approved': true},
        ],
      },
    );
    final report = projectEvidenceLedger(ledger: ledger, sources: [s],
      draft: draft, answerApproved: false);
    final rows = report['entries'] as List;
    expect(rows.length, 2);
    expect(rows[0]['segmentId'], 9);
    expect(rows[0]['covered'], isTrue);
    expect(rows[1]['references'], isEmpty);
    final ref = (rows[0]['references'] as List).single as Map;
    expect(ref['segments'], [3]);
    expect((ref['supports'] as List).single['status'], 'uncertain');
    expect((ref['coverage'] as List).single['approved'], isFalse);
    expect(report['answerApproved'], isFalse);
    expect(report['semanticFidelityCertified'], isFalse);
  });

  test('changed paragraph or stale draft reference cannot acquire review rows', () {
    final a = candidate(9), s = source(a);
    final ledger = EvidenceLedger([a]);
    final stale = s.copyBody('changed');
    final mismatching = changedIdentity(stale);
    final report = projectEvidenceLedger(ledger: ledger, sources: [mismatching],
      answerApproved: false);
    expect((report['entries'] as List).single['references'], isEmpty);
    final badRef = SegmentRef.fromSource(1, mismatching);
    final draft = StructuredAnswer(segments: [AnswerSegment(index: 0,
      kind: SegmentKind.paraphrase, text: 'draft', refs: [badRef])],
      assessment: {'assessment': {'supports': [
        {'segment': 0, 'reference': 1, 'status': 'supported'},
      ]}});
    final projected = projectEvidenceLedger(ledger: ledger, sources: [s],
      draft: draft, answerApproved: false);
    final row = (projected['entries'] as List).single;
    final reference = (row['references'] as List).single;
    expect(reference['segments'], isEmpty);
    expect(reference['supports'], isEmpty);
  });
}

AiSource changedIdentity(AiSource s) => AiSource(
  segmentId: s.segmentId, documentId: s.documentId, sequence: s.sequence,
  title: s.title, body: s.body, score: s.score,
  bodySha256: paragraphDigest(s.body), libraryId: s.libraryId,
  libraryRevision: s.libraryRevision, evidenceVersion: s.evidenceVersion,
);
