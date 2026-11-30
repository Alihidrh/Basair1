import 'dart:async';
import 'dart:convert';
import 'dart:collection';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_journal.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_recovery_gate.dart';
import 'package:albaynat_true_rebuild/ollama_weights_binding.dart';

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

class PrivateReadFailure implements Exception {
  bool rendered = false;
  @override
  String toString() {
    rendered = true;
    return 'PRIVATE_ERROR_PAYLOAD';
  }
}

class ThrowingListenStream extends Stream<List<int>> {
  ThrowingListenStream(this.failure, this.privateStack);
  final Object failure;
  final StackTrace privateStack;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Error.throwWithStackTrace(failure, privateStack);
}

class ThrowingCancelStream extends Stream<List<int>> {
  ThrowingCancelStream(this.source);
  final Stream<List<int>> source;
  bool cancelCalled = false;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => ThrowingCancelSubscription(
    source.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    ),
    () => cancelCalled = true,
  );
}

class ThrowingCancelSubscription implements StreamSubscription<List<int>> {
  ThrowingCancelSubscription(this.source, this.markCancelled);
  final StreamSubscription<List<int>> source;
  final void Function() markCancelled;
  @override
  Future<void> cancel() {
    markCancelled();
    unawaited(source.cancel());
    Error.throwWithStackTrace(
      StateError('PRIVATE_CANCEL_PAYLOAD'),
      StackTrace.fromString('PRIVATE_CANCEL_STACK'),
    );
  }

  @override
  void onData(void Function(List<int>)? handler) => source.onData(handler);
  @override
  void onError(Function? handler) => source.onError(handler);
  @override
  void onDone(void Function()? handler) => source.onDone(handler);
  @override
  void pause([Future<void>? resumeSignal]) => source.pause(resumeSignal);
  @override
  void resume() => source.resume();
  @override
  bool get isPaused => source.isPaused;
  @override
  Future<E> asFuture<E>([E? value]) => source.asFuture<E>(value);
}

class ThrowingByteList extends ListBase<int> {
  @override
  int get length => Error.throwWithStackTrace(
    StateError('PRIVATE_CHUNK_PAYLOAD'),
    StackTrace.fromString('PRIVATE_CHUNK_STACK'),
  );
  @override
  set length(int value) => throw UnsupportedError('immutable');
  @override
  int operator [](int index) => 0;
  @override
  void operator []=(int index, int value) =>
      throw UnsupportedError('immutable');
}

class FixtureHttpHeaders implements HttpHeaders {
  FixtureHttpHeaders(this.fields);
  final Map<String, List<String>> fields;
  @override
  List<String>? operator [](String name) => fields[name.toLowerCase()];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FixtureRedirect implements RedirectInfo {
  @override
  int get statusCode => 302;
  @override
  String get method => 'GET';
  @override
  Uri get location => Uri.parse('http://example.invalid/redirect');
}

class FixtureHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  FixtureHttpResponse(
    this.source,
    this.fields, {
    required this.contentLength,
    this.statusCode = 200,
    this.compressionState = HttpClientResponseCompressionState.notCompressed,
    this.redirectHistory = const [],
    this.metadataFailure,
  });
  final Stream<List<int>> source;
  final Map<String, List<String>> fields;
  final List<RedirectInfo> redirectHistory;
  final Object? metadataFailure;
  int listens = 0, metadataReads = 0;
  @override
  final int contentLength;
  @override
  final int statusCode;
  @override
  final HttpClientResponseCompressionState compressionState;
  @override
  List<RedirectInfo> get redirects => redirectHistory;
  @override
  HttpHeaders get headers {
    metadataReads++;
    if (metadataFailure != null) {
      Error.throwWithStackTrace(
        metadataFailure!,
        StackTrace.fromString('PRIVATE_HEADER_STACK'),
      );
    }
    return FixtureHttpHeaders(fields);
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    listens++;
    return source.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class CountingHttpClient implements HttpClient {
  CountingHttpClient({this.closeFailure});
  final Object? closeFailure;
  int closes = 0;
  final forces = <bool>[];
  @override
  void close({bool force = false}) {
    closes++;
    forces.add(force);
    if (closeFailure != null) {
      Error.throwWithStackTrace(
        closeFailure!,
        StackTrace.fromString('PRIVATE_CLOSE_STACK'),
      );
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('owned Ollama HTTP client lifecycle', () {
    const model = 'http-lifetime-fixture';
    final target = OllamaRequestTarget.capture(null);
    List<int> frame({bool unload = false}) => utf8.encode(
      '${jsonEncode({'model': model, 'response': unload ? '' : 'نص اصطناعي', 'thinking': '', 'done': true, 'done_reason': unload ? 'unload' : 'stop'})}\n',
    );
    ({AiInferenceLease lease, OllamaInferenceRequest request}) fresh({
      bool unload = false,
      bool dispatched = true,
    }) {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      if (unload) {
        final seed = lease.prepareOllamaRequest(model, target: target)
          ..markDispatched(
            currentEnvironmentRaw: null,
            requestUri: target.generateUri,
          );
        seed.observeTerminal({
          'model': model,
          'done': true,
          'done_reason': 'stop',
        });
        seed.finishTransport();
      }
      final request = lease.prepareOllamaRequest(
        model,
        target: target,
        unload: unload,
      );
      if (dispatched) {
        if (unload) {
          request.markDispatched(
            currentEnvironmentRaw: null,
            requestUri: target.generateUri,
          );
        } else {
          final body = request.prepareTextSubmission(prompt: 'synthetic');
          request.markDispatched(
            currentEnvironmentRaw: null,
            requestUri: target.generateUri,
            textPermit: body.confirmForDispatch(),
            bodyJson: body.wireJson,
          );
        }
      }
      return (lease: lease, request: request);
    }

    FixtureHttpResponse response({
      Stream<List<int>>? source,
      int status = 200,
      Object? metadataFailure,
      bool unload = false,
    }) {
      final data = frame(unload: unload);
      return FixtureHttpResponse(
        source ?? Stream.value(data),
        {
          'content-type': ['application/x-ndjson'],
          'content-length': ['${data.length}'],
        },
        contentLength: data.length,
        statusCode: status,
        metadataFailure: metadataFailure,
      );
    }

    Future<OllamaGenerationResult> read(
      OllamaInferenceRequest request,
      HttpClientResponse response, {
      HttpClient? client,
      OllamaResponseControl? control,
      Uri? uri,
      bool streaming = true,
      int maxBytes = 8 * 1024 * 1024,
      Duration first = const Duration(seconds: 2),
      Duration idle = const Duration(seconds: 2),
      Duration total = const Duration(seconds: 5),
      void Function(String)? onText,
    }) => readOllamaHttpGenerationResponse(
      response,
      request: request,
      control: control ?? OllamaResponseControl(),
      responseUri: uri ?? target.generateUri,
      streaming: streaming,
      ownedClient: client,
      maxBytes: maxBytes,
      firstContentTimeout: first,
      idleTimeout: idle,
      totalTimeout: total,
      onTextDelta: onText,
    );
    Future<Object> rejected(Future<Object?> result, Type type) async {
      try {
        await result;
      } catch (error, stack) {
        expect(error.runtimeType, type);
        expect(error.toString(), isNot(contains('PRIVATE')));
        expect(stack.toString(), isEmpty);
        return error;
      }
      throw StateError('Expected owned reader rejection');
    }

    void closed(CountingHttpClient client) {
      expect(client.closes, 1);
      expect(client.forces, [true]);
    }

    void retained(AiInferenceLease lease) {
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    }

    test(
      'client closes only after clean EOF not terminal or callback',
      () async {
        final f = fresh();
        final source = StreamController<List<int>>();
        final client = CountingHttpClient();
        final result = read(
          f.request,
          response(source: source.stream),
          client: client,
          onText: (_) => expect(client.closes, 0),
        );
        source.add(frame());
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(client.closes, 0);
        await source.close();
        expect((await result).text, 'نص اصطناعي');
        closed(client);
        expect(f.lease.ollamaMayBeResident, isTrue);
        expect(f.lease.release, throwsStateError);
      },
    );
    test(
      'without explicit client transfer reading does not close a caller client',
      () async {
        final f = fresh();
        final callerClient = CountingHttpClient();
        await read(f.request, response());
        expect(callerClient.closes, 0);
        callerClient.close(force: true);
        closed(callerClient);
      },
    );
    for (final reason in ['status', 'headers', 'URI', 'mode']) {
      test(
        'owned $reason rejection closes once before listen and retains lease',
        () async {
          final f = fresh();
          final client = CountingHttpClient();
          final failure = PrivateReadFailure();
          final r = response(
            status: reason == 'status' ? 500 : 200,
            metadataFailure: reason == 'headers' ? failure : null,
          );
          final error = await rejected(
            read(
              f.request,
              r,
              client: client,
              uri: reason == 'URI'
                  ? Uri.parse('http://example.invalid/api/generate')
                  : null,
              streaming: reason != 'mode',
            ),
            reason == 'headers' ? OllamaResponseFailure : FormatException,
          );
          if (error is OllamaResponseFailure) {
            expect(error.kind, OllamaResponseFailureKind.processing);
          }
          expect(r.listens, 0);
          expect(failure.rendered, isFalse);
          closed(client);
          retained(f.lease);
          await expectLater(
            read(f.request, response(), client: client),
            throwsStateError,
          );
          closed(client);
        },
      );
    }
    test('source failures close once and retain source category', () async {
      final f = fresh();
      final client = CountingHttpClient();
      final failure = PrivateReadFailure();
      final error = await rejected(
        read(
          f.request,
          response(source: Stream.error(failure)),
          client: client,
        ),
        OllamaResponseFailure,
      );
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.source,
      );
      expect(failure.rendered, isFalse);
      closed(client);
      retained(f.lease);
    });
    test(
      'callback failures close once without leaking private errors',
      () async {
        final f = fresh();
        final client = CountingHttpClient();
        final failure = PrivateReadFailure();
        final error = await rejected(
          read(
            f.request,
            response(),
            client: client,
            onText: (_) => throw failure,
          ),
          OllamaResponseFailure,
        );
        expect(
          (error as OllamaResponseFailure).kind,
          OllamaResponseFailureKind.callback,
        );
        expect(failure.rendered, isFalse);
        closed(client);
        retained(f.lease);
      },
    );
    for (final before in [true, false]) {
      test(
        'local cancellation before listen=$before closes claimed client once',
        () async {
          final f = fresh();
          final client = CountingHttpClient();
          final source = StreamController<List<int>>();
          final control = OllamaResponseControl();
          if (before) control.cancel();
          final r = response(source: source.stream);
          final check = rejected(
            read(f.request, r, client: client, control: control),
            AiCancelled,
          );
          control.cancel();
          await check;
          closed(client);
          retained(f.lease);
          if (before) expect(r.listens, 0);
          unawaited(source.close());
        },
      );
    }
    for (final phase in ['first', 'idle', 'total']) {
      test(
        '$phase timeout closes owned client and preserves pending request',
        () async {
          final f = fresh();
          final client = CountingHttpClient();
          final source = StreamController<List<int>>();
          final task = read(
            f.request,
            response(source: source.stream),
            client: client,
            first: phase == 'first'
                ? const Duration(milliseconds: 5)
                : const Duration(seconds: 1),
            idle: phase == 'idle'
                ? const Duration(milliseconds: 5)
                : const Duration(seconds: 1),
            total: phase == 'total'
                ? const Duration(milliseconds: 5)
                : const Duration(seconds: 2),
          );
          final check = rejected(task, TimeoutException);
          if (phase == 'idle') {
            source.add(
              utf8.encode(
                '${jsonEncode({'model': model, 'response': 'جزئي', 'done': false})}\n',
              ),
            );
          }
          await check;
          closed(client);
          retained(f.lease);
          unawaited(source.close());
        },
      );
    }
    test(
      'competing reader cannot close owner or competitor client before ownership',
      () async {
        final f = fresh();
        final owner = CountingHttpClient(), other = CountingHttpClient();
        final source = StreamController<List<int>>();
        final result = read(
          f.request,
          response(source: source.stream),
          client: owner,
        );
        final competitor = response();
        await expectLater(
          read(f.request, competitor, client: owner),
          throwsStateError,
        );
        await expectLater(
          read(f.request, competitor, client: other),
          throwsStateError,
        );
        expect(owner.closes, 0);
        expect(other.closes, 0);
        expect(competitor.metadataReads, 0);
        source.add(frame());
        await source.close();
        await result;
        closed(owner);
        expect(other.closes, 0);
        other.close(force: true);
      },
    );
    test(
      'invalid arguments unsent and stale requests leave ownership with caller',
      () async {
        final f = fresh();
        final client = CountingHttpClient();
        await expectLater(
          read(f.request, response(), client: client, maxBytes: 0),
          throwsArgumentError,
        );
        expect(client.closes, 0);
        final unsent = fresh(dispatched: false);
        await expectLater(
          read(unsent.request, response(), client: client),
          throwsStateError,
        );
        expect(client.closes, 0);
        unsent.request.abandonBeforeDispatch();
        await expectLater(
          read(unsent.request, response(), client: client),
          throwsStateError,
        );
        expect(client.closes, 0);
        await read(f.request, response(), client: client);
        closed(client);
      },
    );
    for (final success in [true, false]) {
      test(
        'external close failure cannot replace settled success=$success or leak',
        () async {
          final f = fresh();
          final failure = PrivateReadFailure();
          final client = CountingHttpClient(closeFailure: failure);
          final task = read(
            f.request,
            response(status: success ? 200 : 500),
            client: client,
          );
          if (success) {
            expect((await task).text, 'نص اصطناعي');
          } else {
            await rejected(task, FormatException);
            retained(f.lease);
          }
          expect(failure.rendered, isFalse);
          closed(client);
          expect(f.lease.ollamaMayBeResident, isTrue);
        },
      );
    }
    test(
      'hanging subscription cancellation cannot delay owned client closure',
      () async {
        final f = fresh();
        final client = CountingHttpClient();
        final cancelDone = Completer<void>();
        final source = StreamController<List<int>>(
          onCancel: () => cancelDone.future,
        );
        final control = OllamaResponseControl();
        final check = rejected(
          read(
            f.request,
            response(source: source.stream),
            client: client,
            control: control,
          ),
          AiCancelled,
        );
        control.cancel();
        await check;
        closed(client);
        retained(f.lease);
        cancelDone.complete();
        await source.close();
      },
    );
    test(
      'synchronous subscription cancellation errors do not skip client closure',
      () async {
        final f = fresh();
        final client = CountingHttpClient();
        final r = response(source: ThrowingCancelStream(Stream.value(frame())));
        expect((await read(f.request, r, client: client)).text, 'نص اصطناعي');
        closed(client);
      },
    );
    test(
      'valid synthetic unload closes client but truncation never frees residency',
      () async {
        for (final valid in [true, false]) {
          final f = fresh(unload: true);
          final client = CountingHttpClient();
          final data = frame(unload: true);
          final task = read(
            f.request,
            response(
              unload: true,
              source: Stream.value(
                valid ? data : data.sublist(0, data.length - 1),
              ),
            ),
            client: client,
          );
          if (valid) {
            expect((await task).doneReason, 'unload');
            f.lease.release();
          } else {
            await rejected(task, FormatException);
            retained(f.lease);
          }
          closed(client);
        }
      },
    );
    test(
      'real dedicated HTTP client closes on success and rejected response',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var requests = 0;
        final serving = server.listen((http) async {
          requests++;
          await http.drain<void>();
          http.response.headers.set(
            HttpHeaders.contentTypeHeader,
            http.headers.value('x-fixture-outcome') == 'bad'
                ? 'text/html'
                : 'application/x-ndjson',
          );
          final data = frame();
          http.response.contentLength = data.length;
          http.response.add(data);
          await http.response.close();
        });
        try {
          final raw = AiEnvironment(
            endpoint: 'http://127.0.0.1:${server.port}',
          ).encode();
          final local = OllamaRequestTarget.capture(raw);
          for (final valid in [true, false]) {
            final client = HttpClient()
              ..autoUncompress = false
              ..findProxy = ((_) => 'DIRECT');
            try {
              final lease = AiInferenceCoordinator().acquire(
                AiInferenceEngine.ollama,
              );
              final token = lease.prepareOllamaRequest(model, target: local);
              final body = token.prepareTextSubmission(prompt: 'synthetic');
              token.markDispatched(
                currentEnvironmentRaw: raw,
                requestUri: local.generateUri,
                textPermit: body.confirmForDispatch(),
                bodyJson: body.wireJson,
              );
              final http = await client.getUrl(local.generateUri);
              http.followRedirects = false;
              http.headers.set('x-fixture-outcome', valid ? 'good' : 'bad');
              final received = await http.close();
              final result = readOllamaHttpGenerationResponse(
                received,
                request: token,
                control: OllamaResponseControl(),
                responseUri: http.uri,
                streaming: true,
                ownedClient: client,
              );
              if (valid) {
                expect((await result).text, 'نص اصطناعي');
                expect(lease.ollamaMayBeResident, isTrue);
              } else {
                await rejected(result, FormatException);
                retained(lease);
              }
              await expectLater(
                Future.sync(() => client.getUrl(local.generateUri)),
                throwsStateError,
              );
            } finally {
              client.close(force: true);
            }
          }
          expect(requests, 2);
        } finally {
          await serving.cancel();
          await server.close(force: true);
        }
      },
    );
  });

  group('Ollama received HTTP adapter', () {
    const model = 'http-adapter-fixture';
    final target = OllamaRequestTarget.capture(null);
    List<int> frame() => utf8.encode(
      '${jsonEncode({'model': model, 'done': true, 'done_reason': 'stop', 'response': 'جواب HTTP 𐐀', 'thinking': 'تفكير'})}\n',
    );
    ({AiInferenceLease lease, OllamaInferenceRequest request}) fresh({
      bool streaming = true,
    }) {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model, target: target);
      final body = request.prepareTextSubmission(
        prompt: 'synthetic',
        streaming: streaming,
      );
      request.markDispatched(
        currentEnvironmentRaw: null,
        requestUri: target.generateUri,
        textPermit: body.confirmForDispatch(),
        bodyJson: body.wireJson,
      );
      return (lease: lease, request: request);
    }

    FixtureHttpResponse fixture({
      Map<String, List<String>?> overrides = const {},
      int? observedLength,
      int status = 200,
      HttpClientResponseCompressionState compression =
          HttpClientResponseCompressionState.notCompressed,
      List<RedirectInfo> redirects = const [],
      Object? metadataFailure,
      Stream<List<int>>? source,
      bool streaming = true,
    }) {
      final data = frame();
      final fields = <String, List<String>>{
        'content-type': [
          streaming ? 'application/x-ndjson' : 'application/json',
        ],
        'content-length': ['${data.length}'],
      };
      for (final entry in overrides.entries) {
        if (entry.value == null) {
          fields.remove(entry.key);
        } else {
          fields[entry.key] = entry.value!;
        }
      }
      return FixtureHttpResponse(
        source ?? Stream.value(data),
        fields,
        contentLength: observedLength ?? data.length,
        statusCode: status,
        compressionState: compression,
        redirectHistory: redirects,
        metadataFailure: metadataFailure,
      );
    }

    Future<OllamaGenerationResult> read(
      OllamaInferenceRequest request,
      HttpClientResponse response, {
      OllamaResponseControl? control,
      Uri? uri,
      bool streaming = true,
      int maxBytes = 8 * 1024 * 1024,
      int maxLineBytes = 1024 * 1024,
      int maxOutputChars = 2 * 1024 * 1024,
      int maxFrames = 65536,
      Duration first = const Duration(seconds: 2),
      void Function(String)? onText,
      void Function(String)? onThinking,
    }) => readOllamaHttpGenerationResponse(
      response,
      request: request,
      control: control ?? OllamaResponseControl(),
      responseUri: uri ?? target.generateUri,
      streaming: streaming,
      maxBytes: maxBytes,
      maxLineBytes: maxLineBytes,
      maxOutputChars: maxOutputChars,
      maxFrames: maxFrames,
      firstContentTimeout: first,
      onTextDelta: onText,
      onThinkingDelta: onThinking,
    );
    void retained(AiInferenceLease lease) {
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    }

    Future<void> rejected(
      Future<Object?> task, {
      Type type = FormatException,
    }) async {
      try {
        await task;
      } catch (error, stack) {
        expect(error.runtimeType, type);
        expect(error.toString(), isNot(contains('PRIVATE')));
        if (error is FormatException) expect(error.source, isNull);
        if (error is OllamaResponseFailure) {
          expect(error.kind, OllamaResponseFailureKind.processing);
        }
        expect(stack.toString(), isEmpty);
        return;
      }
      fail('Expected HTTP adapter rejection');
    }

    for (final mode in [true, false]) {
      test(
        'reads actual envelope once with UTF8 content stream=$mode until EOF',
        () async {
          final f = fresh(streaming: mode);
          final source = StreamController<List<int>>();
          final response = fixture(source: source.stream, streaming: mode);
          final texts = <String>[], thoughts = <String>[];
          var settled = false;
          final result = read(
            f.request,
            response,
            streaming: mode,
            onText: texts.add,
            onThinking: thoughts.add,
          )..then((_) => settled = true);
          source.add(frame());
          await Future<void>.delayed(const Duration(milliseconds: 10));
          expect(settled, isFalse);
          expect(response.metadataReads, 1);
          expect(response.listens, 1);
          await source.close();
          final value = await result;
          expect(value.text, 'جواب HTTP 𐐀');
          expect(value.thinking, 'تفكير');
          expect(texts, ['جواب HTTP 𐐀']);
          expect(thoughts, ['تفكير']);
          expect(f.lease.hasPendingOllamaRequest, isFalse);
          expect(f.lease.ollamaMayBeResident, isTrue);
        },
      );
    }
    final n = frame().length;
    final bad = <String, FixtureHttpResponse Function()>{
      'missing content type': () => fixture(overrides: {'content-type': null}),
      'duplicate content type': () => fixture(
        overrides: {
          'content-type': ['application/x-ndjson', 'application/x-ndjson'],
        },
      ),
      'oversized content type': () => fixture(
        overrides: {
          'content-type': ['x' * 257],
        },
      ),
      'empty content type': () => fixture(overrides: {'content-type': []}),
      'duplicate length': () => fixture(
        overrides: {
          'content-length': ['$n', '$n'],
        },
      ),
      'joined length': () => fixture(
        overrides: {
          'content-length': ['$n, $n'],
        },
      ),
      'signed length': () => fixture(
        overrides: {
          'content-length': ['+$n'],
        },
      ),
      'negative length': () => fixture(
        overrides: {
          'content-length': ['-1'],
        },
        observedLength: -1,
      ),
      'empty length': () => fixture(
        overrides: {
          'content-length': [''],
        },
      ),
      'overflow length': () => fixture(
        overrides: {
          'content-length': ['9999999999999999999'],
        },
      ),
      'Unicode length': () => fixture(
        overrides: {
          'content-length': ['١٢٣'],
        },
      ),
      'newline length': () => fixture(
        overrides: {
          'content-length': ['$n\n'],
        },
      ),
      'native length mismatch': () => fixture(
        overrides: {
          'content-length': ['${n + 1}'],
        },
      ),
      'missing length but native known': () =>
          fixture(overrides: {'content-length': null}),
      'native invalid unknown': () =>
          fixture(overrides: {'content-length': null}, observedLength: -2),
      'length and chunked conflict': () => fixture(
        overrides: {
          'transfer-encoding': ['chunked'],
        },
      ),
      'unsupported transfer': () => fixture(
        overrides: {
          'content-length': null,
          'transfer-encoding': ['gzip'],
        },
        observedLength: -1,
      ),
      'duplicate transfer': () => fixture(
        overrides: {
          'content-length': null,
          'transfer-encoding': ['chunked', 'chunked'],
        },
        observedLength: -1,
      ),
      'empty transfer': () => fixture(
        overrides: {'content-length': null, 'transfer-encoding': []},
        observedLength: -1,
      ),
      'duplicate encoding': () => fixture(
        overrides: {
          'content-encoding': ['identity', 'identity'],
        },
      ),
      'empty encoding fields': () =>
          fixture(overrides: {'content-encoding': []}),
      'gzip encoding': () => fixture(
        overrides: {
          'content-encoding': ['gzip'],
        },
      ),
      'native compressed': () =>
          fixture(compression: HttpClientResponseCompressionState.compressed),
      'native decompressed': () =>
          fixture(compression: HttpClientResponseCompressionState.decompressed),
      'redirect history': () => fixture(redirects: [FixtureRedirect()]),
      'actual error status': () => fixture(status: 500),
    };
    for (final entry in bad.entries) {
      test(
        'rejects ${entry.key} from response without listening or deltas',
        () async {
          final f = fresh();
          final response = entry.value();
          var deltas = 0;
          await rejected(read(f.request, response, onText: (_) => deltas++));
          expect(response.listens, 0);
          expect(deltas, 0);
          retained(f.lease);
        },
      );
    }
    test(
      'native length observations still reject shorter or longer bodies',
      () async {
        for (final data in [
          frame().sublist(0, frame().length - 1),
          [...frame(), 32],
        ]) {
          final f = fresh();
          await rejected(read(f.request, fixture(source: Stream.value(data))));
          retained(f.lease);
        }
      },
    );
    test(
      'unknown close-delimited and chunked envelopes use actual -1 length',
      () async {
        for (final transfer in [null, ' \tChUnKeD\t ']) {
          final f = fresh();
          final response = fixture(
            observedLength: -1,
            overrides: {
              'content-length': null,
              if (transfer != null) 'transfer-encoding': [transfer],
            },
          );
          expect((await read(f.request, response)).text, 'جواب HTTP 𐐀');
          expect(f.lease.hasPendingOllamaRequest, isFalse);
        }
      },
    );
    test(
      'metadata getter failures are private processing failures under ownership',
      () async {
        final f = fresh();
        final failure = PrivateReadFailure();
        final response = fixture(metadataFailure: failure);
        final control = OllamaResponseControl();
        await rejected(
          read(f.request, response, control: control),
          type: OllamaResponseFailure,
        );
        expect(failure.rendered, isFalse);
        expect(response.listens, 0);
        retained(f.lease);
        final other = fresh();
        expect(
          (await read(other.request, fixture(), control: control)).text,
          'جواب HTTP 𐐀',
        );
      },
    );
    test(
      'URI and approved mode validation precede even failing metadata access',
      () async {
        for (final wrongUri in [true, false]) {
          final f = fresh();
          final failure = PrivateReadFailure();
          final response = fixture(metadataFailure: failure);
          await rejected(
            read(
              f.request,
              response,
              uri: wrongUri
                  ? Uri.parse('http://example.invalid/api/generate')
                  : null,
              streaming: wrongUri ? true : false,
            ),
          );
          expect(response.metadataReads, 0);
          expect(response.listens, 0);
          expect(failure.rendered, isFalse);
          retained(f.lease);
        }
      },
    );
    test(
      'competing HTTP reader cannot touch metadata or poison the owner',
      () async {
        final f = fresh();
        final source = StreamController<List<int>>();
        final result = read(f.request, fixture(source: source.stream));
        final competitor = fixture(metadataFailure: PrivateReadFailure());
        await expectLater(read(f.request, competitor), throwsStateError);
        expect(competitor.metadataReads, 0);
        expect(competitor.listens, 0);
        source.add(frame());
        await source.close();
        expect((await result).text, 'جواب HTTP 𐐀');
      },
    );
    test(
      'cancelled control does not inspect headers or listen and keeps local type',
      () async {
        final f = fresh();
        final response = fixture(metadataFailure: PrivateReadFailure());
        await rejected(
          read(f.request, response, control: OllamaResponseControl()..cancel()),
          type: AiCancelled,
        );
        expect(response.metadataReads, 0);
        expect(response.listens, 0);
        retained(f.lease);
      },
    );
    test(
      'HTTP wrapper forwards all resource limits and first content timeout',
      () async {
        for (final limit in ['bytes', 'line', 'output', 'frames', 'first']) {
          final f = fresh();
          final source = StreamController<List<int>>();
          final task = read(
            f.request,
            fixture(source: source.stream),
            maxBytes: limit == 'bytes' ? 1 : 8 * 1024 * 1024,
            maxLineBytes: limit == 'line' ? 1 : 1024 * 1024,
            maxOutputChars: limit == 'output' ? 1 : 2 * 1024 * 1024,
            maxFrames: limit == 'frames' ? 0 : 65536,
            first: limit == 'first'
                ? const Duration(milliseconds: 5)
                : const Duration(seconds: 2),
          );
          final check = limit == 'frames'
              ? expectLater(task, throwsArgumentError)
              : rejected(
                  task,
                  type: limit == 'first' ? TimeoutException : FormatException,
                );
          if (limit != 'first') source.add(frame());
          await check;
          unawaited(source.close());
          if (limit != 'frames') retained(f.lease);
        }
      },
    );
    test(
      'real dart io loopback responses bind fixed length chunked and decompressed state',
      () async {
        // Synthetic GET-only fixture; no Ollama server, library text or weights.
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final seen = <String>[];
        final serving = server.listen((request) async {
          seen.add(request.method);
          await request.drain<void>();
          request.response.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/x-ndjson',
          );
          final mode = request.headers.value('x-fixture-mode')!;
          final data = mode.startsWith('gzip') ? gzip.encode(frame()) : frame();
          if (mode.startsWith('gzip')) {
            request.response.headers.set(
              HttpHeaders.contentEncodingHeader,
              'gzip',
            );
          }
          if (mode != 'chunked') request.response.contentLength = data.length;
          request.response.add(data);
          await request.response.close();
        });
        final client = HttpClient()..findProxy = ((_) => 'DIRECT');
        try {
          for (final mode in ['fixed', 'chunked', 'gzip', 'gzip-raw']) {
            final raw = AiEnvironment(
              endpoint: 'http://127.0.0.1:${server.port}',
            ).encode();
            final localTarget = OllamaRequestTarget.capture(raw);
            final lease = AiInferenceCoordinator().acquire(
              AiInferenceEngine.ollama,
            );
            final request = lease.prepareOllamaRequest(
              model,
              target: localTarget,
            );
            // No send implementation: only the contract token is dispatched here.
            final body = request.prepareTextSubmission(prompt: 'synthetic');
            request.markDispatched(
              currentEnvironmentRaw: raw,
              requestUri: localTarget.generateUri,
              textPermit: body.confirmForDispatch(),
              bodyJson: body.wireJson,
            );
            client.autoUncompress = mode != 'gzip-raw';
            final httpRequest = await client.getUrl(localTarget.generateUri);
            httpRequest.followRedirects = false;
            httpRequest.headers.set('x-fixture-mode', mode);
            final response = await httpRequest.close();
            final result = readOllamaHttpGenerationResponse(
              response,
              request: request,
              control: OllamaResponseControl(),
              responseUri: httpRequest.uri,
              streaming: true,
            );
            if (mode.startsWith('gzip')) {
              expect(
                response.compressionState,
                mode == 'gzip-raw'
                    ? HttpClientResponseCompressionState.compressed
                    : HttpClientResponseCompressionState.decompressed,
              );
              await rejected(result);
              retained(lease);
            } else {
              expect((await result).text, 'جواب HTTP 𐐀');
              expect(lease.hasPendingOllamaRequest, isFalse);
            }
          }
          expect(seen, ['GET', 'GET', 'GET', 'GET']);
        } finally {
          client.close(force: true);
          await serving.cancel();
          await server.close(force: true);
        }
      },
    );
  });

  group('Ollama response envelope', () {
    const model = 'envelope-fixture';
    final target = OllamaRequestTarget.capture(null);
    final uri = target.generateUri;
    ({AiInferenceLease lease, OllamaInferenceRequest request}) fresh({
      bool streaming = true,
      bool unload = false,
    }) {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      if (unload) {
        final seed = lease.prepareOllamaRequest(model, target: target)
          ..markDispatched(currentEnvironmentRaw: null, requestUri: uri);
        seed.observeTerminal({
          'model': model,
          'done': true,
          'done_reason': 'stop',
        });
        seed.finishTransport();
      }
      final request = lease.prepareOllamaRequest(
        model,
        target: target,
        unload: unload,
      );
      if (unload) {
        request.markDispatched(currentEnvironmentRaw: null, requestUri: uri);
      } else {
        final body = request.prepareTextSubmission(
          prompt: 'synthetic',
          streaming: streaming,
        );
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: uri,
          textPermit: body.confirmForDispatch(),
          bodyJson: body.wireJson,
        );
      }
      return (lease: lease, request: request);
    }

    List<int> frame({bool unload = false}) => utf8.encode(
      '${jsonEncode({'model': model, 'response': unload ? '' : 'جواب 𐐀', 'thinking': '', 'done': true, 'done_reason': unload ? 'unload' : 'stop'})}\n',
    );
    Future<OllamaGenerationResult> read(
      OllamaInferenceRequest request,
      Stream<List<int>> source, {
      List<String> encodings = const [],
      HttpClientResponseCompressionState compression =
          HttpClientResponseCompressionState.notCompressed,
      int? length,
      int maxBytes = 8 * 1024 * 1024,
      bool streaming = true,
      OllamaResponseControl? control,
      void Function(String)? onText,
    }) => readOllamaGenerationResponse(
      source,
      request: request,
      control: control ?? OllamaResponseControl(),
      statusCode: 200,
      responseUri: uri,
      contentType: streaming ? 'application/x-ndjson' : 'application/json',
      contentEncodings: encodings,
      compressionState: compression,
      contentLength: length,
      streaming: streaming,
      maxBytes: maxBytes,
      onTextDelta: onText,
    );
    void retained(AiInferenceLease lease) {
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    }

    Future<void> rejected(Future<Object?> result) async {
      try {
        await result;
      } catch (error, stack) {
        expect(error, isA<FormatException>());
        expect((error as FormatException).source, isNull);
        expect(error.toString(), isNot(contains('PRIVATE')));
        expect(stack.toString(), isEmpty);
        return;
      }
      fail('Expected response envelope rejection');
    }

    for (final entry in <String, List<String>>{
      'gzip': ['gzip'],
      'deflate': ['deflate'],
      'br': ['br'],
      'zstd': ['zstd'],
      'joined codings': ['identity, gzip'],
      'duplicate headers': ['identity', 'identity'],
      'empty header': [''],
      'private value': ['PRIVATE_ENCODING'],
      'CRLF': ['identity\r\n'],
      'unicode whitespace': ['\u00a0identity'],
    }.entries) {
      test('rejects ${entry.key} before listen or deltas', () async {
        final f = fresh();
        var listened = false, deltas = 0;
        final source = Stream<List<int>>.multi((sink) {
          listened = true;
          sink.add(frame());
          sink.close();
        });
        await rejected(
          read(
            f.request,
            source,
            encodings: entry.value,
            onText: (_) => deltas++,
          ),
        );
        expect(listened, isFalse);
        expect(deltas, 0);
        retained(f.lease);
        await expectLater(
          read(f.request, Stream.value(frame())),
          throwsStateError,
        );
      });
    }
    for (final state in [
      HttpClientResponseCompressionState.compressed,
      HttpClientResponseCompressionState.decompressed,
    ]) {
      test(
        'rejects transport compression state $state even without header',
        () async {
          final f = fresh();
          var listens = 0;
          final source = Stream<List<int>>.multi((sink) {
            listens++;
            sink.add(frame());
            sink.close();
          });
          await rejected(read(f.request, source, compression: state));
          expect(listens, 0);
          retained(f.lease);
        },
      );
    }
    for (final mode in [true, false]) {
      for (final entry in <String, List<String>>{
        'absent': [],
        'identity': ['identity'],
        'ASCII OWS and case': [' \tIdEnTiTy\t '],
      }.entries) {
        test(
          'accepts ${entry.key} with exact UTF8 length stream=$mode only after EOF',
          () async {
            final f = fresh(streaming: mode);
            final data = frame();
            final source = StreamController<List<int>>();
            var settled = false;
            final result = read(
              f.request,
              source.stream,
              encodings: entry.value,
              length: data.length,
              maxBytes: data.length,
              streaming: mode,
            )..then((_) => settled = true, onError: (Object _) => false);
            for (final byte in data) {
              source.add([byte]);
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
            expect(settled, isFalse);
            expect(f.lease.hasPendingOllamaRequest, isTrue);
            await source.close();
            expect((await result).text, 'جواب 𐐀');
            expect(f.lease.hasPendingOllamaRequest, isFalse);
            expect(f.lease.ollamaMayBeResident, isTrue);
            expect(f.lease.release, throwsStateError);
          },
        );
      }
      for (final offset in [-1, 1]) {
        test('rejects declared length mismatch $offset stream=$mode', () async {
          final f = fresh(streaming: mode);
          final data = frame();
          await rejected(
            read(
              f.request,
              Stream.value(data),
              length: data.length + offset,
              streaming: mode,
            ),
          );
          retained(f.lease);
        });
      }
    }
    for (final length in [-1, 8 * 1024 * 1024 + 1]) {
      test(
        'rejects invalid or oversized declared length $length before listen',
        () async {
          final f = fresh();
          var listens = 0;
          final source = Stream<List<int>>.multi((sink) {
            listens++;
            sink.add(frame());
            sink.close();
          });
          await rejected(read(f.request, source, length: length));
          expect(listens, 0);
          retained(f.lease);
        },
      );
    }
    test(
      'declared length obeys the caller reduced maxBytes before listen',
      () async {
        final f = fresh();
        var listens = 0;
        final source = Stream<List<int>>.multi((sink) {
          listens++;
          sink.add(frame());
          sink.close();
        });
        await rejected(read(f.request, source, length: 101, maxBytes: 100));
        expect(listens, 0);
        retained(f.lease);
      },
    );
    test(
      'chunk exceeding declared length publishes no part of that chunk',
      () async {
        final f = fresh();
        final data = frame();
        var deltas = 0;
        await rejected(
          read(
            f.request,
            Stream.value(data),
            length: data.length - 1,
            onText: (_) => deltas++,
          ),
        );
        expect(deltas, 0);
        retained(f.lease);
      },
    );
    test(
      'matching length and done do not replace EOF or hide extra whitespace bytes',
      () async {
        final f = fresh();
        final data = frame();
        final source = StreamController<List<int>>();
        var settled = false;
        final result = read(f.request, source.stream, length: data.length)
          ..then((_) => settled = true, onError: (Object _) => false);
        final check = rejected(result);
        source.add(data);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(settled, isFalse);
        source.add([32]);
        await source.close();
        await check;
        retained(f.lease);
      },
    );
    test(
      'unknown length still accepts clean EOF but not missing terminal',
      () async {
        final f = fresh();
        expect((await read(f.request, Stream.value(frame()))).text, 'جواب 𐐀');
        expect(f.lease.ollamaMayBeResident, isTrue);
        final missing = fresh();
        await rejected(read(missing.request, const Stream.empty()));
        retained(missing.lease);
      },
    );
    test(
      'zero declared length plus empty body cannot complete a generation',
      () async {
        final f = fresh();
        await rejected(read(f.request, const Stream.empty(), length: 0));
        retained(f.lease);
      },
    );
    test('truncated unload after terminal cannot release residency', () async {
      final f = fresh(unload: true);
      final data = frame(unload: true);
      await rejected(
        read(f.request, Stream.value(data), length: data.length + 1),
      );
      retained(f.lease);
    });
    test(
      'exact unload length still requires EOF and only then allows release',
      () async {
        final f = fresh(unload: true);
        final data = frame(unload: true);
        final source = StreamController<List<int>>();
        final result = read(f.request, source.stream, length: data.length);
        source.add(data);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(f.lease.release, throwsStateError);
        await source.close();
        expect((await result).doneReason, 'unload');
        expect(f.lease.ollamaMayBeResident, isFalse);
        f.lease.release();
      },
    );
    test(
      'envelope rejection frees control but never its poisoned request lease',
      () async {
        final f = fresh();
        final control = OllamaResponseControl();
        await rejected(
          read(
            f.request,
            Stream.value(frame()),
            encodings: ['gzip'],
            control: control,
          ),
        );
        final other = fresh();
        expect(
          (await read(
            other.request,
            Stream.value(frame()),
            control: control,
          )).text,
          'جواب 𐐀',
        );
        retained(f.lease);
        await expectLater(
          read(f.request, Stream.value(frame()), control: control),
          throwsStateError,
        );
      },
    );
    test(
      'competing reader with invalid envelope cannot poison the owner',
      () async {
        final f = fresh();
        final source = StreamController<List<int>>();
        final data = frame();
        final result = read(f.request, source.stream, length: data.length);
        await expectLater(
          read(f.request, Stream.value(data), encodings: ['gzip']),
          throwsStateError,
        );
        source.add(data);
        await source.close();
        expect((await result).text, 'جواب 𐐀');
        expect(f.lease.hasPendingOllamaRequest, isFalse);
      },
    );
  });

  final target = OllamaRequestTarget.capture(null);
  final generateUri = target.generateUri;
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
  group('Ollama reader error privacy', () {
    const secret = 'PRIVATE_ERROR_PAYLOAD';
    final privateStack = StackTrace.fromString('PRIVATE_STACK_PAYLOAD');
    const model = 'error-privacy-model';
    ({AiInferenceLease lease, OllamaInferenceRequest request}) fresh({
      bool unload = false,
    }) {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      if (unload) {
        final seed = lease.prepareOllamaRequest(
          model,
          target: target,
        )..markDispatched(currentEnvironmentRaw: null, requestUri: generateUri);
        seed.observeTerminal({
          'model': model,
          'done': true,
          'done_reason': 'stop',
        });
        seed.finishTransport();
      }
      final request = lease.prepareOllamaRequest(
        model,
        target: target,
        unload: unload,
      );
      if (unload) {
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
      } else {
        final body = request.prepareTextSubmission(prompt: secret);
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
          textPermit: body.confirmForDispatch(),
          bodyJson: body.wireJson,
        );
      }
      return (lease: lease, request: request);
    }

    String frame({bool unload = false, String text = 'جزئي'}) =>
        '${jsonEncode({'model': model, 'done': true, 'done_reason': unload ? 'unload' : 'stop', 'response': unload ? '' : text, 'thinking': unload ? '' : 'تفكير'})}\n';
    Future<OllamaGenerationResult> read(
      OllamaInferenceRequest request,
      Stream<List<int>> source, {
      OllamaResponseControl? control,
      void Function(String)? onText,
      void Function(String)? onThinking,
      Duration first = const Duration(seconds: 2),
    }) => readOllamaGenerationResponse(
      source,
      request: request,
      control: control ?? OllamaResponseControl(),
      statusCode: 200,
      responseUri: generateUri,
      contentEncodings: const [],
      compressionState: HttpClientResponseCompressionState.notCompressed,
      contentLength: null,
      contentType: 'application/x-ndjson',
      streaming: true,
      onTextDelta: onText,
      onThinkingDelta: onThinking,
      firstContentTimeout: first,
    );
    Future<({Object error, StackTrace stack})> rejected(
      Future<Object?> task,
    ) async {
      try {
        await task;
      } catch (e, s) {
        return (error: e, stack: s);
      }
      throw StateError('Expected reader rejection');
    }

    void retained(AiInferenceLease lease) {
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    }

    void redacted(({Object error, StackTrace stack}) result) {
      expect(result.error.toString(), isNot(contains('PRIVATE')));
      expect(result.stack.toString(), isNot(contains('PRIVATE')));
      expect(result.stack.toString(), isEmpty);
    }

    test(
      'source errors do not expose their object or supplied stack',
      () async {
        final f = fresh();
        final original = StateError(secret);
        final result = await rejected(
          read(f.request, Stream.error(original, privateStack)),
        );
        redacted(result);
        expect(identical(result.error, original), isFalse);
        expect(
          (result.error as OllamaResponseFailure).kind,
          OllamaResponseFailureKind.source,
        );
        retained(f.lease);
      },
    );
    test('synchronous listen failures are scrubbed too', () async {
      final f = fresh();
      final result = await rejected(
        read(f.request, ThrowingListenStream(StateError(secret), privateStack)),
      );
      redacted(result);
      retained(f.lease);
    });
    test(
      'text callback errors suppress thinking and private details',
      () async {
        final f = fresh();
        var thoughts = 0;
        final result = await rejected(
          read(
            f.request,
            Stream.value(utf8.encode(frame())),
            onText: (_) =>
                Error.throwWithStackTrace(StateError(secret), privateStack),
            onThinking: (_) => thoughts++,
          ),
        );
        redacted(result);
        expect(thoughts, 0);
        expect(
          (result.error as OllamaResponseFailure).kind,
          OllamaResponseFailureKind.callback,
        );
        retained(f.lease);
      },
    );
    test('thinking callback errors keep delivered text provisional', () async {
      final f = fresh();
      final text = <String>[];
      final result = await rejected(
        read(
          f.request,
          Stream.value(utf8.encode(frame())),
          onText: text.add,
          onThinking: (_) =>
              Error.throwWithStackTrace(StateError(secret), privateStack),
        ),
      );
      redacted(result);
      expect(text, ['جزئي']);
      retained(f.lease);
    });
    test('source error toString is never invoked during redaction', () async {
      final f = fresh();
      final original = PrivateReadFailure();
      final result = await rejected(
        read(f.request, Stream.error(original, privateStack)),
      );
      redacted(result);
      expect(original.rendered, isFalse);
      retained(f.lease);
    });
    test('callback exception toString is never invoked', () async {
      final f = fresh();
      final original = PrivateReadFailure();
      final result = await rejected(
        read(
          f.request,
          Stream.value(utf8.encode(frame())),
          onText: (_) => Error.throwWithStackTrace(original, privateStack),
        ),
      );
      redacted(result);
      expect(original.rendered, isFalse);
      retained(f.lease);
    });
    test(
      'externally forged timeout or cancellation is not trusted as local control',
      () async {
        for (final error in <Object>[TimeoutException(secret), AiCancelled()]) {
          final f = fresh();
          final result = await rejected(
            read(f.request, Stream.error(error, privateStack)),
          );
          redacted(result);
          expect(result.error, isNot(isA<TimeoutException>()));
          expect(result.error, isNot(isA<AiCancelled>()));
          retained(f.lease);
        }
      },
    );
    test(
      'format exceptions from callbacks do not retain sources or stacks',
      () async {
        final f = fresh();
        final result = await rejected(
          read(
            f.request,
            Stream.value(utf8.encode(frame())),
            onThinking: (_) => Error.throwWithStackTrace(
              const FormatException(secret, secret),
              privateStack,
            ),
          ),
        );
        redacted(result);
        retained(f.lease);
      },
    );
    test(
      'processing failures from custom byte lists cannot leak details',
      () async {
        final f = fresh();
        final result = await rejected(
          read(f.request, Stream.value(ThrowingByteList())),
        );
        redacted(result);
        retained(f.lease);
      },
    );
    test(
      'source failure after unload terminal still prevents lease release',
      () async {
        final f = fresh(unload: true);
        final source = StreamController<List<int>>();
        final task = rejected(read(f.request, source.stream));
        source.add(utf8.encode(frame(unload: true)));
        source.addError(StateError(secret), privateStack);
        final result = await task;
        redacted(result);
        retained(f.lease);
        await source.close();
      },
    );
    test(
      'redacted errors free only reader control for an independent request',
      () async {
        final a = fresh(), b = fresh();
        final control = OllamaResponseControl();
        final result = await rejected(
          read(
            a.request,
            Stream.error(StateError(secret), privateStack),
            control: control,
          ),
        );
        redacted(result);
        expect(
          (await read(
            b.request,
            Stream.value(utf8.encode(frame())),
            control: control,
          )).text,
          'جزئي',
        );
        retained(a.lease);
        expect(b.lease.hasPendingOllamaRequest, isFalse);
        expect(b.lease.ollamaMayBeResident, isTrue);
      },
    );
    test(
      'synchronous cancel cleanup cannot replace failure or success',
      () async {
        for (final cancel in [true, false]) {
          final f = fresh();
          final source = StreamController<List<int>>();
          final wrapper = ThrowingCancelStream(source.stream);
          final control = OllamaResponseControl();
          final task = read(f.request, wrapper, control: control);
          if (cancel) {
            final pending = rejected(task);
            control.cancel();
            final result = await pending;
            expect(result.error, isA<AiCancelled>());
            redacted(result);
            retained(f.lease);
            await source.close();
          } else {
            source.add(utf8.encode(frame()));
            await source.close();
            expect((await task).text, 'جزئي');
            expect(f.lease.hasPendingOllamaRequest, isFalse);
            expect(f.lease.ollamaMayBeResident, isTrue);
            expect(f.lease.release, throwsStateError);
          }
          expect(wrapper.cancelCalled, isTrue);
        }
      },
    );
    test(
      'local cancellation and deadline remain recognizable without raw stacks',
      () async {
        final a = fresh();
        final cancelled = OllamaResponseControl()..cancel();
        final cancelResult = await rejected(
          read(a.request, const Stream.empty(), control: cancelled),
        );
        expect(cancelResult.error, isA<AiCancelled>());
        redacted(cancelResult);
        retained(a.lease);
        final b = fresh();
        final source = StreamController<List<int>>();
        final timeoutResult = await rejected(
          read(
            b.request,
            source.stream,
            first: const Duration(milliseconds: 20),
          ),
        );
        expect(timeoutResult.error, isA<TimeoutException>());
        redacted(timeoutResult);
        retained(b.lease);
        await source.close();
      },
    );
  });
  group('approved Ollama response framing', () {
    const model = 'framing-model';
    ({
      AiInferenceCoordinator gate,
      AiInferenceLease lease,
      OllamaInferenceRequest request,
      OllamaTextSubmission body,
    })
    fresh(bool streaming) {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model, target: target);
      final body = request.prepareTextSubmission(
        prompt: 'PRIVATE_APPROVED_PROMPT',
        streaming: streaming,
      );
      expect(body.streaming, (jsonDecode(body.wireJson) as Map)['stream']);
      request.markDispatched(
        currentEnvironmentRaw: null,
        requestUri: generateUri,
        textPermit: body.confirmForDispatch(),
        bodyJson: body.wireJson,
      );
      return (gate: gate, lease: lease, request: request, body: body);
    }

    String frame({
      bool done = true,
      String text = 'جواب',
      String thinking = '',
    }) => jsonEncode({
      'model': model,
      'response': text,
      'thinking': thinking,
      'done': done,
      if (done) 'done_reason': 'stop',
    });
    Future<OllamaGenerationResult> read(
      OllamaInferenceRequest request,
      Stream<List<int>> bytes,
      bool streaming, {
      OllamaResponseControl? control,
      String? mime,
      void Function(String)? onText,
      void Function(String)? onThinking,
    }) => readOllamaGenerationResponse(
      bytes,
      request: request,
      control: control ?? OllamaResponseControl(),
      statusCode: 200,
      responseUri: generateUri,
      contentEncodings: const [],
      compressionState: HttpClientResponseCompressionState.notCompressed,
      contentLength: null,
      streaming: streaming,
      contentType:
          mime ?? (streaming ? 'application/x-ndjson' : 'application/json'),
      onTextDelta: onText,
      onThinkingDelta: onThinking,
    );
    void retained(AiInferenceLease lease) {
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    }

    for (final approvedMode in [true, false]) {
      test(
        'approved stream=$approvedMode rejects opposite reader before listen',
        () async {
          final f = fresh(approvedMode);
          final texts = <String>[], thoughts = <String>[];
          var listens = 0;
          final source = Stream<List<int>>.multi((sink) {
            listens++;
            sink.add(utf8.encode(frame()));
            sink.close();
          });
          await expectLater(
            read(
              f.request,
              source,
              !approvedMode,
              onText: texts.add,
              onThinking: thoughts.add,
            ),
            throwsA(
              isA<FormatException>().having(
                (error) => error.source,
                'no private parser source',
                isNull,
              ),
            ),
          );
          expect(listens, 0);
          expect(texts, isEmpty);
          expect(thoughts, isEmpty);
          retained(f.lease);
          expect(
            () => f.gate.acquire(AiInferenceEngine.llamaCpp),
            throwsStateError,
          );
          // Correcting framing later must not revive a poisoned response token.
          await expectLater(
            read(f.request, source, approvedMode),
            throwsStateError,
          );
          expect(listens, 0);
          retained(f.lease);
        },
      );
    }
    test(
      'approved streaming body accepts NDJSON only after terminal and EOF',
      () async {
        final f = fresh(true);
        final source = StreamController<List<int>>();
        final texts = <String>[], thoughts = <String>[];
        var completed = false;
        final task =
            read(
              f.request,
              source.stream,
              true,
              onText: texts.add,
              onThinking: thoughts.add,
            ).then((result) {
              completed = true;
              return result;
            });
        source.add(utf8.encode('${frame(done: false, thinking: 'تفكير')}\n'));
        source.add(utf8.encode('${frame(text: 'خاتمة')}\n'));
        await Future<void>.delayed(Duration.zero);
        expect(completed, isFalse);
        retained(f.lease);
        await source.close();
        final result = await task;
        expect(result.text, 'جوابخاتمة');
        expect(result.thinking, 'تفكير');
        expect(texts, ['جواب', 'خاتمة']);
        expect(thoughts, ['تفكير']);
        expect(f.lease.hasPendingOllamaRequest, isFalse);
        expect(f.lease.ollamaMayBeResident, isTrue);
      },
    );
    test(
      'approved non-streaming body accepts pretty JSON without fallback',
      () async {
        final f = fresh(false);
        final frozen = f.body.wireJson;
        f.body.deny(); // Revocation after dispatch is not server cancellation.
        final pretty = const JsonEncoder.withIndent(
          '  ',
        ).convert(jsonDecode(frame()));
        final result = await read(
          f.request,
          Stream.value(utf8.encode(pretty)),
          false,
        );
        expect(result.text, 'جواب');
        expect(f.body.wireJson, frozen);
        expect((jsonDecode(frozen) as Map)['stream'], isFalse);
        expect(f.lease.hasPendingOllamaRequest, isFalse);
        expect(f.lease.release, throwsStateError);
      },
    );
    test(
      'matching approved mode never falls back to the other MIME type',
      () async {
        for (final mode in [true, false]) {
          final f = fresh(mode);
          var listens = 0;
          final source = Stream<List<int>>.multi((sink) {
            listens++;
            sink.close();
          });
          await expectLater(
            read(
              f.request,
              source,
              mode,
              mime: mode ? 'application/json' : 'application/x-ndjson',
            ),
            throwsFormatException,
          );
          expect(listens, 0);
          retained(f.lease);
        }
      },
    );
    test(
      'competing opposite-mode reader cannot poison the existing owner',
      () async {
        final f = fresh(true);
        final source = StreamController<List<int>>();
        final task = read(f.request, source.stream, true);
        await expectLater(
          read(f.request, Stream.value(utf8.encode(frame())), false),
          throwsStateError,
        );
        source.add(utf8.encode('${frame()}\n'));
        await source.close();
        expect((await task).text, 'جواب');
        expect(f.lease.hasPendingOllamaRequest, isFalse);
      },
    );
    test(
      'early framing rejection frees only control, never the old lease',
      () async {
        final a = fresh(false), b = fresh(true);
        final control = OllamaResponseControl();
        await expectLater(
          read(
            a.request,
            Stream.value(utf8.encode(frame())),
            true,
            control: control,
          ),
          throwsFormatException,
        );
        final result = await read(
          b.request,
          Stream.value(utf8.encode('${frame()}\n')),
          true,
          control: control,
        );
        expect(result.text, 'جواب');
        retained(a.lease);
        expect(b.lease.hasPendingOllamaRequest, isFalse);
        expect(b.lease.ollamaMayBeResident, isTrue);
      },
    );
    test(
      'sequential requests pin independent approved framing within one lease',
      () async {
        final a = fresh(true);
        await read(a.request, Stream.value(utf8.encode('${frame()}\n')), true);
        final next = a.lease.prepareOllamaRequest(model, target: target);
        final body = next.prepareTextSubmission(
          prompt: 'next',
          streaming: false,
        );
        next.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
          textPermit: body.confirmForDispatch(),
          bodyJson: body.wireJson,
        );
        expect((jsonDecode(a.body.wireJson) as Map)['stream'], isTrue);
        expect((jsonDecode(body.wireJson) as Map)['stream'], isFalse);
        expect(body.streaming, isFalse);
        await read(next, Stream.value(utf8.encode(frame())), false);
        expect(a.lease.hasPendingOllamaRequest, isFalse);
        expect(a.lease.release, throwsStateError);
        // Legacy bodyless unload simulation still uses its explicit framing.
        final unload = a.lease.prepareOllamaRequest(
          model,
          target: target,
          unload: true,
        )..markDispatched(currentEnvironmentRaw: null, requestUri: generateUri);
        await read(
          unload,
          Stream.value(
            utf8.encode(
              jsonEncode({
                'model': model,
                'response': '',
                'done': true,
                'done_reason': 'unload',
              }),
            ),
          ),
          false,
        );
        a.lease.release();
        expect(a.gate.activeEngine, isNull);
      },
    );
  });
  group('frozen Ollama text permission', () {
    ({
      AiInferenceLease lease,
      OllamaInferenceRequest request,
      OllamaTextSubmission body,
    })
    fresh() {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(
        'consent-model',
        target: target,
      );
      return (
        lease: lease,
        request: request,
        body: request.prepareTextSubmission(prompt: 'سؤال المكتبة'),
      );
    }

    void send(
      OllamaInferenceRequest r,
      OllamaTextPermit? permit,
      String? body,
    ) => r.markDispatched(
      currentEnvironmentRaw: null,
      requestUri: generateUri,
      textPermit: permit,
      bodyJson: body,
    );
    void unsent(AiInferenceLease lease) {
      expect(lease.ollamaMayBeResident, isFalse);
      expect(lease.hasPendingOllamaRequest, isTrue);
    }

    test(
      'freezes complete body and nested options without copying mutable references',
      () {
        final lease = AiInferenceCoordinator().acquire(
          AiInferenceEngine.ollama,
        );
        final r = lease.prepareOllamaRequest('consent-model', target: target);
        final stop = ['PRIVATE_STOP'];
        final options = <String, dynamic>{'stop': stop};
        final b = r.prepareTextSubmission(
          prompt: 'سؤال 𐐀',
          system: 'نص النظام',
          template: 'قالب',
          options: options,
          streaming: false,
          think: false,
        );
        stop.add('changed');
        options['seed'] = 9;
        final j = jsonDecode(b.wireJson) as Map;
        expect(j, {
          'model': 'consent-model',
          'prompt': 'سؤال 𐐀',
          'system': 'نص النظام',
          'template': 'قالب',
          'options': {
            'stop': ['PRIVATE_STOP'],
          },
          'stream': false,
          'think': false,
        });
        expect(utf8.decode(b.wireBytes), b.wireJson);
        expect(b.byteLength, utf8.encode(b.wireJson).length);
        expect(() => b.wireBytes[0] = 0, throwsUnsupportedError);
        unsent(lease);
      },
    );
    test('absent settings do not invent server generation defaults', () {
      final f = fresh();
      final j = jsonDecode(f.body.wireJson) as Map;
      expect(j.keys.toSet(), {'model', 'prompt', 'stream'});
      expect(j['stream'], true);
      expect(identical(f.body.target, target), isTrue);
    });
    test(
      'invalid or excessive text and options reject before attaching submission',
      () {
        for (final prompt in [
          '',
          'a' * (512 * 1024 + 1),
          String.fromCharCode(0xd800),
          '\u0000' * 200000,
        ]) {
          final lease = AiInferenceCoordinator().acquire(
            AiInferenceEngine.ollama,
          );
          final r = lease.prepareOllamaRequest('m', target: target);
          expect(
            () => r.prepareTextSubmission(prompt: prompt),
            throwsFormatException,
          );
          expect(
            r.prepareTextSubmission(prompt: 'valid').byteLength,
            greaterThan(0),
          );
        }
        Object deep = 'x';
        for (var i = 0; i < 8; i++) {
          deep = [deep];
        }
        for (final options in <Map<String, dynamic>>[
          {'x': double.nan},
          {'x': Object()},
          {'x': List.filled(129, 'x')},
          {'x': deep},
          {'x': String.fromCharCode(0xdc00)},
          {for (var i = 0; i < 20; i++) '$i': 'x' * 8000},
        ]) {
          final lease = AiInferenceCoordinator().acquire(
            AiInferenceEngine.ollama,
          );
          final r = lease.prepareOllamaRequest('m', target: target);
          expect(
            () => r.prepareTextSubmission(prompt: 'valid', options: options),
            throwsFormatException,
          );
          unsent(lease);
        }
      },
    );
    test('submission cannot be replaced or be added after dispatch', () {
      final f = fresh();
      expect(
        () => f.request.prepareTextSubmission(prompt: 'replacement'),
        throwsStateError,
      );
      send(f.request, f.body.confirmForDispatch(), f.body.wireJson);
      expect(
        () => f.request.prepareTextSubmission(prompt: 'late'),
        throwsStateError,
      );
    });
    test('prepared text requires approval and exact body before residency', () {
      final f = fresh();
      expect(() => send(f.request, null, f.body.wireJson), throwsStateError);
      unsent(f.lease);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });
    test(
      'changed body rejects without consuming the still valid exact-body decision',
      () {
        final f = fresh();
        final permit = f.body.confirmForDispatch();
        expect(
          () => send(f.request, permit, '${f.body.wireJson} '),
          throwsStateError,
        );
        expect(permit.usable, isTrue);
        unsent(f.lease);
        send(f.request, permit, f.body.wireJson);
        expect(permit.usable, isFalse);
        expect(f.lease.ollamaMayBeResident, isTrue);
      },
    );
    test(
      'permission cannot authorize a different request with identical bytes',
      () {
        final a = fresh(), b = fresh();
        final permit = a.body.confirmForDispatch();
        expect(a.body.wireJson, b.body.wireJson);
        expect(
          () => send(b.request, permit, b.body.wireJson),
          throwsStateError,
        );
        unsent(b.lease);
        a.request.abandonBeforeDispatch();
        expect(permit.usable, isFalse);
        expect(
          () => send(b.request, permit, b.body.wireJson),
          throwsStateError,
        );
      },
    );
    test('environment mismatch rejects before consuming text permission', () {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      expect(
        () => f.request.markDispatched(
          currentEnvironmentRaw: 'changed',
          requestUri: generateUri,
          textPermit: permit,
          bodyJson: f.body.wireJson,
        ),
        throwsStateError,
      );
      expect(permit.usable, isTrue);
      unsent(f.lease);
    });
    test('revocation and denial are sticky and cannot be refreshed', () {
      for (final deny in [false, true]) {
        final f = fresh();
        final permit = f.body.confirmForDispatch();
        if (deny) {
          f.body.deny();
        } else {
          permit.revoke();
        }
        expect(permit.usable, isFalse);
        expect(
          () => send(f.request, permit, f.body.wireJson),
          throwsStateError,
        );
        expect(() => f.body.confirmForDispatch(), throwsStateError);
        unsent(f.lease);
      }
    });
    test('monotonic expiry rejects without an automatic renewal', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch(
        validFor: const Duration(milliseconds: 2),
      );
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(permit.usable, isFalse);
      expect(() => send(f.request, permit, f.body.wireJson), throwsStateError);
      expect(() => f.body.confirmForDispatch(), throwsStateError);
      unsent(f.lease);
    });
    test(
      'one-use approval retains residency and cannot authorize the next generation',
      () {
        final f = fresh();
        final permit = f.body.confirmForDispatch();
        send(f.request, permit, f.body.wireJson);
        f.request.observeTerminal({
          'model': 'consent-model',
          'done': true,
          'done_reason': 'stop',
        });
        f.request.finishTransport();
        expect(f.lease.ollamaMayBeResident, isTrue);
        final next = f.lease.prepareOllamaRequest(
          'consent-model',
          target: target,
        );
        final body = next.prepareTextSubmission(prompt: 'سؤال المكتبة');
        expect(() => send(next, permit, body.wireJson), throwsStateError);
        expect(f.lease.release, throwsStateError);
      },
    );
    test(
      'body cannot be supplied through bodyless lifecycle without a prepared review',
      () {
        final lease = AiInferenceCoordinator().acquire(
          AiInferenceEngine.ollama,
        );
        final r = lease.prepareOllamaRequest('m', target: target);
        expect(() => send(r, null, '{}'), throwsStateError);
        unsent(lease);
        r.abandonBeforeDispatch();
        lease.release();
      },
    );
    test('unload request cannot carry a text submission', () {
      final f = fresh();
      send(f.request, f.body.confirmForDispatch(), f.body.wireJson);
      f.request.observeTerminal({
        'model': 'consent-model',
        'done': true,
        'done_reason': 'stop',
      });
      f.request.finishTransport();
      final unload = f.lease.prepareOllamaRequest(
        'consent-model',
        target: target,
        unload: true,
      );
      expect(
        () => unload.prepareTextSubmission(prompt: 'text'),
        throwsStateError,
      );
      expect(f.lease.ollamaMayBeResident, isTrue);
    });
    test(
      'decline or dismiss permanently denies review without dispatch',
      () async {
        for (final answer in <bool?>[false, null]) {
          final f = fresh();
          expect(await f.body.review((_) async => answer), isNull);
          expect(() => f.body.confirmForDispatch(), throwsStateError);
          unsent(f.lease);
        }
      },
    );
    test(
      'single review owner rejects concurrent callbacks and direct approval',
      () async {
        final f = fresh();
        final decision = Completer<bool?>();
        var secondCalls = 0;
        final first = f.body.review((_) => decision.future);
        await expectLater(
          f.body.review((_) async {
            secondCalls++;
            return true;
          }),
          throwsStateError,
        );
        expect(() => f.body.confirmForDispatch(), throwsStateError);
        expect(secondCalls, 0);
        decision.complete(true);
        expect((await first)!.usable, isTrue);
        unsent(f.lease);
      },
    );
    test('late approval cannot revive abandoned or denied requests', () async {
      for (final abandon in [true, false]) {
        final f = fresh();
        final decision = Completer<bool?>();
        final future = f.body.review((_) => decision.future);
        final expectation = expectLater(future, throwsStateError);
        if (abandon) {
          f.request.abandonBeforeDispatch();
        } else {
          f.body.deny();
        }
        decision.complete(true);
        await expectation;
        expect(() => f.body.confirmForDispatch(), throwsStateError);
      }
    });
    test(
      'review errors deny the submission and after-dispatch revoke cannot unload server',
      () async {
        final a = fresh();
        await expectLater(
          a.body.review((_) async => throw StateError('view disposed')),
          throwsStateError,
        );
        expect(() => a.body.confirmForDispatch(), throwsStateError);
        unsent(a.lease);
        final b = fresh();
        final permit = b.body.confirmForDispatch();
        send(b.request, permit, b.body.wireJson);
        b.body.deny();
        expect(b.lease.release, throwsStateError);
        expect(b.lease.ollamaMayBeResident, isTrue);
      },
    );
    test('invalid approval lifetimes are rejected without minting a grant', () {
      final f = fresh();
      for (final duration in [Duration.zero, const Duration(minutes: 3)]) {
        expect(
          () => f.body.confirmForDispatch(validFor: duration),
          throwsStateError,
        );
      }
      expect(f.body.confirmForDispatch().usable, isTrue);
    });
  });

  group('Ollama endpoint and environment request binding', () {
    const model = 'binding-synthetic:tag';
    String environment(String endpoint, {String marker = 'one'}) =>
        AiEnvironment(endpoint: endpoint, extra: {'marker': marker}).encode();
    Map<String, Object?> terminal({bool unload = false}) => {
      'model': model,
      'response': '',
      'done': true,
      'done_reason': unload ? 'unload' : 'stop',
    };
    void complete(
      AiInferenceLease lease,
      OllamaRequestTarget target,
      String? raw,
    ) {
      final request = lease.prepareOllamaRequest(model, target: target)
        ..markDispatched(
          currentEnvironmentRaw: raw,
          requestUri: target.generateUri,
        );
      request.observeTerminal(terminal());
      request.finishTransport();
    }

    test('absent environment captures existing loopback default', () {
      expect(target.endpoint.toString(), 'http://127.0.0.1:11434');
      expect(generateUri.toString(), 'http://127.0.0.1:11434/api/generate');
    });

    test('explicit HTTPS and IPv6 routes retain scheme host and port', () {
      for (final endpoint in [
        'https://example.invalid:1234/',
        'http://[::1]:11435',
      ]) {
        final captured = OllamaRequestTarget.capture(environment(endpoint));
        expect(captured.generateUri.scheme, Uri.parse(endpoint).scheme);
        expect(captured.generateUri.host, Uri.parse(endpoint).host);
        expect(captured.generateUri.port, Uri.parse(endpoint).port);
        expect(captured.generateUri.path, '/api/generate');
        expect(captured.generateUri.hasQuery, isFalse);
      }
    });

    test('unsafe endpoints cannot produce a routing snapshot', () {
      for (final endpoint in [
        'file:///private',
        'http://user:secret@example.invalid',
        'http://example.invalid/api',
        'http://example.invalid?token=secret',
        'http://example.invalid#secret',
        'http://example.invalid:0',
      ]) {
        expect(
          () => OllamaRequestTarget.capture(environment(endpoint)),
          throwsFormatException,
        );
      }
    });

    test('malformed and oversized environment errors never echo sources', () {
      for (final raw in [
        '{"private":"sensitive-value",',
        'sensitive-value' * 6000,
      ]) {
        try {
          OllamaRequestTarget.capture(raw);
          fail('invalid settings accepted');
        } on FormatException catch (error) {
          expect(error.source, isNull);
          expect(error.toString(), isNot(contains('sensitive-value')));
        }
      }
    });

    test('changed raw settings reject dispatch without claiming residency', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model, target: target);
      expect(
        () => request.markDispatched(
          currentEnvironmentRaw: environment('http://127.0.0.1:11434'),
          requestUri: generateUri,
        ),
        throwsStateError,
      );
      expect(lease.ollamaMayBeResident, isFalse);
      request.abandonBeforeDispatch();
      lease.release();
      expect(gate.activeEngine, isNull);
    });

    test(
      'wrong request route is rejected before dispatch and may be abandoned',
      () {
        for (final uri in [
          'http://localhost:11434/api/generate',
          'https://127.0.0.1:11434/api/generate',
          'http://127.0.0.1:11435/api/generate',
          'http://127.0.0.1:11434/api/chat',
          'http://127.0.0.1:11434/api/generate?x=1',
          'http://127.0.0.1:11434/api/generate#fragment',
          'http://user@127.0.0.1:11434/api/generate',
          '/api/generate',
        ]) {
          final lease = AiInferenceCoordinator().acquire(
            AiInferenceEngine.ollama,
          );
          final request = lease.prepareOllamaRequest(model, target: target);
          expect(
            () => request.markDispatched(
              currentEnvironmentRaw: null,
              requestUri: Uri.parse(uri),
            ),
            throwsStateError,
          );
          expect(lease.ollamaMayBeResident, isFalse);
          request.abandonBeforeDispatch();
          lease.release();
        }
      },
    );

    test('same raw snapshot may be recaptured for subsequent requests', () {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      complete(lease, target, null);
      final next = lease.prepareOllamaRequest(
        model,
        target: OllamaRequestTarget.capture(null),
      );
      expect(identical(next.target, target), isFalse);
      next.abandonBeforeDispatch();
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    });

    test('abandonment does not repurpose a lease for another endpoint', () {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      lease.prepareOllamaRequest(model, target: target).abandonBeforeDispatch();
      final other = OllamaRequestTarget.capture(
        environment('http://localhost:11434'),
      );
      expect(
        () => lease.prepareOllamaRequest(model, target: other),
        throwsStateError,
      );
      expect(lease.hasPendingOllamaRequest, isFalse);
      lease.release();
    });

    test('resident generation cannot be unloaded at a different endpoint', () {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      complete(lease, target, null);
      final other = OllamaRequestTarget.capture(
        environment('http://127.0.0.1:11435'),
      );
      for (final unload in [false, true]) {
        expect(
          () =>
              lease.prepareOllamaRequest(model, target: other, unload: unload),
          throwsStateError,
        );
      }
      expect(lease.hasPendingOllamaRequest, isFalse);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    });

    test(
      'same URL with a different environment revision is not interchangeable',
      () {
        final raw = environment('http://127.0.0.1:11434');
        final original = OllamaRequestTarget.capture(raw);
        final changed = OllamaRequestTarget.capture(
          environment('http://127.0.0.1:11434', marker: 'two'),
        );
        final lease = AiInferenceCoordinator().acquire(
          AiInferenceEngine.ollama,
        );
        complete(lease, original, raw);
        expect(original.endpoint, changed.endpoint);
        expect(
          () =>
              lease.prepareOllamaRequest(model, target: changed, unload: true),
          throwsStateError,
        );
        expect(lease.release, throwsStateError);
      },
    );

    test(
      'bound snapshot cannot be substituted by another raw value at dispatch',
      () {
        final raw = environment('http://127.0.0.1:11434');
        final captured = OllamaRequestTarget.capture(raw);
        final lease = AiInferenceCoordinator().acquire(
          AiInferenceEngine.ollama,
        );
        final request = lease.prepareOllamaRequest(model, target: captured);
        expect(
          () => request.markDispatched(
            currentEnvironmentRaw: '$raw ',
            requestUri: captured.generateUri,
          ),
          throwsStateError,
        );
        expect(lease.ollamaMayBeResident, isFalse);
        request.abandonBeforeDispatch();
        lease.release();
      },
    );

    test(
      'wrong response URI poisons generation and unload without reading bytes',
      () async {
        for (final unload in [false, true]) {
          final lease = AiInferenceCoordinator().acquire(
            AiInferenceEngine.ollama,
          );
          if (unload) complete(lease, target, null);
          final request =
              lease.prepareOllamaRequest(model, target: target, unload: unload)
                ..markDispatched(
                  currentEnvironmentRaw: null,
                  requestUri: generateUri,
                );
          var listened = false, deltas = 0;
          final source = StreamController<List<int>>(
            onListen: () => listened = true,
          );
          await expectLater(
            readOllamaGenerationResponse(
              source.stream,
              request: request,
              control: OllamaResponseControl(),
              statusCode: 200,
              responseUri: Uri.parse('http://localhost:11434/api/generate'),
              contentEncodings: const [],
              compressionState:
                  HttpClientResponseCompressionState.notCompressed,
              contentLength: null,
              contentType: 'application/json',
              streaming: false,
              onTextDelta: (_) => deltas++,
            ),
            throwsFormatException,
          );
          expect(listened, isFalse);
          expect(deltas, 0);
          expect(lease.hasPendingOllamaRequest, isTrue);
          expect(lease.ollamaMayBeResident, isTrue);
          expect(lease.release, throwsStateError);
          expect(
            () => request.observeTerminal(terminal(unload: unload)),
            throwsStateError,
          );
          unawaited(source.close());
        }
      },
    );

    test(
      'nondefault bound generation and synthetic unload read to clean EOF',
      () async {
        final raw = environment('https://example.invalid:1234');
        final captured = OllamaRequestTarget.capture(raw);
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        for (final unload in [false, true]) {
          final request =
              lease.prepareOllamaRequest(
                model,
                target: captured,
                unload: unload,
              )..markDispatched(
                currentEnvironmentRaw: raw,
                requestUri: captured.generateUri,
              );
          final result = await readOllamaGenerationResponse(
            Stream.value(utf8.encode(jsonEncode(terminal(unload: unload)))),
            request: request,
            control: OllamaResponseControl(),
            statusCode: 200,
            responseUri: captured.generateUri,
            contentEncodings: const [],
            compressionState: HttpClientResponseCompressionState.notCompressed,
            contentLength: null,
            contentType: 'application/json',
            streaming: false,
          );
          expect(result.doneReason, unload ? 'unload' : 'stop');
          expect(identical(result.target, captured), isTrue);
          expect(lease.hasPendingOllamaRequest, isFalse);
          expect(lease.ollamaMayBeResident, !unload);
        }
        lease.release();
        expect(gate.activeEngine, isNull);
      },
    );
  });

  group('bounded Ollama generation response reader', () {
    const model = 'synthetic-reader:tag';
    Map<String, Object?> frame({
      bool done = false,
      String text = '',
      String? thinking,
    }) => {
      'model': model,
      'response': text,
      'done': done,
      if (thinking != null) 'thinking': thinking,
      if (done) 'done_reason': 'stop',
    };
    String line(Map<String, Object?> value) => '${jsonEncode(value)}\n';
    ({
      AiInferenceCoordinator gate,
      AiInferenceLease lease,
      OllamaInferenceRequest request,
    })
    fresh({bool unload = false}) {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      if (unload) {
        final before = lease.prepareOllamaRequest(
          model,
          target: target,
        )..markDispatched(currentEnvironmentRaw: null, requestUri: generateUri);
        before.observeTerminal(frame(done: true));
        before.finishTransport();
      }
      final request = lease.prepareOllamaRequest(
        model,
        target: target,
        unload: unload,
      )..markDispatched(currentEnvironmentRaw: null, requestUri: generateUri);
      return (gate: gate, lease: lease, request: request);
    }

    Future<OllamaGenerationResult> read(
      OllamaInferenceRequest request,
      Stream<List<int>> source, {
      OllamaResponseControl? control,
      bool streaming = true,
      int status = 200,
      String? type,
      int maxBytes = 8 * 1024 * 1024,
      int maxLineBytes = 1024 * 1024,
      int maxOutputChars = 2 * 1024 * 1024,
      int maxFrames = 65536,
      Duration first = const Duration(seconds: 2),
      Duration idle = const Duration(seconds: 2),
      Duration total = const Duration(seconds: 5),
      void Function(String)? onText,
      void Function(String)? onThinking,
    }) => readOllamaGenerationResponse(
      source,
      request: request,
      control: control ?? OllamaResponseControl(),
      statusCode: status,
      responseUri: generateUri,
      contentEncodings: const [],
      compressionState: HttpClientResponseCompressionState.notCompressed,
      contentLength: null,
      contentType:
          type ?? (streaming ? 'application/x-ndjson' : 'application/json'),
      streaming: streaming,
      maxBytes: maxBytes,
      maxLineBytes: maxLineBytes,
      maxOutputChars: maxOutputChars,
      maxFrames: maxFrames,
      firstContentTimeout: first,
      idleTimeout: idle,
      totalTimeout: total,
      onTextDelta: onText,
      onThinkingDelta: onThinking,
    );
    Stream<List<int>> body(String value) => Stream.value(utf8.encode(value));
    void retained(AiInferenceLease lease) {
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
    }

    test(
      'one-byte UTF8 Arabic non-BMP CRLF and native thinking remain separate',
      () async {
        final f = fresh();
        final texts = <String>[], thoughts = <String>[];
        final raw =
            '\r\n${line(frame(thinking: 'تفكير 𐐀')).replaceAll('\n', '\r\n')}${line(frame(text: 'نص عربي')).replaceAll('\n', '\r\n')}${jsonEncode({...frame(done: true, text: ' خاتمة'), 'eval_count': 0, 'total_duration': 50})}';
        final result = await read(
          f.request,
          Stream.fromIterable(utf8.encode(raw).map((b) => [b])),
          onText: texts.add,
          onThinking: thoughts.add,
        );
        expect(result.text, 'نص عربي خاتمة');
        expect(result.thinking, 'تفكير 𐐀');
        expect(texts, ['نص عربي', ' خاتمة']);
        expect(thoughts, ['تفكير 𐐀']);
        expect(result.declaredTimings, {'eval_count': 0, 'total_duration': 50});
        expect(
          () => result.declaredTimings['eval_count'] = 2,
          throwsUnsupportedError,
        );
        expect(f.lease.hasPendingOllamaRequest, isFalse);
        expect(f.lease.ollamaMayBeResident, isTrue);
        expect(f.lease.release, throwsStateError);
      },
    );

    test(
      'terminal is provisional until clean EOF; unknown fields are not output',
      () async {
        final f = fresh();
        final source = StreamController<List<int>>();
        var returned = false;
        final task = read(f.request, source.stream).then((r) {
          returned = true;
          return r;
        });
        source.add(
          utf8.encode(
            line({
              ...frame(done: true),
              'future': {'instruction': 'do not execute'},
            }),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(returned, isFalse);
        retained(f.lease);
        await source.close();
        final result = await task;
        expect(result.text, isEmpty);
        expect(result.thinking, isEmpty);
        expect(result.declaredTimings, isEmpty);
        expect(f.lease.hasPendingOllamaRequest, isFalse);
      },
    );

    test(
      'JSON mode accepts pretty JSON with header charset and literal think tags',
      () async {
        final f = fresh();
        final result = await read(
          f.request,
          body(
            const JsonEncoder.withIndent(' ').convert(
              frame(done: true, text: '<think>not native thinking</think>'),
            ),
          ),
          streaming: false,
          type: 'application/json; charset=UTF-8',
        );
        expect(result.text, '<think>not native thinking</think>');
        expect(result.thinking, isEmpty);
      },
    );

    test(
      'wrong HTTP status MIME charset and mode reject without listening',
      () async {
        for (final headers in [
          (302, 'application/x-ndjson'),
          (500, 'application/x-ndjson'),
          (204, 'application/x-ndjson'),
          (200, 'text/html'),
          (200, 'application/json'),
          (200, 'application/x-ndjson; charset=latin1'),
          (200, ''),
        ]) {
          final f = fresh();
          var listened = false;
          final source = StreamController<List<int>>(
            onListen: () {
              listened = true;
            },
          );
          await expectLater(
            read(
              f.request,
              source.stream,
              status: headers.$1,
              type: headers.$2,
            ),
            throwsFormatException,
          );
          expect(listened, isFalse);
          retained(f.lease);
          unawaited(source.close());
        }
      },
    );

    test(
      'malformed JSON roots event fields and server error are rejected atomically',
      () async {
        for (final value in <Object?>[
          null,
          [],
          {},
          {...frame(), 'model': 'other'},
          {...frame(), 'done': 'true'},
          {...frame(), 'response': null},
          {...frame(), 'thinking': false},
          {...frame(), 'error': 'PRIVATE SERVER DETAIL'},
          {...frame(), 'error': null},
          {...frame(), 'done_reason': 'stop'},
        ]) {
          final f = fresh();
          final chunks = <String>[];
          await expectLater(
            read(f.request, body('${jsonEncode(value)}\n'), onText: chunks.add),
            throwsFormatException,
          );
          expect(chunks, isEmpty);
          retained(f.lease);
        }
      },
    );

    test(
      'parser format errors never expose raw response or unknown values',
      () async {
        const secret = 'PRIVATE_MODEL_RESPONSE_VALUE';
        for (final raw in ['{"future":"$secret",', '{"error":"$secret"}\n']) {
          final f = fresh();
          Object? caught;
          try {
            await read(f.request, body(raw));
          } catch (e) {
            caught = e;
          }
          expect(caught, isA<FormatException>());
          expect((caught as FormatException).source, isNull);
          expect(caught.toString(), isNot(contains(secret)));
          retained(f.lease);
        }
      },
    );

    test(
      'non-JSON Unicode whitespace after terminal is not silently ignored',
      () async {
        final f = fresh();
        await expectLater(
          read(f.request, body('${line(frame(done: true))}\u00a0')),
          throwsFormatException,
        );
        retained(f.lease);
      },
    );

    test(
      'UTF8 BOM cannot be stripped from first or post-terminal frame',
      () async {
        for (final raw in [
          '\uFEFF${line(frame(done: true))}',
          '${line(frame(done: true))}\uFEFF\n',
          '${line(frame())}\uFEFF${line(frame(done: true))}',
        ]) {
          final f = fresh();
          await expectLater(read(f.request, body(raw)), throwsFormatException);
          retained(f.lease);
        }
      },
    );

    test(
      'duplicate keys including escapes and nested unknown keys fail closed',
      () async {
        for (final raw in [
          '{"model":"$model","response":"","done":false,"done":true,"done_reason":"stop"}\n',
          '{"model":"$model","response":"","done":true,"done_reason":"stop","do\\u006ee":true}\n',
          '{"model":"$model","response":"","done":true,"done_reason":"stop","future":{"x":1,"x":2}}\n',
        ]) {
          final f = fresh();
          await expectLater(read(f.request, body(raw)), throwsFormatException);
          retained(f.lease);
        }
      },
    );

    test(
      'brackets escapes and colons inside text are not JSON structure',
      () async {
        final f = fresh();
        const text = '"brackets[]{}\\ and colon: \\"done"';
        final result = await read(
          f.request,
          body(line(frame(done: true, text: text))),
        );
        expect(result.text, text);
      },
    );

    test(
      'oversized nesting or maps are rejected even in unknown fields',
      () async {
        for (final extra in <Object>[
          List.generate(17, (_) => 0).fold<Object>(0, (v, _) => [v]),
          {for (var i = 0; i < 129; i++) 'k$i': i},
        ]) {
          final f = fresh();
          await expectLater(
            read(
              f.request,
              body(line({...frame(done: true), 'future': extra})),
            ),
            throwsFormatException,
          );
          retained(f.lease);
        }
      },
    );

    test(
      'malformed and truncated UTF8 never become replacement characters',
      () async {
        for (final bytes in [
          [0xff],
          [0xe2, 0x82],
          [0xc0, 0xaf],
          [0xf0, 0x9f, 0x98],
        ]) {
          final f = fresh();
          await expectLater(
            read(f.request, Stream.value(bytes)),
            throwsFormatException,
          );
          retained(f.lease);
        }
      },
    );

    test(
      'no final marker empty response whitespace or truncated JSON cannot complete',
      () async {
        for (final raw in [
          '',
          ' \r\n\t',
          line(frame(text: 'partial')),
          '{"done":tr',
          'data: [DONE]\n',
        ]) {
          final f = fresh();
          await expectLater(read(f.request, body(raw)), throwsFormatException);
          retained(f.lease);
        }
      },
    );

    test(
      'trailing frame garbage or UTF8 error after done poisons unload too',
      () async {
        for (final tail in <List<int>>[
          utf8.encode(line(frame(done: true))),
          utf8.encode('garbage\n'),
          [0xff],
        ]) {
          final f = fresh(unload: true);
          final finalLine = line({
            ...frame(done: true),
            'done_reason': 'unload',
          });
          await expectLater(
            read(
              f.request,
              Stream.fromIterable([utf8.encode(finalLine), tail]),
            ),
            throwsFormatException,
          );
          retained(f.lease);
        }
      },
    );

    test(
      'JSON mode rejects concatenated objects and streaming intermediate result',
      () async {
        for (final raw in [
          '${jsonEncode(frame(done: true))}${jsonEncode(frame(done: true))}',
          jsonEncode(frame()),
        ]) {
          final f = fresh();
          await expectLater(
            read(f.request, body(raw), streaming: false),
            throwsFormatException,
          );
          retained(f.lease);
        }
      },
    );

    test(
      'byte line frame and combined text limits are enforced without truncation',
      () async {
        for (var variant = 0; variant < 4; variant++) {
          final f = fresh();
          final raw =
              '${line(frame(text: 'abc', thinking: 'def'))}${line(frame(done: true))}';
          await expectLater(
            read(
              f.request,
              body(raw),
              maxBytes: variant == 0 ? 5 : 8192,
              maxLineBytes: variant == 1 ? 10 : 1024,
              maxFrames: variant == 2 ? 1 : 100,
              maxOutputChars: variant == 3 ? 5 : 100,
            ),
            throwsFormatException,
          );
          retained(f.lease);
        }
      },
    );

    test(
      'unpaired escaped UTF16 in response or thinking is rejected',
      () async {
        for (final entry in [
          {'response': '\uD800'},
          {'thinking': '\uDC00'},
          {'response': '\uD800x'},
          {'thinking': '\uDC00\uD800'},
        ]) {
          final f = fresh();
          await expectLater(
            read(f.request, body(line({...frame(done: true), ...entry}))),
            throwsFormatException,
          );
          retained(f.lease);
        }
      },
    );

    test(
      'external cancellation terminates a stalled subscription promptly',
      () async {
        final f = fresh();
        final control = OllamaResponseControl();
        var detached = false;
        final source = StreamController<List<int>>(
          onCancel: () {
            detached = true;
          },
        );
        final task = read(f.request, source.stream, control: control);
        final expectation = expectLater(task, throwsA(isA<AiCancelled>()));
        control.cancel();
        await expectation;
        await Future<void>.delayed(Duration.zero);
        expect(detached, isTrue);
        retained(f.lease);
        await source.close();
      },
    );

    test(
      'a hanging cancel Future does not hold completion or the control owner',
      () async {
        final f = fresh();
        final control = OllamaResponseControl();
        final cancelDone = Completer<void>();
        final source = StreamController<List<int>>(
          onCancel: () => cancelDone.future,
        );
        final task = read(f.request, source.stream, control: control);
        final expectation = expectLater(task, throwsA(isA<AiCancelled>()));
        control.cancel();
        await expectation;
        retained(f.lease);
        final other = fresh();
        var listened = false;
        final never = StreamController<List<int>>(
          onListen: () {
            listened = true;
          },
        );
        await expectLater(
          read(other.request, never.stream, control: control),
          throwsA(isA<AiCancelled>()),
        );
        expect(listened, isFalse);
        retained(other.lease);
        cancelDone.complete();
        await source.close();
        unawaited(never.close());
      },
    );

    test(
      'async subscription cancellation failure cannot mask cancellation result',
      () async {
        final f = fresh();
        final control = OllamaResponseControl();
        final source = StreamController<List<int>>(
          onCancel: () => Future<void>.error(StateError('cancel cleanup')),
        );
        final task = read(f.request, source.stream, control: control);
        final expectation = expectLater(task, throwsA(isA<AiCancelled>()));
        control.cancel();
        await expectation;
        await Future<void>.delayed(Duration.zero);
        retained(f.lease);
        await source.close();
      },
    );

    test(
      'reader callback cannot prematurely finish its owned transport',
      () async {
        final f = fresh();
        await expectLater(
          read(
            f.request,
            body(line(frame(done: true, text: 'partial'))),
            onText: (_) => f.request.finishTransport(),
          ),
          throwsA(
            isA<OllamaResponseFailure>().having(
              (e) => e.kind,
              'callback failure',
              OllamaResponseFailureKind.callback,
            ),
          ),
        );
        retained(f.lease);
      },
    );

    test(
      'line bound applies before newline and before JSON decoding',
      () async {
        final f = fresh();
        await expectLater(
          read(f.request, body(' ' * 100), maxLineBytes: 16),
          throwsFormatException,
        );
        retained(f.lease);
      },
    );

    test(
      'bad declared metrics reject while absent and zero are distinct',
      () async {
        for (final metric in <Object?>[
          null,
          -1,
          1.2,
          '0',
          false,
          9223372036854775808.0,
        ]) {
          final f = fresh();
          await expectLater(
            read(
              f.request,
              body(line({...frame(done: true), 'eval_count': metric})),
            ),
            throwsFormatException,
          );
          retained(f.lease);
        }
      },
    );

    test(
      'unload is one empty terminal frame and cannot carry thinking or deltas',
      () async {
        for (final raw in [
          line(frame(text: 'x')),
          line({...frame(done: true, text: 'x'), 'done_reason': 'unload'}),
          line({...frame(done: true, thinking: 'x'), 'done_reason': 'unload'}),
          line(frame(done: true)),
        ]) {
          final f = fresh(unload: true);
          await expectLater(read(f.request, body(raw)), throwsFormatException);
          retained(f.lease);
        }
        final f = fresh(unload: true);
        final result = await read(
          f.request,
          body(line({...frame(done: true), 'done_reason': 'unload'})),
        );
        expect(result.doneReason, 'unload');
        expect(f.lease.ollamaMayBeResident, isFalse);
        f.lease.release();
        expect(f.gate.activeEngine, isNull);
      },
    );

    test(
      'cancel before reading does not listen or pretend the dispatched request was unsent',
      () async {
        final f = fresh();
        final control = OllamaResponseControl()..cancel();
        var listened = false;
        final source = StreamController<List<int>>(
          onListen: () {
            listened = true;
          },
        );
        await expectLater(
          read(f.request, source.stream, control: control),
          throwsA(isA<AiCancelled>()),
        );
        expect(listened, isFalse);
        retained(f.lease);
        unawaited(source.close());
      },
    );

    test(
      'cancellation from a delta prevents thinking callbacks and later completion',
      () async {
        final f = fresh();
        final control = OllamaResponseControl();
        final thoughts = <String>[];
        await expectLater(
          read(
            f.request,
            body(
              '${line(frame(text: 'partial', thinking: 'private'))}${line(frame(done: true))}',
            ),
            control: control,
            onText: (_) => control.cancel(),
            onThinking: thoughts.add,
          ),
          throwsA(isA<AiCancelled>()),
        );
        expect(thoughts, isEmpty);
        retained(f.lease);
      },
    );

    test(
      'throwing consumer callback poisons request rather than accepting done',
      () async {
        final f = fresh();
        await expectLater(
          read(
            f.request,
            body(line(frame(done: true, text: 'partial'))),
            onText: (_) => throw StateError('consumer'),
          ),
          throwsA(
            isA<OllamaResponseFailure>().having(
              (e) => e.kind,
              'callback failure',
              OllamaResponseFailureKind.callback,
            ),
          ),
        );
        retained(f.lease);
      },
    );

    test(
      'stream errors after done and callback cancellation keep unload admission',
      () async {
        final f = fresh(unload: true);
        final source = StreamController<List<int>>();
        final task = read(f.request, source.stream);
        final expectation = expectLater(
          task,
          throwsA(
            isA<OllamaResponseFailure>().having(
              (e) => e.kind,
              'source failure',
              OllamaResponseFailureKind.source,
            ),
          ),
        );
        source.add(
          utf8.encode(line({...frame(done: true), 'done_reason': 'unload'})),
        );
        source.addError(StateError('stream failure'));
        await expectation;
        retained(f.lease);
        await source.close();
      },
    );

    test(
      'a request and cancellation control have one reader owner each',
      () async {
        final f = fresh(), other = fresh();
        final control = OllamaResponseControl();
        final source = StreamController<List<int>>();
        final task = read(f.request, source.stream, control: control);
        expect(f.request.finishTransport, throwsStateError);
        expect(
          () => f.request.observeTerminal(frame(done: true)),
          throwsStateError,
        );
        await expectLater(
          read(f.request, body(line(frame(done: true)))),
          throwsStateError,
        );
        await expectLater(
          read(other.request, body(line(frame(done: true))), control: control),
          throwsStateError,
        );
        expect(other.request.finishTransport, returnsNormally);
        source.add(utf8.encode(line(frame(done: true))));
        await source.close();
        await task;
        expect(f.lease.hasPendingOllamaRequest, isFalse);
        final next = f.lease.prepareOllamaRequest(
          model,
          target: target,
        )..markDispatched(currentEnvironmentRaw: null, requestUri: generateUri);
        await read(next, body(line(frame(done: true))), control: control);
        expect(f.lease.hasPendingOllamaRequest, isFalse);
      },
    );

    test(
      'invalid limits and un-dispatched tokens reject without claiming ownership',
      () async {
        final f = fresh();
        await expectLater(
          read(f.request, body(''), maxBytes: 0),
          throwsArgumentError,
        );
        expect(f.request.finishTransport, returnsNormally);
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final unsent = lease.prepareOllamaRequest(model, target: target);
        await expectLater(read(unsent, body('')), throwsStateError);
        unsent.abandonBeforeDispatch();
        lease.release();
        expect(gate.activeEngine, isNull);
      },
    );

    test(
      'blank heartbeats and empty frames cannot hide first-content timeout',
      () async {
        final f = fresh();
        final source = StreamController<List<int>>();
        final task = read(
          f.request,
          source.stream,
          first: const Duration(milliseconds: 30),
        );
        final expectation = expectLater(
          task,
          throwsA(
            isA<TimeoutException>().having(
              (e) => e.duration,
              'first duration',
              const Duration(milliseconds: 30),
            ),
          ),
        );
        final timer = Timer.periodic(const Duration(milliseconds: 2), (_) {
          source.add(utf8.encode('\n${line(frame())}'));
        });
        try {
          await expectation;
          retained(f.lease);
        } finally {
          timer.cancel();
          await source.close();
        }
      },
    );

    test(
      'native thinking is real progress but total deadline is not reset',
      () async {
        final f = fresh();
        final source = StreamController<List<int>>();
        var deltas = 0;
        final task = read(
          f.request,
          source.stream,
          total: const Duration(milliseconds: 40),
          onThinking: (_) => deltas++,
        );
        final expectation = expectLater(
          task,
          throwsA(
            isA<TimeoutException>().having(
              (e) => e.duration,
              'total duration',
              const Duration(milliseconds: 40),
            ),
          ),
        );
        final timer = Timer.periodic(const Duration(milliseconds: 2), (_) {
          source.add(utf8.encode(line(frame(thinking: 't'))));
        });
        try {
          await expectation;
          expect(deltas, greaterThan(0));
          retained(f.lease);
        } finally {
          timer.cancel();
          await source.close();
        }
      },
    );

    test(
      'idle deadline applies after actual text and while done waits for EOF',
      () async {
        for (final done in [false, true]) {
          final f = fresh();
          final source = StreamController<List<int>>();
          final task = read(
            f.request,
            source.stream,
            idle: const Duration(milliseconds: 20),
          );
          final expectation = expectLater(
            task,
            throwsA(
              isA<TimeoutException>().having(
                (e) => e.duration,
                'idle duration',
                const Duration(milliseconds: 20),
              ),
            ),
          );
          source.add(
            utf8.encode(line(frame(done: done, text: done ? '' : 'x'))),
          );
          await expectation;
          retained(f.lease);
          await source.close();
        }
      },
    );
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
      final request = lease.prepareOllamaRequest(model, target: target);
      request.markDispatched(
        currentEnvironmentRaw: null,
        requestUri: generateUri,
      );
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
      final request = lease.prepareOllamaRequest(model, target: target);
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(lease.ollamaMayBeResident, isFalse);
      expect(lease.release, throwsStateError);
      expect(
        () => lease.prepareOllamaRequest(model, target: target),
        throwsStateError,
      );
      expect(
        () => lease.prepareOllamaRequest(model, target: target, unload: true),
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
        expect(
          () => local.prepareOllamaRequest(model, target: target),
          throwsStateError,
        );
        local.release();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        for (final name in ['', ' x', 'x ', 'x\n', 'x\u0000y', 'x' * 513]) {
          expect(
            () => lease.prepareOllamaRequest(name, target: target),
            throwsArgumentError,
          );
          expect(lease.hasPendingOllamaRequest, isFalse);
        }
        expect(
          () => lease.prepareOllamaRequest(model, target: target, unload: true),
          throwsStateError,
        );
        lease.release();
        expect(
          () => lease.prepareOllamaRequest(model, target: target),
          throwsStateError,
        );
      },
    );

    test('dispatch conservatively retains admission before any await', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model, target: target);
      request.markDispatched(
        currentEnvironmentRaw: null,
        requestUri: generateUri,
      );
      expect(lease.ollamaMayBeResident, isTrue);
      expect(
        () => request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        ),
        throwsStateError,
      );
      expect(request.abandonBeforeDispatch, throwsStateError);
      expect(lease.release, throwsStateError);
      expect(() => gate.acquire(AiInferenceEngine.llamaCpp), throwsStateError);
    });

    test(
      'EOF socket close cancel or timeout alone never settles the request',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model, target: target);
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
        request.finishTransport();
        request.finishTransport();
        expect(lease.hasPendingOllamaRequest, isTrue);
        expect(lease.ollamaMayBeResident, isTrue);
        expect(lease.release, throwsStateError);
        expect(
          () => lease.prepareOllamaRequest(model, target: target, unload: true),
          throwsStateError,
        );
      },
    );

    test(
      'late done cannot replay a cancelled generation into a drained state',
      () {
        final gate = AiInferenceCoordinator();
        final lease = gate.acquire(AiInferenceEngine.ollama);
        final request = lease.prepareOllamaRequest(model, target: target);
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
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
        final request = lease.prepareOllamaRequest(
          model,
          target: target,
          unload: true,
        );
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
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
      final request = lease.prepareOllamaRequest(model, target: target);
      request.markDispatched(
        currentEnvironmentRaw: null,
        requestUri: generateUri,
      );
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
          () => lease.prepareOllamaRequest('other-alias', target: target),
          throwsArgumentError,
        );
        expect(
          () => lease.prepareOllamaRequest(
            'other-alias',
            target: target,
            unload: true,
          ),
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
        final request = lease.prepareOllamaRequest(model, target: target);
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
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
        final request = lease.prepareOllamaRequest(model, target: target);
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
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
        final request = lease.prepareOllamaRequest(model, target: target);
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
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
          final request = lease.prepareOllamaRequest(
            model,
            target: target,
            unload: true,
          );
          request.markDispatched(
            currentEnvironmentRaw: null,
            requestUri: generateUri,
          );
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
        final request = lease.prepareOllamaRequest(
          model,
          target: target,
          unload: true,
        );
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
        request.finishTransport();
        expect(lease.release, throwsStateError);
        expect(
          () => gate.acquire(AiInferenceEngine.llamaCpp),
          throwsStateError,
        );
        expect(
          () => lease.prepareOllamaRequest(model, target: target),
          throwsStateError,
        );
      },
    );

    test('unload done still retains admission until its transport drains', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      completedGeneration(lease);
      final request = lease.prepareOllamaRequest(
        model,
        target: target,
        unload: true,
      );
      request.markDispatched(
        currentEnvironmentRaw: null,
        requestUri: generateUri,
      );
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
      expect(
        () => request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        ),
        throwsStateError,
      );
      expect(gate.activeEngine, AiInferenceEngine.llamaCpp);
      local.release();
    });

    test('abandoning unsent unload preserves already resident model state', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      completedGeneration(lease);
      final request = lease.prepareOllamaRequest(
        model,
        target: target,
        unload: true,
      );
      request.abandonBeforeDispatch();
      expect(lease.hasPendingOllamaRequest, isFalse);
      expect(lease.ollamaMayBeResident, isTrue);
      expect(lease.release, throwsStateError);
      final retry = lease.prepareOllamaRequest(
        model,
        target: target,
        unload: true,
      );
      retry.markDispatched(
        currentEnvironmentRaw: null,
        requestUri: generateUri,
      );
      retry.observeTerminal(terminal(unload: true));
      retry.finishTransport();
      lease.release();
      expect(gate.activeEngine, isNull);
    });

    test('responses before dispatch cannot erase the unsent request token', () {
      final gate = AiInferenceCoordinator();
      final lease = gate.acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest(model, target: target);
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
        final request = lease.prepareOllamaRequest(model, target: target);
        request.markDispatched(
          currentEnvironmentRaw: null,
          requestUri: generateUri,
        );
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

  group('Ollama frozen text sender', () {
    const model = 'sender-fixture';
    const prompt = 'سؤال اصطناعي 𐐀';
    late HttpServer server;
    late int port;
    late int connections;
    late List<({String method, String path, List<int> body, String? type})>
    received;
    late Future<void> Function(HttpRequest) answer;
    late HttpClient lastClient;
    late int resamples;
    late Directory journalRoot;
    late FileOllamaDispatchJournal journal;

    String profileId([String fill = 'a']) =>
        'basair-ollama-declared-profile-v1:${fill * 64}';

    String registration([String fill = 'd']) => 'sha256:${fill * 64}';

    OllamaDeclaredProfileIdentity identity({
      int? at,
      String? id,
      String? name,
      String? digest,
      bool withDigest = true,
    }) => OllamaDeclaredProfileIdentity.capture(
      id: id ?? profileId(),
      endpoint: 'http://127.0.0.1:${at ?? port}',
      model: name ?? model,
      registrationDigest: withDigest ? (digest ?? registration()) : null,
    );

    OllamaWeightsBinding weights({String? name, String? digest}) =>
        OllamaWeightsBinding(
          model: name ?? model,
          registrationDigest: digest ?? registration(),
          manifestPath: '/synthetic/manifest',
          manifestDigest: digest ?? registration(),
          modelLayerPath: '/synthetic/blob',
          modelLayerDigest: registration('e'),
          modelLayerBytes: 10,
          boundAtUtc: DateTime.utc(2026, 11, 30),
        );

    HttpClient open() {
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      lastClient = client;
      return client;
    }

    String raw({int? at}) =>
        AiEnvironment(endpoint: 'http://127.0.0.1:${at ?? port}').encode();

    String chatIdentity([String fill = 'c']) =>
        'basair-chat-runtime-v1:${fill * 64}';

    OllamaChatRuntimeBinding runtimeBinding({
      int session = 3,
      String? identity,
    }) => OllamaChatRuntimeBinding.capture(
      sessionId: session,
      chatRuntimeIdentity: identity ?? chatIdentity(),
    );

    ({AiInferenceLease lease, OllamaInferenceRequest request,
      OllamaTextSubmission body}) fresh({bool streaming = true, int? at}) {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final target = OllamaRequestTarget.capture(raw(at: at));
      final request = lease.prepareOllamaRequest(model, target: target);
      final body = request.prepareTextSubmission(
        prompt: prompt,
        system: 'نظام اصطناعي',
        options: const {'temperature': 0},
        streaming: streaming,
      );
      return (lease: lease, request: request, body: body);
    }

    Future<OllamaGenerationResult> send(
      ({AiInferenceLease lease, OllamaInferenceRequest request,
        OllamaTextSubmission body}) f, {
      OllamaTextPermit? permit,
      OllamaResponseControl? control,
      String? currentRaw,
      OllamaDeclaredProfileIdentity? reviewed,
      Future<OllamaDeclaredProfileIdentity> Function()? resample,
      OllamaWeightsBinding? reviewedWeights,
      OllamaChatRuntimeBinding? chatRuntime,
      String Function()? currentChatRuntime,
      OllamaDispatchJournal? dispatchJournal,
      OllamaDispatchRecoveryGate? recoveryGate,
    }) async {
      final targetJournal = dispatchJournal ?? journal;
      return sendOllamaTextGeneration(
        request: f.request,
        submission: f.body,
        textPermit: permit ?? f.body.confirmForDispatch(),
        control: control ?? OllamaResponseControl(),
        reviewedServerIdentity:
            reviewed ?? identity(at: f.request.target.endpoint.port),
        resampleServerIdentity:
            resample ??
            () async {
              resamples++;
              return identity(at: f.request.target.endpoint.port);
            },
        reviewedWeights: reviewedWeights ?? weights(),
        reviewedChatRuntime: chatRuntime ?? runtimeBinding(),
        readCurrentChatRuntimeIdentity:
            currentChatRuntime ?? () => chatIdentity(),
        dispatchJournal: targetJournal,
        recoveryGate:
            recoveryGate ??
            await OllamaDispatchRecoveryGate.load(targetJournal),
        readCurrentEnvironmentRaw: () => currentRaw ?? raw(),
        openClient: open,
      );
    }

    Future<Object> rejected(
      Future<Object?> task,
      Type type, {
      bool sanitized = false,
    }) async {
      try {
        await task;
      } catch (error, stack) {
        expect(error.runtimeType, type);
        expect(error.toString(), isNot(contains('PRIVATE')));
        if (sanitized) expect(stack.toString(), isEmpty);
        return error;
      }
      throw StateError('Expected sender rejection');
    }

    Future<void> reply(
      HttpRequest r,
      String text, {
      String? doneModel,
    }) async {
      final bytes = utf8.encode(
        '${jsonEncode({'model': doneModel ?? model, 'response': text, 'thinking': '', 'done': true, 'done_reason': 'stop'})}\n',
      );
      r.response.headers.contentType = ContentType(
        'application',
        'x-ndjson',
        charset: 'utf-8',
      );
      r.response.contentLength = bytes.length;
      r.response.add(bytes);
      await r.response.close();
    }

    setUp(() async {
      connections = 0;
      resamples = 0;
      received = [];
      journalRoot = await Directory.systemTemp.createTemp('basair-journal-');
      journal = FileOllamaDispatchJournal(
        File('${journalRoot.path}/dispatch.jsonl'),
      );
      answer = (r) async {
        r.response.statusCode = 500;
        await r.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((r) async {
        connections++;
        var body = const <int>[];
        try {
          body = await r.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        } catch (_) {}
        received.add((
          method: r.method,
          path: r.uri.path,
          body: body,
          type: r.headers.contentType?.mimeType,
        ));
        try {
          await answer(r);
        } catch (_) {}
      });
    });
    tearDown(() async {
      await server.close(force: true);
      await journalRoot.delete(recursive: true);
    });

    test('posts the frozen body unchanged and reads the streamed answer', () async {
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final result = await send(f, permit: permit);
      expect(result.text, 'جواب');
      expect(result.target.endpoint.port, port);
      expect(received, hasLength(1));
      expect(received.single.method, 'POST');
      expect(received.single.path, '/api/generate');
      expect(received.single.type, 'application/json');
      expect(received.single.body, f.body.wireBytes);
      final decoded =
          jsonDecode(utf8.decode(received.single.body)) as Map<String, dynamic>;
      expect(decoded['model'], model);
      expect(decoded['prompt'], prompt);
      expect(decoded['system'], 'نظام اصطناعي');
      expect(decoded['stream'], isTrue);
      expect(decoded['options'], {'temperature': 0});
      expect(permit.usable, isFalse);
      expect(f.lease.hasPendingOllamaRequest, isFalse);
      expect(f.lease.release, throwsStateError);
      await expectLater(
        Future.sync(
          () => lastClient.getUrl(Uri.parse('http://127.0.0.1:$port/')),
        ),
        throwsStateError,
      );
    });

    test('a non-streaming submission is answered by one JSON object', () async {
      answer = (r) async {
        final bytes = utf8.encode(
          jsonEncode({'model': model, 'response': 'جواب', 'thinking': '', 'done': true, 'done_reason': 'stop'}),
        );
        r.response.headers.contentType = ContentType('application', 'json');
        r.response.contentLength = bytes.length;
        r.response.add(bytes);
        await r.response.close();
      };
      final f = fresh(streaming: false);
      expect((await send(f)).text, 'جواب');
      final decoded =
          jsonDecode(utf8.decode(received.single.body)) as Map<String, dynamic>;
      expect(decoded['stream'], isFalse);
    });

    test('a denied submission never opens a connection', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      f.body.deny();
      await rejected(send(f, permit: permit), StateError);
      expect(connections, 0);
      expect(f.lease.ollamaMayBeResident, isFalse);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a permit belonging to another request is rejected before the wire', () async {
      final a = fresh();
      final b = fresh();
      final foreign = a.body.confirmForDispatch();
      await rejected(send(b, permit: foreign), StateError);
      expect(connections, 0);
      expect(b.lease.ollamaMayBeResident, isFalse);
      expect(foreign.usable, isTrue);
      b.request.abandonBeforeDispatch();
      b.lease.release();
      a.request.abandonBeforeDispatch();
      a.lease.release();
    });

    test('a changed endpoint rejects dispatch and keeps the permit usable', () async {
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await rejected(
        send(f, permit: permit, currentRaw: raw(at: port + 1)),
        StateError,
      );
      expect(received, isEmpty);
      expect(f.lease.ollamaMayBeResident, isFalse);
      expect(permit.usable, isTrue);
      expect((await send(f, permit: permit)).text, 'جواب');
    });

    test('a refused connection is not a dispatched request', () async {
      final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dead = probe.port;
      await probe.close(force: true);
      final f = fresh(at: dead);
      final error = await rejected(send(f), OllamaResponseFailure);
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.dispatch,
      );
      expect(f.lease.ollamaMayBeResident, isFalse);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a non-200 response poisons the request and keeps the lease', () async {
      final f = fresh();
      await rejected(send(f), FormatException, sanitized: true);
      expect(received, hasLength(1));
      expect(f.lease.hasPendingOllamaRequest, isTrue);
      expect(f.lease.release, throwsStateError);
      await expectLater(
        Future.sync(
          () => lastClient.getUrl(Uri.parse('http://127.0.0.1:$port/')),
        ),
        throwsStateError,
      );
    });

    test('a redirect response is not followed', () async {
      answer = (r) async {
        r.response.statusCode = 302;
        r.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:$port/api/other',
        );
        await r.response.close();
      };
      final f = fresh();
      await rejected(send(f), FormatException, sanitized: true);
      expect(received, hasLength(1));
      expect(received.single.path, '/api/generate');
      expect(f.lease.release, throwsStateError);
    });

    test('a compressed response is rejected before its body is used', () async {
      answer = (r) async {
        final bytes = gzip.encode(utf8.encode('{"model":"$model"}'));
        r.response.headers.contentType = ContentType(
          'application',
          'x-ndjson',
        );
        r.response.headers.set(
          HttpHeaders.contentEncodingHeader,
          'gzip',
        );
        r.response.contentLength = bytes.length;
        r.response.add(bytes);
        await r.response.close();
      };
      final f = fresh();
      await rejected(send(f), FormatException, sanitized: true);
      expect(f.lease.release, throwsStateError);
    });

    test('a terminal frame for another model is rejected', () async {
      answer = (r) => reply(r, 'جواب', doneModel: 'other-model');
      final f = fresh();
      await rejected(send(f), FormatException, sanitized: true);
      expect(f.lease.release, throwsStateError);
    });

    test('cancellation before dispatch opens no connection', () async {
      final f = fresh();
      final control = OllamaResponseControl()..cancel();
      await rejected(send(f, control: control), AiCancelled);
      expect(connections, 0);
      expect(f.lease.ollamaMayBeResident, isFalse);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('cancelling while awaiting headers keeps the uncertain lease', () async {
      answer = (r) async {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        await reply(r, 'متأخر');
      };
      final f = fresh();
      final control = OllamaResponseControl();
      final task = send(f, control: control);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      control.cancel();
      await rejected(task, AiCancelled);
      expect(received, hasLength(1));
      expect(f.lease.hasPendingOllamaRequest, isTrue);
      expect(f.lease.release, throwsStateError);
    });

    test('a settled request cannot be sent again', () async {
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await send(f, permit: permit);
      await rejected(
        Future.sync(() => send(f, permit: permit)),
        StateError,
      );
      expect(() => f.body.confirmForDispatch(), throwsStateError);
      expect(received, hasLength(1));
    });

    test('a matching declared identity is sampled once before the POST', () async {
      var posted = false;
      answer = (r) async {
        posted = true;
        await reply(r, 'جواب');
      };
      final f = fresh();
      final result = await send(
        f,
        resample: () async {
          resamples++;
          expect(posted, isFalse);
          return identity();
        },
      );
      expect(result.text, 'جواب');
      expect(resamples, 1);
      expect(received, hasLength(1));
      expect(received.single.path, '/api/generate');
    });

    test('weights bound to another registration digest refuse dispatch before '
        'any resample, connection or journal write', () async {
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await rejected(
        send(f, permit: permit, reviewedWeights: weights(digest: registration('f'))),
        StateError,
      );
      expect(resamples, 0);
      expect(connections, 0);
      expect(await journal.file.exists(), isFalse);
      expect(permit.usable, isTrue);
      expect((await send(f, permit: permit)).text, 'جواب');
      expect(received, hasLength(1));
    });

    test('weights proven for another model name refuse dispatch', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await rejected(
        send(f, permit: permit, reviewedWeights: weights(name: 'other:latest')),
        StateError,
      );
      expect(resamples, 0);
      expect(connections, 0);
      expect(permit.usable, isTrue);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a reviewed declaration without a registration digest cannot satisfy '
        'the weights gate', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await rejected(
        send(
          f,
          permit: permit,
          reviewed: identity(at: f.request.target.endpoint.port, withDigest: false),
        ),
        StateError,
      );
      expect(resamples, 0);
      expect(connections, 0);
      expect(permit.usable, isTrue);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a re-read registration digest that drifted from the proven weights '
        'is a safe unsent identity refusal', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final drift = identity(digest: registration('f'));
      final error = await rejected(
        send(f, permit: permit, resample: () async => drift),
        OllamaResponseFailure,
        sanitized: true,
      );
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.identity,
      );
      expect(connections, 0);
      expect(await journal.file.exists(), isFalse);
      expect(permit.usable, isTrue);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a re-read identity with the same id but no digest is refused', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final error = await rejected(
        send(f, permit: permit, resample: () async => identity(withDigest: false)),
        OllamaResponseFailure,
        sanitized: true,
      );
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.identity,
      );
      expect(connections, 0);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a malformed registration digest cannot build a declared identity', () {
      for (final bad in ['', 'sha256:abc', 'md5:${'a' * 64}', 'SHA256:${'A' * 64}', 'a' * 64]) {
        expect(
          () => OllamaDeclaredProfileIdentity.capture(
            id: profileId(),
            endpoint: 'http://127.0.0.1:$port',
            model: model,
            registrationDigest: bad,
          ),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('declared identity drift refuses dispatch without bytes and keeps '
        'the permit usable', () async {
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final drift = identity(id: profileId('b'));
      final error = await rejected(
        send(f, permit: permit, resample: () async => drift),
        OllamaResponseFailure,
        sanitized: true,
      );
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.identity,
      );
      expect(received, isEmpty);
      expect(f.lease.ollamaMayBeResident, isFalse);
      expect(f.lease.hasPendingOllamaRequest, isTrue);
      expect(permit.usable, isTrue);
      expect((await send(f, permit: permit)).text, 'جواب');
      expect(received, hasLength(1));
    });

    test('a failed identity resample is a safe unsent refusal', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final error = await rejected(
        send(
          f,
          permit: permit,
          resample: () async => throw StateError('PRIVATE sampler detail'),
        ),
        OllamaResponseFailure,
        sanitized: true,
      );
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.identity,
      );
      expect(received, isEmpty);
      expect(f.lease.ollamaMayBeResident, isFalse);
      expect(permit.usable, isTrue);
    });

    test('an identity resampled for another endpoint refuses dispatch', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final foreign = identity(at: port + 1);
      final error = await rejected(
        send(f, permit: permit, resample: () async => foreign),
        OllamaResponseFailure,
        sanitized: true,
      );
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.identity,
      );
      expect(received, isEmpty);
      expect(permit.usable, isTrue);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a reviewed identity for another model or endpoint is rejected '
        'before any sampler call', () async {
      final foreignModel = fresh();
      await rejected(
        Future.sync(
          () => send(foreignModel, reviewed: identity(name: 'other-model')),
        ),
        StateError,
      );
      final foreignEndpoint = fresh();
      await rejected(
        Future.sync(
          () => send(foreignEndpoint, reviewed: identity(at: port + 1)),
        ),
        StateError,
      );
      expect(resamples, 0);
      expect(connections, 0);
      foreignModel.request.abandonBeforeDispatch();
      foreignModel.lease.release();
      foreignEndpoint.request.abandonBeforeDispatch();
      foreignEndpoint.lease.release();
    });

    test('cancellation while resampling identity opens no connection', () async {
      final f = fresh();
      final control = OllamaResponseControl();
      final task = send(
        f,
        control: control,
        resample: () async {
          control.cancel();
          return identity();
        },
      );
      await rejected(task, AiCancelled);
      expect(connections, 0);
      expect(f.lease.hasPendingOllamaRequest, isTrue);
      f.request.abandonBeforeDispatch();
      f.lease.release();
    });

    test('a changed chat runtime identity refuses dispatch before any wire or '
        'journal write', () async {
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await rejected(
        send(f, permit: permit, currentChatRuntime: () => chatIdentity('d')),
        StateError,
      );
      expect(resamples, 0);
      expect(connections, 0);
      expect(await journal.pendingDispatches(), isEmpty);
      expect(f.lease.hasPendingOllamaRequest, isTrue);
      expect(permit.usable, isTrue);
      expect((await send(f, permit: permit)).text, 'جواب');
    });

    test('an unreadable chat runtime identity refuses dispatch safely', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final error = await rejected(
        send(
          f,
          permit: permit,
          currentChatRuntime: () => throw StateError('PRIVATE session store'),
        ),
        StateError,
      );
      expect(error.toString(), isNot(contains('PRIVATE')));
      expect(resamples, 0);
      expect(connections, 0);
      expect(permit.usable, isTrue);
    });

    test('the journal records a text-free entry before the connection and '
        'clears it on success', () async {
      var pendingAtServer = -1;
      answer = (r) async {
        pendingAtServer = (await journal.pendingDispatches()).length;
        await reply(r, 'جواب');
      };
      final f = fresh();
      final result = await send(f);
      expect(result.text, 'جواب');
      expect(pendingAtServer, 1);
      expect(await journal.pendingDispatches(), isEmpty);
      final text = await journal.file.readAsString();
      expect(text, isNot(contains(prompt)));
      expect(text, isNot(contains('نظام اصطناعي')));
      expect(text, isNot(contains('temperature')));
      final begin =
          jsonDecode(text.trim().split('\n').first) as Map<String, dynamic>;
      expect(begin['event'], 'begin');
      expect(begin['session'], 3);
      expect(begin['chat'], chatIdentity());
      expect(begin['server'], profileId());
      expect(begin['weights'], weights().id);
      expect(begin['weights'], matches(RegExp(r'^basair-ollama-weights-v1:[0-9a-f]{64}$')));
      expect(text, isNot(contains('manifest')));
      expect(begin['model'], model);
      expect(begin['sha256'], sha256.convert(f.body.wireBytes).toString());
      expect(begin['bytes'], f.body.wireBytes.length);
      expect(begin['uri'], 'http://127.0.0.1:$port/api/generate');
      expect(
        text.trim().split('\n').last,
        contains('"outcome":"confirmed"'),
      );
    });

    test('a journal write failure refuses dispatch with no connection and a '
        'usable permit', () async {
      final blocker = File('${journalRoot.path}/blocker')
        ..writeAsStringSync('not a directory');
      final broken = FileOllamaDispatchJournal(
        File('${blocker.path}/dispatch.jsonl'),
      );
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await rejected(
        send(f, permit: permit, dispatchJournal: broken),
        StateError,
      );
      expect(connections, 0);
      expect(resamples, 1);
      expect(permit.usable, isTrue);
      expect((await send(f, permit: permit)).text, 'جواب');
    });

    test('a protocol failure leaves an uncertain entry for independent '
        'recovery', () async {
      final f = fresh();
      await rejected(send(f), FormatException, sanitized: true);
      final recovered = FileOllamaDispatchJournal(journal.file);
      final pending = await recovered.pendingDispatches();
      expect(pending, hasLength(1));
      expect(pending.single.state, OllamaDispatchJournalState.uncertain);
      expect(pending.single.sessionId, 3);
      expect(pending.single.weightsBindingId, weights().id);
      expect(
        pending.single.bodySha256,
        sha256.convert(f.body.wireBytes).toString(),
      );
      final text = await journal.file.readAsString();
      expect(text, isNot(contains(prompt)));
      expect(f.lease.release, throwsStateError);
    });

    test('a failed outcome write after a completed read is a safe recovery '
        'failure', () async {
      final wrapper = _SettleFailingJournal(journal)..failNextSettle = true;
      answer = (r) => reply(r, 'جواب');
      final f = fresh();
      final error = await rejected(
        send(f, dispatchJournal: wrapper),
        OllamaResponseFailure,
        sanitized: true,
      );
      expect(
        (error as OllamaResponseFailure).kind,
        OllamaResponseFailureKind.recovery,
      );
      expect(received, hasLength(1));
      expect(await journal.pendingDispatches(), hasLength(1));
    });

    test('an unresolved pending dispatch blocks any new send until an explicit '
        'decision', () async {
      answer = (r) => reply(r, 'جواب');
      final earlier = await journal.begin(
        sessionId: 3,
        chatRuntimeIdentity: chatIdentity(),
        serverIdentityId: profileId(),
        endpoint: 'http://127.0.0.1:$port',
        model: model,
        wireBytes: utf8.encode('{"model":"$model"}'),
        targetUri: Uri.parse('http://127.0.0.1:$port/api/generate'),
      );
      final gate = await OllamaDispatchRecoveryGate.load(journal);
      expect(gate.requiresDecision, isTrue);
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final error = await rejected(
        send(f, permit: permit, recoveryGate: gate),
        StateError,
      );
      expect(error.toString(), contains('سجل التعافي'));
      expect(resamples, 0);
      expect(connections, 0);
      expect(f.lease.hasPendingOllamaRequest, isTrue);
      expect(permit.usable, isTrue);
      expect(await journal.pendingDispatches(), hasLength(1));
      final resolved = await gate.decide(
        earlier,
        OllamaDispatchRecoveryDecision.treatAsNotSent,
      );
      expect(
        resolved.recoveryDecision,
        OllamaDispatchRecoveryDecision.treatAsNotSent,
      );
      expect(gate.requiresDecision, isFalse);
      expect((await send(f, permit: permit, recoveryGate: gate)).text, 'جواب');
      expect(connections, 1);
      expect(await journal.pendingDispatches(), isEmpty);
    });

    test('a decision for a record outside the startup snapshot keeps the gate '
        'closed', () async {
      Future<OllamaDispatchJournalEntry> record(int session) => journal.begin(
        sessionId: session,
        chatRuntimeIdentity: chatIdentity(),
        serverIdentityId: profileId(),
        endpoint: 'http://127.0.0.1:$port',
        model: model,
        wireBytes: utf8.encode('{"model":"$model"}'),
        targetUri: Uri.parse('http://127.0.0.1:$port/api/generate'),
      );
      await record(3);
      final gate = await OllamaDispatchRecoveryGate.load(journal);
      final foreign = await record(9);
      expect(gate.pending, hasLength(1));
      await expectLater(
        gate.decide(foreign, OllamaDispatchRecoveryDecision.treatAsSent),
        throwsStateError,
      );
      expect(gate.requiresDecision, isTrue);
      expect(await journal.pendingDispatches(), hasLength(2));
    });

    test('chat runtime binding values are validated on capture', () {
      expect(
        () => OllamaChatRuntimeBinding.capture(
          sessionId: 0,
          chatRuntimeIdentity: chatIdentity(),
        ),
        throwsFormatException,
      );
      expect(
        () => OllamaChatRuntimeBinding.capture(
          sessionId: 3,
          chatRuntimeIdentity: 'renamed',
        ),
        throwsFormatException,
      );
      final binding = runtimeBinding();
      expect(binding.matches(chatIdentity()), isTrue);
      expect(binding.matches(chatIdentity('e')), isFalse);
    });

    test('declared identity values are validated on capture', () {
      expect(
        () => OllamaDeclaredProfileIdentity.capture(
          id: 'basair-ollama-declared-profile-v1:short',
          endpoint: 'http://127.0.0.1:11434',
          model: model,
        ),
        throwsFormatException,
      );
      expect(
        () => OllamaDeclaredProfileIdentity.capture(
          id: profileId(),
          endpoint: 'http://127.0.0.1:11434/secret',
          model: model,
        ),
        throwsFormatException,
      );
      expect(
        () => OllamaDeclaredProfileIdentity.capture(
          id: profileId(),
          endpoint: 'ftp://127.0.0.1:11434',
          model: model,
        ),
        throwsFormatException,
      );
      expect(
        () => OllamaDeclaredProfileIdentity.capture(
          id: profileId(),
          endpoint: 'http://127.0.0.1:11434',
          model: '',
        ),
        throwsFormatException,
      );
    });
  });
}

/// Test-only wrapper that can fail an outcome write after a completed read.
class _SettleFailingJournal implements OllamaDispatchJournal {
  _SettleFailingJournal(this.inner);

  final OllamaDispatchJournal inner;
  bool failNextSettle = false;

  @override
  Future<OllamaDispatchJournalEntry> begin({
    required int sessionId,
    required String chatRuntimeIdentity,
    required String serverIdentityId,
    required String endpoint,
    required String model,
    required List<int> wireBytes,
    required Uri targetUri,
    String? weightsBindingId,
    DateTime Function()? clock,
  }) => inner.begin(
    sessionId: sessionId,
    chatRuntimeIdentity: chatRuntimeIdentity,
    serverIdentityId: serverIdentityId,
    endpoint: endpoint,
    model: model,
    wireBytes: wireBytes,
    targetUri: targetUri,
    weightsBindingId: weightsBindingId,
    clock: clock,
  );

  @override
  Future<void> settle(
    OllamaDispatchJournalEntry entry,
    OllamaDispatchOutcome outcome,
  ) async {
    if (failNextSettle) throw const FileSystemException('PRIVATE settle path');
    await inner.settle(entry, outcome);
  }

  @override
  Future<List<OllamaDispatchJournalEntry>> pendingDispatches() =>
      inner.pendingDispatches();

  @override
  Future<OllamaDispatchJournalEntry> resolve(
    OllamaDispatchJournalEntry entry,
    OllamaDispatchRecoveryDecision decision,
  ) => inner.resolve(entry, decision);
}
