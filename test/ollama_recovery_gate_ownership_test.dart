// P8B2F-30: contract tests for who owns the Ollama dispatch recovery gate.
//
// Source/behaviour contract on Linux with a loopback fixture server. It does
// NOT wire the frozen sender to any UI, does NOT open T10/T12 and is not
// evidence of real Ollama, real weights, Windows or GPU behaviour.
// Design text: docs/Basair_Ollama_Recovery_Gate_Ownership_AR.md
import 'dart:convert';
import 'dart:io';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_journal.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_recovery_gate.dart';
import 'package:albaynat_true_rebuild/ollama_weights_binding.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const model = 'ownership-fixture';
  const secretPrompt = 'سؤال خاص اصطناعي';
  late HttpServer server;
  late int port;
  late Directory root;
  late File journalFile;
  late FileOllamaDispatchJournal journal;
  var respondBroken = true;

  String profileId() => 'basair-ollama-declared-profile-v1:${'a' * 64}';
  String registration([String fill = 'd']) => 'sha256:${fill * 64}';
  String chatIdentity() => 'basair-chat-runtime-v1:${'c' * 64}';

  OllamaDeclaredProfileIdentity identity() =>
      OllamaDeclaredProfileIdentity.capture(
        id: profileId(),
        endpoint: 'http://127.0.0.1:$port',
        model: model,
        registrationDigest: registration(),
      );

  OllamaWeightsBinding weights() => OllamaWeightsBinding(
    model: model,
    registrationDigest: registration(),
    manifestPath: '/synthetic/manifest',
    manifestDigest: registration(),
    modelLayerPath: '/synthetic/blob',
    modelLayerDigest: registration('e'),
    modelLayerBytes: 10,
    boundAtUtc: DateTime.utc(2026, 12, 1),
  );

  String raw() => AiEnvironment(endpoint: 'http://127.0.0.1:$port').encode();

  Future<OllamaDispatchJournalEntry> begin(
    OllamaDispatchJournal target, {
    String name = model,
  }) => target.begin(
    sessionId: 3,
    chatRuntimeIdentity: chatIdentity(),
    serverIdentityId: profileId(),
    endpoint: 'http://127.0.0.1:$port',
    model: name,
    wireBytes: utf8.encode('{"model":"$name"}'),
    targetUri: Uri.parse('http://127.0.0.1:$port/api/generate'),
  );

  /// One real frozen-sender call with a gate chosen by the caller.
  Future<OllamaGenerationResult> sendWith(
    AiInferenceLease lease,
    OllamaDispatchRecoveryGate gate,
  ) {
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
    return sendOllamaTextGeneration(
      request: request,
      submission: body,
      textPermit: body.confirmForDispatch(),
      control: OllamaResponseControl(),
      reviewedServerIdentity: identity(),
      resampleServerIdentity: () async => identity(),
      reviewedWeights: weights(),
      reviewedChatRuntime: OllamaChatRuntimeBinding.capture(
        sessionId: 3,
        chatRuntimeIdentity: chatIdentity(),
      ),
      readCurrentChatRuntimeIdentity: chatIdentity,
      dispatchJournal: journal,
      recoveryGate: gate,
      readCurrentEnvironmentRaw: raw,
      openClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
    );
  }

  setUp(() async {
    respondBroken = true;
    root = await Directory.systemTemp.createTemp('basair-gate-owner-');
    journalFile = File('${root.path}/dispatch.jsonl');
    journal = FileOllamaDispatchJournal(journalFile);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    port = server.port;
    server.listen((r) async {
      await r.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      if (respondBroken) {
        // A reachable server that never produces a valid generation frame.
        r.response.statusCode = 500;
        r.response.write('not json');
        await r.response.close();
        return;
      }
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

  group('the gate is a snapshot, so it must be loaded fresh per send', () {
    test('1 a gate loaded clean stays open after a later uncertain dispatch', () async {
      final stale = await OllamaDispatchRecoveryGate.load(journal);
      expect(stale.ensureClear, returnsNormally);
      final entry = await begin(journal);
      await journal.settle(entry, OllamaDispatchOutcome.uncertain);
      // The journal now holds a pending record...
      expect((await journal.pendingDispatches()).map((e) => e.id), [entry.id]);
      // ...but the old snapshot cannot know it: this is why it must not be kept.
      expect(stale.requiresDecision, isFalse);
      expect(stale.ensureClear, returnsNormally);
    });

    test('2 a freshly loaded gate sees the same record and refuses', () async {
      final entry = await begin(journal);
      await journal.settle(entry, OllamaDispatchOutcome.uncertain);
      final fresh = await loadOllamaDispatchRecoveryGate(journalFile);
      expect(fresh.requiresDecision, isTrue);
      expect(fresh.pending.single.id, entry.id);
      expect(fresh.ensureClear, throwsStateError);
    });

    test('3 the real sender: a failed dispatch leaves a pending record that a fresh gate refuses', () async {
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final gate = await OllamaDispatchRecoveryGate.load(journal);
      Object? caught;
      try {
        await sendWith(lease, gate);
      } catch (error) {
        caught = error;
      }
      expect(caught, isA<FormatException>(), reason: 'reader refusal is sanitised');
      expect(caught.toString(), isNot(contains(secretPrompt)));
      final pending = await journal.pendingDispatches();
      expect(pending, hasLength(1));
      expect(pending.single.state, OllamaDispatchJournalState.uncertain);
      // The snapshot used for that very send is still "clear": stale by design.
      expect(gate.ensureClear, returnsNormally);
      final fresh = await OllamaDispatchRecoveryGate.load(journal);
      expect(fresh.ensureClear, throwsStateError);
    });

    test('4 a failed dispatch keeps the lease and blocks a second request in-process', () async {
      final coordinator = AiInferenceCoordinator();
      final lease = coordinator.acquire(AiInferenceEngine.ollama);
      final gate = await OllamaDispatchRecoveryGate.load(journal);
      await expectLater(sendWith(lease, gate), throwsA(isA<FormatException>()));
      expect(lease.hasPendingOllamaRequest, isTrue);
      expect(() => lease.release(), throwsStateError);
      expect(() => coordinator.acquire(AiInferenceEngine.ollama), throwsStateError);
      expect(
        () => lease.prepareOllamaRequest(
          model,
          target: OllamaRequestTarget.capture(raw()),
        ),
        throwsStateError,
      );
    });

    test('5 the same stale gate cannot be trusted by a new lease: the sender is not the second guard', () async {
      // First send fails and leaves an uncertain record (journal on disk).
      final first = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final stale = await OllamaDispatchRecoveryGate.load(journal);
      await expectLater(sendWith(first, stale), throwsA(isA<FormatException>()));
      // A different coordinator/lease (e.g. after an app restart in the same
      // process model) with the OLD snapshot would pass the gate. Only a fresh
      // load refuses. The design therefore forbids keeping the snapshot.
      respondBroken = false;
      final second = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final viaStale = await sendWith(second, stale);
      expect(viaStale.text, 'جواب');
      final third = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final fresh = await OllamaDispatchRecoveryGate.load(journal);
      await expectLater(sendWith(third, fresh), throwsStateError);
    });
  });

  group('the user decision is the only way to open a fresh gate', () {
    test('6 a durable decision makes the next fresh gate open; a stale closed one stays closed', () async {
      final entry = await begin(journal);
      await journal.settle(entry, OllamaDispatchOutcome.uncertain);
      final closed = await OllamaDispatchRecoveryGate.load(journal);
      final other = await OllamaDispatchRecoveryGate.load(journal);
      await other.decide(
        closed.pending.single,
        OllamaDispatchRecoveryDecision.treatAsSent,
      );
      expect(other.ensureClear, returnsNormally);
      // The older closed snapshot is stale in the SAFE direction: it only blocks.
      expect(closed.ensureClear, throwsStateError);
      final next = await OllamaDispatchRecoveryGate.load(journal);
      expect(next.requiresDecision, isFalse);
      expect(next.ensureClear, returnsNormally);
    });

    test('7 loading a gate never writes, creates or resolves anything', () async {
      expect(journalFile.existsSync(), isFalse);
      final gate = await loadOllamaDispatchRecoveryGate(journalFile);
      expect(gate.requiresDecision, isFalse);
      expect(journalFile.existsSync(), isFalse, reason: 'load is read-only');
      final entry = await begin(journal);
      await journal.settle(entry, OllamaDispatchOutcome.uncertain);
      final before = await journalFile.readAsBytes();
      await loadOllamaDispatchRecoveryGate(journalFile);
      await loadOllamaDispatchRecoveryGate(journalFile);
      expect(await journalFile.readAsBytes(), before);
    });

    test('8 an unreadable journal is never an open gate and never leaks text', () async {
      await journalFile.writeAsString('{"event":"begin","private":"$secretPrompt"\n{broken}\n');
      Object? caught;
      try {
        await loadOllamaDispatchRecoveryGate(journalFile);
      } catch (error) {
        caught = error;
      }
      expect(caught, isNotNull, reason: 'a corrupt journal must fail the load');
      expect(caught.toString(), isNot(contains(secretPrompt)));
      // The file is left as it was: no repair, no delete.
      expect(await journalFile.readAsString(), contains('{broken}'));
    });

    test('9 aborted and confirmed records never close a fresh gate', () async {
      final a = await begin(journal);
      await journal.settle(a, OllamaDispatchOutcome.aborted);
      final c = await begin(journal);
      await journal.settle(c, OllamaDispatchOutcome.confirmed);
      final gate = await OllamaDispatchRecoveryGate.load(journal);
      expect(gate.requiresDecision, isFalse);
      expect(gate.ensureClear, returnsNormally);
    });
  });

  group('the journal belongs to one library folder', () {
    test('10 a pending record in one folder is invisible to a gate for another', () async {
      final folderA = await Directory('${root.path}/a').create();
      final folderB = await Directory('${root.path}/b').create();
      final fileA = ollamaDispatchJournalFile(folderA);
      final fileB = ollamaDispatchJournalFile(folderB);
      expect(fileA.path, isNot(fileB.path));
      final entry = await begin(FileOllamaDispatchJournal(fileA));
      await FileOllamaDispatchJournal(fileA).settle(
        entry,
        OllamaDispatchOutcome.uncertain,
      );
      expect((await loadOllamaDispatchRecoveryGate(fileA)).requiresDecision, isTrue);
      // Current behaviour, recorded as an OPEN RISK in the design (section 6):
      // a different library folder does not see the other folder's record.
      expect((await loadOllamaDispatchRecoveryGate(fileB)).requiresDecision, isFalse);
    });

    test('11 the journal path only names a file; it creates nothing', () async {
      final folder = Directory('${root.path}/never-created');
      final file = ollamaDispatchJournalFile(folder);
      expect(file.path.endsWith(ollamaDispatchJournalFileName), isTrue);
      expect(folder.existsSync(), isFalse);
      expect(file.existsSync(), isFalse);
    });
  });

  group('source rules that keep the ownership design true', () {
    final libFiles = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();

    String name(File f) => f.path.split(Platform.pathSeparator).last;

    String code(File f) => f
        .readAsLinesSync()
        .map((l) => l.replaceFirst(RegExp(r'//.*$'), ''))
        .join('\n');

    test('12 no file outside the gate file stores a gate (field, static, late)', () {
      final stored = RegExp(
        r'(static|late|final)\s+(Future<)?OllamaDispatchRecoveryGate\b[^;(]*;',
      );
      final holders = [
        for (final f in libFiles)
          if (name(f) != 'ollama_dispatch_recovery_gate.dart' &&
              stored.hasMatch(code(f)))
            name(f),
      ];
      expect(holders, isEmpty, reason: 'a stored snapshot is a false clearance');
      // The one public type usage allowed outside: a parameter/factory type.
      for (final f in libFiles) {
        expect(
          RegExp(r'OllamaDispatchRecoveryGate\s+_?\w+\s*[;=]').hasMatch(code(f)) &&
              name(f) != 'ollama_dispatch_recovery_gate.dart',
          isFalse,
          reason: name(f),
        );
      }
    });

    test('13 gates are created only through the loader, in the pages that exist today', () {
      final callers = [
        for (final f in libFiles)
          if (RegExp(r'loadOllamaDispatchRecoveryGate\(').hasMatch(code(f)) &&
              name(f) != 'ollama_dispatch_recovery_gate.dart')
            name(f),
      ]..sort();
      expect(callers, ['local_ai_page.dart']);
      final direct = [
        for (final f in libFiles)
          if (RegExp(r'OllamaDispatchRecoveryGate\.load\(').hasMatch(code(f)) &&
              name(f) != 'ollama_dispatch_recovery_gate.dart')
            name(f),
      ];
      expect(direct, isEmpty);
    });

    test('14 the journal file name is spelled in exactly one place', () {
      final spelled = [
        for (final f in libFiles)
          if (f.readAsStringSync().contains('ollama_dispatch_journal.jsonl'))
            name(f),
      ];
      expect(spelled, ['ollama_dispatch_recovery_gate.dart']);
    });

    test('15 the sender still has no caller and the lib sender signature still demands a gate', () {
      final sender = File('lib/local_ai_engine.dart').readAsStringSync();
      expect(sender, contains('required OllamaDispatchRecoveryGate recoveryGate'));
      expect(sender, contains('recoveryGate.ensureClear();'));
      final callers = [
        for (final f in libFiles)
          if (f.readAsStringSync().contains('sendOllamaTextGeneration')) name(f),
      ];
      expect(callers, ['local_ai_engine.dart']);
    });
  });

  group('the design document stays honest', () {
    final doc = File('docs/Basair_Ollama_Recovery_Gate_Ownership_AR.md');

    test('16 it exists and states the no-wiring and non-evidence limits', () {
      expect(doc.existsSync(), isTrue);
      final text = doc.readAsStringSync();
      expect(text, contains('لا توصيل للمرسل'));
      expect(text, contains('لا تفتح T10 ولا T12'));
      expect(text, contains('قرار المالك'));
      for (final heading in [
        '## 3.',
        '## 4.',
        '## 5.',
        '## 6.',
      ]) {
        expect(text, contains(heading));
      }
    });

    test('17 every open gate is listed as pending, none as passed', () {
      final text = doc.readAsStringSync();
      for (final open in ['T10', 'T12', 'Windows أصلي', 'GPU']) {
        expect(text, contains(open));
      }
      final rows = text.split('\n').where((l) => l.startsWith('| ')).toList();
      for (final row in rows.where((r) =>
          r.contains('T10') || r.contains('T12') || r.contains('قرار المالك'))) {
        expect(row.contains('متبقٍ'), isTrue, reason: row);
      }
    });
  });
}
