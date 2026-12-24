import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_local_research_bridge.dart';
import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_source.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';

void main(){
  const body='التكافل وإطعام المحتاجين';
  final source=AiSource(documentId:'A',sequence:'1',title:'كتاب اصطناعي',
    body:body,score:1,segmentId:7,bodySha256:paragraphDigest(body),
    libraryId:'basair-library-v1:synthetic',libraryRevision:1,evidenceVersion:1);
  AiReply reply(String quote,{String review='model_review_passed'})=>AiReply(
    quote,[source],'synthetic',structured:StructuredAnswer(assessment:{'decision':review},
    segments:[AnswerSegment(index:0,kind:SegmentKind.quote,text:quote,
      refs:[SegmentRef.fromSource(1,source)])]));
  test('scope never silently expands',(){
    expect(isAuthorizedScope(['A'],['A','B'],['A']),isTrue);
    expect(isAuthorizedScope(['A'],['A','B'],['B']),isFalse);
    expect(isAuthorizedScope(['A'],['A'],[]),isFalse);
    expect(isAuthorizedScope(['A'],null,['A']),isFalse);
    expect(isAuthorizedScope(['A'],['A'],['A','A']),isFalse);
  });
  test('real Basair literal verifier blocks manufactured quote',(){
    expect(verifyResearchReply(reply('التكافل'),[source],{'A'}),isNotNull);
    expect(verifyResearchReply(reply('مختلق'),[source],{'A'}),isNull);
    expect(verifyResearchReply(reply('التكافل',review:'missing'),[source],{'A'}),isNull);
    expect(verifyResearchReply(reply('التكافل'),[source],{'B'}),isNull);
    expect(verifyResearchReply(reply('التكافل'),[source.copyBody('changed')],{'A'}),isNull);
  });
}
