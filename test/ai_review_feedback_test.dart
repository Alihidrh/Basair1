import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_execution.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart' show StageId;
import 'package:albaynat_true_rebuild/ai_review_feedback.dart';

void main() {
  test('only the rejected coverage finding for the identical source is forwarded', () {
    final identity = <String,Object?>{'documentId':'d','sequence':'1',
      'segmentId':7,'bodySha256':'a','libraryId':'L','libraryRevision':2};
    final request=ExecutionReturn(StageId.synthesis,'semanticUncertain',
      reference:1,detail:'missing',sourceIdentity:identity);
    final answer=StructuredAnswer(assessment:{
      'coverageAssessments':[
        {'reference':1,'approved':false,
          'sourceIdentity':{...identity,'libraryRevision':3},
          'obligations':[{'text':'stale'}]},
        {'reference':1,'approved':false,'sourceIdentity':identity,
          'method':'bounded_obligations','issues':['فجوة'],
          'obligations':[{'text':'قيد مفقود','modelApproved':false}]},
      ],
    });
    final review=AnswerReviewResult('',DraftCheck(answer,null,[]),
      false,'unapproved',0,0,[]);
    final feedback=synthesisReturnFeedback(request,review);
    expect((feedback['coverageFinding'] as Map)['method'],'bounded_obligations');
    expect(((feedback['coverageFinding'] as Map)['obligations'] as List).single['text'],
      'قيد مفقود');
    expect(synthesisReturnFeedback(ExecutionReturn(StageId.answer,'x',
      reference:1,sourceIdentity:identity),review)['coverageFinding'],isNull);
    expect(synthesisReturnFeedback(request,null)['coverageFinding'],isNull);
    expect(reviewDirectedQueries(request,review), ['قيد مفقود']);
    final directed=ExecutionReturn(StageId.supplementary,'semanticUncertain',
      reference:1,sourceIdentity:identity);
    expect(reviewDirectedQueries(directed,review), ['قيد مفقود']);
    expect(reviewDirectedQueries(ExecutionReturn(StageId.supplementary,
      'semanticUncertain',reference:1,sourceIdentity:{...identity,'segmentId':8}),review),isEmpty);
    expect(reviewDirectedQueries(ExecutionReturn(StageId.supplementary,
      'corpusChanged',reference:1,sourceIdentity:identity),review),isEmpty);
  });
}
