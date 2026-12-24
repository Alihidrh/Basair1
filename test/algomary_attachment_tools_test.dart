import 'dart:convert';
import 'dart:io';
import 'package:albaynat_true_rebuild/algomary_attachment_tools.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';

Future<XFile> fixture(String name,List<int> bytes)async{
  final d=await Directory.systemTemp.createTemp('basair_gateway_attachment_');
  addTearDown(()=>d.delete(recursive:true));
  final f=File('${d.path}/$name');await f.writeAsBytes(bytes);return XFile(f.path);
}
const approvedTools=['documents.read','ocr','stt'];
class Fake {
  final calls=<String>[];
  bool oldPdf=false,partialPdf=false,denyOcr=false;
  int audioRequests=0;
  Map<String,dynamic> account()=>{'id':'synthetic-account','enabled':true,
    'policy':{'tools':denyOcr?['documents.read','stt']:approvedTools}};
  Future<Map<String,dynamic>> request(Uri base,String route,String? token,Map<String,dynamic>? body)async{
    calls.add(route);expect(base.host,'127.0.0.1');
    if(route=='/api/accounts/login'){
      expect(token,isNull);
      return {'token':'alg-account-${'a'*43}','expires':DateTime.now().millisecondsSinceEpoch~/1000+600,'account':account()};
    }
    expect(token,'alg-account-${'a'*43}');
    if(route=='/api/accounts/me')return {'account':account()};
    if(route=='/api/accounts/logout')return {'ok':true};
    if(route=='/api/status')return {'engine':'llama.cpp-direct','tools':['documents','ocr','stt-wav']};
    if(route=='/api/documents/read'){
      expect(body?['format'],'pdf');
      return {'text':'نص محدد 472','truncated':partialPdf,'limits':'PDF first 30 pages',if(!oldPdf)'warnings':[]};
    }
    if(route=='/api/ocr')return {'text':'OCR تجريبي'};
    if(route=='/api/studio/prepare'){
      // Mock-only header; no generated audio, no actual media inference.
      final frame=List<int>.filled(44,0);
      frame.setRange(0,4,ascii.encode('RIFF'));frame.setRange(8,12,ascii.encode('WAVE'));
      return {'duration':1.0,'has_audio':true,'audio':[{'start':0.0,'end':1.0,'data':base64Encode(frame)}]};
    }
    if(route=='/api/stt'){audioRequests++;return {'text':'تفريغ تجريبي'};}
    throw StateError('unexpected route');
  }
  Future<AlgomaryAttachmentSession> login()=>AlgomaryAttachmentSession.login(endpoint:'http://127.0.0.1:18110',username:'test',password:'synthetic-password',ownerConfirmedInternalServer:true,transport:request);
}
void main(){
  test('refuses plaintext network and credentials in URL',(){
    expect(()=>privateAttachmentEndpoint('http://192.0.2.1:18110'),throwsFormatException);
    expect(()=>privateAttachmentEndpoint('https://user:pass@example.invalid'),throwsFormatException);
    expect(privateAttachmentEndpoint('https://example.invalid:18110').scheme,'https');
  });
  test('requires explicit selected file consent and bounded PDF metadata',()async{
    final f=Fake(),session=await f.login();addTearDown(session.close);
    final x=await fixture('synthetic.pdf',ascii.encode('%PDF-1.4'));
    await expectLater(session.read(x,approvedSelectedFileUpload:false),throwsStateError);
    expect(f.calls, isNot(contains('/api/documents/read')));
    f.oldPdf=true;
    await expectLater(session.read(x,approvedSelectedFileUpload:true),throwsStateError);
    f.oldPdf=false;f.partialPdf=true;
    await expectLater(session.read(x,approvedSelectedFileUpload:true),throwsStateError);
    f.partialPdf=false;
    final text=await session.read(x,approvedSelectedFileUpload:true);
    expect(text,contains('SHA-256'));expect(text,contains('نص محدد 472'));
    expect(text,contains('لا OCR'));expect(await File(x.path).readAsBytes(),ascii.encode('%PDF-1.4'));
  });
  test('OCR route enforces account scope before any upload',()async{
    final f=Fake(),session=await f.login();addTearDown(session.close);
    final img=await fixture('synthetic.png',[137,80,78,71,13,10,26,10]);
    f.denyOcr=true;
    await expectLater(session.read(img,approvedSelectedFileUpload:true),throwsStateError);
    expect(f.calls,isNot(contains('/api/ocr')));
    f.denyOcr=false;
    final txt=await session.read(img,approvedSelectedFileUpload:true);
    expect(txt,contains('OCR آلي دون توثيق دقة'));
    expect(txt,contains('OCR تجريبي'));
  });
  test('mock audio transport retains timestamps, no generation, no generic model',()async{
    final f=Fake(),session=await f.login();addTearDown(session.close);
    final x=await fixture('selected.wav',[1,2,3]); // mock-only, no real audio artifact
    final txt=await session.read(x,approvedSelectedFileUpload:true);
    expect(txt,contains('0.00–1.00 ثانية'));
    expect(txt,contains('تفريغ تجريبي'));
    expect(f.audioRequests,1);expect(f.calls,isNot(contains('/v1/chat/completions')));
  });
}
