import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/original_data.dart';
import 'package:albaynat_true_rebuild/reader_store.dart';
import 'package:albaynat_true_rebuild/transfers.dart';
import 'package:albaynat_true_rebuild/updates.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory support;
  late LibraryDatabase store;
  final payload=<String,String>{
    'new_ar_words.txt':r'900^000^#عنوان التحديث\nالسبت 1-9-1441ه' '\n' '900^001^مقطع جديد من الخادم\n',
    'new_ar_words_h.txt':r'900^000^عنوان التحديث\nالسبت 1-9-1441ه^محاضراتb004 s010' '\n'
      '900^001^عنوان فرعي أصلي^1-9-1441ه^محاضراتb004 s010\n',
    'new_s_link.txt':'900^https://edu.albayynat.net.ye/audio/900.mp3\n',
    'new_v_link.txt':'900^https://example.com/video/900\n',
    'my_tags.txt':'900^000^عنوان التحديث^رمضان1441\n',
  };
  MockClient clientFor(Map<String,String> files) => MockClient((request) async {
    final name=request.url.pathSegments.last;
    return http.Response(files[name]??'',files.containsKey(name)?200:404,headers:{'content-type':'text/plain; charset=utf-8'});
  });
  setUpAll(() async {
    final root=await Directory('.test-data').absolute.create(recursive:true);
    support=await root.createTemp('updates_');
    store=await LibraryDatabase.open(supportDirectory:support);
    await ReaderStore(store).initialize();
  });
  tearDownAll(() async {await store.close();await support.delete(recursive:true);});

  test('authentic reference headers parse title date and category without shifting fields',() async {
    final files=<String,Uint8List>{};
    for(final name in UpdateService.names) {
      files[name]=await File('Original_Update_Files/$name').readAsBytes();
    }
    final catalog=OriginalCatalog(jsonDecode(await rootBundle.loadString('assets/legacy/localization.json')) as Map<String,dynamic>);
    final batch=parseOriginalUpdate(files,catalog);
    final doc=batch.entries.singleWhere((d)=>d.code=='685');
    expect(doc.title,startsWith('كلمة السيد القائد'));
    expect(doc.title, isNot(contains(r'\n')));
    expect(doc.date,contains('1448'));
    expect(doc.legacy,'كلمات');
    expect(doc.type,contains('كلمات'));
    expect(doc.headings.length,greaterThan(1));
    expect(doc.segments.any((p)=>p['sequence']=='000'),isTrue);
    final stored=(await store.documentById('arabic:685'))!;
    expect(stored.date,contains('1448'));
    expect(stored.forDimension('type').any((c)=>c.name=='كلمات'),isTrue);
    expect((await store.documentById('arabic:183'))!.title,isNot(contains(r'\n')));
  });

  test('online update commits into SQLite without separate downloaded files and survives reopen',() async {
    final before=await store.statistics();
    final client=clientFor(payload);
    try {
      final result=await UpdateService(store,client:client).updateDatabase();
      expect(result.addedDocuments,1);
      expect(result.addedSegments,2);
      expect(await File(result.backupPath).exists(),isTrue);
      final doc=(await store.documentById('arabic:900'))!;
      expect(doc.title,'عنوان التحديث');
      expect(doc.date,'السبت 1-9-1441ه');
      expect(doc.names('occasion'),contains('يوم القدس العالمي'));
      expect(doc.names('year'),contains('1441'));
      expect(doc.names('type'),contains('سلسلة المحاضرات الرمضانية 1441هـ'));
      expect((await store.headings(doc.id)).any((h)=>h['title']=='عنوان فرعي أصلي'),isTrue);
      expect(await Directory('${store.folder.path}/staged_updates').exists(),isFalse);
      final again=await UpdateService(store,client:client).updateDatabase();
      expect(again.addedDocuments,0);expect(again.addedSegments,0);
      expect((await store.statistics())['documents'],before['documents']!+1);
      final reader=ReaderStore(store);
      await reader.bookmark(doc.id,sequence:'001',note:'علامة لا تضيع');
      final part=(await store.segments(doc.id)).last;
      await store.saveSegment(doc.id,id:part.id,sequence:part.sequence,body:'نص المستخدم المعدل');
      await UpdateService(store,client:client).updateDatabase();
      expect((await store.segments(doc.id)).last.body,'نص المستخدم المعدل');
      expect((await reader.bookmarks()).single['note'],'علامة لا تضيع');
      await store.close();
      store=await LibraryDatabase.open(supportDirectory:support);
      expect((await store.documentById(doc.id))!.title,'عنوان التحديث');
      expect((await store.db.query('local_meta',where:'key=?',whereArgs:['last_content_update'])).length,1);
    } finally {client.close();}
  });

  test('failed or invalid download does not partially merge or change successful timestamp',() async {
    final before=await store.statistics();
    final stamp=await store.db.query('local_meta',where:'key=?',whereArgs:['last_content_update']);
    for(final broken in [
      {...payload,'new_ar_words_h.txt':'<html>Server error</html>'},
      {...payload}..remove('new_ar_words_h.txt'),
      {...payload,'new_ar_words.txt':'invalid content row'},
    ]) {
      final client=clientFor(broken);
      try {await expectLater(UpdateService(store,client:client).updateDatabase(),throwsA(anything));}
      finally {client.close();}
      expect(await store.statistics(),before);
      expect(await store.db.query('local_meta',where:'key=?',whereArgs:['last_content_update']),stamp);
    }
  });

  test('database error rolls back materials headings tags and sync metadata together',() async {
    final before=await store.statistics();
    final files={for(final e in payload.entries)e.key:Uint8List.fromList(utf8.encode(e.value.replaceAll('900','901')))};
    await store.db.execute("CREATE TRIGGER reject_test_tag BEFORE INSERT ON original_tags WHEN NEW.code='901' BEGIN SELECT RAISE(ABORT, 'test rollback'); END");
    try {
      await expectLater(TransferService(store).importOriginalFiles(files,metadata:{'rollback_probe':'must_not_exist'}),throwsA(anything));
      expect(await store.documentById('arabic:901'),isNull);
      expect(await store.headings('arabic:901'),isEmpty);
      expect(await store.statistics(),before);
      expect(await store.db.query('local_meta',where:'key=?',whereArgs:['rollback_probe']),isEmpty);
    } finally {await store.db.execute('DROP TRIGGER reject_test_tag');}
  });
  test('same-origin HTTPS redirects and unavailable optional media do not block text sync',() async {
    final visited=<Uri>[];
    final client=MockClient((request) async {
      visited.add(request.url);
      final name=request.url.pathSegments.last;
      if(request.url.path.startsWith('/text/'))return http.Response('',302,headers:{'location':'/relocated/$name'});
      if(name=='new_s_link.txt')return http.Response('',403);
      if(name=='new_v_link.txt')return http.Response('<html>missing</html>',200,headers:{'content-type':'text/html'});
      return http.Response(payload[name]!,200,headers:{'content-type':'text/plain; charset=utf-8'});
    });
    try {
      final result=await UpdateService(store,client:client,retryDelay:Duration.zero).updateDatabase();
      expect(result.materials,1);expect(result.warnings,hasLength(2));
      expect(visited.any((u)=>u.path.endsWith('my_tags.txt')),isFalse);
      expect((await store.documentById('arabic:900'))!.title,'عنوان التحديث');
    } finally {client.close();}
  });

  test('HTTPS source can be configured and unsafe or credential-bearing URLs are rejected',() async {
    for(final bad in ['http://example.com/text/','https://user:pass@example.com/','https://example.com/a.txt','https://example.com/?token=x']) {
      expect(()=>UpdateService.validateSource(bad),throwsFormatException);
    }
    final updater=UpdateService(store);
    await updater.saveSource('https://updates.example.com/library');
    expect((await updater.configuredSource()).toString(),'https://updates.example.com/library/');
    final seen=<Uri>[];
    final client=MockClient((r) async {
      seen.add(r.url);final name=r.url.pathSegments.last;
      return http.Response(payload[name]??'',payload.containsKey(name)?200:404,headers:{'content-type':'text/plain; charset=utf-8'});
    });
    try {
      await UpdateService(store,client:client).updateDatabase();
      expect(seen.every((u)=>u.host=='updates.example.com'&&u.path.startsWith('/library/')),isTrue);
    } finally {await updater.saveSource(UpdateService.baseUrl);client.close();}
  });

  test('untrusted or insecure redirects are not followed and leave the database untouched',() async {
    final before=await store.statistics();
    for(final target in ['http://edu.albayynat.net.ye/text/a','https://untrusted.example/words.txt']) {
      var requests=0;
      final client=MockClient((r) async {requests++;return http.Response('',302,headers:{'location':target});});
      try {
        await expectLater(UpdateService(store,client:client).updateDatabase(),throwsA(isA<UpdateFailure>().having((e)=>e.code,'code','redirect_untrusted')));
        expect(requests,1);expect(await store.statistics(),before);
      } finally {client.close();}
    }
  });

  test('temporary network failure is retried but certificate errors are not bypassed',() async {
    var attempts=0;
    final client=MockClient((r) async {
      if(attempts++==0)throw http.ClientException('Connection reset',r.url);
      return http.Response(payload[r.url.pathSegments.last]??'',200,headers:{'content-type':'text/plain; charset=utf-8'});
    });
    try {await UpdateService(store,client:client,retryDelay:Duration.zero).updateDatabase();expect(attempts,5);}
    finally {client.close();}
    var tlsAttempts=0;
    final tls=MockClient((r) async {tlsAttempts++;throw http.ClientException('HandshakeException: CERTIFICATE_VERIFY_FAILED',r.url);});
    try {
      await expectLater(UpdateService(store,client:tls).updateDatabase(),throwsA(isA<UpdateFailure>().having((e)=>e.code,'code','tls')));
      expect(tlsAttempts,1);
    } finally {tls.close();}
  });

  test('streaming transfer has its own timeout separate from connection headers',() async {
    final client=MockClient.streaming((request,body) async {
      final data=utf8.encode(payload[request.url.pathSegments.last]!);
      Stream<List<int>> chunks() async* {
        for(var i=0;i<data.length;i+=40) {
          await Future<void>.delayed(const Duration(milliseconds:15));
          yield data.sublist(i,(i+40).clamp(0,data.length));
        }
      }
      return http.StreamedResponse(chunks(),200,headers:{'content-type':'text/plain; charset=utf-8'});
    });
    try {
      final result=await UpdateService(store,client:client,requestTimeout:const Duration(milliseconds:10),
        idleTimeout:const Duration(seconds:1),transferTimeout:const Duration(seconds:2)).updateDatabase();
      expect(result.materials,1);
    } finally {client.close();}
  });

  test('stalled stream is aborted and database is not modified',() async {
    final before=await store.statistics();
    Future<void>? aborted;
    final stream=StreamController<List<int>>();
    final client=MockClient.streaming((request,body) async {
      aborted=(request as http.Abortable).abortTrigger;
      return http.StreamedResponse(stream.stream,200);
    });
    try {
      await expectLater(UpdateService(store,client:client,retryCount:0,idleTimeout:const Duration(milliseconds:15)).updateDatabase(),
        throwsA(isA<UpdateFailure>().having((e)=>e.code,'code','timeout')));
      await aborted!.timeout(const Duration(seconds:1));
      expect(await store.statistics(),before);
    } finally {await stream.close();client.close();}
  });

  test('original protocol diagnostics request observed endpoints without interpreting or changing sync state',() async {
    final before=await store.statistics();
    final stamp=await store.db.query('local_meta',where:'key=?',whereArgs:['last_content_update']);
    final visited=<String>[],reports=<DownloadStatus>[];
    final client=MockClient((request) async {
      visited.add(request.url.pathSegments.last);
      return http.Response(request.url.path.endsWith('vr_new.txt')?'123':'opaque index format — not a manifest',200,headers:{'content-type':'text/plain; charset=utf-8'});
    });
    try {
      await UpdateService(store,client:client).inspectOriginalProtocol(onResult:reports.add);
      expect(visited,UpdateService.protocolNames);
      expect(reports.where((r)=>r.status=='تم الفحص فقط'),hasLength(2));
      expect(reports.last.message,contains('opaque index format'));
      expect(await store.statistics(),before);
      expect(await store.db.query('local_meta',where:'key=?',whereArgs:['last_content_update']),stamp);
    } finally {client.close();}
  });

  test('original diagnostic endpoints reject oversized or HTML responses',() async {
    for(final response in [
      http.Response('x'*65537,200),
      http.Response('<!DOCTYPE html><html>not protocol data</html>',200),
    ]) {
      final client=MockClient((_) async=>response);
      try {
        await expectLater(UpdateService(store,client:client).inspectOriginalProtocol(onResult:(_){}),throwsA(isA<UpdateFailure>()));
      } finally {client.close();}
    }
  });

  test('original download folder merges atomically without altering files or manual text',() async {
    final folder=await support.createTemp('original_downloads_');
    final originals={for(final e in payload.entries)e.key:e.value.replaceAll('900','910')};
    try {
      for(final e in originals.entries){await File('${folder.path}/${e.key}').writeAsString(e.value);}
      await File('${folder.path}/unrelated-private-profile.txt').writeAsString('must not be read or imported');
      final reports=<DownloadStatus>[];
      final result=await UpdateService(store).mergeOriginalDownloads(folder,onResult:reports.add);
      expect(result.addedDocuments,1);expect(result.addedSegments,2);
      expect(reports.where((r)=>r.status=='تمت القراءة').every((r)=>r.bytes>0),isTrue);
      expect(await File(result.backupPath).exists(),isTrue);
      final reader=ReaderStore(store);
      await reader.bookmark('arabic:910',sequence:'001',note:'علامة بعد الدمج');
      final part=(await store.segments('arabic:910')).last;
      await store.saveSegment('arabic:910',id:part.id,sequence:part.sequence,body:'تعديل مستخدم محفوظ');
      final repeated=await UpdateService(store).mergeOriginalDownloads(folder);
      expect(repeated.addedDocuments,0);expect(repeated.addedSegments,0);
      expect((await store.segments('arabic:910')).last.body,'تعديل مستخدم محفوظ');
      expect((await reader.bookmarks()).any((b)=>b['note']=='علامة بعد الدمج'),isTrue);
      for(final e in originals.entries){expect(await File('${folder.path}/${e.key}').readAsString(),e.value);}
      expect(await folder.list().length,originals.length+1);
      expect(await Directory('${store.folder.path}/staged_updates').exists(),isFalse);
    } finally {await folder.delete(recursive:true);}
  });

  test('missing changing invalid or symlinked original downloads cannot partially merge',() async {
    final folder=await support.createTemp('invalid_downloads_');
    final before=await store.statistics();
    final stamp=await store.db.query('local_meta',where:'key=?',whereArgs:['last_content_update']);
    Future<void> restore() async {
      for(final e in payload.entries){await File('${folder.path}/${e.key}').writeAsString(e.value.replaceAll('900','911'));}
    }
    try {
      await restore();
      await File('${folder.path}/new_ar_words_h.txt').delete();
      await expectLater(UpdateService(store).mergeOriginalDownloads(folder),throwsFormatException);
      await restore();
      await File('${folder.path}/new_ar_words_h.txt').writeAsString('malformed header');
      await expectLater(UpdateService(store).mergeOriginalDownloads(folder),throwsFormatException);
      await restore();
      await expectLater(UpdateService(store).mergeOriginalDownloads(folder,onResult:(r){
        if(r.filename=='new_ar_words_h.txt')File('${folder.path}/new_ar_words.txt').writeAsStringSync('still downloading');
      }),throwsFormatException);
      await restore();
      await File('${folder.path}/new_ar_words.txt').rename('${folder.path}/outside.txt');
      await Link('${folder.path}/new_ar_words.txt').create('${folder.path}/outside.txt');
      await expectLater(UpdateService(store).mergeOriginalDownloads(folder),throwsFormatException);
      expect(await store.documentById('arabic:911'),isNull);
      expect(await store.statistics(),before);
      expect(await store.db.query('local_meta',where:'key=?',whereArgs:['last_content_update']),stamp);
    } finally {await folder.delete(recursive:true);}
  });

}
