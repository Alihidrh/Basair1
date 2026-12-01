// P8B2F-29: the pure readiness summary only lists gaps in SAVED state.
// Linux source test; it proves no readiness, no weights hash, no server contact.
import 'dart:io';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/ollama_send_readiness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final digest = 'sha256:${'a' * 64}';
  OllamaModelInfo info(String name) => OllamaModelInfo.fromJson({
    'name': name,
    'digest': digest,
    'size': 10,
    'details': <String, dynamic>{},
  });
  OllamaInventory inventory({
    String endpoint = 'http://127.0.0.1:11434',
    List<String> names = const ['m1'],
  }) => OllamaInventory(endpoint, '1', DateTime.utc(2026, 12, 1).toIso8601String(),
      [for (final n in names) info(n)]);
  AiEnvironment env({String storage = '/store', String? endpoint}) =>
      AiEnvironment(
        endpoint: endpoint ?? 'http://127.0.0.1:11434',
        ollamaStorage: storage,
      );
  List<OllamaSendGap> gaps({
    AiEnvironment? environment,
    OllamaInventory? inv,
    bool noInventory = false,
    String model = 'm1',
    int? pending = 0,
    String? error,
  }) => assessOllamaSendReadiness(
    environment: environment ?? env(),
    inventory: noInventory ? null : (inv ?? inventory()),
    model: model,
    pendingRecovery: pending,
    recoveryError: error,
  ).gaps;

  test('nothing is missing: no known gaps, which is not a readiness claim', () {
    final result = assessOllamaSendReadiness(
      environment: env(),
      inventory: inventory(),
      model: 'm1',
      pendingRecovery: 0,
    );
    expect(result.gaps, isEmpty);
    expect(result.hasKnownGaps, isFalse);
    expect(result.messages, isEmpty);
  });

  test('each missing piece is reported alone', () {
    expect(gaps(environment: env(storage: '')), [OllamaSendGap.storageUnset]);
    expect(gaps(environment: env(storage: '   ')), [OllamaSendGap.storageUnset]);
    expect(gaps(noInventory: true), [OllamaSendGap.noInventory]);
    expect(gaps(inv: inventory(endpoint: 'http://127.0.0.1:9999')),
        [OllamaSendGap.inventoryOtherEndpoint]);
    expect(gaps(model: 'absent'), [OllamaSendGap.modelNotRegistered]);
    expect(gaps(pending: 2), [OllamaSendGap.recoveryPending]);
    expect(gaps(pending: null), [OllamaSendGap.recoveryUnknown]);
    expect(gaps(error: 'x'), [OllamaSendGap.recoveryUnreadable]);
  });

  test('an unreadable journal is never read as clear, whatever the count', () {
    expect(gaps(pending: 0, error: 'x'), [OllamaSendGap.recoveryUnreadable]);
    expect(gaps(pending: null, error: 'x'), [OllamaSendGap.recoveryUnreadable]);
    expect(gaps(pending: 5, error: 'x'), [OllamaSendGap.recoveryUnreadable]);
  });

  test('endpoint comparison ignores host case and the default port only', () {
    expect(gaps(inv: inventory(endpoint: 'http://LOCALHOST:11434'),
        environment: env(endpoint: 'http://localhost:11434')), isEmpty);
    expect(gaps(inv: inventory(endpoint: 'http://localhost:11434'),
        environment: env(endpoint: 'http://localhost:11435')),
        [OllamaSendGap.inventoryOtherEndpoint]);
  });

  test('a model name must be registered exactly once, without prefix matching', () {
    expect(gaps(inv: inventory(names: ['m1', 'm10']), model: 'm1'), isEmpty);
    expect(gaps(inv: inventory(names: ['m10']), model: 'm1'),
        [OllamaSendGap.modelNotRegistered]);
    expect(gaps(inv: inventory(names: const []), model: 'm1'),
        [OllamaSendGap.modelNotRegistered]);
  });

  test('gaps accumulate in a stable order and stay immutable', () {
    final result = assessOllamaSendReadiness(
      environment: env(storage: ''),
      inventory: null,
      model: 'm1',
      pendingRecovery: 1,
    );
    expect(result.gaps, [
      OllamaSendGap.storageUnset,
      OllamaSendGap.noInventory,
      OllamaSendGap.recoveryPending,
    ]);
    expect(result.messages, hasLength(3));
    expect(() => result.gaps.add(OllamaSendGap.noInventory),
        throwsUnsupportedError);
  });

  test('messages carry no paths, digests, model text or journal detail', () {
    final result = assessOllamaSendReadiness(
      environment: env(storage: '/PRIVATE/store'),
      inventory: inventory(endpoint: 'http://127.0.0.1:9999'),
      model: 'PRIVATE-model',
      pendingRecovery: null,
      recoveryError: 'PRIVATE journal detail',
    );
    final text = result.messages.join('\n');
    expect(text, isNot(contains('PRIVATE')));
    expect(text, isNot(contains(digest)));
    expect(text, isNot(contains('/store')));
    expect(result.gaps, contains(OllamaSendGap.modelNotRegistered));
  });

  test('the module does no I/O and imports nothing that could send', () {
    final raw = File('lib/ollama_send_readiness.dart').readAsStringSync();
    // Code only: documentation comments may name the journal without using it.
    final source = raw.replaceAll(RegExp(r'//.*'), '');
    final imports = RegExp(r"^import '([^']+)'", multiLine: true)
        .allMatches(raw)
        .map((m) => m.group(1))
        .toList();
    expect(imports, ['ai_environment.dart']);
    for (final forbidden in [
      'dart:io', 'HttpClient', 'Socket', 'File(', 'sendOllama',
      'Permit', 'journal', 'sqflite',
    ]) {
      expect(source.contains(forbidden), isFalse, reason: forbidden);
    }
  });
}
