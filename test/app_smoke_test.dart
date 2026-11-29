import 'dart:io';

import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/main.dart';
import 'package:albaynat_true_rebuild/content_filters.dart';
import 'package:albaynat_true_rebuild/original_reader.dart';
import 'package:albaynat_true_rebuild/reader_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory support;
  late LibraryDatabase store;

  setUpAll(() async {
    final root = await Directory('.test-data').absolute.create(recursive: true);
    support = await root.createTemp('interface_');
    store = await LibraryDatabase.open(supportDirectory: support);
  });
  tearDownAll(() async {
    await store.close();
    await support.delete(recursive: true);
  });

  testWidgets('desktop interface renders and navigation opens without errors', (tester) async {
    tester.view.physicalSize = const Size(1366, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: Directionality(textDirection: TextDirection.rtl, child: DesktopHome(store: store))));
    await tester.runAsync(() async {
      for(var attempt=0;attempt<150;attempt++){
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        if(find.textContaining('721 مادة').evaluate().isNotEmpty)break;
      }
    });
    await tester.pump();
    expect(find.text('بصائر'), findsOneWidget);
    expect(find.byKey(const Key('basair-workbench-navigation')),findsOneWidget);
    expect(find.textContaining('721 مادة'), findsOneWidget);

    for (final label in ['تهيئات التصنيفات', 'استيراد وتصدير', 'تحديثات الإنترنت', 'حول البرنامج', 'المكتبة والمحرر']) {
      await tester.tap(find.text(label).first);
      await tester.pumpAndSettle();
    }
    tester.view.physicalSize = const Size(1024, 768);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('restored home, settings and original reader open at desktop widths', (tester) async {
    tester.view.physicalSize = const Size(1024,768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Future<void> settleIO(bool Function() loaded) async {
      await tester.runAsync(() async {
        for(var i=0;i<150;i++) {
          await Future<void>.delayed(const Duration(milliseconds:100));
          await tester.pump();
          if(loaded())break;
        }
      });
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(AlbaynatApp(store:store));
    await settleIO(()=>find.textContaining('721 مادة').evaluate().isNotEmpty);
    expect(find.byKey(const Key('basair-bottom-navigation')),findsOneWidget);
    expect(find.text('بصائر'),findsOneWidget);
    expect(find.text('المُحْتَوَى'),findsOneWidget);
    expect(find.text('مَفَاهِيْم قُرْآنِيّة'),findsOneWidget);
    await tester.tap(find.byTooltip('الإعدادات').first);
    await tester.pumpAndSettle();
    expect(find.text('اختر نوع الخط'),findsOneWidget);
    await tester.tap(find.text('تحديث المحتوى'));
    await tester.pumpAndSettle();
    expect(find.text('تحديث القاعدة الداخلية الآن'),findsOneWidget);
    await tester.tap(find.text('رابط مصدر التحديث'));
    await settleIO(()=>find.byKey(const Key('update-source-url')).evaluate().isNotEmpty);
    await tester.enterText(find.byKey(const Key('update-source-url')),'http://example.com/text/');
    await tester.tap(find.text('حفظ المصدر'));
    await tester.pumpAndSettle();
    expect(find.textContaining('أدخل رابط مجلد التحديث'),findsOneWidget);
    await tester.enterText(find.byKey(const Key('update-source-url')),'https://edu.albayynat.net.ye/text/');
    await tester.tap(find.text('حفظ المصدر'));
    await settleIO(()=>find.byKey(const Key('update-source-url')).evaluate().isEmpty);
    await tester.tap(find.byTooltip('رجوع'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('الرئيسية').first);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of:find.byKey(const Key('basair-bottom-navigation')),matching:find.text('المكتبة')));
    await tester.pumpAndSettle();
    for(final dimension in ['type','year','occasion']) {
      expect(find.byKey(Key('filter-$dimension')),findsOneWidget);
    }
    final all=await tester.runAsync(()=>store.documents(limit:2000));
    final categories=await tester.runAsync(()=>store.categories());
    final type=categories!.firstWhere((c)=>c.dimension=='type'&&c.name=='كلمات').id;
    final year=categories.firstWhere((c)=>c.dimension=='year'&&c.name=='1448').id;
    final occasion=categories.firstWhere((c)=>c.dimension=='occasion'&&c.count>0).id;
    for(final values in [[type,null,null],[null,year,null],[null,null,occasion],[type,year,occasion]]) {
      for(var i=0;i<3;i++) {
        tester.widget<DropdownButton<int>>(find.byKey(Key('filter-${['type','year','occasion'][i]}'))).onChanged!(values[i]??0);
        await tester.pumpAndSettle();
      }
      final expected=all!.where((d)=>d.language=='arabic' && matchesCategory(d,values[0],categories) && matchesCategory(d,values[1],categories) && matchesCategory(d,values[2],categories)).length;
      expect(tester.widget<Text>(find.byKey(const Key('content-result-count'))).data,'$expected مادة');
    }
    await tester.tap(find.byKey(const Key('reset-content-filters')));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const Key('content-result-count'))).data,'680 مادة');
    final tiles=find.byType(ListTile);
    expect(tiles,findsWidgets);
    await tester.tap(tiles.first);
    await settleIO(()=>find.text('تعليمات القراءة').evaluate().isNotEmpty);
    if(find.text('موافق').evaluate().isNotEmpty) {
      await tester.tap(find.text('موافق')); await tester.pumpAndSettle();
    }
    expect(find.byTooltip('العناوين الفرعية'),findsOneWidget);
    expect(find.text('قصاصة فنية'),findsOneWidget);
    await tester.tap(find.byTooltip('العناوين الفرعية'));
    await tester.pumpAndSettle();
    expect(find.text('العناوين الفرعية'),findsOneWidget);
    await tester.tap(find.text('إغلاق'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:200)));
    expect(tester.takeException(),isNull);
  });

  testWidgets('compact home keeps shortcuts visible and Basair about and settings adapt to narrow windows',(tester) async {
    tester.view.physicalSize=const Size(1024,768);tester.view.devicePixelRatio=1;
    addTearDown(tester.view.resetPhysicalSize);addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(AlbaynatApp(store:store));
    await tester.runAsync(() async {for(var i=0;i<60;i++){await Future<void>.delayed(const Duration(milliseconds:50));await tester.pump();if(find.textContaining('721 مادة').evaluate().isNotEmpty)break;}});
    await tester.pumpAndSettle();
    final nav=find.byKey(const Key('basair-bottom-navigation'));
    expect(tester.getSize(nav).height,60);
    expect(tester.getBottomLeft(find.byKey(const Key('home-shortcut-ai'))).dy,lessThan(tester.getTopLeft(nav).dy));
    await tester.tap(find.byTooltip('الإعدادات').first);await tester.pumpAndSettle();
    expect((tester.getTopLeft(find.text('القراءة والمظهر')).dx-tester.getTopLeft(find.text('المكتبة والبيانات')).dx).abs(),greaterThan(200));
    await tester.ensureVisible(find.text('حول التطبيق'));await tester.pumpAndSettle();await tester.tap(find.text('حول التطبيق'));await tester.pumpAndSettle();
    expect(find.byKey(const Key('basair-about')),findsOneWidget);
    expect(find.textContaining('مكتبة عربية للقراءة'),findsOneWidget);
    expect(find.text('ماذا يمكنك أن تنجز؟'),findsOneWidget);
    for(final size in [const Size(800,700),const Size(640,600)]) {
      tester.view.physicalSize=size;await tester.pumpAndSettle();expect(tester.takeException(),isNull);
    }
    await tester.tap(find.byTooltip('رجوع'));await tester.pumpAndSettle();
    final night=find.widgetWithText(ListTile,'الوضع الليلي');await tester.tap(night);await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('حول التطبيق'));await tester.pumpAndSettle();await tester.tap(find.text('حول التطبيق'));await tester.pumpAndSettle();
    expect(tester.takeException(),isNull);
    await tester.tap(find.byTooltip('رجوع'));await tester.pumpAndSettle();
    await tester.ensureVisible(night);await tester.pumpAndSettle();await tester.tap(night);await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());await tester.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:100)));
  });

  testWidgets('reader search and clipping controls preserve visible Arabic text', (tester) async {
    tester.view.physicalSize=const Size(1024,768);
    tester.view.devicePixelRatio=1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final reader=ReaderStore(store);
    await tester.runAsync(() async {
      await reader.initialize();
      await store.saveDocument(code:'ui82',title:'اختبار قارئ',subtitle:'',date:'',audio:'',video:'',categoryIds:{});
      await store.saveSegment('arabic:ui82',sequence:'001',body:'بسم الله الرَّحمن الرَّحيم');
      await store.saveSegment('arabic:ui82',sequence:'002',body:'الحمد لله — إِلَى الْقُرْآنِ');
      await store.saveSegment('arabic:ui82',sequence:'003',body:'الله نور السماوات والأرض');
    });
    final item=await tester.runAsync(()=>store.documentById('arabic:ui82'));
    await tester.pumpWidget(MaterialApp(home:Directionality(textDirection:TextDirection.rtl,child:OriginalReader(
      library:store,reader:reader,item:item!,preferences:{'help':'false'},
    ))));
    await tester.runAsync(() async {
      for(var i=0;i<50;i++) {
        await Future<void>.delayed(const Duration(milliseconds:100));await tester.pump();
        if(find.byKey(const Key('reader-find')).evaluate().isNotEmpty)break;
      }
    });
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('reader-find')),'الله');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reader-match-count')),findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('reader-match-count'))).data,isNot(contains('المطابقة: 0')));
    await tester.tap(find.byTooltip('النتيجة التالية'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const Key('reader-match-count'))).data,contains(' — 1/'));
    await tester.tap(find.byTooltip('النتيجة السابقة'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('مسح بحث المادة'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reader-match-count')),findsNothing);
    await tester.tap(find.text('قصاصة فنية'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('clipping-text')),'نص قصاصة مع تشكيل إِلَى الْقُرْآنِ');
    tester.widget<DropdownButtonFormField<TextAlign>>(find.byKey(const Key('clipping-alignment'))).onChanged!(TextAlign.center);
    await tester.pumpAndSettle();
    tester.widget<DropdownButtonFormField<TextDirection>>(find.byKey(const Key('clipping-direction'))).onChanged!(TextDirection.ltr);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('clipping-bold')));
    await tester.tap(find.byKey(const Key('clipping-bold')));
    await tester.pumpAndSettle();
    final preview=tester.widget<Text>(find.byKey(const Key('clipping-preview-text')));
    expect(preview.textAlign,TextAlign.center);
    expect(preview.textDirection,TextDirection.ltr);
    expect(preview.style!.fontWeight,FontWeight.bold);
    expect(preview.data,contains('إِلَى الْقُرْآنِ'));
    await tester.tap(find.text('إغلاق'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:200)));
    expect(tester.takeException(),isNull);
  });
}
