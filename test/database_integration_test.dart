import 'dart:io';
import 'package:path/path.dart' as p;

import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/model.dart';
import 'package:albaynat_true_rebuild/reader_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Basair Windows identity resolves old libraries without copying or replacing data', () async {
    final root=await Directory('.test-data').createTemp('basair_paths_');
    try {
      final legacy=Directory(p.join(root.path, 'albaynat_true_rebuild'));
      final packaged=Directory(p.join(root.path, 'com.example', 'albaynat_true_rebuild'));
      final branded=Directory(p.join(root.path, 'com.example', 'Basair'));
      Future<File> marker(Directory support,String value) async {
        final folder=await Directory('${support.path}/AlbaynatFlutterRebuiltV6').create(recursive:true);
        return File('${folder.path}/albaynat.sqlite').writeAsString(value);
      }
      Future<Directory> resolve()=>LibraryDatabase.resolveWindowsSupportDirectory(roaming:root,currentSupport:branded);
      expect((await resolve()).path,legacy.path);
      final brandFile=await marker(branded,'new branding data');
      expect((await resolve()).path,branded.path);
      final packagedFile=await marker(packaged,'packaged legacy data');
      expect((await resolve()).path,packaged.path);
      final oldFile=await marker(legacy,'original library, vectors, sessions and preferences');
      expect((await resolve()).path,legacy.path);
      expect(await oldFile.readAsString(),'original library, vectors, sessions and preferences');
      expect(await packagedFile.readAsString(),'packaged legacy data');
      expect(await brandFile.readAsString(),'new branding data');
    } finally {await root.delete(recursive:true);}
  });

  test('real seed migrates, edits persist, and imports preserve user content', () async {
    final root = await Directory('.test-data').create(recursive: true);
    final support = await root.createTemp('library_');
    LibraryDatabase? store;
    try {
      store = await LibraryDatabase.open(supportDirectory: support);
      final counts = await store.statistics();
      expect(counts['documents'], 721);
      expect(counts['segments'], 45342);
      expect(await store.documentById('arabic:685'), isNotNull);
      expect(await store.segments('arabic:685'), isNotEmpty);
      expect(await File('${store.databasePath}.installing').exists(), isFalse);

      final reader = ReaderStore(store);
      await reader.initialize();
      final concepts = await reader.concepts();
      expect(concepts.length, greaterThan(3000));
      await reader.initialize();
      expect((await reader.concepts()).length, concepts.length);
      expect(normalizeArabic('إِلَى الْقُرْآنِ'), 'الي القران');
      final allWords = await reader.search('الطمع الظلم', scope:'subtitle');
      expect(allWords.any((r)=>r['document_id']=='arabic:030' && r['sequence']=='025'),isTrue);
      expect(await reader.search('الطمع الظلم',scope:'subtitle',mode:'phrase'),isEmpty);
      expect(await reader.search('الطمع كلمةغيرموجودة',scope:'subtitle',mode:'any'),isNotEmpty);
      expect(await reader.search('السيد',documentIds:{}),isEmpty);
      final scoped=await reader.search('السيد',scope:'title',documentIds:{'arabic:685'},limit:1);
      expect(scoped.single['document_id'],'arabic:685');
      expect(await reader.search('الطمع الظلم',scope:'subtitle',documentIds:{'arabic:685'}),isEmpty);
      final bodyScope=await reader.search('الله',scope:'body',documentIds:{'arabic:030'},limit:1);
      expect(bodyScope.single['document_id'],'arabic:030');
      await reader.bookmark('arabic:030',sequence:'025',collection:'اختبار',note:'ملاحظة محفوظة');
      await reader.bookmark('arabic:030',sequence:'025',collection:'اختبار',note:'ملاحظة محدثة');
      expect(await reader.bookmarks(collection:'اختبار'),hasLength(1));
      expect(await reader.bookmarkText(),contains('ملاحظة محدثة'));
      await reader.remember('arabic:030',position:123.5);
      await reader.setPreference('font','Bashir');

      final type = await store.addCategory('type', 'اختبار');
      final child = await store.addCategory('type', 'فرع الاختبار', parent: type);
      final occasion = await store.addCategory('occasion', 'مناسبة اختبار');
      final year = await store.addCategory('year', '1448');
      await store.saveDocument(
        code: 'test-001', title: 'عنوان اختباري', subtitle: 'وصف محفوظ',
        date: '1448', audio: '', video: '', categoryIds: {child, occasion, year},
      );
      await store.saveSegment('arabic:test-001', sequence: '001', body: 'نص يدوي محفوظ');
      final filtered = await store.documents(type: type, occasion: occasion, year: year);
      expect(filtered.map((item) => item.id), contains('arabic:test-001'));
      await store.importEntries([
        ImportEntry(code: 'test-001', title: 'عنوان مستورد', segments: const [
          {'sequence': '001', 'body': 'لا ينبغي استبدال النص اليدوي'},
          {'sequence': '002', 'body': 'مقطع جديد'},
        ]),
      ]);
      expect((await store.documentById('arabic:test-001'))!.title, 'عنوان اختباري');
      expect((await store.segments('arabic:test-001')).first.body, 'نص يدوي محفوظ');
      expect(await store.segments('arabic:test-001'), hasLength(2));
      await store.db.insert('original_headings',{'document_id':'arabic:test-001','sequence':'002','title':'مصطلحفهرسمميز','date_text':'','classification':''});
      final combined=await reader.search('مصطلحفهرسمميز',scope:'all',documentIds:{'arabic:test-001'});
      expect(combined.single['sequence'],'002');
      expect(await reader.search('مصطلحفهرسمميز',scope:'body',documentIds:{'arabic:test-001'}),isEmpty);
      expect(await reader.search('عنوان',limit:0),isEmpty);
      final deduplicated=await reader.search('الطمع الظلم',scope:'all',documentIds:{'arabic:030'});
      expect(deduplicated.any((r)=>r['sequence']=='025'),isTrue);
      expect(deduplicated.map((r)=>(r['document_id'],r['sequence'])).toSet().length,deduplicated.length);
      expect(await File(await store.backup()).exists(), isTrue);
      await store.close();
      store = null;

      store = await LibraryDatabase.open(supportDirectory: support);
      final reopenedReader=ReaderStore(store);
      await reopenedReader.initialize();
      expect((await reopenedReader.preferences())['font'],'Bashir');
      expect((await reopenedReader.lastPosition('arabic:030'))!['position'],123.5);
      expect((await reopenedReader.history()).first['id'],'arabic:030');
      final saved=(await reopenedReader.bookmarks()).single;
      expect(saved['note'],'ملاحظة محدثة');
      await reopenedReader.removeBookmark(saved['id'] as int);
      expect(await reopenedReader.bookmarks(),isEmpty);
      expect((await store.documentById('arabic:test-001'))!.subtitle, 'وصف محفوظ');
      expect((await store.statistics())['documents'], 722);
      await store.deleteDocument('arabic:test-001');
      expect(await store.segments('arabic:test-001'), isEmpty);
      expect((await store.statistics())['documents'], 721);
    } finally {
      await store?.close();
      await support.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
