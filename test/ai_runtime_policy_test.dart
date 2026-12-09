// Policy/measurement fixtures, not real model evaluation or parallel hardware proof.
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_resource_manager.dart';
import 'package:albaynat_true_rebuild/ai_run_profile.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';

ModelEntry model(
  String id, {
  int bytes = 100,
  bool measured = false,
  String? scope,
  List<ModelTestRecord> tests = const [],
}) => ModelEntry(
  id: id,
  name: id,
  origin: ModelOrigin.localFile,
  catalogId: id,
  weightId: 'weights-$id',
  engine: engineLlamaCpp,
  kind: ModelKind.llm,
  tasks: languageTasks,
  bytes: bytes,
  tests: tests,
  need: ResourceNeed(
    ramBytes: 1 << 30,
    measured: measured,
    measurementKey: scope,
  ),
);
void main() {
  test(
    'new language roles inherit old declarations without rewriting old JSON',
    () {
      final old = model('a').copyWith(
        tasks: {
          ModelTask.chat,
          ModelTask.read,
          ModelTask.analyze,
          ModelTask.classify,
          ModelTask.review,
        },
      );
      final r = ModelRegistry.decode(ModelRegistry(entries: [old]).encode());
      for (final role in languageTasks) {
        expect(
          resolveOperation(r, OperationSettings()).of(role).entry?.id,
          'a',
        );
      }
      expect(r.entries.single.tasks, old.tasks);
    },
  );
  test(
    'auto uses only exact human-reviewed real-library evaluation provenance',
    () {
      ModelTestRecord grade({
        bool reviewed = true,
        String engine = 'engine',
        EvidenceLevel level = EvidenceLevel.realLibrary,
      }) => ModelTestRecord(
        task: ModelTask.read,
        passed: true,
        level: level,
        at: DateTime.utc(2026),
        weightsIdentity: 'weights-b',
        engineIdentity: engine,
        configurationIdentity: 'cfg',
        questionKind: 'compare',
        questionSetId: 'IA-01:approved-v1',
        qualityScore: 95,
        humanReviewed: reviewed,
      );
      final a = model('a', bytes: 1),
          b = model('b', bytes: 1000, tests: [grade()]);
      RoutingContext context() => const RoutingContext(
        questionKind: 'compare',
        configurationIdentity: 'cfg',
        engineIdentities: {engineLlamaCpp: 'engine'},
      );
      OperationPlan plan(ModelEntry b) => resolveOperation(
        ModelRegistry(entries: [a, b], defaults: {ModelTask.read: 'a'}),
        OperationSettings(),
        routing: context(),
      );
      expect(plan(b).of(ModelTask.read).entry!.id, 'b');
      expect(plan(b).of(ModelTask.read).source, AssignmentSource.evaluated);
      for (final record in [
        grade(reviewed: false),
        grade(engine: 'stale'),
        grade(level: EvidenceLevel.automated),
      ]) {
        final p = plan(b.copyWith(tests: [record]));
        expect(p.of(ModelTask.read).entry!.id, 'a');
        expect(p.of(ModelTask.read).source, isNot(AssignmentSource.evaluated));
      }
    },
  );
  test(
    'run profiles customize budgets and CPU policy independently of assignment modes',
    () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute(
        'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT)',
      );
      try {
        await OperationSettingsStore(
          db,
        ).save(OperationSettings(mode: AiOperationMode.manual));
        final before = (await db.query('local_meta')).single['value'];
        final profiles = Map<String, AiRunProfile>.of(
          await RunProfileStore(db).load(),
        );
        profiles['balanced'] = const AiRunProfile(
          id: 'balanced',
          context: 6144,
          outputTokens: 1500,
          threads: 0,
          reranker: 'bypass',
        );
        await RunProfileStore(db).save(profiles);
        final actual = (await RunProfileStore(db).load())['balanced']!;
        expect(actual.context, 6144);
        expect(actual.threadCount(16), 15);
        expect(actual.threadCount(128, manual: 8), 8);
        expect(
          actual.apply(const AiOptions(), processors: 128).effectiveThreads,
          127,
        );
        expect(
          (await OperationSettingsStore(db).load()).mode,
          AiOperationMode.manual,
        );
        expect(
          (await db.query(
            'local_meta',
            where: 'key=?',
            whereArgs: [operationModeMetaKey],
          )).single['value'],
          before,
        );
      } finally {
        await db.close();
      }
    },
  );
  test(
    'parallel execution requires both scoped measured capacity and actual adapter admissions',
    () async {
      final snapshot = ResourceSnapshot(
        totalRamBytes: 16 << 30,
        availRamBytes: 12 << 30,
        cpuThreads: 8,
        source: 'synthetic',
      );
      Future<int> maximum({required int slots, required bool scoped}) async {
        var active = 0, peak = 0;
        final jobs = [
          for (final id in ['a', 'b'])
            (
              entry: model(id, measured: true, scope: scoped ? 'scope' : null),
              execute: () async {
                active++;
                if (active > peak) peak = active;
                await Future<void>.delayed(const Duration(milliseconds: 10));
                active--;
                return 1;
              },
            ),
        ];
        final scheduler = RuntimeResourceScheduler(
          probe: FixedResourceProbe(snapshot),
          options: const AiOptions(singleModel: false, gpuLayers: 0),
          measurementKey: (_, __) => 'scope',
          maxParallelAdmissions: slots,
          onEvent: (_, __) {},
        );
        expect(await scheduler.independent(jobs, preferParallel: true), [1, 1]);
        return peak;
      }

      expect(await maximum(slots: 2, scoped: true), 2);
      expect(await maximum(slots: 1, scoped: true), 1);
      expect(await maximum(slots: 2, scoped: false), 1);
    },
  );
  test(
    'cancellation while waiting on resource admission never starts a model',
    () async {
      final gate = Completer<ResourceSnapshot>();
      final probe = _WaitingProbe(gate);
      var started = false;
      final scheduler = RuntimeResourceScheduler(
        probe: probe,
        options: const AiOptions(),
        measurementKey: (_, __) => 'scope',
        onEvent: (_, __) {},
      );
      final work = scheduler.run(
        model('a'),
        resident: [],
        evict: () async {},
        execute: (_) async {
          started = true;
          return 1;
        },
      );
      final rejected = expectLater(work, throwsA(isA<AiCancelled>()));
      scheduler.cancel();
      gate.complete(ResourceSnapshot());
      await rejected;
      expect(started, false);
    },
  );
  test(
    'switch retirement is confirmed before a new measured memory admission',
    () async {
      var freed = false, started = false, probes = 0;
      final scheduler = RuntimeResourceScheduler(
        probe: _CallbackProbe(() async {
          probes++;
          return ResourceSnapshot(
            totalRamBytes: 8 << 30,
            availRamBytes: (freed ? 6 : 2) << 30,
            source: 'synthetic',
          );
        }),
        options: const AiOptions(gpuLayers: 0),
        measurementKey: (_, __) => 'scope',
        onEvent: (_, __) {},
      );
      final value = await scheduler.run(
        model('b', measured: true, scope: 'scope'),
        resident: [model('a', measured: true, scope: 'scope')],
        evict: () async {
          freed = true;
        },
        execute: (retain) async {
          expect(freed, true);
          expect(retain, false);
          started = true;
          return 7;
        },
      );
      expect(value, 7);
      expect(started, true);
      expect(probes, 2);
    },
  );
}

class _WaitingProbe implements ResourceProbe {
  _WaitingProbe(this.gate);
  final Completer<ResourceSnapshot> gate;
  @override
  Future<ResourceSnapshot> read() => gate.future;
}

class _CallbackProbe implements ResourceProbe {
  _CallbackProbe(this.callback);
  final Future<ResourceSnapshot> Function() callback;
  @override
  Future<ResourceSnapshot> read() => callback();
}
