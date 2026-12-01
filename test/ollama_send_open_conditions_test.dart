// P8B2F-28: executable checklist of the conditions that must hold before the
// frozen Ollama text sender may reach the wire, and of the fact that nothing
// in the app wires it up yet.
//
// This is a source/behaviour contract on Linux with a loopback fixture server.
// It does NOT open T10/T12, does not wire the sender to any UI and is not
// evidence of real Ollama, real weights, Windows or GPU behaviour.
import 'dart:convert';
import 'dart:io';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_journal.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_recovery_gate.dart';
import 'package:albaynat_true_rebuild/ollama_weights_binding.dart';
import 'package:flutter_test/flutter_test.dart';

/// Wraps a real journal and records the order of journal events.
class _RecordingJournal implements OllamaDispatchJournal {
  _RecordingJournal(this.inner, this.events);

  final OllamaDispatchJournal inner;
  final List<String> events;
  bool failBegin = false;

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
  }) async {
    if (failBegin) {
      events.add('begin-failed');
      throw const FileSystemException('synthetic journal failure');
    }
    events.add('begin');
    return inner.begin(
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
  }

  @override
  Future<void> settle(
    OllamaDispatchJournalEntry entry,
    OllamaDispatchOutcome outcome,
  ) {
    events.add('settle:${outcome.name}');
    return inner.settle(entry, outcome);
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

typedef _Fixture = ({
  AiInferenceLease lease,
  OllamaInferenceRequest request,
  OllamaTextSubmission body,
});

void main() {
  const model = 'checklist-fixture';
  const secretPrompt = 'سؤال اصطناعي';
  late HttpServer server;
  late int port;
  late List<String> events;
  late Directory root;
  late FileOllamaDispatchJournal realJournal;
  late _RecordingJournal journal;

  String profileId([String fill = 'a']) =>
      'basair-ollama-declared-profile-v1:${fill * 64}';
  String registration([String fill = 'd']) => 'sha256:${fill * 64}';
  String chatIdentity([String fill = 'c']) =>
      'basair-chat-runtime-v1:${fill * 64}';

  OllamaDeclaredProfileIdentity identity({
    String? id,
    String? digest,
    bool withDigest = true,
    String? name,
  }) => OllamaDeclaredProfileIdentity.capture(
    id: id ?? profileId(),
    endpoint: 'http://127.0.0.1:$port',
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
        boundAtUtc: DateTime.utc(2026, 12, 1),
      );

  String raw({int? at}) =>
      AiEnvironment(endpoint: 'http://127.0.0.1:${at ?? port}').encode();

  _Fixture fresh() {
    final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
    final request = lease.prepareOllamaRequest(
      model,
      target: OllamaRequestTarget.capture(raw()),
    );
    final body = request.prepareTextSubmission(
      prompt: secretPrompt,
      system: 'نظام اصطناعي',
      options: const {'temperature': 0},
      streaming: true,
    );
    return (lease: lease, request: request, body: body);
  }

  Future<OllamaGenerationResult> send(
    _Fixture f, {
    required OllamaTextPermit permit,
    OllamaResponseControl? control,
    String? currentRaw,
    OllamaDeclaredProfileIdentity? reviewed,
    Future<OllamaDeclaredProfileIdentity> Function()? resample,
    OllamaWeightsBinding? reviewedWeights,
    String Function()? currentChatRuntime,
    OllamaDispatchRecoveryGate? gate,
  }) async => sendOllamaTextGeneration(
    request: f.request,
    submission: f.body,
    textPermit: permit,
    control: control ?? OllamaResponseControl(),
    reviewedServerIdentity: reviewed ?? identity(),
    resampleServerIdentity:
        resample ??
        () async {
          events.add('resample');
          return identity();
        },
    reviewedWeights: reviewedWeights ?? weights(),
    reviewedChatRuntime: OllamaChatRuntimeBinding.capture(
      sessionId: 3,
      chatRuntimeIdentity: chatIdentity(),
    ),
    readCurrentChatRuntimeIdentity: currentChatRuntime ?? () => chatIdentity(),
    dispatchJournal: journal,
    recoveryGate: gate ?? await OllamaDispatchRecoveryGate.load(journal),
    readCurrentEnvironmentRaw: () => currentRaw ?? raw(),
    openClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
  );

  setUp(() async {
    events = [];
    root = await Directory.systemTemp.createTemp('basair-checklist-');
    realJournal = FileOllamaDispatchJournal(File('${root.path}/dispatch.jsonl'));
    journal = _RecordingJournal(realJournal, events);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    port = server.port;
    server.listen((r) async {
      events.add('connect');
      await r.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      final bytes = utf8.encode(
        '${jsonEncode({'model': model, 'response': 'جواب', 'thinking': '', 'done': true, 'done_reason': 'stop'})}\n',
      );
      r.response.headers.contentType = ContentType(
        'application',
        'x-ndjson',
        charset: 'utf-8',
      );
      r.response.contentLength = bytes.length;
      r.response.add(bytes);
      await r.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await root.delete(recursive: true);
  });

  /// One refusal row of the checklist: the send is refused, the exact journal
  /// and wire events that happened are the expected ones, the permit stays
  /// usable, and the request stays pending (never released, never poisoned).
  Future<void> expectRefusal(
    _Fixture f,
    OllamaTextPermit permit,
    Future<Object?> task,
    Type type,
    List<String> expectedEvents, {
    OllamaResponseFailureKind? kind,
  }) async {
    Object? caught;
    try {
      await task;
    } catch (error) {
      caught = error;
    }
    expect(caught.runtimeType, type, reason: 'refusal type');
    if (kind != null) expect((caught as OllamaResponseFailure).kind, kind);
    expect(caught.toString(), isNot(contains(secretPrompt)));
    expect(caught.toString(), isNot(contains('PRIVATE')));
    expect(events, expectedEvents, reason: 'order of effects');
    expect(permit.usable, isTrue, reason: 'permit stays usable');
    expect(f.lease.hasPendingOllamaRequest, isTrue);
  }

  group('conditions that refuse the send before any journal write', () {
    test('1 cancelled control: nothing happens', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, control: OllamaResponseControl()..cancel()),
        AiCancelled, const [],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('2 reviewed identity for another model: nothing happens', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, reviewed: identity(name: 'other-model')),
        StateError, const [],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('3 weights proven for another registration: nothing happens', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, reviewedWeights: weights(digest: registration('9'))),
        StateError, const [],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('4 weights proven for another model name: nothing happens', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, reviewedWeights: weights(name: 'other-model')),
        StateError, const [],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('5 reviewed declaration without registration digest: nothing happens', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, reviewed: identity(withDigest: false)),
        StateError, const [],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('6 changed chat runtime identity: nothing happens', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, currentChatRuntime: () => chatIdentity('f')),
        StateError, const [],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('7 unreadable chat runtime identity: nothing happens', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit,
            currentChatRuntime: () => throw const FormatException('PRIVATE')),
        StateError, const [],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('8 unresolved earlier dispatch: no resample, no new record', () async {
      final earlier = await realJournal.begin(
        sessionId: 3,
        chatRuntimeIdentity: chatIdentity(),
        serverIdentityId: profileId(),
        endpoint: 'http://127.0.0.1:$port',
        model: model,
        wireBytes: utf8.encode('{"model":"$model"}'),
        targetUri: Uri.parse('http://127.0.0.1:$port/api/generate'),
      );
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final gate = await OllamaDispatchRecoveryGate.load(journal);
      await expectRefusal(
        f, permit, send(f, permit: permit, gate: gate), StateError, const [],
      );
      expect((await realJournal.pendingDispatches()).map((e) => e.id), [earlier.id]);
    });
  });

  group('conditions checked by a fresh re-read, still before any journal write', () {
    Future<void> driftCase(
      Future<OllamaDeclaredProfileIdentity> Function() reread,
    ) async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, resample: () async {
          events.add('resample');
          return reread();
        }),
        OllamaResponseFailure, const ['resample'],
        kind: OllamaResponseFailureKind.identity,
      );
      expect(realJournal.file.existsSync(), isFalse);
    }

    test('9 declaration drift', () => driftCase(() async => identity(id: profileId('b'))));

    test('10 re-read failure', () =>
        driftCase(() async => throw const SocketException('PRIVATE')));

    test('11 re-read registration digest drifted from the proven weights', () =>
        driftCase(() async => identity(digest: registration('9'))));

    test('12 re-read without registration digest', () =>
        driftCase(() async => identity(withDigest: false)));
  });

  group('the durable record comes before the wire', () {
    test('13 a journal that cannot write refuses the send unsent', () async {
      journal.failBegin = true;
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit, send(f, permit: permit), StateError,
        const ['resample', 'begin-failed'],
      );
      expect(realJournal.file.existsSync(), isFalse);
    });

    test('14 environment changed after the record: settled as aborted, no wire', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      await expectRefusal(
        f, permit,
        send(f, permit: permit, currentRaw: raw(at: port + 1)),
        StateError, const ['resample', 'begin', 'settle:aborted'],
      );
      expect(await realJournal.pendingDispatches(), isEmpty,
          reason: 'an aborted record needs no user decision');
    });

    test('15 all conditions met: re-read, record, wire, then confirmation, in that order', () async {
      final f = fresh();
      final permit = f.body.confirmForDispatch();
      final result = await send(f, permit: permit);
      expect(result.text, 'جواب');
      expect(events, ['resample', 'begin', 'connect', 'settle:confirmed']);
      expect(permit.usable, isFalse, reason: 'permit is one-use');
      expect(await realJournal.pendingDispatches(), isEmpty);
      final text = await realJournal.file.readAsString();
      expect(text, contains(weights().id));
      expect(text, isNot(contains(secretPrompt)));
    });
  });

  group('nothing in the app wires the sender yet', () {
    final libFiles = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();

    List<String> filesMatching(Pattern pattern) => [
      for (final file in libFiles)
        if (file.readAsStringSync().contains(pattern))
          file.path.split(Platform.pathSeparator).last,
    ]..sort();

    test('16 the frozen sender is referenced only by its own file', () {
      expect(filesMatching('sendOllamaTextGeneration'), ['local_ai_engine.dart']);
    });

    test('17 only the sender begins or settles dispatch journal records', () {
      expect(
        filesMatching(RegExp(r'[jJ]ournal\.(begin|settle)\(')),
        ['local_ai_engine.dart'],
      );
    });

    test('18 only the recovery card applies a user decision', () {
      expect(filesMatching(RegExp(r'\bgate\.decide\(')), ['ai_environment_page.dart']);
      expect(filesMatching(RegExp(r'[jJ]ournal\.resolve\(')),
          ['ollama_dispatch_recovery_gate.dart']);
    });

    test('19 the assistant page only reads the journal (no begin/settle/decide/send)', () {
      final page = File('lib/local_ai_page.dart').readAsStringSync();
      expect(page, contains('loadOllamaDispatchRecoveryGate'));
      for (final forbidden in ['.begin(', '.settle(', '.decide(', 'sendOllama']) {
        expect(page.contains(forbidden), isFalse, reason: forbidden);
      }
    });
  });
}
