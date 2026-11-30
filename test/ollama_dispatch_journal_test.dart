import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_journal.dart';

void main() {
  final body = utf8.encode('{"model":"fixture","prompt":"PRIVATE سؤال"}');
  final chat = 'basair-chat-runtime-v1:${'c' * 64}';
  final server = 'basair-ollama-declared-profile-v1:${'a' * 64}';
  late Directory root;
  late FileOllamaDispatchJournal journal;

  Future<OllamaDispatchJournalEntry> record({
    OllamaDispatchJournal? target,
    List<int>? bytes,
    int session = 7,
  }) => (target ?? journal).begin(
    sessionId: session,
    chatRuntimeIdentity: chat,
    serverIdentityId: server,
    endpoint: 'http://127.0.0.1:11434',
    model: 'fixture',
    wireBytes: bytes ?? body,
    targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
    clock: () => DateTime.utc(2026, 11, 30, 12),
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('basair-recovery-journal-');
    journal = FileOllamaDispatchJournal(File('${root.path}/dispatch.jsonl'));
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('begin writes one complete text-free line and lists it as pending', () async {
    final entry = await record();
    final text = await journal.file.readAsString();
    expect(text.endsWith('\n'), isTrue);
    expect(text.trim().split('\n'), hasLength(1));
    expect(text, isNot(contains('PRIVATE')));
    expect(text, isNot(contains('prompt')));
    final row = jsonDecode(text.trim()) as Map<String, dynamic>;
    expect(row['v'], 1);
    expect(row['event'], 'begin');
    expect(row['id'], entry.id);
    expect(row['session'], 7);
    expect(row['chat'], chat);
    expect(row['server'], server);
    expect(row['endpoint'], 'http://127.0.0.1:11434');
    expect(row['model'], 'fixture');
    expect(row['sha256'], sha256.convert(body).toString());
    expect(row['bytes'], body.length);
    expect(row['uri'], 'http://127.0.0.1:11434/api/generate');
    expect(row['at'], DateTime.utc(2026, 11, 30, 12).toIso8601String());
    final pending = await journal.pendingDispatches();
    expect(pending, hasLength(1));
    expect(pending.single.id, entry.id);
    expect(pending.single.state, OllamaDispatchJournalState.dispatching);
  });

  test('a new instance on the same file recovers the pending dispatch', () async {
    final entry = await record();
    final reopened = FileOllamaDispatchJournal(journal.file);
    final pending = await reopened.pendingDispatches();
    expect(pending.single.id, entry.id);
    expect(pending.single.chatRuntimeIdentity, chat);
    expect(pending.single.serverIdentityId, server);
    expect(
      pending.single.bodySha256,
      sha256.convert(body).toString(),
    );
  });

  test('confirmed and aborted outcomes clear the pending entry', () async {
    final confirmed = await record();
    final aborted = await record(bytes: utf8.encode('{"x":1}'));
    await journal.settle(confirmed, OllamaDispatchOutcome.confirmed);
    await journal.settle(aborted, OllamaDispatchOutcome.aborted);
    expect(await journal.pendingDispatches(), isEmpty);
  });

  test('an uncertain outcome stays pending for independent recovery', () async {
    final entry = await record();
    await journal.settle(entry, OllamaDispatchOutcome.uncertain);
    final pending = await journal.pendingDispatches();
    expect(pending.single.id, entry.id);
    expect(pending.single.state, OllamaDispatchJournalState.uncertain);
  });

  test('a missing journal file has no pending entries', () async {
    final missing = FileOllamaDispatchJournal(
      File('${root.path}/nested/none.jsonl'),
    );
    expect(await missing.pendingDispatches(), isEmpty);
  });

  test('a torn trailing line is ignored but malformed complete lines fail', () async {
    final entry = await record();
    await journal.file.writeAsString(
      '{"v":1,"event":"outcome"',
      mode: FileMode.append,
    );
    final pending = await journal.pendingDispatches();
    expect(pending.single.id, entry.id);

    final bad = File('${root.path}/bad.jsonl')..writeAsStringSync('{"v":1}\n');
    await expectLater(
      FileOllamaDispatchJournal(bad).pendingDispatches(),
      throwsFormatException,
    );
    final orphan = File('${root.path}/orphan.jsonl')
      ..writeAsStringSync(
        '{"v":1,"event":"outcome","id":"${'0' * 32}",'
        '"outcome":"confirmed","at":"2026-11-30T00:00:00.000Z"}\n',
      );
    await expectLater(
      FileOllamaDispatchJournal(orphan).pendingDispatches(),
      throwsFormatException,
    );
  });

  test('begin creates parent directories and validates every field', () async {
    final nested = FileOllamaDispatchJournal(
      File('${root.path}/deep/a/b/dispatch.jsonl'),
    );
    final entry = await record(target: nested);
    expect(await nested.file.exists(), isTrue);
    expect(entry.bodyBytes, body.length);
    expect(entry.state, OllamaDispatchJournalState.dispatching);

    await expectLater(
      journal.begin(
        sessionId: 0,
        chatRuntimeIdentity: chat,
        serverIdentityId: server,
        endpoint: 'http://127.0.0.1:11434',
        model: 'fixture',
        wireBytes: body,
        targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
      ),
      throwsFormatException,
    );
    await expectLater(
      journal.begin(
        sessionId: 7,
        chatRuntimeIdentity: 'renamed',
        serverIdentityId: server,
        endpoint: 'http://127.0.0.1:11434',
        model: 'fixture',
        wireBytes: body,
        targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
      ),
      throwsFormatException,
    );
    await expectLater(
      journal.begin(
        sessionId: 7,
        chatRuntimeIdentity: chat,
        serverIdentityId: 'basair-ollama-declared-profile-v1:short',
        endpoint: 'http://127.0.0.1:11434',
        model: 'fixture',
        wireBytes: body,
        targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
      ),
      throwsFormatException,
    );
    await expectLater(
      journal.begin(
        sessionId: 7,
        chatRuntimeIdentity: chat,
        serverIdentityId: server,
        endpoint: 'http://127.0.0.1:11434',
        model: 'fixture',
        wireBytes: const [],
        targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
      ),
      throwsFormatException,
    );
    await expectLater(
      journal.begin(
        sessionId: 7,
        chatRuntimeIdentity: chat,
        serverIdentityId: server,
        endpoint: 'http://127.0.0.1:11434',
        model: 'fixture',
        wireBytes: body,
        targetUri: Uri.parse('http://127.0.0.1:11434/api/generate?x=1'),
      ),
      throwsFormatException,
    );
  });
}
