import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';

int _n = 0;
String Function() ids() => () => 'r${_n++}';

WeightIdentity ident(int bytes, String hash) => WeightIdentity([
  WeightPart(bytes, hash),
], DateTime.utc(2026, 12, 2));

const h1 =
    'a8caa7fecf38d064f216f66d3d59641c1fbefdca9756af0703f4a872ab852eeb';
const hx =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

CatalogModel cm(
  String id, {
  WeightIdentity? identity,
  int bytes = 1000,
  List<String> warnings = const [],
  String name = 'تجربة',
}) => CatalogModel(
  id: id,
  paths: ['/m/$id.gguf'],
  bytes: bytes,
  expectedParts: 1,
  metadata: {
    'general.architecture': 'llama',
    'general.name': name,
    'llama.context_length': 4096,
  },
  warnings: warnings,
  identity: identity,
);

ModelEntry llm(String id, {Set<ModelTask>? tasks}) => ModelEntry(
  id: id,
  name: 'llm-$id',
  origin: ModelOrigin.localFile,
  catalogId: 'c-$id',
  engine: engineLlamaCpp,
  kind: ModelKind.llm,
  tasks: tasks ?? {ModelTask.chat, ModelTask.read},
);

ModelEntry emb(String id, String index) => ModelEntry(
  id: id,
  name: 'emb-$id',
  origin: ModelOrigin.localFile,
  catalogId: 'c-$id',
  engine: engineLlamaCpp,
  kind: ModelKind.embedding,
  tasks: {ModelTask.embedding},
  indexId: index,
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('validation', () {
    test('local entry needs catalog ref, no provider ref', () {
      expect(
        () => ModelEntry(
          id: 'a',
          name: 'n',
          origin: ModelOrigin.localFile,
          engine: engineLlamaCpp,
        ),
        throwsFormatException,
      );
      expect(
        () => ModelEntry(
          id: 'a',
          name: 'n',
          origin: ModelOrigin.localFile,
          catalogId: 'c',
          providerRef: 'x',
          engine: engineLlamaCpp,
        ),
        throwsFormatException,
      );
    });
    test('tasks must match kind', () {
      expect(
        () => llm('a', tasks: {ModelTask.embedding}),
        throwsFormatException,
      );
      expect(
        () => ModelEntry(
          id: 'a',
          name: 'n',
          origin: ModelOrigin.localFile,
          catalogId: 'c',
          engine: engineLlamaCpp,
          tasks: {ModelTask.chat},
        ),
        throwsFormatException,
        reason: 'unknown kind can hold no tasks',
      );
    });
    test('embedding needs explicit index id; index id only for embedding', () {
      expect(
        () => ModelEntry(
          id: 'a',
          name: 'n',
          origin: ModelOrigin.localFile,
          catalogId: 'c',
          engine: engineLlamaCpp,
          kind: ModelKind.embedding,
          tasks: {ModelTask.embedding},
        ),
        throwsFormatException,
      );
      expect(
        () => ModelEntry(
          id: 'a',
          name: 'n',
          origin: ModelOrigin.localFile,
          catalogId: 'c',
          engine: engineLlamaCpp,
          kind: ModelKind.llm,
          tasks: {ModelTask.chat},
          indexId: 'i',
        ),
        throwsFormatException,
      );
    });
    test('bad id/name/negatives are refused', () {
      for (final bad in [
        () => llm(' a'),
        () => llm(''),
        () => ModelEntry(
          id: 'a',
          name: ' ',
          origin: ModelOrigin.localFile,
          catalogId: 'c',
          engine: engineLlamaCpp,
        ),
        () => ModelEntry(
          id: 'a',
          name: 'n',
          origin: ModelOrigin.localFile,
          catalogId: 'c',
          engine: engineLlamaCpp,
          bytes: -1,
        ),
      ]) {
        expect(bad, throwsFormatException);
      }
    });
  });

  group('state machine', () {
    test('legal path registered→ready→loading→running→stopped→ready', () {
      var r = ModelRegistry().add(llm('a'));
      for (final s in [
        ModelState.ready,
        ModelState.loading,
        ModelState.running,
        ModelState.stopped,
        ModelState.ready,
      ]) {
        r = r.setState('a', s);
        expect(r.byId('a')!.state, s);
      }
    });
    test('illegal transitions are refused', () {
      final r = ModelRegistry().add(llm('a'));
      expect(() => r.setState('a', ModelState.running), throwsFormatException);
      expect(() => r.setState('a', ModelState.loading), throwsFormatException);
      final p = r.setState('a', ModelState.problem, note: 'x');
      expect(() => p.setState('a', ModelState.running), throwsFormatException);
    });
    test('problem needs a description and clears note on recovery', () {
      final r = ModelRegistry().add(llm('a'));
      expect(
        () => r.setState('a', ModelState.problem),
        throwsFormatException,
      );
      final p = r.setState('a', ModelState.problem, note: 'ملف مفقود');
      expect(p.byId('a')!.stateNote, 'ملف مفقود');
      final back = p.setState('a', ModelState.ready);
      expect(back.byId('a')!.stateNote, '');
    });
    test('canTransition table is total over enum values', () {
      for (final a in ModelState.values) {
        expect(canTransition(a, a), isTrue);
      }
      expect(canTransition(ModelState.registered, ModelState.running), isFalse);
    });
  });

  group('defaults per task', () {
    test('set, read, no silent fallback', () {
      var r = ModelRegistry().add(llm('a')).add(llm('b'));
      expect(r.defaultFor(ModelTask.chat), isNull);
      r = r.setDefault('a', ModelTask.chat);
      expect(r.defaultFor(ModelTask.chat)!.id, 'a');
      r = r.setDefault('b', ModelTask.read);
      expect(r.defaultFor(ModelTask.read)!.id, 'b');
      expect(r.defaultFor(ModelTask.analyze), isNull);
    });
    test('model without the task cannot be default', () {
      final r = ModelRegistry().add(llm('a', tasks: {ModelTask.chat}));
      expect(
        () => r.setDefault('a', ModelTask.analyze),
        throwsFormatException,
      );
    });
    test('problem model is not eligible; default disappears, never replaced',
        () {
      var r = ModelRegistry().add(llm('a')).add(llm('b'));
      r = r.setDefault('a', ModelTask.chat);
      r = r.setState('a', ModelState.problem, note: 'x');
      expect(r.defaultFor(ModelTask.chat), isNull);
      expect(
        () => r.setDefault('a', ModelTask.chat),
        throwsFormatException,
      );
    });
    test('removing task or entry drops its defaults only', () {
      var r = ModelRegistry().add(llm('a')).add(llm('b'));
      r = r.setDefault('a', ModelTask.chat).setDefault('b', ModelTask.read);
      final r2 = r.replace(r.byId('a')!.copyWith(tasks: {ModelTask.read}));
      expect(r2.defaults.containsKey(ModelTask.chat), isFalse);
      expect(r2.defaults[ModelTask.read], 'b');
      final r3 = r.remove('b');
      expect(r3.defaults.containsKey(ModelTask.read), isFalse);
      expect(r3.defaults[ModelTask.chat], 'a');
    });
    test('changing a default needs no code change, only data', () {
      var r = ModelRegistry().add(llm('a')).add(llm('b'));
      r = r.setDefault('a', ModelTask.chat).setDefault('b', ModelTask.chat);
      expect(r.defaultFor(ModelTask.chat)!.id, 'b');
    });
    test('clearDefault', () {
      var r = ModelRegistry().add(llm('a'));
      r = r.setDefault('a', ModelTask.chat).clearDefault(ModelTask.chat);
      expect(r.defaultFor(ModelTask.chat), isNull);
    });
  });

  group('embedding protection (T14)', () {
    test('embedding default with a different index identity is refused', () {
      final r = ModelRegistry().add(emb('e1', 'idx-A')).add(emb('e2', 'idx-B'));
      expect(
        () => r.setDefault('e2', ModelTask.embedding, activeIndexId: 'idx-A'),
        throwsFormatException,
      );
      final ok = r.setDefault('e1', ModelTask.embedding, activeIndexId: 'idx-A');
      expect(ok.defaultFor(ModelTask.embedding)!.id, 'e1');
    });
    test('assign embedding requires an index id', () {
      final r = ModelRegistry().add(
        ModelEntry(
          id: 'a',
          name: 'n',
          origin: ModelOrigin.localFile,
          catalogId: 'c',
          engine: engineLlamaCpp,
        ),
      );
      expect(
        () => r.assign(
          'a',
          kind: ModelKind.embedding,
          tasks: {ModelTask.embedding},
        ),
        throwsFormatException,
      );
      final ok = r.assign(
        'a',
        kind: ModelKind.embedding,
        tasks: {ModelTask.embedding},
        indexId: 'idx',
      );
      expect(ok.byId('a')!.indexId, 'idx');
    });
  });

  group('external providers', () {
    test('created disabled, no tasks assumed, never embedding', () {
      final r = ModelRegistry().addExternalProvider(
        name: 'مزود',
        providerRef: 'prov-1',
        tasks: {ModelTask.chat},
        newId: ids(),
      );
      final e = r.entries.single;
      expect(e.enabled, isFalse);
      expect(e.external, isTrue);
      expect(e.engine, engineExternal);
      expect(
        () => ModelRegistry().addExternalProvider(
          name: 'x',
          providerRef: 'p',
          tasks: {ModelTask.embedding},
        ),
        throwsFormatException,
      );
    });
    test('disabled provider cannot be default; per-send grant is not stored',
        () {
      var r = ModelRegistry().addExternalProvider(
        name: 'مزود',
        providerRef: 'p',
        tasks: {ModelTask.chat},
        newId: ids(),
      );
      final id = r.entries.single.id;
      expect(() => r.setDefault(id, ModelTask.chat), throwsFormatException);
      expect(
        externalSendAllowed(r.byId(id)!, grantForThisSend: true),
        isFalse,
        reason: 'disabled even with a grant',
      );
      r = r.setEnabled(id, true);
      expect(externalSendAllowed(r.byId(id)!, grantForThisSend: false), isFalse);
      expect(externalSendAllowed(r.byId(id)!, grantForThisSend: true), isTrue);
      expect(r.encode().contains('grant'), isFalse);
    });
    test('disabling drops the provider default', () {
      var r = ModelRegistry().addExternalProvider(
        name: 'مزود',
        providerRef: 'p',
        tasks: {ModelTask.chat},
        newId: ids(),
      );
      final id = r.entries.single.id;
      r = r.setEnabled(id, true).setDefault(id, ModelTask.chat);
      expect(r.defaultFor(ModelTask.chat), isNotNull);
      r = r.setEnabled(id, false);
      expect(r.defaultFor(ModelTask.chat), isNull);
      expect(r.defaults, isEmpty);
    });
    test('external provider cannot enter a local load state', () {
      expect(
        () => ModelEntry(
          id: 'x',
          name: 'n',
          origin: ModelOrigin.externalProvider,
          providerRef: 'p',
          engine: engineExternal,
          state: ModelState.running,
        ),
        throwsFormatException,
      );
    });
  });

  group('catalog sync', () {
    test('adds registered entries with hints only; no tasks assigned', () {
      final cat = ModelCatalog(
        models: [cm('c1', identity: ident(5592226016, h1)), cm('c2')],
      );
      final s = ModelRegistry().syncCatalog(cat, newId: ids());
      expect(s.added, ['c1', 'c2']);
      final e1 = s.registry.byCatalogId('c1')!;
      expect(e1.tasks, isEmpty, reason: 'hint is not an assignment');
      expect(e1.kind, ModelKind.unknown);
      expect(e1.recommendedKind, ModelKind.llm);
      expect(e1.recommendedTasks, contains(ModelTask.read));
      expect(e1.weightId, isNotNull);
      expect(e1.contextLength, 4096);
      expect(e1.engine, engineLlamaCpp);
      final e2 = s.registry.byCatalogId('c2')!;
      expect(e2.recommendedKind, ModelKind.unknown);
      expect(e2.weightId, isNull);
    });
    test('recommendation applies only on explicit call', () {
      final cat = ModelCatalog(models: [cm('c1', identity: ident(5592226016, h1))]);
      var r = ModelRegistry().syncCatalog(cat, newId: ids()).registry;
      final id = r.entries.single.id;
      r = r.applyRecommended(id);
      expect(r.byId(id)!.kind, ModelKind.llm);
      expect(r.byId(id)!.tasks, contains(ModelTask.analyze));
      expect(
        () => ModelRegistry()
            .syncCatalog(ModelCatalog(models: [cm('z')]), newId: ids())
            .registry
            .applyRecommended('r0'),
        throwsFormatException,
      );
    });
    test('embedding hint cannot be applied without an index identity', () {
      final cat = ModelCatalog(models: [
        cm(
          'e',
          identity: ident(
            639150592,
            '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439',
          ),
        ),
      ]);
      final r = ModelRegistry().syncCatalog(cat, newId: ids()).registry;
      final id = r.entries.single.id;
      expect(r.byId(id)!.recommendedKind, ModelKind.embedding);
      expect(() => r.applyRecommended(id), throwsFormatException);
      expect(
        r.applyRecommended(id, indexId: 'idx').byId(id)!.indexId,
        'idx',
      );
    });
    test('is idempotent and never deletes or duplicates', () {
      final cat = ModelCatalog(models: [cm('c1')]);
      final a = ModelRegistry().syncCatalog(cat, newId: ids());
      final b = a.registry.syncCatalog(cat, newId: ids());
      expect(b.added, isEmpty);
      expect(b.updated, isEmpty);
      expect(b.registry.entries.length, 1);
      expect(b.registry.entries.single.id, a.registry.entries.single.id);
    });
    test('vanished catalog record → problem, entry and defaults survive', () {
      var r = ModelRegistry().syncCatalog(ModelCatalog(models: [cm('c1')]), newId: ids()).registry;
      final id = r.entries.single.id;
      r = r.assign(id, kind: ModelKind.llm, tasks: {ModelTask.chat});
      r = r.setDefault(id, ModelTask.chat);
      final s = r.syncCatalog(ModelCatalog(), newId: ids());
      expect(s.missing, ['c1']);
      expect(s.registry.byId(id)!.state, ModelState.problem);
      expect(s.registry.entries.length, 1);
      expect(s.registry.defaultFor(ModelTask.chat), isNull);
    });
    test('changed weight identity → problem; assignments kept', () {
      var r = ModelRegistry()
          .syncCatalog(ModelCatalog(models: [cm('c1', identity: ident(10, h1))]), newId: ids())
          .registry;
      final id = r.entries.single.id;
      r = r.assign(id, kind: ModelKind.llm, tasks: {ModelTask.chat});
      final s = r.syncCatalog(
        ModelCatalog(models: [cm('c1', identity: ident(11, hx), bytes: 1000)]),
        newId: ids(),
      );
      final e = s.registry.byId(id)!;
      expect(e.state, ModelState.problem);
      expect(e.tasks, {ModelTask.chat});
      expect(s.updated, ['c1']);
    });
    test('incomplete catalog record is registered as problem', () {
      final s = ModelRegistry().syncCatalog(
        ModelCatalog(models: [cm('c1', warnings: ['جزء ناقص'])]),
        newId: ids(),
      );
      expect(s.registry.entries.single.state, ModelState.problem);
    });
    test('size refresh counts as update, state is preserved', () {
      var r = ModelRegistry()
          .syncCatalog(ModelCatalog(models: [cm('c1')]), newId: ids())
          .registry;
      final id = r.entries.single.id;
      r = r.setState(id, ModelState.ready);
      final s = r.syncCatalog(ModelCatalog(models: [cm('c1', bytes: 2000)]), newId: ids());
      expect(s.registry.byId(id)!.bytes, 2000);
      expect(s.registry.byId(id)!.state, ModelState.ready);
    });
  });

  group('tests record & resources', () {
    test('records only for assigned tasks; keeps best real level', () {
      var r = ModelRegistry().add(llm('a'));
      expect(
        () => r.recordTest(
          'a',
          ModelTestRecord(
            task: ModelTask.analyze,
            passed: true,
            level: EvidenceLevel.automated,
            at: DateTime.utc(2026),
          ),
        ),
        throwsFormatException,
      );
      r = r.recordTest(
        'a',
        ModelTestRecord(
          task: ModelTask.read,
          passed: true,
          level: EvidenceLevel.automated,
          at: DateTime.utc(2026),
        ),
      );
      expect(r.bestPassedLevel('a', ModelTask.read), EvidenceLevel.automated);
      r = r.recordTest(
        'a',
        ModelTestRecord(
          task: ModelTask.read,
          passed: true,
          level: EvidenceLevel.realModel,
          at: DateTime.utc(2026),
        ),
      );
      r = r.recordTest(
        'a',
        ModelTestRecord(
          task: ModelTask.chat,
          passed: false,
          level: EvidenceLevel.windows,
          at: DateTime.utc(2026),
        ),
      );
      expect(r.bestPassedLevel('a', ModelTask.read), EvidenceLevel.realModel);
      expect(r.bestPassedLevel('a', ModelTask.chat), isNull);
    });
    test('test list is capped', () {
      var r = ModelRegistry().add(llm('a'));
      for (var i = 0; i < maxTestRecords + 7; i++) {
        r = r.recordTest(
          'a',
          ModelTestRecord(
            task: ModelTask.chat,
            passed: true,
            level: EvidenceLevel.source,
            at: DateTime.utc(2026),
            note: 'n$i',
          ),
        );
      }
      expect(r.byId('a')!.tests.length, maxTestRecords);
      expect(r.byId('a')!.tests.last.note, 'n${maxTestRecords + 6}');
    });
    test('resource need unknown by default, measured flag explicit', () {
      final e = llm('a');
      expect(e.need.ramBytes, isNull);
      expect(e.need.measured, isFalse);
      expect(
        () => ResourceNeed.fromJson({'ramBytes': -1, 'vramBytes': null, 'measured': false}),
        throwsFormatException,
      );
    });
  });

  group('serialization', () {
    test('round trip keeps everything', () {
      var r = ModelRegistry()
          .add(llm('a'))
          .add(emb('e', 'idx'))
          .addExternalProvider(name: 'مزود', providerRef: 'p', tasks: {ModelTask.chat}, newId: ids());
      r = r.setDefault('a', ModelTask.chat).setDefault('e', ModelTask.embedding);
      r = r.recordTest(
        'a',
        ModelTestRecord(
          task: ModelTask.chat,
          passed: true,
          level: EvidenceLevel.source,
          at: DateTime.utc(2026, 12, 2),
          note: 'ملاحظة',
        ),
      );
      final back = ModelRegistry.decode(r.encode());
      expect(back.encode(), r.encode());
      expect(back.revision, r.revision);
    });
    test('rejects corruption', () {
      final good = ModelRegistry().add(llm('a')).setDefault('a', ModelTask.chat);
      for (final bad in [
        '{',
        '[]',
        '{"version":2}',
        good.encode().replaceAll('"chat"', '"nonsense"'),
        good.encode().replaceAll('"defaults":{"chat":"a"}', '"defaults":{"chat":"zzz"}'),
        good.encode().replaceAll('"entries":[', '"entries":[null,'),
        'x' * (maxRegistryBytes + 1),
      ]) {
        expect(() => ModelRegistry.decode(bad), throwsA(anything), reason: bad.length > 80 ? 'long' : bad);
      }
    });
    test('duplicate ids / catalog refs refused', () {
      final r = ModelRegistry().add(llm('a'));
      expect(() => r.add(llm('a')), throwsFormatException);
      final dupCatalog = ModelEntry(
        id: 'other',
        name: 'n',
        origin: ModelOrigin.localFile,
        catalogId: 'c-a',
        engine: engineLlamaCpp,
      );
      expect(() => r.add(dupCatalog), throwsFormatException);
    });
    test('no secret or url fields exist in the encoding', () {
      final r = ModelRegistry().addExternalProvider(
        name: 'مزود',
        providerRef: 'label',
        newId: ids(),
      );
      final text = r.encode().toLowerCase();
      for (final w in ['apikey', 'api_key', '"token"', 'secret', '"url"', 'endpoint', 'http']) {
        expect(text.contains(w), isFalse, reason: w);
      }
    });
  });

  group('store', () {
    late Database db;
    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('CREATE TABLE local_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    });
    tearDown(() => db.close());

    test('empty load, save, reload; separate key from the catalog', () async {
      final store = ModelRegistryStore(db);
      final base = await store.load();
      expect(base.entries, isEmpty);
      final next = base.add(llm('a'));
      await store.save(next, base: base);
      expect((await store.load()).entries.single.id, 'a');
      final keys = (await db.query('local_meta')).map((r) => r['key']).toList();
      expect(keys, [registryMetaKey]);
      expect(registryMetaKey, isNot(catalogMetaKey));
    });
    test('stale writer is refused and stored data is intact', () async {
      final store = ModelRegistryStore(db);
      final base = await store.load();
      await store.save(base.add(llm('a')), base: base);
      expect(
        () => store.save(base.add(llm('b')), base: base),
        throwsStateError,
      );
      final now = await store.load();
      expect(now.entries.map((e) => e.id), ['a']);
      await store.save(now.add(llm('b')), base: now);
      expect((await store.load()).entries.length, 2);
    });
    test('saving does not touch the catalog record or other keys', () async {
      await db.insert('local_meta', {'key': catalogMetaKey, 'value': ModelCatalog().encode()});
      await db.insert('local_meta', {'key': 'ai_fts_v1_ready', 'value': '1'});
      final before = await db.query('local_meta', orderBy: 'key');
      final store = ModelRegistryStore(db);
      final base = await store.load();
      await store.save(base.add(llm('a')), base: base);
      final after = await db.query('local_meta', where: 'key!=?', whereArgs: [registryMetaKey], orderBy: 'key');
      expect(after, before);
    });
    test('a corrupt stored value surfaces as an error, never auto-reset', () async {
      await db.insert('local_meta', {'key': registryMetaKey, 'value': '{broken'});
      final store = ModelRegistryStore(db);
      expect(store.load(), throwsA(anything));
      expect((await db.query('local_meta')).single['value'], '{broken');
    });
  });
}
