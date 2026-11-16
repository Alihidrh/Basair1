import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';

class FakeProcess implements Process {
  FakeProcess(this.arguments, {this.failure, this.tokens = 100});
  final List<String> arguments;
  final String? failure;
  final int tokens;
  final out = StreamController<List<int>>(),
      err = StreamController<List<int>>();
  final done = Completer<int>();
  final input = StreamController<List<int>>();
  late final IOSink sink = IOSink(input.sink);
  HttpServer? server;
  int generations = 0, healthCalls = 0;
  Map<String, dynamic>? requestBody;
  String? secret;
  @override
  int get pid => 1;
  @override
  Stream<List<int>> get stdout => out.stream;
  @override
  Stream<List<int>> get stderr => err.stream;
  @override
  IOSink get stdin => sink;
  @override
  Future<int> get exitCode => done.future;
  Future<void> begin() async {
    if (failure != null) {
      Timer(const Duration(milliseconds: 15), () {
        err.add(utf8.encode(failure!));
        finish(1);
      });
      return;
    }
    final port = int.parse(arguments[arguments.indexOf('--port') + 1]);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    // Split a hardware line across chunks, matching Windows pipe behavior.
    err.add(utf8.encode('load_tensors: offloaded 0/'));
    err.add(utf8.encode('37 layers to GPU\n'));
    server!.listen((r) async {
      final body = await utf8.decoder.bind(r).join();
      if (r.headers.value(HttpHeaders.authorizationHeader) !=
          'Bearer $secret') {
        r.response.statusCode = 401;
        await r.response.close();
        return;
      }
      r.response.headers.contentType = ContentType.json;
      switch (r.uri.path) {
        case '/health':
          healthCalls++;
          r.response.statusCode = healthCalls == 1 ? 503 : 200;
          r.response.write('{}');
        case '/apply-template':
          r.response.write(jsonEncode({'prompt': 'TEMPLATE'}));
        case '/tokenize':
          r.response.write(jsonEncode({'tokens': List.filled(tokens, 1)}));
        case '/v1/chat/completions':
          generations++;
          requestBody = jsonDecode(body) as Map<String, dynamic>;
          r.response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          r.response.write(
            'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'جاهز'},
                },
              ],
            })}\n\ndata: [DONE]\n\n',
          );
        default:
          r.response.statusCode = 404;
      }
      await r.response.close();
    });
  }

  void finish(int code) {
    if (!done.isCompleted) {
      done.complete(code);
      unawaited(out.close());
      unawaited(err.close());
    }
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    unawaited(server?.close(force: true) ?? Future<void>.value());
    finish(0);
    return true;
  }
}

void main() {
  late Directory root;
  final processes = <FakeProcess>[];
  setUp(() async {
    root = await Directory('.test-data').absolute.createTemp('engine_memory_');
    for (final name in [
      'models/chat-00001-of-00002.gguf',
      'engine/cpu/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
    ]) {
      final file = File('${root.path}/$name');
      await file.parent.create(recursive: true);
      await file.writeAsString('placeholder');
    }
  });
  tearDown(() async {
    for (final p in processes) {
      p.kill();
    }
    processes.clear();
    await root.delete(recursive: true);
  });
  test(
    'old saved thorough profile becomes safe without altering research generation budgets',
    () {
      final options = AiOptions.fromJson({'profile': 'thorough'});
      expect(options.memorySafety, isTrue);
      final e = LocalAiEngine(options: options);
      final args = e.arguments('chat', 1234, 'model', false);
      expect(args[args.indexOf('--ctx-size') + 1], '4096');
      expect(args, contains('--no-repack'));
      expect(options.outputTokens, 768);
      expect(
        aiLoadAttempts(
          'chat',
          const AiOptions(profile: 'thorough', memorySafety: false),
        ).map((p) => p.context),
        [16384, 8192, 4096],
      );
      expect(aiLoadAttempts('embedding', options).single.context, 1024);
    },
  );
  test(
    'detect exact allocation failure without treating loading warnings or low GPU count as OOM',
    () {
      expect(
        aiMemoryFailure(
          'failed to allocate buffer of size 2415919104\nfailed to allocate buffer for kv cache',
        ),
        isTrue,
      );
      expect(
        aiMemoryFailure(
          'load_tensors: offloaded 0/37 layers to GPU\nGET /health 503\nn_ctx_per_seq < n_ctx_train',
        ),
        isFalse,
      );
      expect(aiMemoryFailure('model loading error: invalid GGUF'), isFalse);
    },
  );
  test(
    'real engine orchestration retries two OOMs then streams safely and remembers successful context',
    () async {
      var pressure = 0;
      final e = LocalAiEngine(
        directory: root,
        acceleration: 'cpu',
        options: const AiOptions(
          profile: 'thorough',
          memorySafety: false,
          prefillSeconds: 15,
        ),
        onMemoryPressure: () => pressure++,
        launchProcess: (exe, args, cwd, env) async {
          final fake = FakeProcess(
            args,
            failure: processes.length < 2
                ? 'load_tensors: CPU_REPACK model buffer size = 1683.28 MiB\nggml_backend_cpu_buffer_type_alloc_buffer: failed to allocate buffer of size 2415919104\nfailed to allocate buffer for kv cache\n'
                : null,
            tokens: 3400,
          )..secret = env['LLAMA_API_KEY'];
          processes.add(fake);
          await fake.begin();
          return fake;
        },
      );
      try {
        expect(
          await e.completeResearch([
            {'role': 'user', 'content': 'PRIVATE_QUESTION'},
          ], maxTokens: 1024),
          'جاهز',
        );
        expect(pressure, 2);
        expect(processes.length, 3);
        expect(processes.last.healthCalls, 2);
        expect(processes.last.requestBody!['max_tokens'], 664);
        final diagnostic = e.diagnosticReport();
        expect(diagnostic, contains('2415919104'));
        expect(diagnostic, contains('4096'));
        expect(diagnostic, contains('0/37'));
        expect(diagnostic, isNot(contains('PRIVATE_QUESTION')));
        for (final p in processes) {
          expect(diagnostic, isNot(contains(p.secret!)));
        }
        e.cancel();
        expect(
          await e.completeResearch([
            {'role': 'user', 'content': 'متابعة'},
          ]),
          'جاهز',
        );
        expect(processes.length, 4);
        expect(
          processes.last.arguments[processes.last.arguments.indexOf(
                '--ctx-size',
              ) +
              1],
          '4096',
        );
      } finally {
        await e.stop();
      }
    },
  );
  test(
    'non-memory model failure is not retried with smaller contexts and yields short actionable message',
    () async {
      final e = LocalAiEngine(
        directory: root,
        acceleration: 'cpu',
        options: const AiOptions(
          profile: 'thorough',
          memorySafety: false,
          prefillSeconds: 15,
        ),
        launchProcess: (exe, args, cwd, env) async {
          final fake = FakeProcess(
            args,
            failure: 'error: invalid model magic\n',
          )..secret = env['LLAMA_API_KEY'];
          processes.add(fake);
          await fake.begin();
          return fake;
        },
      );
      try {
        await expectLater(
          e.completeResearch([
            {'role': 'user', 'content': 'hello'},
          ]),
          throwsA(isA<AiEngineLoadFailure>()),
        );
        expect(processes.length, 1);
        expect(e.diagnosticReport(), contains('خروج 1'));
      } finally {
        await e.stop();
      }
    },
  );
  test(
    'cancellation between memory attempts never launches another process',
    () async {
      late LocalAiEngine e;
      e = LocalAiEngine(
        directory: root,
        acceleration: 'cpu',
        options: const AiOptions(
          profile: 'thorough',
          memorySafety: false,
          prefillSeconds: 15,
        ),
        onMemoryPressure: () => e.cancel(),
        launchProcess: (exe, args, cwd, env) async {
          final fake = FakeProcess(
            args,
            failure: 'failed to allocate buffer for kv cache\n',
          )..secret = env['LLAMA_API_KEY'];
          processes.add(fake);
          await fake.begin();
          return fake;
        },
      );
      try {
        await expectLater(
          e.completeResearch([
            {'role': 'user', 'content': 'hello'},
          ]),
          throwsA(isA<AiCancelled>()),
        );
        expect(processes.length, 1);
      } finally {
        await e.stop();
      }
    },
  );
  test(
    'Vulkan startup failure remains in diagnostics after successful CPU fallback',
    () async {
      final file = File(
        '${root.path}/engine/vulkan/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
      );
      await file.parent.create(recursive: true);
      await file.writeAsString('placeholder');
      final e = LocalAiEngine(
        directory: root,
        options: const AiOptions(prefillSeconds: 15),
        launchProcess: (exe, args, cwd, env) async {
          final fake = FakeProcess(
            args,
            failure: exe.contains('vulkan')
                ? 'ggml_vulkan: No devices found\n'
                : null,
          )..secret = env['LLAMA_API_KEY'];
          processes.add(fake);
          await fake.begin();
          return fake;
        },
      );
      try {
        expect(
          await e.completeResearch([
            {'role': 'user', 'content': 'hello'},
          ]),
          'جاهز',
        );
        expect(processes.length, 2);
        expect(e.diagnosticReport(), contains('No devices found'));
      } finally {
        await e.stop();
      }
    },
  );
  test('safe mode retries once after freeing pressure and never loops indefinitely',() async {
    final e=LocalAiEngine(directory:root,acceleration:'cpu',options:const AiOptions(prefillSeconds:15),launchProcess:(exe,args,cwd,env) async {
      final fake=FakeProcess(args,failure:'failed to allocate buffer of size 603979776\n')..secret=env['LLAMA_API_KEY'];processes.add(fake);await fake.begin();return fake;
    });
    try{await expectLater(e.completeResearch([{'role':'user','content':'hello'}]),throwsA(isA<AiEngineLoadFailure>()));expect(processes.length,2);}
    finally{await e.stop();}
  });
  test(
    'token preflight rejects overfull prompt before generation without truncating content',
    () async {
      final e = LocalAiEngine(
        directory: root,
        acceleration: 'cpu',
        options: const AiOptions(prefillSeconds: 15),
        launchProcess: (exe, args, cwd, env) async {
          final fake = FakeProcess(args, tokens: 4090)
            ..secret = env['LLAMA_API_KEY'];
          processes.add(fake);
          await fake.begin();
          return fake;
        },
      );
      try {
        await expectLater(
          e.completeResearch([
            {'role': 'user', 'content': 'احتفظ بالنص'},
          ]),
          throwsA(isA<AiEngineLoadFailure>()),
        );
        expect(processes.single.generations, 0);
      } finally {
        await e.stop();
      }
    },
  );
}
