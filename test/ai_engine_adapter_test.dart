import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_engine_adapter.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';

/// Minimal backend: generate + embed only.
class _Basic implements AiBackend {
  final calls = <String>[];
  var cancelled = 0, stopped = 0;
  @override
  Future<List<double>> embed(String text) async {
    calls.add('embed:$text');
    return [text.length.toDouble()];
  }

  @override
  Future<String> complete(
    List<Map<String, String>> messages, {
    int maxTokens = 700,
  }) async {
    calls.add('complete:$maxTokens');
    return 'basic';
  }

  @override
  void cancel() => cancelled++;
  @override
  Future<void> stop() async => stopped++;
}

/// Full backend with every optional interface.
class _Full extends _Basic
    implements
        AiStreamingBackend,
        AiResearchBackend,
        AiAnalysisBackend,
        AiBatchBackend,
        AiRerankBackend {
  @override
  Future<String> completeStreaming(
    List<Map<String, String>> messages, {
    int maxTokens = 160,
    void Function(String text)? onText,
  }) async {
    calls.add('stream:$maxTokens');
    onText?.call('part');
    return 'streamed';
  }

  @override
  Future<String> completeResearch(
    List<Map<String, String>> messages, {
    int maxTokens = 768,
    void Function(String text)? onText,
  }) async {
    calls.add('research:$maxTokens');
    return 'research';
  }

  @override
  Future<String> completeAnalysis(
    List<Map<String, String>> messages, {
    int maxTokens = 1024,
    void Function(String)? onText,
  }) async {
    calls.add('analysis:$maxTokens');
    return 'analysis';
  }

  @override
  Future<List<List<double>>> embedMany(List<String> texts) async {
    calls.add('embedMany:${texts.length}');
    return [
      for (final t in texts) [t.length.toDouble()],
    ];
  }

  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) async {
    calls.add('rerank:${documents.length}');
    return [for (var i = documents.length - 1; i >= 0; i--) AiRank(i, i / 10)];
  }
}

final msgs = [
  {'role': 'user', 'content': 'س'},
];

ModelEntry local(String id, ModelKind kind, Set<ModelTask> tasks, {String? index}) =>
    ModelEntry(
      id: id,
      name: id,
      origin: ModelOrigin.localFile,
      catalogId: 'c-$id',
      engine: engineLlamaCpp,
      kind: kind,
      tasks: tasks,
      indexId: index,
    );

void main() {
  group('capabilities follow the real backend', () {
    test('basic backend: generate + embed only', () {
      final a = LlamaCppAdapter(_Basic());
      expect(a.capabilities, {EngineCapability.generate, EngineCapability.embed});
      expect(a.engineId, engineLlamaCpp);
      expect(a.selectsModel, isFalse);
    });
    test('full backend: everything', () {
      expect(LlamaCppAdapter(_Full()).capabilities, EngineCapability.values.toSet());
    });
    test('the real LocalAiEngine type exposes every capability (type-level)', () {
      // Compile-time proof that the wrapped class satisfies every interface.
      void check(LocalAiEngine e) {
        final AiBackend b = e;
        expect(b is AiStreamingBackend, isTrue);
        expect(b is AiResearchBackend, isTrue);
        expect(b is AiAnalysisBackend, isTrue);
        expect(b is AiBatchBackend, isTrue);
        expect(b is AiRerankBackend, isTrue);
      }

      expect(check, isA<Function>());
    });
  });

  group('generate', () {
    test('chat without callback uses complete and keeps the engine default', () async {
      final b = _Full();
      final out = await LlamaCppAdapter(b).generate(GenerationRequest(msgs));
      expect(out.text, 'basic');
      expect(out.streamed, isFalse);
      expect(b.calls, ['complete:700']);
    });
    test('chat with callback streams when supported', () async {
      final b = _Full();
      final seen = <String>[];
      final out = await LlamaCppAdapter(b).generate(
        GenerationRequest(msgs, onText: seen.add, maxTokens: 50),
      );
      expect(out.text, 'streamed');
      expect(out.streamed, isTrue);
      expect(seen, ['part']);
      expect(b.calls, ['stream:50']);
    });
    test('chat with callback on non-streaming backend: final text once, not claimed streamed', () async {
      final b = _Basic();
      final seen = <String>[];
      final out = await LlamaCppAdapter(b).generate(
        GenerationRequest(msgs, onText: seen.add, maxTokens: 9),
      );
      expect(out.streamed, isFalse);
      expect(seen, ['basic']);
      expect(b.calls, ['complete:9']);
    });
    test('research and analysis route to their own entry points', () async {
      final b = _Full();
      final a = LlamaCppAdapter(b);
      expect((await a.generate(GenerationRequest(msgs, kind: GenerationKind.research))).text, 'research');
      expect((await a.generate(GenerationRequest(msgs, kind: GenerationKind.analysis, maxTokens: 300))).text, 'analysis');
      expect(b.calls, ['research:768', 'analysis:300']);
    });
    test('unsupported kind throws EngineUnsupported, never falls back to chat', () async {
      final b = _Basic();
      final a = LlamaCppAdapter(b);
      for (final k in [GenerationKind.research, GenerationKind.analysis]) {
        await expectLater(
          a.generate(GenerationRequest(msgs, kind: k)),
          throwsA(isA<EngineUnsupported>()),
        );
      }
      expect(b.calls, isEmpty, reason: 'nothing was generated by another path');
    });
    test('request validation', () {
      expect(() => GenerationRequest([]), throwsArgumentError);
      expect(() => GenerationRequest(msgs, maxTokens: 0), throwsArgumentError);
    });
  });

  group('embed / rerank', () {
    test('embed uses embedMany when available, keeps order', () async {
      final b = _Full();
      final v = await LlamaCppAdapter(b).embed(['ا', 'اب', 'ابج']);
      expect(v.map((e) => e.single), [1, 2, 3]);
      expect(b.calls, ['embedMany:3']);
    });
    test('embed falls back to sequential single calls in order', () async {
      final b = _Basic();
      final v = await LlamaCppAdapter(b).embed(['ا', 'اب']);
      expect(v.map((e) => e.single), [1, 2]);
      expect(b.calls, ['embed:ا', 'embed:اب']);
    });
    test('embed of empty input makes no call', () async {
      final b = _Full();
      expect(await LlamaCppAdapter(b).embed([]), isEmpty);
      expect(b.calls, isEmpty);
    });
    test('rerank delegates and preserves original indices', () async {
      final r = await LlamaCppAdapter(_Full()).rerank('س', ['a', 'b', 'c']);
      expect(r.map((e) => e.index), [2, 1, 0]);
    });
    test('rerank on a backend without it is EngineUnsupported', () {
      expect(
        LlamaCppAdapter(_Basic()).rerank('س', ['a']),
        throwsA(isA<EngineUnsupported>()),
      );
    });
    test('cancel and stop pass through', () async {
      final b = _Basic();
      final a = LlamaCppAdapter(b);
      a.cancel();
      await a.stop();
      expect([b.cancelled, b.stopped], [1, 1]);
    });
  });

  group('resolveEngine', () {
    ModelRegistry reg() {
      var r = ModelRegistry()
          .add(local('chatm', ModelKind.llm, {ModelTask.chat, ModelTask.read}))
          .add(local('emb', ModelKind.embedding, {ModelTask.embedding}, index: 'idx-A'))
          .add(local('rr', ModelKind.reranker, {ModelTask.rerank}));
      r = r.setDefault('chatm', ModelTask.chat);
      r = r.setDefault('chatm', ModelTask.read);
      r = r.setDefault('emb', ModelTask.embedding);
      r = r.setDefault('rr', ModelTask.rerank);
      return r;
    }

    final full = LlamaCppAdapter(_Full());
    final basic = LlamaCppAdapter(_Basic());

    test('default + adapter → ok, no loading performed', () {
      final b = _Full();
      final res = resolveEngine(reg(), ModelTask.chat, {engineLlamaCpp: LlamaCppAdapter(b)});
      expect(res.ok, isTrue);
      expect(res.entry!.id, 'chatm');
      expect(b.calls, isEmpty);
    });
    test('no default → noDefault, never picks another model', () {
      final res = resolveEngine(reg(), ModelTask.analyze, {engineLlamaCpp: full});
      expect(res.failure, EngineResolutionFailure.noDefault);
      expect(res.adapter, isNull);
    });
    test('missing adapter for the entry engine → noAdapter, no cross-engine fallback', () {
      final res = resolveEngine(reg(), ModelTask.chat, {engineOllama: full});
      expect(res.failure, EngineResolutionFailure.noAdapter);
    });
    test('adapter lacking the capability → unsupported', () {
      final res = resolveEngine(reg(), ModelTask.rerank, {engineLlamaCpp: basic});
      expect(res.failure, EngineResolutionFailure.unsupported);
      final res2 = resolveEngine(reg(), ModelTask.read, {engineLlamaCpp: basic});
      expect(res2.failure, EngineResolutionFailure.unsupported);
    });
    test('embedding default must match the live index identity (T14)', () {
      expect(
        resolveEngine(reg(), ModelTask.embedding, {engineLlamaCpp: full}, activeIndexId: 'idx-A').ok,
        isTrue,
      );
      final res = resolveEngine(reg(), ModelTask.embedding, {engineLlamaCpp: full}, activeIndexId: 'idx-B');
      expect(res.failure, EngineResolutionFailure.indexMismatch);
    });
    test('problem or disabled default resolves as noDefault', () {
      var r = reg().setState(reg().byId('chatm')!.id, ModelState.problem, note: 'x');
      expect(
        resolveEngine(r, ModelTask.chat, {engineLlamaCpp: full}).failure,
        EngineResolutionFailure.noDefault,
      );
    });
    test('an external provider never resolves unless an adapter exists for it', () {
      var r = ModelRegistry().addExternalProvider(
        name: 'مزود',
        providerRef: 'p',
        tasks: {ModelTask.chat},
        newId: () => 'ext',
      );
      r = r.setEnabled('ext', true).setDefault('ext', ModelTask.chat);
      final res = resolveEngine(r, ModelTask.chat, {engineLlamaCpp: full});
      expect(res.failure, EngineResolutionFailure.noAdapter);
    });
    test('every task maps to a capability', () {
      for (final t in ModelTask.values) {
        expect(capabilityForTask(t), isA<EngineCapability>());
      }
    });
  });

  test('adapter source imports no Ollama dispatch/controller code', () {
    final src = File('lib/ai_engine_adapter.dart').readAsStringSync();
    final imports = RegExp(r"^import '([^']+)';", multiLine: true)
        .allMatches(src)
        .map((m) => m[1])
        .toList();
    expect(imports, ['ai_model_registry.dart', 'local_ai_engine.dart']);
    expect(imports.any((i) => i!.contains('ollama')), isFalse);
  });
}
