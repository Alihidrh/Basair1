import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/ai_execution_snapshots.dart';
import 'package:albaynat_true_rebuild/ai_question_plan.dart';
import 'package:albaynat_true_rebuild/ai_synthesis.dart';

void main() {
  test(
    'full original bodies, advisory hints and reading marks survive; reused calls are not new inference',
    () {
      final pool = CandidatePool();
      final c = pool.add(
        segmentId: 1,
        documentId: 'a',
        sequence: '001',
        title: 'navigation only',
        date: '',
        body: 'النص الأصلي كاملًا بقيده ونفيه.',
        lexicalScore: 1,
        finding: const CandidateFinding(
          method: 'lexical-body',
          query: 'قيد',
          rank: 0,
        ),
      );
      c.hint = const RerankHint(score: .7, rank: 1, query: 'قيد');
      final ledger = EvidenceLedger([c]);
      ledger.entries.single.put(
        EvidenceMark(0, c.body.length, EvidenceClass.direct),
      );
      final report = ReadingReport('reader-1')
        ..state = 'complete'
        ..modelCalls = 2
        ..batchesRun = 2;
      final restored = restoreReading(
        readingCheckpoint(EvidenceReading(ledger, report, pool)),
      );
      expect(restored.ledger.entries.single.candidate.body, c.body);
      expect(restored.pool.bySegment(1)!.hint!.score, .7);
      expect(restored.ledger.entries.single.covered, true);
      expect(restored.report.modelCalls, 0);
      expect(restored.report.resumedMarks, 1);
      expect(
        readingSemanticInput(restored),
        readingSemanticInput(EvidenceReading(ledger, report, pool)),
        reason: 'resume counters are not inference inputs',
      );
      final axis = AxisSynthesis('قيد')
        ..status = AxisStatus.covered
        ..entries.add(ledger.entries.single)
        ..text = 'استنتاج [1]'
        ..ids = {1};
      final synthesis = SynthesisResult(
        skip: null,
        skipDetail: '',
        axes: [axis],
        general: null,
        usable: ledger.entries,
        globalOf: {1: 1},
        reasons: [],
        notes: [],
        modelCalls: 1,
        reusedStages: 0,
        cancelled: false,
        callLimitHit: false,
      );
      final recovered = restoreSynthesis(
        synthesisCheckpoint(synthesis),
        restored,
      );
      expect(recovered.axes.single.text, 'استنتاج [1]');
      expect(recovered.entryOf(1)!.candidate.body, c.body);
      expect(recovered.modelCalls, 0);
      expect(recovered.reusedStages, 1);
      expect(recovered.complete, true);
    },
  );
  test(
    'question plan round-trip retains existing IA-23 queries, axes and provenance',
    () {
      final plan = ruleBasedPlan('قارن بين الزكاة والصدقة');
      final restored = QuestionPlan.fromCheckpoint(
        Map<String, dynamic>.from(plan.toJson()),
      );
      expect(restored.toJson(), plan.toJson());
    },
  );
}
