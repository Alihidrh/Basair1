import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';

class FakeProcess implements Process {
  FakeProcess(
    this.arguments, {
    this.failure,
    this.tokens = 100,
    this.exitOnKill = true,
  });
  final List<String> arguments;
  final String? failure;
  final int tokens;
  final bool exitOnKill;
  final killSignals = <ProcessSignal>[];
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
    killSignals.add(signal);
    unawaited(server?.close(force: true) ?? Future<void>.value());
    if (exitOnKill) finish(0);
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
      p.finish(0);
    }
    processes.clear();
    await root.delete(recursive: true);
  });
  group('Ollama request lifecycle admission', () {
    const model = 'synthetic-model:tag';
    Map<String, Object?> terminal({bool unload = false}) => {
      'model': model,
      'done': true,
      'done_reason': unload ? 'unload' : 'stop',
      'response': '',
    };
    void completedGeneration(AiInferenceLease lease) {
      final request = lease.prepareOllamaRequest(model);
      request.markDispatched();
      request.observeTerminal(terminal());
      request.finishTransport();
    }

    test('unused Ollama lease can release without a network operation', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      expect(lease.hasPendingOllamaRequest, isFalse);
      expect(lease.ollamaMayBeResident, isFalse);
      lease.release();
      expect(gate.activeEngine, isNull);
    });

    test('prepared unsent call blocks release until explicitly abandoned', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model);
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isFalse);
      expect(lease.release, throwsStateError);
      expect(() => lease.prepareOllamaRequest(model), throwsStateError);
      expect(
        () => lease.prepareOllamaRequest(model, unload: true),
        throwsStateError,
      );
      request.abandonBeforeDispatch();
      expect(lease.hasPendingOllamaRequest, isFalse);
      lease.release();
      expect(gate.activeEngine, isNull);
    });

    test(
      'only an active Ollama owner can prepare bounded exact model names',
      () {
        final gate = AiInferenceCoordinator();
        final local = gate.acquire(AiInferenceEngine.llamaCpp);
        expect(() => local.prepareOllamaRequest(model), throwsStateError);
        local.release();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        for (final name in ['', ' x', 'x ', 'x\n', 'x\u0000y', 'x' * 513]) {
          expect(() => lease.prepareOllamaRequest(name), throwsArgumentError);
          expect(lease.hasPendingOllamaRequest, isFalse);
        }
        expect(
          () => lease.prepareOllamaRequest(model, unload: true),
          throwsStateError,
        );
        lease.release();
        expect(() => lease.prepareOllamaRequest(model), throwsStateError);
      },
    );

    test('dispatch conservatively retains admission before any await', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model);
      request.markDispatched();
      expect(lease.ollamaMayBeResident, isTrue);
      expect(request.markDispatched, throwsStateError);
      expect(request.abandonBeforeDispatch, throwsStateError);
      expect(lease.release, throwsStateError);
      expect(() => gate.acquire(AiInferenceEngine.llamaCpp), throwsStateError);
    });

    test(
      'EOF socket close cancel or timeout alone never settles the request',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model);
        request.markDispatched();
        request.finishTransport();
        request.finishTransport();
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(lease.ollamaMayBeResident, isTrue);
        expect(lease.release, throwsStateError);
        expect(
          () => lease.prepareOllamaRequest(model, unload: true),
          throwsStateError,
        );
      },
    );

    test(
      'late done cannot replay a cancelled generation into a drained state',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model);
        request.markDispatched();
        request.finishTransport();
        expect(
          () => request.observeTerminal(terminal()),
          throwsFormatException,
        );
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(lease.release, throwsStateError);
      },
    );

    test(
      'late unload terminal cannot repair an already disconnected request',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        completedGeneration(lease);
        final request = lease.prepareOllamaRequest(model, unload: true);
        request.markDispatched();
        request.finishTransport();
        expect(
          () => request.observeTerminal(terminal(unload: true)),
          throwsFormatException,
        );
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(lease.ollamaMayBeResident, isTrue);
        expect(lease.release, throwsStateError);
      },
    );

    test('terminal alone cannot drain a request or prove model unload', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model);
      request.markDispatched();
      request.observeTerminal(terminal());
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.release, throwsStateError);
      request.finishTransport();
      expect(lease.hasPendingOllamaRequest, isFalse);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    });

    test(
      'drained completion allows sequential work only on the same model',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        completedGeneration(lease);
        expect(
          () => lease.prepareOllamaRequest('other-alias'),
          throwsArgumentError,
        );
        expect(
          () => lease.prepareOllamaRequest('other-alias', unload: true),
          throwsArgumentError,
        );
        completedGeneration(lease);
        expect(lease.hasPendingOllamaRequest, isFalse);
        expect(lease.ollamaMayBeResident, isTrue);
        expect(lease.release, throwsStateError);
      },
    );

    test('malformed terminal poisons the token without partial admission', () {
      for (final value in <Object?>[
        null,
        [],
        {},
        {...terminal(), 'done': false},
        {...terminal(), 'done': 'true'},
        {...terminal(), 'model': 'other-alias'},
        {...terminal(), 'done_reason': null},
        {...terminal(), 'done_reason': ''},
        {...terminal(), 'done_reason': 'stop\n'},
        {...terminal(), 'done_reason': 'x' * 513},
        terminal(unload: true),
      ]) {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model);
        request.markDispatched();
        expect(() => request.observeTerminal(value), throwsFormatException);
        request.finishTransport();
        expect(
          () => request.observeTerminal(terminal()),
          throwsFormatException,
        );
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(lease.release, throwsStateError);
        expect(gate.activeEngine, AiInferenceEngine.ollama);
      }
    });

    test(
      'HTTP framing or parse error after done retains a poisoned request',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model);
        request.markDispatched();
        request.observeTerminal(terminal());
        request.rejectResponse();
        request.finishTransport();
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(lease.release, throwsStateError);
      },
    );

    test(
      'duplicate terminal before EOF is an error not a second completion',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model);
        request.markDispatched();
        request.observeTerminal(terminal());
        expect(
          () => request.observeTerminal(terminal()),
          throwsFormatException,
        );
        request.finishTransport();
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(lease.release, throwsStateError);
      },
    );

    test(
      'unload needs exact terminal reason empty response and transport drain',
      () {
        for (final value in <Object?>[
          {'models': []},
          {...terminal(unload: true), 'done': false},
          terminal(),
          {...terminal(unload: true), 'model': 'other-alias'},
          {...terminal(unload: true), 'response': null},
          {...terminal(unload: true), 'response': 'generated text'},
          {'model': model, 'done': true, 'expires_at': '0001-01-01T00:00:00Z'},
        ]) {
          final gate = AiInferenceCoordinator();
          final lease = gate.acquire(AiInferenceEngine.ollama);
          completedGeneration(lease);
          final request = lease.prepareOllamaRequest(model, unload: true);
          request.markDispatched();
          expect(() => request.observeTerminal(value), throwsFormatException);
          request.finishTransport();
          expect(lease.hasPendingOllamaRequest, isTrue);
          expect(lease.ollamaMayBeResident, isTrue);
          expect(lease.release, throwsStateError);
        }
      },
    );

    test(
      'cancelled unload without terminal does not enable a local engine',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        completedGeneration(lease);
        final request = lease.prepareOllamaRequest(model, unload: true);
        request.markDispatched();
        request.finishTransport();
        expect(lease.release, throwsStateError);
        expect(
          () => gate.acquire(AiInferenceEngine.llamaCpp),
          throwsStateError,
        );
        expect(() => lease.prepareOllamaRequest(model), throwsStateError);
      },
    );

    test('unload done still retains admission until its transport drains', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      completedGeneration(lease);
      final request = lease.prepareOllamaRequest(model, unload: true);
      request.markDispatched();
      request.observeTerminal(terminal(unload: true));
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
      request.finishTransport();
      expect(lease.hasPendingOllamaRequest, isFalse);
      expect(lease.ollamaMayBeResident, isFalse);
      lease.release();
      final local = gate.acquire(AiInferenceEngine.llamaCpp);
      request.finishTransport();
      lease.release();
      expect(
        () => request.observeTerminal(terminal(unload: true)),
        throwsStateError,
      );
      expect(() => request.markDispatched(), throwsStateError);
      expect(gate.activeEngine, AiInferenceEngine.llamaCpp);
      local.release();
    });

    test('abandoning unsent unload preserves already resident model state', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      completedGeneration(lease);
      final request = lease.prepareOllamaRequest(model, unload: true);
      request.abandonBeforeDispatch();
      expect(lease.hasPendingOllamaRequest, isFalse);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
      final retry = lease.prepareOllamaRequest(model, unload: true);
      retry.markDispatched();
      retry.observeTerminal(terminal(unload: true));
      retry.finishTransport();
      lease.release();
      expect(gate.activeEngine, isNull);
    });

    test('responses before dispatch cannot erase the unsent request token', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model);
      expect(() => request.observeTerminal(terminal()), throwsStateError);
      expect(request.finishTransport, throwsStateError);
      expect(request.rejectResponse, throwsStateError);
      expect(lease.hasPendingOllamaRequest, isTrue);
      request.abandonBeforeDispatch();
      lease.release();
      final replacement = gate.acquire(AiInferenceEngine.ollama);
      expect(request.abandonBeforeDispatch, throwsStateError);
      lease.release();
      expect(gate.activeEngine, AiInferenceEngine.ollama);
      replacement.release();
    });

    test(
      'pending cancelled external request blocks local inference before launch',
      () async {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model);
        request.markDispatched();
        request.finishTransport();
        var launches = 0;
        final engine = LocalAiEngine(
          directory: root,
          inferenceCoordinator: gate,
          launchProcess: (_, args, cwd, env) async {
            launches++;
            throw StateError('must not launch');
          },
        );
        await expectLater(engine.complete([]), throwsStateError);
        await engine.stop();
        expect(launches, 0);
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(gate.activeEngine, AiInferenceEngine.ollama);
      },
    );
  });

  group('shared inference admission', () {
    test(
      'opaque lease rejects same and other engine; stale release is harmless',
      () {
        final gate = AiInferenceCoordinator();
        final local = gate.acquire(AiInferenceEngine.llamaCpp);
        expect(gate.activeEngine, AiInferenceEngine.llamaCpp);
        expect(() => gate.acquire(AiInferenceEngine.ollama), throwsStateError);
        expect(
          () => gate.acquire(AiInferenceEngine.llamaCpp),
          throwsStateError,
        );
        local.release();
        final remote = gate.acquire(AiInferenceEngine.ollama);
        local.release();
        expect(gate.activeEngine, AiInferenceEngine.ollama);
        expect(
          () => gate.acquire(AiInferenceEngine.llamaCpp),
          throwsStateError,
        );
        remote.release();
        remote.release();
        expect(gate.activeEngine, isNull);
      },
    );

    test(
      'external admission rejects every local entry before any launch',
      () async {
        final gate = AiInferenceCoordinator();
        final remote = gate.acquire(AiInferenceEngine.ollama);
        var launched = 0;
        final engine = LocalAiEngine(
          directory: root,
          inferenceCoordinator: gate,
          launchProcess: (exe, args, cwd, env) async {
            launched++;
            throw StateError('must never launch');
          },
        );
        final calls = <Future<void> Function()>[
          () async {
            await engine.embed('synthetic');
          },
          () async {
            await engine.embedMany(['synthetic']);
          },
          () async {
            await engine.rerank('q', ['synthetic']);
          },
          () async {
            await engine.complete([]);
          },
          () async {
            await engine.completeStreaming([]);
          },
          () async {
            await engine.completeResearch([]);
          },
          () async {
            await engine.completeAnalysis([]);
          },
          () async {
            await engine.prepareChatRuntime(includeRetrieval: false);
          },
          () async {
            await engine.prepareResearchRuntime(includeRetrieval: false);
          },
        ];
        try {
          for (final call in calls) {
            await expectLater(call(), throwsStateError);
          }
          engine.cancel();
          engine.releaseChatRuntime();
          await engine.stop();
          expect(launched, 0);
          expect(gate.activeEngine, AiInferenceEngine.ollama);
        } finally {
          remote.release();
          await engine.stop();
        }
      },
    );

    test(
      'default shared gate excludes another instance during runtime guard',
      () async {
        final first = LocalAiEngine(directory: root, acceleration: 'cpu');
        final second = LocalAiEngine(directory: root, acceleration: 'cpu');
        try {
          expect(
            await first.prepareChatRuntime(includeRetrieval: false),
            startsWith('basair-chat-runtime-v1:'),
          );
          await expectLater(
            second.prepareResearchRuntime(includeRetrieval: false),
            throwsStateError,
          );
          second.releaseResearchRuntime();
          await expectLater(second.embed('not sent'), throwsStateError);
          first.releaseChatRuntime();
          expect(
            await second.prepareResearchRuntime(includeRetrieval: false),
            startsWith('basair-research-runtime-v1:'),
          );
          await expectLater(
            first.prepareChatRuntime(includeRetrieval: false),
            throwsStateError,
          );
          second.releaseResearchRuntime();
          expect(AiInferenceCoordinator.shared.activeEngine, isNull);
        } finally {
          await first.stop();
          await second.stop();
        }
      },
    );

    test(
      'preparing guard rejects another operation without releasing the owner',
      () async {
        final gate = AiInferenceCoordinator();
        final engine = LocalAiEngine(
          directory: root,
          acceleration: 'cpu',
          inferenceCoordinator: gate,
        );
        try {
          final pending = engine.prepareChatRuntime(includeRetrieval: false);
          await expectLater(
            engine.prepareResearchRuntime(includeRetrieval: false),
            throwsStateError,
          );
          await expectLater(engine.complete([]), throwsStateError);
          await pending;
          expect(
            () => gate.acquire(AiInferenceEngine.ollama),
            throwsStateError,
          );
          engine.releaseChatRuntime();
          expect(gate.activeEngine, isNull);
        } finally {
          await engine.stop();
        }
      },
    );

    test(
      'cancel during fingerprint releases failed preparation without a runtime',
      () async {
        final gate = AiInferenceCoordinator();
        late LocalAiEngine engine;
        engine = LocalAiEngine(
          directory: root,
          acceleration: 'cpu',
          inferenceCoordinator: gate,
          onStatus: (_) => engine.cancel(),
        );
        try {
          await expectLater(
            engine.prepareChatRuntime(includeRetrieval: false),
            throwsA(isA<AiCancelled>()),
          );
          expect(gate.activeEngine, isNull);
        } finally {
          await engine.stop();
        }
      },
    );

    test(
      'missing runtime and missing model failures free only their own lease',
      () async {
        final gate = AiInferenceCoordinator();
        final engine = LocalAiEngine(
          directory: Directory('${root.path}/missing'),
          acceleration: 'cpu',
          inferenceCoordinator: gate,
        );
        try {
          await expectLater(
            engine.prepareChatRuntime(includeRetrieval: false),
            throwsA(isA<AiEngineLoadFailure>()),
          );
          expect(gate.activeEngine, isNull);
          await expectLater(
            engine.embed('synthetic'),
            throwsA(isA<AiEngineLoadFailure>()),
          );
          expect(gate.activeEngine, isNull);
          final remote = gate.acquire(AiInferenceEngine.ollama);
          engine.cancel();
          await engine.stop();
          expect(gate.activeEngine, AiInferenceEngine.ollama);
          remote.release();
        } finally {
          await engine.stop();
        }
      },
    );

    for (final stopping in [false, true]) {
      test(
        'pending launch retains reservation through ${stopping ? 'stop' : 'cancel'} and late exit',
        () async {
          final gate = AiInferenceCoordinator();
          final entered = Completer<void>(), allowLaunch = Completer<void>();
          var launched = 0;
          final engine = LocalAiEngine(
            directory: root,
            acceleration: 'cpu',
            inferenceCoordinator: gate,
            launchProcess: (exe, args, cwd, env) async {
              launched++;
              entered.complete();
              await allowLaunch.future;
              final fake = FakeProcess(args)..secret = env['LLAMA_API_KEY'];
              processes.add(fake);
              await fake.begin();
              return fake;
            },
          );
          try {
            final pending = expectLater(
              engine.completeResearch([]),
              throwsA(isA<AiCancelled>()),
            );
            await entered.future;
            await expectLater(engine.embed('not sent'), throwsStateError);
            await expectLater(
              engine.rerank('q', ['not sent']),
              throwsStateError,
            );
            await expectLater(
              engine.prepareChatRuntime(includeRetrieval: false),
              throwsStateError,
            );
            if (stopping) {
              await engine.stop();
            } else {
              engine.cancel();
            }
            expect(
              () => gate.acquire(AiInferenceEngine.ollama),
              throwsStateError,
            );
            allowLaunch.complete();
            await pending;
            expect(launched, 1);
            expect(processes.single.done.isCompleted, isTrue);
            expect(processes.single.generations, 0);
            expect(gate.activeEngine, isNull);
          } finally {
            if (!allowLaunch.isCompleted) allowLaunch.complete();
            await engine.stop();
          }
        },
      );
    }

    test(
      'idle resident process and delayed cancellation keep lease until actual exit',
      () async {
        final gate = AiInferenceCoordinator();
        final engine = LocalAiEngine(
          directory: root,
          acceleration: 'cpu',
          inferenceCoordinator: gate,
          launchProcess: (exe, args, cwd, env) async {
            final fake = FakeProcess(args, exitOnKill: false)
              ..secret = env['LLAMA_API_KEY'];
            processes.add(fake);
            await fake.begin();
            return fake;
          },
        );
        try {
          expect(await engine.completeResearch([]), 'جاهز');
          engine.releaseResearchRuntime();
          expect(
            () => gate.acquire(AiInferenceEngine.ollama),
            throwsStateError,
          );
          engine.cancel();
          await expectLater(engine.completeResearch([]), throwsStateError);
          await expectLater(
            engine.prepareChatRuntime(includeRetrieval: false),
            throwsStateError,
          );
          expect(processes.length, 1);
          expect(processes.single.killSignals, isNotEmpty);
          expect(
            () => gate.acquire(AiInferenceEngine.ollama),
            throwsStateError,
          );
          processes.single.finish(0);
          await Future<void>.delayed(Duration.zero);
          final remote = gate.acquire(AiInferenceEngine.ollama);
          engine.releaseChatRuntime();
          await engine.stop();
          expect(gate.activeEngine, AiInferenceEngine.ollama);
          remote.release();
        } finally {
          processes.single.finish(0);
          await engine.stop();
        }
      },
    );

    test(
      'unconfirmed forced kill fails closed; a late exit permits retry',
      () async {
        final gate = AiInferenceCoordinator();
        final engine = LocalAiEngine(
          directory: root,
          acceleration: 'cpu',
          inferenceCoordinator: gate,
          launchProcess: (exe, args, cwd, env) async {
            final fake = FakeProcess(args, exitOnKill: false)
              ..secret = env['LLAMA_API_KEY'];
            processes.add(fake);
            await fake.begin();
            return fake;
          },
        );
        try {
          expect(await engine.completeResearch([]), 'جاهز');
          await expectLater(engine.stop(), throwsA(isA<TimeoutException>()));
          expect(processes.single.killSignals, contains(ProcessSignal.sigkill));
          expect(
            () => gate.acquire(AiInferenceEngine.ollama),
            throwsStateError,
          );
          processes.single.finish(0);
          await Future<void>.delayed(Duration.zero);
          expect(gate.activeEngine, isNull);
          await engine.stop();
        } finally {
          processes.single.finish(0);
          await engine.stop();
        }
      },
    );

    test(
      'runtime release does not unload resident model; cancel then retry succeeds',
      () async {
        final gate = AiInferenceCoordinator();
        final engine = LocalAiEngine(
          directory: root,
          acceleration: 'cpu',
          inferenceCoordinator: gate,
          launchProcess: (exe, args, cwd, env) async {
            final fake = FakeProcess(args)..secret = env['LLAMA_API_KEY'];
            processes.add(fake);
            await fake.begin();
            return fake;
          },
        );
        try {
          await engine.prepareChatRuntime(includeRetrieval: false);
          expect(await engine.completeResearch([]), 'جاهز');
          engine.releaseChatRuntime();
          expect(
            () => gate.acquire(AiInferenceEngine.ollama),
            throwsStateError,
          );
          engine.cancel();
          await Future<void>.delayed(Duration.zero);
          final remote = gate.acquire(AiInferenceEngine.ollama);
          remote.release();
          await engine.prepareResearchRuntime(includeRetrieval: false);
          expect(await engine.completeResearch([]), 'جاهز');
          engine.releaseResearchRuntime();
          expect(processes.length, 2);
        } finally {
          await engine.stop();
        }
        expect(gate.activeEngine, isNull);
      },
    );

    test(
      'launch exception frees reservation after bounded non-memory failure',
      () async {
        final gate = AiInferenceCoordinator();
        var launches = 0;
        final engine = LocalAiEngine(
          directory: root,
          acceleration: 'cpu',
          inferenceCoordinator: gate,
          launchProcess: (exe, args, cwd, env) async {
            launches++;
            throw const ProcessException('synthetic', [], 'not started');
          },
        );
        try {
          await expectLater(
            engine.completeResearch([]),
            throwsA(isA<AiEngineLoadFailure>()),
          );
          expect(launches, 1);
          expect(gate.activeEngine, isNull);
        } finally {
          await engine.stop();
        }
      },
    );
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
  test(
    'safe mode retries once after freeing pressure and never loops indefinitely',
    () async {
      final e = LocalAiEngine(
        directory: root,
        acceleration: 'cpu',
        options: const AiOptions(prefillSeconds: 15),
        launchProcess: (exe, args, cwd, env) async {
          final fake = FakeProcess(
            args,
            failure: 'failed to allocate buffer of size 603979776\n',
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
        expect(processes.length, 2);
      } finally {
        await e.stop();
      }
    },
  );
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
