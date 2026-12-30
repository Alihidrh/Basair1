import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_generic_activation.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_run_profile.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';

void main() {
  test('assigned pinned Jais retains reviewed reasoning flags, not by filename', () {
    final path = p.join(Directory.systemTemp.path, 'Jais-3-7B-Q4_K_M.gguf');
    AiGenericChatBinding binding(WeightPart part) => AiGenericChatBinding.create(
      paths: [path],
      identity: WeightIdentity([part], DateTime.utc(2026)),
      registryId: 'test-catalog-entry',
    );
    final pinned = binding(const WeightPart(jaisModelBytes, jaisModelSha256));
    final other = binding(WeightPart(jaisModelBytes, List.filled(64, 'b').join()));
    expect(pinned.identity.id, 'basair-weights-v1:6a6cb7f40ed0890fd0056f64caa3825bb75d1df3e8c95f73466dec67db4c7136');
    final engine = LocalAiEngine(
      directory: Directory.systemTemp,
      options: const AiOptions(chatModel: 'generic', gpuLayers: 0),
    );
    engine.configureExecutionBindings(roles: {'chat': pinned});
    final args = engine.arguments('chat', 12345, path, false);
    expect(args, contains('--jinja'));
    expect(args[args.indexOf('--reasoning-budget') + 1], '256');
    expect(args[args.indexOf('--reasoning-format') + 1], 'deepseek');
    engine.configureExecutionBindings(roles: {'chat': other});
    final otherArgs = engine.arguments('chat', 12345, path, false);
    expect(otherArgs, isNot(contains('--reasoning-budget')));
    expect(otherArgs, isNot(contains('--reasoning-format')));
  });

  test('local role profile uses available threads without changing stored setting', () {
    final profile = AiRunProfile.defaults['balanced']!;
    const requested = AiOptions(profile: 'balanced', threads: 32);
    expect(profile.apply(requested, processors: 8).effectiveThreads, 8);
    expect(requested.threads, 32);
    expect(profile.threadCount(8, manual: 4), 4);
    expect(profile.threadCount(8), 7);
    expect(profile.threadCount(null, manual: 32), 32);
  });

  test('only completed visible text is returned; reasoning count is diagnostic', () async {
    final bytes = utf8.encode(
      'data: {"choices":[{"delta":{"reasoning_content":"private"}}]}\n\n'
      'data: {"choices":[{"delta":{"content":"جواب"}}]}\n\n'
      'data: [DONE]\n\n',
    );
    final visible = <String>[];
    var size = 0;
    final answer = await readAiSse(
      Stream.value(bytes),
      firstTokenTimeout: const Duration(seconds: 1),
      idleTimeout: const Duration(seconds: 1),
      onText: visible.add,
      onReasoningProgress: (n) { size += n; },
    );
    expect(answer, 'جواب');
    expect(visible, ['جواب']);
    expect(size, 7);
  });

  test('first-text timeout names actual execution and explicit alternate engine', () {
    final error = localFirstTextTimeout(
      elapsedSeconds: 600,
      context: 4096,
      threads: 8,
      reasoningCharacters: 100,
      duration: const Duration(minutes: 10),
    );
    expect(error.message, contains('4096'));
    expect(error.message, contains('الخيوط 8'));
    expect(error.message, contains('استدلال داخلي دون جواب'));
    expect(error.message, contains('خادم الغماري الداخلي المتحقق صراحة'));
    expect(error.duration, const Duration(minutes: 10));
  });
}
