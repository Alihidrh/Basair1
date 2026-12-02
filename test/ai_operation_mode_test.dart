import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';

ModelEntry llm(String id, {Set<ModelTask>? tasks, bool ext = false}) => ext
    ? ModelEntry(
        id: id,
        name: id,
        origin: ModelOrigin.externalProvider,
        providerRef: 'p-$id',
        engine: engineExternal,
        kind: ModelKind.llm,
        tasks: tasks ?? {ModelTask.chat},
        enabled: true,
      )
    : ModelEntry(
        id: id,
        name: id,
        origin: ModelOrigin.localFile,
        catalogId: 'c-$id',
        engine: engineLlamaCpp,
        kind: ModelKind.llm,
        tasks: tasks ??
            {ModelTask.chat, ModelTask.read, ModelTask.analyze},
      );

ModelEntry emb(String id, String idx) => ModelEntry(
  id: id,
  name: id,
  origin: ModelOrigin.localFile,
  catalogId: 'c-$id',
  engine: engineLlamaCpp,
  kind: ModelKind.embedding,
  tasks: {ModelTask.embedding},
  indexId: idx,
);

ModelEntry rr(String id) => ModelEntry(
  id: id,
  name: id,
  origin: ModelOrigin.localFile,
  catalogId: 'c-$id',
  engine: engineLlamaCpp,
  kind: ModelKind.reranker,
  tasks: {ModelTask.rerank},
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('auto', () {
    test('uses registry defaults; sole local candidate is inferred', () {
      var r = ModelRegistry().add(llm('a')).add(emb('e', 'I')).add(rr('r'));
      r = r.setDefault('a', ModelTask.chat).setDefault('e', ModelTask.embedding);
      final p = resolveOperation(r, OperationSettings(), activeIndexId: 'I');
      expect(p.of(ModelTask.chat).source, AssignmentSource.registryDefault);
      expect(p.of(ModelTask.read).source, AssignmentSource.inferredSole);
      expect(p.of(ModelTask.read).entry!.id, 'a');
      expect(p.of(ModelTask.rerank).entry!.id, 'r');
      expect(p.of(ModelTask.embedding).entry!.id, 'e');
    });
    test('embedding is never inferred (T14): no default → noDefault', () {
      final r = ModelRegistry().add(emb('e', 'I'));
      final p = resolveOperation(r, OperationSettings(), activeIndexId: 'I');
      expect(p.of(ModelTask.embedding).failure, AssignmentFailure.noDefault);
    });
    test('two candidates without default → ambiguous, no guess', () {
      final r = ModelRegistry().add(llm('a')).add(llm('b'));
      final p = resolveOperation(r, OperationSettings());
      expect(p.of(ModelTask.chat).failure, AssignmentFailure.ambiguous);
      expect(p.unassigned, contains(ModelTask.chat));
    });
    test('external providers are never inferred', () {
      final r = ModelRegistry().add(llm('x', ext: true));
      final p = resolveOperation(r, OperationSettings());
      expect(p.of(ModelTask.chat).failure, AssignmentFailure.noDefault);
    });
    test('an explicit external default is honoured but flags the send grant', () {
      var r = ModelRegistry().add(llm('x', ext: true));
      r = r.setDefault('x', ModelTask.chat);
      final a = resolveOperation(r, OperationSettings()).of(ModelTask.chat);
      expect(a.ok, isTrue);
      expect(a.requiresSendGrant, isTrue);
    });
    test('embedding default with a different index identity fails', () {
      var r = ModelRegistry().add(emb('e', 'I'));
      r = r.setDefault('e', ModelTask.embedding);
      expect(
        resolveOperation(r, OperationSettings(), activeIndexId: 'OTHER')
            .of(ModelTask.embedding)
            .failure,
        AssignmentFailure.indexMismatch,
      );
    });
    test('problem default → ineligible, not silently replaced', () {
      var r = ModelRegistry().add(llm('a')).add(llm('b'));
      r = r.setDefault('a', ModelTask.chat);
      r = r.setState('a', ModelState.problem, note: 'x');
      // registry clears nothing on setState; resolver reads defaults map.
      final p = resolveOperation(r, OperationSettings());
      expect(p.of(ModelTask.chat).failure, AssignmentFailure.ineligible);
    });
  });

  group('single', () {
    test('one language model serves every task it supports; no second LLM', () {
      var r = ModelRegistry().add(llm('a')).add(llm('b')).add(rr('r'));
      r = r.setDefault('b', ModelTask.chat); // default must NOT win here
      final p = resolveOperation(
        r,
        OperationSettings(mode: AiOperationMode.single, singleModelId: 'a'),
      );
      for (final t in [ModelTask.chat, ModelTask.read, ModelTask.analyze]) {
        expect(p.of(t).entry!.id, 'a');
        expect(p.of(t).source, AssignmentSource.singleChoice);
      }
      expect(p.languageModelIds, {'a'});
      // classify/review are not registered for 'a' → unassigned, not given to b.
      expect(p.of(ModelTask.classify).failure, AssignmentFailure.taskNotSupported);
      expect(p.of(ModelTask.review).failure, AssignmentFailure.taskNotSupported);
      expect(p.languageModelIds.contains('b'), isFalse);
    });
    test('support models still resolve via auto in single mode', () {
      var r = ModelRegistry().add(llm('a')).add(rr('r')).add(emb('e', 'I'));
      r = r.setDefault('e', ModelTask.embedding);
      final p = resolveOperation(
        r,
        OperationSettings(mode: AiOperationMode.single, singleModelId: 'a'),
        activeIndexId: 'I',
      );
      expect(p.of(ModelTask.rerank).entry!.id, 'r');
      expect(p.of(ModelTask.embedding).entry!.id, 'e');
      expect(p.languageModelIds, {'a'});
    });
    test('missing / unknown / non-LLM choice fails by name', () {
      final r = ModelRegistry().add(llm('a')).add(rr('r'));
      expect(
        resolveOperation(r, OperationSettings(mode: AiOperationMode.single))
            .of(ModelTask.chat)
            .failure,
        AssignmentFailure.noSingleChoice,
      );
      expect(
        resolveOperation(
          r,
          OperationSettings(mode: AiOperationMode.single, singleModelId: 'zz'),
        ).of(ModelTask.chat).failure,
        AssignmentFailure.unknownModel,
      );
      expect(
        resolveOperation(
          r,
          OperationSettings(mode: AiOperationMode.single, singleModelId: 'r'),
        ).of(ModelTask.chat).failure,
        AssignmentFailure.notALanguageModel,
      );
    });
  });

  group('manual', () {
    test('only explicit choices; no defaults, no inference', () {
      var r = ModelRegistry().add(llm('a')).add(llm('b'));
      r = r.setDefault('a', ModelTask.chat);
      final p = resolveOperation(
        r,
        OperationSettings(
          mode: AiOperationMode.manual,
          manual: {ModelTask.read: 'b'},
        ),
      );
      expect(p.of(ModelTask.read).entry!.id, 'b');
      expect(p.of(ModelTask.read).source, AssignmentSource.manualChoice);
      expect(p.of(ModelTask.chat).failure, AssignmentFailure.notAssigned);
    });
    test('manual choice still obeys task support, eligibility and T14', () {
      var r = ModelRegistry().add(llm('a', tasks: {ModelTask.chat})).add(emb('e', 'I'));
      final s = OperationSettings(
        mode: AiOperationMode.manual,
        manual: {ModelTask.analyze: 'a', ModelTask.embedding: 'e', ModelTask.chat: 'ghost'},
      );
      final p = resolveOperation(r, s, activeIndexId: 'OTHER');
      expect(p.of(ModelTask.analyze).failure, AssignmentFailure.taskNotSupported);
      expect(p.of(ModelTask.embedding).failure, AssignmentFailure.indexMismatch);
      expect(p.of(ModelTask.chat).failure, AssignmentFailure.unknownModel);
      r = r.setState('a', ModelState.problem, note: 'x');
      final p2 = resolveOperation(
        r,
        OperationSettings(mode: AiOperationMode.manual, manual: {ModelTask.chat: 'a'}),
      );
      expect(p2.of(ModelTask.chat).failure, AssignmentFailure.ineligible);
    });
    test('disabled external provider chosen manually is ineligible', () {
      final r = ModelRegistry().addExternalProvider(
        name: 'x',
        providerRef: 'p',
        tasks: {ModelTask.chat},
        newId: () => 'ext',
      );
      final p = resolveOperation(
        r,
        OperationSettings(mode: AiOperationMode.manual, manual: {ModelTask.chat: 'ext'}),
      );
      expect(p.of(ModelTask.chat).failure, AssignmentFailure.ineligible);
    });
  });

  group('plan', () {
    test('every task always has an assignment or a named failure', () {
      for (final m in AiOperationMode.values) {
        final p = resolveOperation(ModelRegistry(), OperationSettings(mode: m));
        expect(p.assignments.keys.toSet(), ModelTask.values.toSet());
        for (final a in p.assignments.values) {
          expect(a.ok || a.reason.isNotEmpty, isTrue);
        }
      }
    });
    test('resolver does not mutate the registry', () {
      final r = ModelRegistry().add(llm('a'));
      final before = r.encode();
      resolveOperation(r, OperationSettings(mode: AiOperationMode.single, singleModelId: 'a'));
      expect(r.encode(), before);
    });
    test('mode name is independent of AiOptions.singleModel', () {
      // The two settings live in different places and cannot clash.
      expect(const AiOptions().toJson().containsKey('aiOperationMode'), isFalse);
      expect(OperationSettings().encode().contains('singleModel"'), isFalse);
      expect(OperationSettings().encode().contains('aiOperationMode'), isTrue);
    });
  });

  group('settings serialization and store', () {
    test('round trip', () {
      final s = OperationSettings(
        mode: AiOperationMode.manual,
        singleModelId: 'a',
        manual: {ModelTask.read: 'b', ModelTask.chat: 'a'},
      );
      expect(OperationSettings.decode(s.encode()).encode(), s.encode());
      expect(OperationSettings().mode, AiOperationMode.auto, reason: 'auto is the default');
    });
    test('rejects corruption', () {
      for (final bad in [
        '{',
        '[]',
        '{"version":2}',
        '{"version":1,"aiOperationMode":"x","manual":{}}',
        '{"version":1,"aiOperationMode":"auto","manual":{"nope":"a"}}',
        '{"version":1,"aiOperationMode":"auto","manual":{"chat":3}}',
        '{"version":1,"aiOperationMode":"auto","singleModelId":5,"manual":{}}',
      ]) {
        expect(() => OperationSettings.decode(bad), throwsA(anything), reason: bad);
      }
    });
    late Database db;
    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('CREATE TABLE local_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)');
      await db.execute('CREATE TABLE ai_indexed(segment_id INTEGER, model TEXT)');
      await db.insert('ai_indexed', {'segment_id': 1, 'model': 'M'});
    });
    tearDown(() => db.close());
    test('default when absent; save/load; switching touches only its key', () async {
      await db.insert('local_meta', {'key': catalogMetaKey, 'value': ModelCatalog().encode()});
      await db.insert('local_meta', {'key': registryMetaKey, 'value': ModelRegistry().encode()});
      final before = {
        for (final r in await db.query('local_meta')) r['key']: r['value'],
      };
      final store = OperationSettingsStore(db);
      expect((await store.load()).mode, AiOperationMode.auto);
      for (final m in AiOperationMode.values) {
        await store.save(OperationSettings(mode: m, singleModelId: 'a'));
        expect((await store.load()).mode, m);
      }
      final after = {
        for (final r in await db.query('local_meta'))
          if (r['key'] != operationModeMetaKey) r['key']: r['value'],
      };
      expect(after, before);
      expect((await db.query('ai_indexed')).length, 1, reason: 'indexes untouched');
    });
    test('corrupt stored value is an error, never auto-reset', () async {
      await db.insert('local_meta', {'key': operationModeMetaKey, 'value': '{broken'});
      expect(OperationSettingsStore(db).load(), throwsA(anything));
      expect((await db.query('local_meta')).single['value'], '{broken');
    });
  });
}
