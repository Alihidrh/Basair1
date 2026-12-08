import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_journal.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_recovery_gate.dart';

void main() {
  final body = utf8.encode('{"model":"fixture","prompt":"PRIVATE سؤال"}');
  final chat = 'basair-chat-runtime-v1:${'c' * 64}';
  final server = 'basair-ollama-declared-profile-v1:${'a' * 64}';
  late Directory root;
  late File file;
  late FileOllamaDispatchJournal journal;

  Future<OllamaDispatchJournalEntry> record({
    OllamaDispatchJournal? target,
    int session = 7,
  }) => (target ?? journal).begin(
    sessionId: session,
    chatRuntimeIdentity: chat,
    serverIdentityId: server,
    endpoint: 'http://127.0.0.1:11434',
    model: 'fixture',
    wireBytes: body,
    targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
    clock: () => DateTime.utc(2026, 11, 30, 12),
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('basair-recovery-gate-');
    file = File('${root.path}/dispatch.jsonl');
    journal = FileOllamaDispatchJournal(file);
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('a missing journal loads an open gate', () async {
    final gate = await OllamaDispatchRecoveryGate.load(journal);
    expect(gate.requiresDecision, isFalse);
    expect(gate.pending, isEmpty);
    expect(gate.ensureClear, returnsNormally);
  });

  test('a begun dispatch loads a closed gate that reports text-free details',
      () async {
    final entry = await record();
    final gate = await loadOllamaDispatchRecoveryGate(file);
    expect(gate.requiresDecision, isTrue);
    expect(gate.pending, hasLength(1));
    final pending = gate.pending.single;
    expect(pending.id, entry.id);
    expect(pending.sessionId, 7);
    expect(pending.model, 'fixture');
    expect(pending.bodySha256, sha256.convert(body).toString());
    expect(pending.bodyBytes, body.length);
    expect(pending.needsRecovery, isTrue);
    expect(pending.recoveryDecision, isNull);
    expect(gate.ensureClear, throwsStateError);
  });

  test('treatAsSent records the decision and opens the gate', () async {
    final entry = await record();
    final gate = await OllamaDispatchRecoveryGate.load(journal);
    final resolved = await gate.decide(
      entry,
      OllamaDispatchRecoveryDecision.treatAsSent,
    );
    expect(resolved.id, entry.id);
    expect(resolved.state, OllamaDispatchJournalState.dispatching);
    expect(
      resolved.recoveryDecision,
      OllamaDispatchRecoveryDecision.treatAsSent,
    );
    expect(resolved.needsRecovery, isFalse);
    expect(gate.requiresDecision, isFalse);
    expect(gate.ensureClear, returnsNormally);
    final text = await file.readAsString();
    expect(text, isNot(contains('PRIVATE')));
    expect(text, isNot(contains('prompt')));
    final lines = text.trim().split('\n');
    expect(lines, hasLength(2));
    final resolution = jsonDecode(lines.last) as Map<String, dynamic>;
    expect(resolution['event'], 'resolution');
    expect(resolution['id'], entry.id);
    expect(resolution['decision'], 'sent');
    expect(await journal.pendingDispatches(), isEmpty);
    expect(
      await FileOllamaDispatchJournal(file).pendingDispatches(),
      isEmpty,
    );
  });

  test('treatAsNotSent also opens the gate and survives an independent read',
      () async {
    final entry = await record();
    final gate = await OllamaDispatchRecoveryGate.load(journal);
    await gate.decide(entry, OllamaDispatchRecoveryDecision.treatAsNotSent);
    final text = await file.readAsString();
    expect(text.trim().split('\n').last, contains('"decision":"not-sent"'));
    final fresh = await OllamaDispatchRecoveryGate.load(
      FileOllamaDispatchJournal(file),
    );
    expect(fresh.requiresDecision, isFalse);
  });

  test('a second decision on the same record is refused', () async {
    final entry = await record();
    final gate = await OllamaDispatchRecoveryGate.load(journal);
    await gate.decide(entry, OllamaDispatchRecoveryDecision.treatAsSent);
    await expectLater(
      gate.decide(entry, OllamaDispatchRecoveryDecision.treatAsNotSent),
      throwsStateError,
    );
    expect(gate.requiresDecision, isFalse);
  });

  test('a decision for a record outside the snapshot is refused and writes '
      'nothing', () async {
    await record(session: 7);
    final gate = await OllamaDispatchRecoveryGate.load(journal);
    final foreign = await record(session: 9);
    final before = (await file.readAsString()).trim().split('\n').length;
    await expectLater(
      gate.decide(foreign, OllamaDispatchRecoveryDecision.treatAsSent),
      throwsStateError,
    );
    final after = (await file.readAsString()).trim().split('\n').length;
    expect(after, before);
    expect(gate.requiresDecision, isTrue);
    expect(await journal.pendingDispatches(), hasLength(2));
  });

  test('a confirmed or aborted dispatch cannot be resolved', () async {
    final entry = await record();
    await journal.settle(entry, OllamaDispatchOutcome.confirmed);
    final gate = await OllamaDispatchRecoveryGate.load(journal);
    expect(gate.requiresDecision, isFalse);
    await expectLater(
      journal.resolve(entry, OllamaDispatchRecoveryDecision.treatAsSent),
      throwsFormatException,
    );
    expect((await file.readAsString()).trim().split('\n'), hasLength(2));
  });

  test('a duplicate resolution or a resolution without a begin is rejected',
      () async {
    final entry = await record();
    await journal.resolve(entry, OllamaDispatchRecoveryDecision.treatAsSent);
    await file.writeAsString(
      '${await file.readAsString()}'
      '${jsonEncode({'v': 1, 'event': 'resolution', 'id': entry.id, 'decision': 'not-sent', 'at': DateTime.utc(2026, 11, 30, 13).toIso8601String()})}\n',
      flush: true,
    );
    await expectLater(journal.pendingDispatches(), throwsFormatException);

    final orphan = File('${root.path}/orphan.jsonl')
      ..writeAsStringSync(
        '${jsonEncode({'v': 1, 'event': 'resolution', 'id': 'f' * 32, 'decision': 'sent', 'at': DateTime.utc(2026, 11, 30, 13).toIso8601String()})}\n',
      );
    await expectLater(
      FileOllamaDispatchJournal(orphan).pendingDispatches(),
      throwsFormatException,
    );
  });

  test('a corrupt journal fails the startup load instead of opening the gate',
      () async {
    await record();
    await file.writeAsString(
      '${await file.readAsString()}not-json\n',
      flush: true,
    );
    await expectLater(
      OllamaDispatchRecoveryGate.load(journal),
      throwsFormatException,
    );
  });

  test('a failed decision write keeps the gate closed', () async {
    final entry = await record();
    final gate = await OllamaDispatchRecoveryGate.load(journal);
    await file.delete();
    await Directory(file.path).create();
    await expectLater(
      gate.decide(entry, OllamaDispatchRecoveryDecision.treatAsSent),
      throwsFormatException,
    );
    expect(gate.requiresDecision, isTrue);
  });

  group('library journal location', () {
    test('names one fixed file inside the data folder without creating it',
        () async {
      final folder = Directory('${root.path}/library-data');
      final located = ollamaDispatchJournalFile(folder);
      expect(located.path, p.join(folder.path, 'ollama_dispatch_journal.jsonl'));
      expect(ollamaDispatchJournalFileName, 'ollama_dispatch_journal.jsonl');
      expect(await folder.exists(), isFalse);
      expect(await located.exists(), isFalse);
    });

    test('a missing file under a missing folder is a clear gate', () async {
      final gate = await loadOllamaDispatchRecoveryGate(
        ollamaDispatchJournalFile(Directory('${root.path}/never-created')),
      );
      expect(gate.requiresDecision, isFalse);
      expect(gate.pending, isEmpty);
      expect(await Directory('${root.path}/never-created').exists(), isFalse);
    });

    test('a record written there is found by the same location', () async {
      final folder = Directory('${root.path}/library-data');
      final target = FileOllamaDispatchJournal(ollamaDispatchJournalFile(folder));
      final entry = await record(target: target);
      final gate = await loadOllamaDispatchRecoveryGate(
        ollamaDispatchJournalFile(folder),
      );
      expect(gate.pending.single.id, entry.id);
    });
  });
}
