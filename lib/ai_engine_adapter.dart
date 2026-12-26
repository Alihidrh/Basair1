import 'ai_model_registry.dart';
import 'local_ai_engine.dart';

/// IA-03: engine-neutral adapter over generation / embedding / reranking.
///
/// The first (and for now only) adapter wraps the existing llama.cpp
/// [LocalAiEngine] without changing it: no new process, no new load path, no
/// new setting. An Ollama adapter is a possible later addition behind the same
/// interface; nothing here imports or depends on any Ollama code.
///
/// Honest limits (kept visible in the type, not hidden):
///  * [EngineAdapter.selectsModel] is false for llama.cpp: the engine binds
///    each role to its pinned bundle files, so a registry default does not yet
///    choose which weights run. [resolveEngine] only checks consistency.
///  * Capabilities are derived from what the wrapped backend really
///    implements, never from a table of model names.
enum EngineCapability { generate, stream, research, analyze, embed, rerank }

enum GenerationKind { chat, research, analysis }

class GenerationRequest {
  GenerationRequest(
    this.messages, {
    this.kind = GenerationKind.chat,
    this.maxTokens,
    this.onText,
    this.task,
  }) {
    if (messages.isEmpty) {
      throw ArgumentError('طلب التوليد بلا رسائل');
    }
    if (maxTokens != null && maxTokens! <= 0) {
      throw ArgumentError('حد رموز التوليد يجب أن يكون موجبًا');
    }
  }
  final List<Map<String, String>> messages;
  final GenerationKind kind;
  final ModelTask? task;

  /// `null` keeps the wrapped engine's own default for that kind.
  final int? maxTokens;
  final void Function(String text)? onText;
}

class GenerationOutput {
  const GenerationOutput(this.text, {required this.streamed});
  final String text;

  /// True only if the engine really streamed partial text to `onText`.
  final bool streamed;
}

/// The capability needed is not provided by this adapter. Never a silent
/// downgrade to another model or engine.
class EngineUnsupported implements Exception {
  const EngineUnsupported(this.capability, this.engineId);
  final EngineCapability capability;
  final String engineId;
  @override
  String toString() =>
      'المحرك $engineId لا يوفّر القدرة المطلوبة: ${capability.name}';
}

abstract interface class EngineAdapter {
  String get engineId;
  Set<EngineCapability> get capabilities;

  /// Whether a registry entry can choose which weights this engine runs.
  bool get selectsModel;
  Future<GenerationOutput> generate(GenerationRequest request);
  Future<List<List<double>>> embed(List<String> texts);

  /// Scores refer to the original `documents` indices, best first.
  Future<List<AiRank>> rerank(String query, List<String> documents);
  void cancel();
  Future<void> stop();
}

/// Existing adapters can select an actual registry role when this boundary is
/// implemented. Merely declaring tasks never makes selectsModel true.
abstract interface class AiAssignedTaskBackend {
  Future<void> prepareTask(String question,String mode);
  Future<void> selectTask(ModelTask task);
  Future<GenerationOutput> generateTask(ModelTask task,GenerationRequest request);
}
/// The only exception to a generic external-provider denial is the current,
/// explicitly granted private Algomary role lease. Implementations must check
/// the actual entry and task against that lease, never merely a provider name.
abstract interface class AuthorizedPrivateRoleAdapter {
  bool authorizesPrivateRole(ModelEntry entry, ModelTask task);
}
bool permitsAuthorizedPrivateRole(ModelEntry entry,ModelTask task,EngineAdapter? adapter) =>
  entry.external&&entry.engine==engineExternal&&entry.providerRef=='algomary-verified-roles-v1'&&
  adapter is AuthorizedPrivateRoleAdapter&&
  (adapter as AuthorizedPrivateRoleAdapter).authorizesPrivateRole(entry,task);

abstract interface class EngineTokenBudgetAdapter {
  AiTokenBudgetBackend get tokens;
}

/// Wraps any backend built from the existing engine interfaces. Capabilities
/// follow the interfaces the wrapped object actually implements, so a fake or
/// a reduced backend reports exactly what it can do.
class LlamaCppAdapter implements EngineAdapter {
  LlamaCppAdapter(this.backend);
  final AiBackend backend;

  @override
  String get engineId => engineLlamaCpp;

  @override
  bool get selectsModel => backend is AiAssignedTaskBackend;

  @override
  Set<EngineCapability> get capabilities => {
    EngineCapability.generate,
    if (backend is AiStreamingBackend) EngineCapability.stream,
    if (backend is AiResearchBackend) EngineCapability.research,
    if (backend is AiAnalysisBackend) EngineCapability.analyze,
    EngineCapability.embed,
    if (backend is AiRerankBackend) EngineCapability.rerank,
  };

  @override
  Future<GenerationOutput> generate(GenerationRequest request) async {
    final b = backend;
    if(b is AiAssignedTaskBackend)return (b as AiAssignedTaskBackend).generateTask(request.task??switch(request.kind){GenerationKind.chat=>ModelTask.chat,GenerationKind.research=>ModelTask.read,GenerationKind.analysis=>ModelTask.analyze},request);
    switch (request.kind) {
      case GenerationKind.chat:
        final max = request.maxTokens;
        if (request.onText != null && b is AiStreamingBackend) {
          final streaming = b as AiStreamingBackend;
          final text = max == null
              ? await streaming.completeStreaming(
                  request.messages,
                  onText: request.onText,
                )
              : await streaming.completeStreaming(
                  request.messages,
                  maxTokens: max,
                  onText: request.onText,
                );
          return GenerationOutput(text, streamed: true);
        }
        final text = max == null
            ? await b.complete(request.messages)
            : await b.complete(request.messages, maxTokens: max);
        // Not streamed: report the final text once, never claim streaming.
        request.onText?.call(text);
        return GenerationOutput(text, streamed: false);
      case GenerationKind.research:
        if (b is! AiResearchBackend) {
          throw EngineUnsupported(EngineCapability.research, engineId);
        }
        final research = b as AiResearchBackend;
        final max = request.maxTokens;
        final text = max == null
            ? await research.completeResearch(
                request.messages,
                onText: request.onText,
              )
            : await research.completeResearch(
                request.messages,
                maxTokens: max,
                onText: request.onText,
              );
        return GenerationOutput(text, streamed: request.onText != null);
      case GenerationKind.analysis:
        if (b is! AiAnalysisBackend) {
          throw EngineUnsupported(EngineCapability.analyze, engineId);
        }
        final analysis = b as AiAnalysisBackend;
        final max = request.maxTokens;
        final text = max == null
            ? await analysis.completeAnalysis(
                request.messages,
                onText: request.onText,
              )
            : await analysis.completeAnalysis(
                request.messages,
                maxTokens: max,
                onText: request.onText,
              );
        return GenerationOutput(text, streamed: request.onText != null);
    }
  }

  @override
  Future<List<List<double>>> embed(List<String> texts) async {
    if (texts.isEmpty) return const [];
    final b = backend;
    if (b is AiBatchBackend) return (b as AiBatchBackend).embedMany(texts);
    // Sequential fallback keeps order and fails as a whole, never partially.
    final out = <List<double>>[];
    for (final t in texts) {
      out.add(await backend.embed(t));
    }
    return out;
  }

  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) async {
    final b = backend;
    if (b is! AiRerankBackend) {
      throw EngineUnsupported(EngineCapability.rerank, engineId);
    }
    return (b as AiRerankBackend).rerank(query, documents);
  }

  @override
  void cancel() => backend.cancel();

  @override
  Future<void> stop() => backend.stop();
}

/// Maps a task onto the capability an adapter must have.
EngineCapability capabilityForTask(ModelTask task) => switch (task) {
  ModelTask.chat ||
  ModelTask.classify ||
  ModelTask.review || ModelTask.plan || ModelTask.query || ModelTask.gap || ModelTask.write || ModelTask.correct || ModelTask.languageCheck => EngineCapability.generate,
  ModelTask.read || ModelTask.extract => EngineCapability.research,
  ModelTask.analyze || ModelTask.synthesize => EngineCapability.analyze,
  ModelTask.embedding => EngineCapability.embed,
  ModelTask.rerank => EngineCapability.rerank,
};

enum EngineResolutionFailure {
  noDefault,
  noAdapter,
  unsupported,
  indexMismatch,
}

class EngineResolution {
  const EngineResolution._(this.entry, this.adapter, this.failure, this.reason);
  const EngineResolution.ok(ModelEntry entry, EngineAdapter adapter)
    : this._(entry, adapter, null, '');
  const EngineResolution.failed(EngineResolutionFailure failure, String reason)
    : this._(null, null, failure, reason);
  final ModelEntry? entry;
  final EngineAdapter? adapter;
  final EngineResolutionFailure? failure;
  final String reason;
  bool get ok => failure == null;
}

/// Pure resolver: registry default for [task] → adapter registered for that
/// entry's engine. It never falls back to another model, another engine or an
/// external provider, and never loads anything.
///
/// [activeIndexId] (embedding only) refuses a default whose index identity
/// differs from the live vector index (T14).
EngineResolution resolveEngine(
  ModelRegistry registry,
  ModelTask task,
  Map<String, EngineAdapter> adapters, {
  String? activeIndexId,
}) {
  final entry = registry.defaultFor(task);
  if (entry == null) {
    return const EngineResolution.failed(
      EngineResolutionFailure.noDefault,
      'لا نموذج افتراضي صالح لهذه المهمة في السجل',
    );
  }
  final adapter = adapters[entry.engine];
  if (adapter == null) {
    return EngineResolution.failed(
      EngineResolutionFailure.noAdapter,
      'لا محوّل مسجل للمحرك ${entry.engine}',
    );
  }
  final need = capabilityForTask(task);
  if (!adapter.capabilities.contains(need)) {
    return EngineResolution.failed(
      EngineResolutionFailure.unsupported,
      'المحرك ${adapter.engineId} لا يوفّر ${need.name}',
    );
  }
  if (task == ModelTask.embedding &&
      activeIndexId != null &&
      entry.indexId != activeIndexId) {
    return const EngineResolution.failed(
      EngineResolutionFailure.indexMismatch,
      'هوية فهرس نموذج التضمين تختلف عن الفهرس الحالي',
    );
  }
  return EngineResolution.ok(entry, adapter);
}
