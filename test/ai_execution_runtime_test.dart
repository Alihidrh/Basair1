// Real engine adapter + fake loopback server/files. No real model quality claim.
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_generic_activation.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'ai_memory_recovery_test.dart' show FakeProcess;
import 'ai_evidence_reader_test.dart' show RealHttp;

class _MeasuredProcess extends FakeProcess {
  _MeasuredProcess(super.args, {this.reportContext = true});
  final bool reportContext;
  @override
  Future<void> begin() async {
    await super.begin();
    if (reportContext) {
      err.add(
        utf8.encode(
          'build: synthetic-test-only\nllama_context: n_ctx_per_seq = 4096\n',
        ),
      );
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late File weights, exe;
  late AiGenericChatBinding binding;
  setUp(() async {
    folder = await Directory(
      '.test-data',
    ).absolute.createTemp('execution_runtime_');
    weights = await File(
      p.join(folder.path, 'weights.gguf'),
    ).writeAsString('GGUF synthetic only');
    exe = await File(
      p.join(folder.path, 'engine.exe'),
    ).writeAsString('synthetic engine');
    final identity = await hashModelWeights([
      weights.path,
    ], control: WeightHashControl());
    binding = AiGenericChatBinding.create(
      paths: [weights.path],
      identity: identity,
      registryId: 'synthetic',
    );
  });
  tearDown(() async {
    await folder.delete(recursive: true);
  });
  LocalAiEngine engine({bool report = true}) => LocalAiEngine(
    directory: folder,
    applicationRoot: folder.path,
    paths: AiLocalPaths(modernCpu: exe.path),
    genericChatBinding: binding,
    acceleration: 'cpu',
    options: AiOptions.fromJson({'chatModel': 'generic', 'gpuLayers': 0}),
    launchProcess: (path, args, cwd, env) async {
      final process = _MeasuredProcess(args, reportContext: report)
        ..secret = env['LLAMA_API_KEY'];
      await process.begin();
      return process;
    },
  );
  test(
    'fresh weight authority and actual load/generation events remain distinct from requested names',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final e = engine();
        final observed = <Map<String, Object?>>[];
        final sub = e.executionTelemetry.listen(observed.add);
        try {
          await e.prepareChatRuntime(includeRetrieval: false);
          final id = await e.prepareExecutionIdentity(
            retrieval: false,
            reranker: false,
          );
          expect(id, startsWith('basair-execution-weights-v1:'));
          expect(
            await e.complete([
              {'role': 'user', 'content': 'synthetic'},
            ]),
            'جاهز',
          );
          expect(
            await e.complete([
              {'role': 'user', 'content': 'again'},
            ]),
            'جاهز',
          );
          expect(
            observed.where((x) => x['type'] == 'weights_verified'),
            hasLength(1),
            reason: 'no duplicate full hashing inside the same guarded lease',
          );
          final loaded = observed.firstWhere((x) => x['type'] == 'loaded');
          expect(loaded['modelPath'], weights.path);
          expect(loaded['verifiedWeightsIdentity'], binding.identity.id);
          expect(loaded['engineVersion'], 'synthetic-test-only');
          expect(loaded['contextActual'], 4096);
          expect(loaded['engineFilesIdentity'], isNotNull);
          expect(loaded['loadMs'], isA<int>());
          final generated = observed
              .where((x) => x['type'] == 'generation_complete')
              .last;
          expect(generated['firstTextMs'], isA<int>());
          expect(
            generated['generationTokensPerSecond'],
            isNull,
            reason: 'server gave no token statistics',
          );
          expect(observed.any((x) => jsonEncode(x).contains('Bearer ')), false);
          expect(
            (generated['resourceSnapshot'] as Map)['scope'],
            contains('application process only'),
          );
          expect(
            observed.where((x) => x['type'] == 'session_reused'),
            isNotEmpty,
          );
        } finally {
          await e.stop();
          await sub.cancel();
        }
      }, RealHttp());
    },
  );
  test(
    'unknown engine version/context never become configured values presented as observations',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final e = engine(report: false);
        final events = <Map<String, Object?>>[];
        final sub = e.executionTelemetry.listen(events.add);
        try {
          await e.complete([
            {'role': 'user', 'content': 'x'},
          ]);
          final loaded = events.firstWhere((x) => x['type'] == 'loaded');
          expect(loaded['contextActual'], null);
          expect(loaded['contextConfigured'], 4096);
          expect(loaded['engineVersion'], null);
          expect(e.diagnosticReport(), contains('السياق المهيأ chat: 4096'));
          expect(
            e.diagnosticReport(),
            contains('السياق الذي أبلغه المحرك: غير متاح'),
          );
          expect(e.diagnosticReport(), isNot(contains('السياق الفعلي chat:')));
        } finally {
          await e.stop();
          await sub.cancel();
        }
      }, RealHttp());
    },
  );
  test(
    'changed weight file refuses the current lease; restoring metadata is not a cross-run authority',
    () async {
      final e = engine();
      try {
        await e.prepareChatRuntime(includeRetrieval: false);
        final id = await e.prepareExecutionIdentity(
          retrieval: false,
          reranker: false,
        );
        expect(id, isNotEmpty);
        await weights.writeAsString('different length and content');
        await expectLater(e.validateExecutionIdentity(), throwsStateError);
        e.releaseChatRuntime();
        await e.prepareChatRuntime(includeRetrieval: false);
        await expectLater(
          e.prepareExecutionIdentity(retrieval: false, reranker: false),
          throwsFormatException,
        );
      } finally {
        await e.stop();
      }
    },
  );
  test(
    'SSE finish_reason and throughput are recorded only when explicitly sent by the engine',
    () async {
      final stream = Stream<List<int>>.value(
        utf8.encode(
          'data: {"choices":[{"delta":{"content":"x"},"finish_reason":"length"}],"timings":{"prompt_per_second":3.5,"predicted_per_second":2.48}}\n\ndata: [DONE]\n\n',
        ),
      );
      String? reason;
      Map<String, dynamic>? timings;
      final text = await readAiSse(
        stream,
        firstTokenTimeout: const Duration(seconds: 1),
        idleTimeout: const Duration(seconds: 1),
        onFinish: (s) => reason = s,
        onTimings: (m) => timings = m,
      );
      expect(text, 'x');
      expect(reason, 'length');
      expect(timings!['predicted_per_second'], 2.48);
    },
  );
}
