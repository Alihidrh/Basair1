// Existing LocalAiEngine with fake files/process/HTTP. No real model quality.
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_generic_activation.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'ai_memory_recovery_test.dart' show FakeProcess;
import 'ai_evidence_reader_test.dart' show RealHttp;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late AiGenericChatBinding first, second;
  late LocalAiEngine engine;
  final launches = <List<String>>[];
  final observed = <Map<String, Object?>>[];
  setUp(() async {
    folder = await Directory('.test-data').absolute.createTemp('assigned_');
    launches.clear();
    observed.clear();
    Future<AiGenericChatBinding> bind(String id) async {
      final f = await File(
        p.join(folder.path, '$id.gguf'),
      ).writeAsString('GGUF synthetic $id');
      return AiGenericChatBinding.create(
        paths: [f.path],
        identity: await hashModelWeights([
          f.path,
        ], control: WeightHashControl()),
        registryId: id,
      );
    }

    first = await bind('first');
    second = await bind('second');
    final exe = await File(
      p.join(folder.path, 'engine.exe'),
    ).writeAsString('synthetic engine');
    engine = LocalAiEngine(
      directory: folder,
      applicationRoot: folder.path,
      paths: AiLocalPaths(modernCpu: exe.path),
      acceleration: 'cpu',
      genericChatBinding: first,
      options: const AiOptions(chatModel: 'generic', gpuLayers: 0),
      launchProcess: (path, args, cwd, env) async {
        launches.add(args);
        final process = FakeProcess(args)..secret = env['LLAMA_API_KEY'];
        await process.begin();
        return process;
      },
    );
    engine.executionTelemetry.listen(observed.add);
    engine.configureExecutionBindings(
      roles: {'chat': first},
      models: {'first': first, 'second': second},
    );
    await engine.prepareChatRuntime(includeRetrieval: false);
    await engine.prepareExecutionIdentity(retrieval: false, reranker: false);
  });
  tearDown(() async {
    await engine.stop();
    await folder.delete(recursive: true);
  });
  const opts = AiOptions(chatModel: 'generic', gpuLayers: 0);
  Future<String> generate(AiGenericChatBinding b) => engine.withAssignedModel(
    b,
    (e) => e.complete([
      {'role': 'user', 'content': 'اختبار'},
    ]),
    executionOptions: opts,
  );
  test(
    'assigned files really reach the process; equal binding reuses its session; switching retires previous model',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        await generate(first);
        await generate(first);
        expect(launches, hasLength(1));
        await generate(second);
        expect(launches, hasLength(2));
        expect(
          launches[0][launches[0].indexOf('--model') + 1],
          first.firstPath,
        );
        expect(
          launches[1][launches[1].indexOf('--model') + 1],
          second.firstPath,
        );
        final ids = observed
            .where((e) => e['type'] == 'generation_complete')
            .map((e) => e['verifiedWeightsIdentity'])
            .toList();
        expect(ids, [first.identity.id, first.identity.id, second.identity.id]);
        final unloaded = observed.indexWhere(
          (e) =>
              e['type'] == 'unloaded' &&
              e['verifiedWeightsIdentity'] == first.identity.id,
        );
        final loaded = observed.indexWhere(
          (e) =>
              e['type'] == 'loaded' &&
              e['verifiedWeightsIdentity'] == second.identity.id,
        );
        expect(unloaded, greaterThanOrEqualTo(0));
        expect(loaded, greaterThan(unloaded));
        expect(
          observed.where((e) => e['type'] == 'weights_verified'),
          hasLength(2),
          reason: 'one full hash per distinct selected binding in this task',
        );
      }, RealHttp());
    },
  );
  test(
    'a binding not verified by this task and changed bound bytes are rejected before another launch',
    () async {
      final rogue = AiGenericChatBinding.create(
        paths: second.paths,
        identity: second.identity,
        registryId: 'not-authorized',
      );
      await expectLater(generate(rogue), throwsStateError);
      expect(launches, isEmpty);
      await File(second.firstPath).writeAsString('modified and longer');
      await expectLater(generate(second), throwsStateError);
      expect(launches, isEmpty);
    },
  );
  test(
    'global admission remains held while an assigned process is resident',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        await generate(first);
        final other = LocalAiEngine(directory: folder);
        try {
          await expectLater(
            other.complete([
              {'role': 'user', 'content': 'unsafe concurrent request'},
            ]),
            throwsStateError,
          );
        } finally {
          await other.stop();
        }
      }, RealHttp());
    },
  );
}
