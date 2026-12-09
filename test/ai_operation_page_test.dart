import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_operation_page.dart';
import 'package:albaynat_true_rebuild/ai_run_profile.dart';
import 'package:albaynat_true_rebuild/ai_resource_manager.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';

class _Backend implements AiBackend {
  @override
  Future<List<double>> embed(String text) => throw StateError('must not be called');
  @override
  Future<String> complete(List<Map<String, String>> messages, {int maxTokens = 700}) =>
      throw StateError('must not be called');
  @override
  void cancel() {}
  @override
  Future<void> stop() async {}
}

const jaisHash = 'a8caa7fecf38d064f216f66d3d59641c1fbefdca9756af0703f4a872ab852eeb';
const embHash = '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439';

CatalogModel cm(String id, int bytes, String hash) => CatalogModel(
  id: id,
  paths: ['/m/$id.gguf'],
  bytes: bytes,
  expectedParts: 1,
  metadata: {'general.name': 'name-$id', 'llama.context_length': 4096, 'general.architecture': 'llama'},
  warnings: const [],
  identity: WeightIdentity([WeightPart(bytes, hash)], DateTime.utc(2026, 12, 2)),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('CREATE TABLE local_meta(key TEXT PRIMARY KEY, value TEXT)');
    await db.execute('CREATE TABLE ai_indexed(segment_id INTEGER, model TEXT)');
    await db.insert('ai_indexed', {'segment_id': 1, 'model': 'IDX'});
    await ModelCatalogStore(db).save(
      ModelCatalog(models: [cm('j', 5592226016, jaisHash), cm('e', 639150592, embHash)]),
    );
  });
  tearDown(() => db.close());

  Future<void> tick(WidgetTester t) async {
    await t.runAsync(() async {
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await t.pump();
      }
    });
    await t.pumpAndSettle();
  }

  Future<void> open(WidgetTester t, {AiBackend? backend, ResourceProbe? probe, AiOptions options = const AiOptions()}) async {
    t.view.physicalSize = const Size(1200, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
      home: AiOperationPage(db: db, activeIndexId: 'IDX', backend: backend, probe: probe, options: options),
    ));
    await tick(t);
  }

  testWidgets('empty registry: nothing assigned automatically, honest status', (t) async {
    await open(t);
    expect(find.textContaining('السجل فارغ'), findsOneWidget);
    expect(find.textContaining('غير مُسنَد'), findsWidgets);
    expect(find.byKey(const Key('op-mode')), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('sync from catalog registers models without assigning any task', (t) async {
    await open(t);
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    expect(find.textContaining('أُضيف 2'), findsOneWidget);
    final saved = await t.runAsync(() => ModelRegistryStore(db).load());
    expect(saved!.entries.length, 2);
    expect(saved.entries.every((e) => e.tasks.isEmpty), isTrue);
    expect(saved.defaults, isEmpty);
    // The recommendation is shown as a hint with an explicit button.
    expect(find.textContaining('توصية من بصمة الحزمة المثبتة'), findsWidgets);
    expect(find.textContaining('غير مُسنَد'), findsWidgets);
  });

  testWidgets('applying a recommendation binds embedding to the LIVE index id, no reindex', (t) async {
    await open(t);
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    final reg = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    final emb = reg.entries.firstWhere((e) => e.recommendedKind == ModelKind.embedding);
    await t.ensureVisible(find.byKey(ValueKey('op-apply-${emb.id}')));
    await t.tap(find.byKey(ValueKey('op-apply-${emb.id}')));
    await tick(t);
    final after = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    expect(after.byId(emb.id)!.indexId, 'IDX');
    expect(after.byId(emb.id)!.tasks, {ModelTask.embedding});
    final idx = await t.runAsync(() => db.query('ai_indexed'));
    expect(idx!.length, 1);
    expect(idx.single['model'], 'IDX');
  });

  testWidgets('mode switch persists, touches only its key, keeps registry/catalog/index', (t) async {
    await open(t);
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    final before = {
      for (final r in (await t.runAsync(() => db.query('local_meta')))!)
        if (r['key'] != operationModeMetaKey) r['key']: r['value'],
    };
    await t.tap(find.byKey(const Key('op-mode')));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('يدوي —').last);
    await tick(t);
    final s = (await t.runAsync(() => OperationSettingsStore(db).load()))!;
    expect(s.mode, AiOperationMode.manual);
    final after = {
      for (final r in (await t.runAsync(() => db.query('local_meta')))!)
        if (r['key'] != operationModeMetaKey) r['key']: r['value'],
    };
    expect(after, before);
    expect((await t.runAsync(() => db.query('ai_indexed')))!.length, 1);
  });

  testWidgets('single mode: choose one language model; every language task points at it', (t) async {
    await open(t);
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    var reg = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    final jais = reg.entries.firstWhere((e) => e.recommendedKind == ModelKind.llm);
    await t.ensureVisible(find.byKey(ValueKey('op-apply-${jais.id}')));
    await t.tap(find.byKey(ValueKey('op-apply-${jais.id}')));
    await tick(t);
    await t.tap(find.byKey(const Key('op-mode')));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('نموذج واحد —').last);
    await tick(t);
    await t.tap(find.byKey(const Key('op-single')));
    await t.pumpAndSettle();
    await t.tap(find.text('name-j').last);
    await tick(t);
    final s = (await t.runAsync(() => OperationSettingsStore(db).load()))!;
    expect(s.mode, AiOperationMode.single);
    expect(s.singleModelId, jais.id);
    for (final label in ['المحادثة', 'قراءة الأدلة', 'التحليل']) {
      expect(find.textContaining('$label: name-j'), findsOneWidget, reason: label);
    }
    // classify/review are not registered for this model: unassigned, never given to another.
    expect(find.textContaining('تصنيف الأسئلة: غير مُسنَد'), findsOneWidget);
  });

  testWidgets('setting a default via the page saves to the registry (CAS) and survives reload', (t) async {
    await open(t);
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    final reg = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    final jais = reg.entries.firstWhere((e) => e.recommendedKind == ModelKind.llm);
    await t.ensureVisible(find.byKey(ValueKey('op-apply-${jais.id}')));
    await t.tap(find.byKey(ValueKey('op-apply-${jais.id}')));
    await tick(t);
    final btn = find.byKey(ValueKey('op-default-chat-${jais.id}'));
    await t.ensureVisible(btn);
    await t.tap(btn);
    await tick(t);
    final saved = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    expect(saved.defaults[ModelTask.chat], jais.id);
    // Re-open: the same default comes back from the database.
    await t.pumpWidget(const SizedBox.shrink());
    await open(t);
    expect(find.textContaining('المحادثة: name-j'), findsOneWidget);
  });

  testWidgets('adapter note reports capability from the real backend type, never calls it', (t) async {
    await open(t, backend: _Backend());
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    final reg = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    final jais = reg.entries.firstWhere((e) => e.recommendedKind == ModelKind.llm);
    await t.ensureVisible(find.byKey(ValueKey('op-apply-${jais.id}')));
    await t.tap(find.byKey(ValueKey('op-apply-${jais.id}')));
    await tick(t);
    // _Backend implements only AiBackend: chat is supported, read is not.
    expect(
      find.descendant(of: find.byKey(const ValueKey('op-task-chat')), matching: find.textContaining('المحوّل يدعم المهمة')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byKey(const ValueKey('op-task-read')), matching: find.textContaining('لا يدعم')),
      findsOneWidget,
    );
    expect(t.takeException(), isNull);
  });

  testWidgets('resources: unknown figures are shown as unknown, never as OK; nothing is written', (t) async {
    await open(t, probe: FixedResourceProbe(ResourceSnapshot(source: 'unknown')));
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    final reg = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    final jais = reg.entries.firstWhere((e) => e.recommendedKind == ModelKind.llm);
    await t.ensureVisible(find.byKey(ValueKey('op-apply-${jais.id}')));
    await t.tap(find.byKey(ValueKey('op-apply-${jais.id}')));
    await tick(t);
    final before = await t.runAsync(() => db.query('local_meta', orderBy: 'key'));
    await t.ensureVisible(find.byKey(const Key('op-resources')));
    await t.tap(find.byKey(const Key('op-resources')));
    await tick(t);
    expect(find.textContaining('غير معروف'), findsWidgets);
    expect(find.textContaining('الذاكرة المتاحة غير معروفة'), findsOneWidget);
    expect(find.textContaining('تتابع'), findsWidgets);
    final after = await t.runAsync(() => db.query('local_meta', orderBy: 'key'));
    expect(after, before, reason: 'resource check is read-only');
    expect(t.takeException(), isNull);
  });

  testWidgets('resources: measured need that cannot fit is blocked and explained', (t) async {
    const gib = 1024 * 1024 * 1024;
    await open(
      t,
      probe: FixedResourceProbe(ResourceSnapshot(
        totalRamBytes: 8 * gib,
        availRamBytes: 4 * gib,
        source: 'test',
        cpuThreads: 4,
      )),
    );
    await t.tap(find.byKey(const Key('op-sync')));
    await tick(t);
    var reg = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    final jais = reg.entries.firstWhere((e) => e.recommendedKind == ModelKind.llm);
    await t.ensureVisible(find.byKey(ValueKey('op-apply-${jais.id}')));
    await t.tap(find.byKey(ValueKey('op-apply-${jais.id}')));
    await tick(t);
    // Owner-measured figure (simulated here): 6 GiB needed vs 4-2 GiB budget.
    await t.runAsync(() async {
      final store = ModelRegistryStore(db);
      final base = await store.load();
      final next = base.replace(base.byId(jais.id)!.copyWith(
        need: const ResourceNeed(ramBytes: 6 * gib, measured: true),
      ));
      await store.save(next, base: base);
    });
    await t.pumpWidget(const SizedBox());
    await open(t, probe: FixedResourceProbe(ResourceSnapshot(
      totalRamBytes: 8 * gib,
      availRamBytes: 4 * gib,
      source: 'test',
      cpuThreads: 4,
    )));
    await t.ensureVisible(find.byKey(const Key('op-resources')));
    await t.tap(find.byKey(const Key('op-resources')));
    await tick(t);
    expect(find.text('الخطة محجوبة'), findsOneWidget);
    expect(find.textContaining('الاحتياج المقيس أكبر'), findsOneWidget);
    expect(find.textContaining('4.0 GiB'), findsWidgets);
    reg = (await t.runAsync(() => ModelRegistryStore(db).load()))!;
    expect(reg.byId(jais.id)!.state, isNot(ModelState.running), reason: 'nothing was loaded');
  });

  testWidgets('corrupt stored registry: error shown, nothing overwritten, controls disabled', (t) async {
    await t.runAsync(() => db.insert('local_meta', {'key': registryMetaKey, 'value': '{broken'}));
    await open(t);
    expect(find.textContaining('تعذر قراءة السجل أو الإعداد'), findsOneWidget);
    final btn = t.widget<FilledButton>(find.byKey(const Key('op-sync')));
    expect(btn.onPressed, isNull);
    expect((await t.runAsync(() => db.query('local_meta', where: 'key=?', whereArgs: [registryMetaKey])))!.single['value'], '{broken');
  });
  testWidgets('editable profiles save independently of mode, catalog and current index',(t) async {
    final base=OperationSettings(mode:AiOperationMode.manual);
    await t.runAsync(()=>OperationSettingsStore(db).save(base));
    final before=await t.runAsync(()=>db.query('local_meta'));
    await open(t);
    await t.tap(find.byKey(const Key('op-profiles')));await tick(t);
    await t.enterText(find.byKey(const Key('op-profile-context')),'6144');
    await t.tap(find.text('حفظ ملف التشغيل'));await tick(t);
    final profiles=await t.runAsync(()=>RunProfileStore(db).load());
    expect(profiles!['fast']!.context,6144);
    final settings=await t.runAsync(()=>OperationSettingsStore(db).load());
    expect(settings!.mode,AiOperationMode.manual);
    final after=await t.runAsync(()=>db.query('local_meta',where:'key!=?',whereArgs:[runProfilesMetaKey]));
    expect(after,before);expect((await t.runAsync(()=>db.query('ai_indexed')))!.single['model'],'IDX');
    expect(t.takeException(),isNull);
  });
  testWidgets('arbitrary catalog model roles can be assigned without names or index edits',(t) async {
    final catalog=await t.runAsync(()=>ModelCatalogStore(db).load());
    final reg=ModelRegistry().syncCatalog(catalog!).registry;
    await t.runAsync(()=>ModelRegistryStore(db).save(reg,base:ModelRegistry()));
    await open(t);
    final id=reg.entries.first.id;
    await t.ensureVisible(find.byKey(ValueKey('op-edit-$id')));
    await t.tap(find.byKey(ValueKey('op-edit-$id')));await tick(t);
    await t.tap(find.byType(DropdownButtonFormField<ModelKind>));await t.pumpAndSettle();
    await t.tap(find.text('نموذج لغوي').last);await t.pumpAndSettle();
    await t.tap(find.text('حفظ الأدوار'));await tick(t);
    final saved=await t.runAsync(()=>ModelRegistryStore(db).load());
    expect(saved!.byId(id)!.tasks,languageTasks);expect(saved.byId(id)!.kind,ModelKind.llm);
    expect((await t.runAsync(()=>db.query('ai_indexed')))!.single['model'],'IDX');
    expect(t.takeException(),isNull);
  });

}
