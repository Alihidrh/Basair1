// Real existing engine/HTTP entry points, synthetic GGUF/files/processes only.
import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_engine_adapter.dart';
import 'package:albaynat_true_rebuild/ai_role_runtime.dart';
import 'package:albaynat_true_rebuild/ai_resource_manager.dart';
import 'ai_memory_recovery_test.dart' show FakeProcess;
import 'ai_pipeline_integration_test.dart' show ScriptedLlama;
import 'package:albaynat_true_rebuild/local_ai_chat.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_setup.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'package:albaynat_true_rebuild/ai_supplementary_search.dart';
import 'ai_synthesis_test.dart' show cfg2;
import 'ai_supplementary_search_test.dart' show qc, small;

import 'ai_evidence_reader_test.dart' show RealHttp;
import 'ai_model_catalog_test.dart' show gguf;
import 'ai_supplementary_search_test.dart' show seed;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late LibraryDatabase library;
  late LocalAiStore store;
  late CatalogModel a, b;
  late ModelRegistry registry;
  AiRoleRuntime? runtime;
  final launches = <List<String>>[];
  final events = <Map<String, Object?>>[];
  Completer<void>? launchGate, launchStarted;
  var pipelineServer = false;
  setUpAll(() async {
    root = await Directory('.test-data').absolute.createTemp('role_runtime_');
    library = await LibraryDatabase.open(supportDirectory: root);
    store = LocalAiStore(library);
    await store.initialize();
    await seed(library);
    await Directory(p.join(root.path, 'engine')).create();
    await File(
      p.join(root.path, 'engine', 'server.exe'),
    ).writeAsString('synthetic executable');
    Future<CatalogModel> model(String id) async {
      final file = await File(
        p.join(root.path, 'engine', '$id.gguf'),
      ).writeAsBytes(gguf(extra: {'general.name': 'synthetic-$id'}));
      return CatalogModel(
        id: id,
        paths: [file.path],
        bytes: await file.length(),
        expectedParts: 1,
        metadata: (await inspectGguf(file)).values,
        warnings: const [],
        identity: await hashModelWeights([
          file.path,
        ], control: WeightHashControl()),
      );
    }

    a = await model('a');
    b = await model('b');
    await ModelCatalogStore(library.db).save(ModelCatalog(models: [a, b]));
  });
  setUp(() async {
    launches.clear();
    events.clear();
    launchGate = null;
    launchStarted = null;
    pipelineServer = false;
    await library.db.delete(
      'local_meta',
      where: 'key IN (?,?)',
      whereArgs: [registryMetaKey, operationModeMetaKey],
    );
    registry = ModelRegistry(
      entries: [
        for (final model in [a, b])
          ModelEntry(
            id: model.id,
            name: model.id,
            origin: ModelOrigin.localFile,
            catalogId: model.id,
            weightId: model.identity!.id,
            kind: ModelKind.llm,
            tasks: languageTasks,
            engine: engineLlamaCpp,
            contextLength: 4096,
            bytes: model.bytes,
          ),
      ],
    );
    await ModelRegistryStore(library.db).save(registry, base: ModelRegistry());
  });
  tearDown(() async {
    await runtime?.stop();
    runtime = null;
  });
  tearDownAll(() async {
    await library.db.close();
    await root.delete(recursive: true);
  });
  Future<AiRoleRuntime> start(OperationSettings settings, {int manualThreads = 8}) async {
    await OperationSettingsStore(library.db).save(settings);
    final engine = LocalAiEngine(
      directory: root,
      applicationRoot: root.path,
      acceleration: 'cpu',
      options: AiOptions(
        profile: 'balanced',
        chatModel: 'generic',
        threads: manualThreads,
        gpuLayers: 0,
      ),
      paths: AiLocalPaths(modernCpu: p.join(root.path, 'engine', 'server.exe')),
      launchProcess: (exe, args, cwd, env) async {
        launches.add(args);
        if (launchGate != null) {
          launchStarted?.complete();
          await launchGate!.future;
          launchGate = null;
        }
        final process =
            (pipelineServer ? ScriptedLlama(args) : FakeProcess(args))
              ..secret = env['LLAMA_API_KEY'];
        await process.begin();
        return process;
      },
    );
    runtime = AiRoleRuntime(
      store: store,
      primary: engine,
      probe: FixedResourceProbe(
        ResourceSnapshot(
          totalRamBytes: 16 << 30,
          availRamBytes: 12 << 30,
          cpuThreads: 8,
          source: 'synthetic',
        ),
      ),
    );
    runtime!.executionTelemetry.listen(events.add);
    await runtime!.prepareTask('قارن بين المحور الأول والثاني', 'analysis');
    await runtime!.prepareChatRuntime(includeRetrieval: false);
    await runtime!.prepareExecutionIdentity(retrieval: false, reranker: false);
    return runtime!;
  }

  Future<GenerationOutput> call(AiRoleRuntime r, ModelTask task) =>
      r.generateTask(
        task,
        GenerationRequest(
          [
            {'role': 'user', 'content': 'اختبار اصطناعي'},
          ],
          kind: task == ModelTask.read
              ? GenerationKind.research
              : GenerationKind.chat,
          maxTokens: 128,
          task: task,
        ),
      );
  test(
    'manual role dispatch runs distinct verified weights and reports actual process identity',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final r = await start(
          OperationSettings(
            mode: AiOperationMode.manual,
            manual: {
              for (final role in languageTasks)
                role: role == ModelTask.read ? 'b' : 'a',
            },
          ),
          manualThreads: 32,
        );
        await call(r, ModelTask.plan);
        await call(r, ModelTask.read);
        await call(r, ModelTask.write);
        final paths = [
          for (final args in launches) args[args.indexOf('--model') + 1],
        ];
        expect(paths, [a.paths.single, b.paths.single, a.paths.single]);
        expect(
          launches.map((args) => args[args.indexOf('--threads') + 1]),
          everyElement('8'),
        );
        expect(launches.every((args) => !args.contains('--reasoning-budget')), isTrue);
        expect(
          events
              .where((e) => e['type'] == 'generation_complete')
              .map((e) => e['verifiedWeightsIdentity']),
          [a.identity!.id, b.identity!.id, a.identity!.id],
        );
        expect(
          events
              .where((e) => e['type'] == 'role_compatibility_observed')
              .every((e) => e['modelQualityCertified'] == false),
          true,
        );
        expect(
          events
              .where((e) => e['type'] == 'loaded')
              .every((e) => (e['settingsActual'] as Map)['threads'] == 8),
          true,
        );
        // The standalone local embedding exporter may acquire a fresh native
        // lease only after the preceding role runtime confirms retirement.
        r.releaseChatRuntime();
        await r.primary.retireResidentModels();
        expect(r.primary.inferenceCoordinator.activeEngine, isNull);
      }, RealHttp());
    },
  );
  test(
    'single mode authorizes every linguistic role using one old chat-only declaration and weight identity',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final updated = registry.replace(
          registry.byId('a')!.copyWith(tasks: {ModelTask.chat}),
        );
        await ModelRegistryStore(library.db).save(updated, base: registry);
        final r = await start(
          OperationSettings(mode: AiOperationMode.single, singleModelId: 'a'),
        );
        for (final role in languageTasks) {
          await call(r, role);
        }
        expect(launches, hasLength(1));
        expect(r.operation!.languageModelIds, {'a'});
        expect(
          events
              .where((e) => e['type'] == 'generation_complete')
              .map((e) => e['verifiedWeightsIdentity'])
              .toSet(),
          {a.identity!.id},
        );
      }, RealHttp());
    },
  );
  test(
    'manual unassigned roles fail instead of invoking the primary model',
    () async {
      final r = await start(
        OperationSettings(
          mode: AiOperationMode.manual,
          manual: {ModelTask.write: 'a'},
        ),
      );
      await expectLater(call(r, ModelTask.read), throwsStateError);
      expect(launches, isEmpty);
    },
  );
  test(
    'cancellation during a model switch confirms cleanup and a fresh authority can resume',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final settings = OperationSettings(
          mode: AiOperationMode.manual,
          manual: {
            for (final role in languageTasks)
              role: role == ModelTask.read ? 'b' : 'a',
          },
        );
        final r = await start(settings);
        await call(r, ModelTask.write);
        launchGate = Completer<void>();
        launchStarted = Completer<void>();
        final pending = call(r, ModelTask.read);
        final stopped = expectLater(pending, throwsA(isA<AiCancelled>()));
        await launchStarted!.future;
        r.cancel();
        launchGate!.complete();
        await stopped;
        r.releaseChatRuntime();
        await r.prepareTask('قارن بين المحور الأول والثاني', 'analysis');
        await r.prepareChatRuntime(includeRetrieval: false);
        await r.prepareExecutionIdentity(retrieval: false, reranker: false);
        await call(r, ModelTask.read);
        expect(
          events.lastWhere(
            (e) => e['type'] == 'generation_complete',
          )['verifiedWeightsIdentity'],
          b.identity!.id,
        );
      }, RealHttp());
    },
  );
  test(
    'overlapping calls cannot change the running role or contaminate actual identity',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final r = await start(
          OperationSettings(
            mode: AiOperationMode.manual,
            manual: {
              for (final role in languageTasks)
                role: role == ModelTask.read ? 'b' : 'a',
            },
          ),
        );
        launchGate = Completer<void>();
        launchStarted = Completer<void>();
        final pending = call(r, ModelTask.read);
        await launchStarted!.future;
        final before = events.length;
        await expectLater(call(r, ModelTask.write), throwsStateError);
        await expectLater(r.selectTask(ModelTask.write), throwsStateError);
        expect(events.length, before);
        expect(r.selectedTask, ModelTask.read);
        launchGate!.complete();
        await pending;
        expect(
          events.lastWhere(
            (e) => e['type'] == 'generation_complete',
          )['verifiedWeightsIdentity'],
          b.identity!.id,
        );
        expect(
          events.lastWhere(
            (e) => e['type'] == 'generation_complete',
          )['requestedTask'],
          'read',
        );
      }, RealHttp());
    },
  );
  test(
    'production chat facade executes assigned pipeline, preserves corrections and exports actual identities',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        pipelineServer = true;
        final r = await start(
          OperationSettings(
            mode: AiOperationMode.manual,
            manual: {
              for (final role in languageTasks)
                role: role == ModelTask.read || role == ModelTask.review
                    ? 'b'
                    : 'a',
            },
          ),
        );
        r.releaseChatRuntime();
        await store.ensureLexicalIndex();
        final progress = PipelineProgress();
        final service = LocalAiService(
          store,
          r,
          options: const AiOptions(profile: 'balanced', reranking: false),
          structuredAnswers: true,
          readerSetup: () => loadReaderSetup(
            library.db,
            config: small,
            operationOverride: r.operation,
            adapters: r.adapters,
          ),
          supplementary: const SupplementaryConfig(),
          synthesis: cfg2,
          review: const AnswerReviewConfig(),
          progress: progress,
        );
        await LocalAiChat(store, service).send(qc, mode: 'analysis');
        expect(
          service.lastReply!.state,
          AnswerState.complete,
          reason: service.lastReply!.text,
        );
        expect(service.lastReview!.corrections, 1);
        expect(
          service.lastReply!.structured!.segments.every((s) => s.quoteMatched),
          true,
        );
        expect(progress.assignmentViolations, isEmpty);
        expect(progress.stateOf(StageId.correct), StageState.done);
        expect(progress.stateOf(StageId.review), StageState.done);
        final completions = events
            .where((e) => e['type'] == 'generation_complete')
            .toList();
        expect(
          completions
              .where((e) => e['requestedTask'] == 'read')
              .every((e) => e['verifiedWeightsIdentity'] == b.identity!.id),
          true,
        );
        expect(
          completions
              .where((e) => e['requestedTask'] == 'review')
              .every((e) => e['verifiedWeightsIdentity'] == b.identity!.id),
          true,
        );
        expect(
          completions
              .where(
                (e) =>
                    e['requestedTask'] == 'write' ||
                    e['requestedTask'] == 'correct',
              )
              .every((e) => e['verifiedWeightsIdentity'] == a.identity!.id),
          true,
        );
        final report = await service.exportExecution(includeArtifacts: true);
        expect(report.toString(), contains('verifiedWeightsIdentity'));
        expect(report.toString(), contains('correction'));
      }, RealHttp());
    },
  );
}
