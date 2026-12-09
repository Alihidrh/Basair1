import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_library_language.dart';
import 'package:albaynat_true_rebuild/ai_library_language_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT)',
    );
  });
  tearDown(() async => db.close());
  Future<void> tick(WidgetTester t) async {
    await t.runAsync(() async {
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await t.pump();
      }
    });
    await t.pumpAndSettle();
  }

  Future<void> open(WidgetTester t) async {
    t.view.physicalSize = const Size(1200, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(home: LibraryLanguagePage(db: db)));
    await tick(t);
  }

  testWidgets(
    'owner edits saved policy and explicitly approves a term; no dictionary is invented',
    (t) async {
      await open(t);
      expect(find.textContaining('0 مصطلحا'), findsNothing);
      final initial = await t.runAsync(() => LibraryLanguageStore(db).load());
      expect(initial!.terms, isEmpty);
      await t.tap(find.byKey(const Key('language-edit-style')));
      await tick(t);
      await t.enterText(
        find.byKey(const Key('language-style-rules')),
        'لغة يضبطها المالك ويحافظ فيها على القيود',
      );
      await t.tap(find.text('حفظ إصدار جديد'));
      await tick(t);
      expect(
        (await t.runAsync(() => LibraryLanguageStore(db).load()))!.styleRules,
        contains('يضبطها المالك'),
      );
      await t.tap(find.byKey(const Key('language-add-term')));
      await tick(t);
      await t.enterText(
        find.byKey(const Key('language-term-preferred')),
        'مصطلح يقره المالك',
      );
      await t.tap(find.text('اعتماد المصطلح'));
      await tick(t);
      final saved = await t.runAsync(() => LibraryLanguageStore(db).load());
      expect(saved!.terms.single.preferred, 'مصطلح يقره المالك');
      expect(saved.version, 2);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets('cancelling an edit never changes current policy', (t) async {
    await open(t);
    await t.tap(find.byKey(const Key('language-add-term')));
    await tick(t);
    await t.enterText(
      find.byKey(const Key('language-term-preferred')),
      'لفظ لم يعتمد',
    );
    await t.tap(find.text('إلغاء'));
    await tick(t);
    expect(
      (await t.runAsync(() => LibraryLanguageStore(db).load()))!.terms,
      isEmpty,
    );
    expect(t.takeException(), isNull);
  });
}
