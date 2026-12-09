import 'dart:async';
import 'dart:io';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_engine_adapter.dart';
import 'ai_execution.dart' show executionHash;
import 'ai_execution_event.dart';
import 'ai_generic_activation.dart';
import 'ai_model_catalog.dart';
import 'ai_model_identity.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'ai_question_plan.dart' show ruleBasedPlan;
import 'ai_rerank_cache.dart';
import 'ai_resource_manager.dart';
import 'ai_run_profile.dart';
import 'local_ai_engine.dart';
import 'local_ai_options.dart';
import 'local_ai_store.dart';

/// IA-02/03/05/22 execution facade over the EXISTING LocalAiEngine. It does not
/// implement another reader, orchestrator, generator, verifier or evaluator.
class AiRoleRuntime
    implements
        AiBackend,
        AiStreamingBackend,
        AiResearchBackend,
        AiAnalysisBackend,
        AiBatchBackend,
        AiRerankBackend,
        AiTokenBudgetBackend,
        AiChatRuntimeBackend,
        AiResearchRuntimeBackend,
        ExecutionTelemetryBackend,
        ExecutionIdentityBackend,
        AiAssignedTaskBackend,
        RerankCacheBackend {
  AiRoleRuntime({
    required this.store,
    required this.primary,
    ResourceProbe? probe,
    Future<GgufHeader> Function(File)? headerReader,
  }) : probe = probe ?? SystemResourceProbe(),
       headerReader = headerReader ?? inspectGguf;
  final LocalAiStore store;
  Database get db => store.db;
  final LocalAiEngine primary;
  final ResourceProbe probe;
  final Future<GgufHeader> Function(File) headerReader;
  final _telemetry = StreamController<Map<String, Object?>>.broadcast(
    sync: true,
  );
  StreamSubscription<Map<String, Object?>>? _subscription;
  @override
  Stream<Map<String, Object?>> get executionTelemetry => _telemetry.stream;
  void _event(String type, Map<String, Object?> data) {
    if (!_telemetry.isClosed) _telemetry.add({'type': type, ...data});
  }

  ModelRegistry registry = ModelRegistry();
  OperationSettings settings = OperationSettings();
  OperationPlan? operation;
  ModelCatalog? catalog;
  late ResourceSnapshot snapshot;
  AiRunProfile profile = AiRunProfile.defaults['fast']!;
  RuntimeResourceScheduler? scheduler;
  final _bindings = <String, AiGenericChatBinding>{};
  final _headers = <String, GgufHeader>{};
  final _incompatible = <String, String>{};
  final _resident = <String, ModelEntry>{};
  ModelTask selectedTask = ModelTask.chat;
  String questionKind = 'chat', _mode = 'chat';
  bool _prepared = false,
      _closed = false,
      _hasVectors = false,
      _dispatchBusy = false;
  int _epoch = 0;
  @override
  bool get rerankAllowed =>
      profile.reranker == 'enabled' && primary.options.reranking;
  @override
  late final RerankBatchCache rerankBatchCache = RerankBatchCache(db);
  void _check(int epoch) {
    if (_closed || epoch != _epoch) throw AiCancelled();
  }

  List<ModelTask> get _needed => switch (_mode) {
    'free' || 'chat' => [ModelTask.chat],
    'semantic' => [],
    _ => [
      ModelTask.plan,
      ModelTask.read,
      ModelTask.query,
      ModelTask.analyze,
      ModelTask.synthesize,
      ModelTask.write,
      ModelTask.review,
      ModelTask.correct,
    ],
  };
  Map<String, EngineAdapter> get adapters => {
    engineLlamaCpp: LlamaCppAdapter(this),
    for (final e in registry.entries)
      if (e.engine == engineLlamaCpp && !e.external)
        'model:${e.id}': _BoundRoleAdapter(this, e),
  };

  @override
  Future<void> prepareTask(String question, String mode) async {
    if (_closed) throw AiCancelled();
    if (_dispatchBusy) {
      throw StateError('لا يمكن تغيير خطة الأدوار أثناء الاستدلال');
    }
    final epoch = _epoch;
    _mode = mode;
    _prepared = false;
    _bindings.clear();
    _headers.clear();
    _incompatible.clear();
    _resident.clear();
    _subscription ??= primary.executionTelemetry.listen(
      (event) => _event(event['type'] as String, {
        ...event,
        'requestedTask': selectedTask.name,
      }),
    );
    registry = await ModelRegistryStore(db).load();
    settings = await OperationSettingsStore(db).load();
    catalog = await ModelCatalogStore(db).load();
    snapshot = await probe.read();
    _check(epoch);
    profile =
        (await RunProfileStore(db).load())[primary.options.profile] ??
        AiRunProfile.defaults['fast']!;
    final plan = ruleBasedPlan(question);
    questionKind =
        '$mode:${plan.axes.length > 1 ? 'multiple_axes' : 'single_axis'}';
    _hasVectors = mode != 'free' && (await store.counts()).chunks > 0;
    for (final e in registry.entries) {
      if (e.external || e.engine != engineLlamaCpp) {
        _incompatible[e.id] =
            'لا محول تنفيذ محلي لهذا المحرك؛ لا إرسال خارجي ضمن هذا المسار';
        continue;
      }
      final model = catalog!.models
          .where((m) => m.id == e.catalogId)
          .firstOrNull;
      if (model == null ||
          !model.complete ||
          model.identity == null ||
          e.weightId != model.identity!.id) {
        _incompatible[e.id] =
            'هوية الكتالوج/الأجزاء لا تطابق التسجيل؛ أعد التحقق';
        continue;
      }
      try {
        final header = await headerReader(File(model.paths.first));
        _check(epoch);
        if (header.architecture.isEmpty) {
          throw const FormatException('معمارية GGUF غير متاحة');
        }
        if (model.header.architecture.isNotEmpty &&
            model.header.architecture != header.architecture) {
          throw const FormatException('معمارية الترويسة تغيرت');
        }
        if (model.metadata['general.file_type'] != null &&
            model.metadata['general.file_type'] !=
                header.values['general.file_type']) {
          throw const FormatException('إعلان تكميم الأوزان تغير');
        }
        _headers[e.id] = header;
        _bindings[e.id] = AiGenericChatBinding.create(
          paths: model.paths,
          identity: model.identity!,
          registryId: e.id,
        );
      } on AiCancelled {
        rethrow;
      } catch (error) {
        _incompatible[e.id] = 'فحص بيانات الأوزان رفض الإسناد: $error';
      }
    }
    _resolve();
    _configure();
    _prepared = true;
    scheduler = RuntimeResourceScheduler(
      probe: probe,
      options: primary.options,
      onEvent: _event,
      measurementKey: (entry, hardware) => executionHash({
        'machine': executionHash(Platform.localHostname),
        'os': Platform.operatingSystem,
        'ram': hardware.totalRamBytes,
        'vram': hardware.totalVramBytes,
        'cpu': hardware.cpuThreads,
        'weights': entry.weightId,
        'runtime': _configuration,
        'modelOptions': _options(entry).toJson(),
      }),
    );
  }

  String get _configuration => executionHash({
    'profile': profile.toJson(),
    'options': primary.options.toJson(),
  });
  void _resolve() {
    final identities = primary.verifiedRuntimeFiles;
    final modern = primary.enginePath(
      'chat',
      primary.acceleration == 'gpu' ? 'vulkan' : 'cpu',
    );
    operation = resolveOperation(
      registry,
      settings,
      activeIndexId: semanticModelId,
      routing: RoutingContext(
        questionKind: questionKind,
        configurationIdentity: _configuration,
        engineIdentities: identities[modern] == null
            ? {}
            : {engineLlamaCpp: identities[modern]!},
        compatibility: _incompatible,
        availableRamBytes: snapshot.availRamBytes,
      ),
    );
  }

  void _configure() {
    final models = <String, AiGenericChatBinding>{},
        roles = <String, AiGenericChatBinding>{};
    for (final task in _needed) {
      final e = operation?.of(task).entry;
      if (e != null && _bindings[e.id] != null) models[e.id] = _bindings[e.id]!;
    }
    final writer = operation
        ?.of(
          _mode == 'chat' || _mode == 'free' ? ModelTask.chat : ModelTask.write,
        )
        .entry;
    if (writer != null && _bindings[writer.id] != null) {
      roles['chat'] = _bindings[writer.id]!;
    }
    if (rerankAllowed) {
      final e = operation?.of(ModelTask.rerank).entry;
      if (e != null && _bindings[e.id] != null) {
        roles['reranker'] = _bindings[e.id]!;
        models[e.id] = _bindings[e.id]!;
      }
    }
    if (_hasVectors) {
      final e = operation?.of(ModelTask.embedding).entry;
      if (e != null) {
        final expected = WeightIdentity([
          const WeightPart(
            639150592,
            '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439',
          ),
        ], DateTime.utc(2026)).id;
        if (e.indexId != semanticModelId || e.weightId != expected) {
          throw const FormatException(
            'إسناد التضمين يغير هوية الأوزان المرتبطة بالفهرس الحالي؛ مرفوض',
          );
        }
        if (_bindings[e.id] != null) {
          roles['embedding'] = _bindings[e.id]!;
          models[e.id] = _bindings[e.id]!;
        }
      }
    }
    primary.configureExecutionBindings(
      roles: roles,
      models: models,
      preparationRoles: [
        if (_mode != 'semantic') 'chat',
        if (_hasVectors) 'embedding',
        if (rerankAllowed) 'reranker',
      ],
    );
  }

  AiOptions _options(ModelEntry entry) => profile.apply(
    AiOptions.fromJson({...primary.options.toJson(), 'chatModel': 'generic'}),
    processors: snapshot.cpuThreads,
    modelContext: entry.contextLength ?? _headers[entry.id]?.context,
  );
  ModelEntry? _entry(ModelTask task) {
    final a = operation?.of(task);
    if (a?.entry != null && _bindings[a!.entry!.id] != null) return a.entry;
    // Empty legacy setup retains the existing activated binding in AUTO only.
    // An explicit manual/single choice never falls back to a different model.
    if (settings.mode == AiOperationMode.auto &&
        registry.entries.where((e) => e.kind == ModelKind.llm).isEmpty) {
      return null;
    }
    throw StateError('تعذر إسناد ${task.name}: ${a?.reason ?? 'لا خطة'}');
  }

  @override
  Future<void> selectTask(ModelTask task) async {
    if (_dispatchBusy && selectedTask != task) {
      throw StateError('دور آخر قيد التنفيذ؛ لا تغيير لهوية الاستدعاء الجاري');
    }
    _publishTask(task);
  }

  void _publishTask(ModelTask task) {
    selectedTask = task;
    _event('role_selected', {
      'requestedTask': task.name,
      'requestedRegistryId': operation?.of(task).entry?.id,
      'expectedWeightsIdentity': operation?.of(task).entry?.weightId,
      'actualExecutionProven': false,
    });
  }

  Future<T> _with<T>(
    ModelTask task,
    Future<T> Function(LocalAiEngine) action, {
    ModelEntry? bound,
    bool primaryFallback = false,
  }) async {
    if (_dispatchBusy) {
      throw StateError(
        'استدعاء دور آخر قيد التنفيذ؛ المحرك لا يسمح بتحميل متعارض',
      );
    }
    _dispatchBusy = true;
    try {
      _publishTask(task);
      final epoch = _epoch;
      _check(epoch);
      final entry =
          bound ??
          (primaryFallback && operation?.of(task).entry == null
              ? null
              : _entry(task));
      if (entry == null) {
        return await primary.withPrimaryBinding(() => action(primary));
      }
      final binding = _bindings[entry.id];
      if (binding == null) throw StateError('لا ربط أوزان للدور ${task.name}');
      final options = _options(entry);
      final living = [
        for (final e in _resident.values)
          if (primary.hasAssignedModel(
            _bindings[e.id]!,
            executionOptions: _options(e),
            backendRole: e.kind == ModelKind.embedding
                ? 'embedding'
                : e.kind == ModelKind.reranker
                ? 'reranker'
                : 'chat',
          ))
            e,
      ];
      return await scheduler!.run(
        entry,
        resident: living,
        alreadyResident: primary.hasAssignedModel(
          binding,
          executionOptions: options,
          backendRole: task == ModelTask.embedding
              ? 'embedding'
              : task == ModelTask.rerank
              ? 'reranker'
              : 'chat',
        ),
        preferResidency: profile.keepResident && !primary.options.singleModel,
        // The engine itself performs and confirms the eviction under its lease.
        evict: () async {
          await primary.retireResidentModels();
          _resident.clear();
        },
        execute: (retain) async {
          _check(epoch);
          final result = await primary.withAssignedModel(
            binding,
            action,
            executionOptions: options,
            backendRole: task == ModelTask.embedding
                ? 'embedding'
                : task == ModelTask.rerank
                ? 'reranker'
                : 'chat',
            retainOtherModels: retain,
            keepResident: profile.keepResident,
          );
          if (!retain) _resident.clear();
          if (profile.keepResident) _resident[entry.id] = entry;
          _check(epoch);
          return result;
        },
      );
    } finally {
      _dispatchBusy = false;
    }
  }

  Future<GenerationOutput> _generate(
    ModelTask task,
    GenerationRequest request, {
    ModelEntry? bound,
  }) async {
    final entry = bound ?? _entry(task);
    return _with(task, (engine) async {
      _event('role_dispatch', {
        'requestedTask': task.name,
        'requestedRegistryId': entry?.id,
        'assignmentSource': operation?.of(task).source?.name,
        'qualityEvaluated':
            operation?.of(task).source == AssignmentSource.evaluated,
        'architectureDeclared': _headers[entry?.id]?.architecture,
        'quantizationDeclared': _headers[entry?.id]?.quantization,
        'expectedWeightsIdentity': entry?.weightId,
        'configurationIdentity': _configuration,
        'profile': profile.toJson(),
        'programmaticVerifierIndependent': true,
      });
      // Executed token/template verification precedes every actual generation.
      final tokens = await engine.countPromptTokens(request.messages),
          context = await engine.contextTokens();
      final output = request.maxTokens ?? profile.outputTokens;
      if (tokens + 64 >= context) {
        throw AiContextBudgetFailure(
          'مطالبة الدور ${task.name} تحتاج $tokens رمزًا والسياق المهيأ $context؛ لا بتر للنص',
        );
      }
      final generated = await LlamaCppAdapter(engine).generate(
        GenerationRequest(
          request.messages,
          kind: request.kind,
          maxTokens: output,
          onText: request.onText,
        ),
      );
      _event('role_compatibility_observed', {
        'requestedTask': task.name,
        'requestedRegistryId': entry?.id,
        'templateAppliedAndTokenized': true,
        'generationCompleted': true,
        'modelQualityCertified': false,
      });
      return generated;
    }, bound: entry);
  }

  @override
  Future<GenerationOutput> generateTask(
    ModelTask task,
    GenerationRequest request,
  ) => _generate(task, request);
  @override
  Future<String> complete(
    List<Map<String, String>> m, {
    int maxTokens = 700,
  }) async => (await _generate(
    selectedTask,
    GenerationRequest(m, maxTokens: maxTokens),
  )).text;
  @override
  Future<String> completeStreaming(
    List<Map<String, String>> m, {
    int maxTokens = 160,
    void Function(String)? onText,
  }) async => (await _generate(
    selectedTask,
    GenerationRequest(m, maxTokens: maxTokens, onText: onText),
  )).text;
  @override
  Future<String> completeResearch(
    List<Map<String, String>> m, {
    int maxTokens = 768,
    void Function(String)? onText,
  }) async => (await _generate(
    ModelTask.read,
    GenerationRequest(
      m,
      kind: GenerationKind.research,
      maxTokens: maxTokens,
      onText: onText,
    ),
  )).text;
  @override
  Future<String> completeAnalysis(
    List<Map<String, String>> m, {
    int maxTokens = 1024,
    void Function(String)? onText,
  }) async => (await _generate(
    selectedTask,
    GenerationRequest(
      m,
      kind: GenerationKind.analysis,
      maxTokens: maxTokens,
      onText: onText,
    ),
  )).text;
  @override
  Future<List<double>> embed(String t) async => (await embedMany([t])).single;
  @override
  Future<List<List<double>>> embedMany(List<String> texts) async {
    if (!_prepared) return primary.embedMany(texts);
    return _with(
      ModelTask.embedding,
      (e) => e.embedMany(texts),
      primaryFallback: true,
    );
  }

  @override
  Future<List<AiRank>> rerank(String q, List<String> docs) async {
    if (!rerankAllowed) {
      throw const FormatException(
        'المرتّب متجاوز وفق ملف التشغيل؛ الأدلة محفوظة',
      );
    }
    return _with(
      ModelTask.rerank,
      (e) => e.rerank(q, docs),
      primaryFallback: settings.mode == AiOperationMode.auto,
    );
  }

  @override
  Future<Map<String, Object?>> prepareRerankCacheIdentity() async {
    if (!rerankAllowed) return {};
    final facts = await _with(
      ModelTask.rerank,
      (e) => e.readyForAssignedRole('reranker'),
      primaryFallback: settings.mode == AiOperationMode.auto,
    );
    // Exclude durations, resource samples and request ids from cache identity.
    return {
      'verifiedWeightsIdentity': facts['verifiedWeightsIdentity'],
      'engineFilesIdentity': facts['engineFilesIdentity'],
      'engineVersion': facts['engineVersion'],
      'contextActual': facts['contextActual'],
      'contextConfigured': facts['contextConfigured'],
      'settingsActual': facts['settingsActual'],
      'api': 'llama.cpp/reranking',
      'scoreContract': 'whole_batch_unproved_independence',
    };
  }

  @override
  void recordRerankCache(Map<String, Object?> data) =>
      _event('rerank_cache', data);
  @override
  Future<int> contextTokens() => _with(selectedTask, (e) => e.contextTokens());
  @override
  Future<int> countPromptTokens(List<Map<String, String>> messages) =>
      _with(selectedTask, (e) => e.countPromptTokens(messages));
  @override
  Future<int> countText(String text) =>
      _with(selectedTask, (e) => e.countText(text));
  @override
  Future<String> prepareChatRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  }) async {
    if (!_prepared) throw StateError('لم تُعد خطة أدوار المهمة');
    final identity = await primary.prepareChatRuntime(
      includeRetrieval: includeRetrieval && _hasVectors,
      includeReranker: includeReranker && rerankAllowed,
    );
    _resolve();
    _configure();
    return identity;
  }

  @override
  Future<String> prepareResearchRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  }) async => await primary.prepareResearchRuntime(
    includeRetrieval: includeRetrieval && _hasVectors,
    includeReranker: includeReranker && rerankAllowed,
  );
  @override
  Future<void> validateChatRuntime() => primary.validateChatRuntime();
  @override
  Future<void> validateResearchRuntime() => primary.validateResearchRuntime();
  @override
  void releaseChatRuntime() => primary.releaseChatRuntime();
  @override
  void releaseResearchRuntime() => primary.releaseResearchRuntime();
  @override
  Future<String> prepareExecutionIdentity({
    required bool retrieval,
    required bool reranker,
  }) async {
    final identity = await primary.prepareExecutionIdentity(
      retrieval: retrieval && _hasVectors,
      reranker: reranker && rerankAllowed,
    );
    return '$identity:${executionHash({
      'profile': profile.toJson(),
      'assignments': {for (final a in operation?.assignments.values ?? <TaskAssignment>[]) a.task.name: a.entry?.toJson()},
      'configuration': _configuration,
    })}';
  }

  @override
  Future<void> validateExecutionIdentity() =>
      primary.validateExecutionIdentity();
  @override
  void cancel() {
    _epoch++;
    scheduler?.cancel();
    primary.cancel();
  }

  @override
  Future<void> stop() async {
    _closed = true;
    cancel();
    await primary.stop();
    await _subscription?.cancel();
    await _telemetry.close();
  }
}

class _BoundRoleAdapter
    implements
        EngineAdapter,
        ExecutionCheckpointGuard,
        EngineTokenBudgetAdapter {
  _BoundRoleAdapter(this.runtime, this.entry);
  final AiRoleRuntime runtime;
  final ModelEntry entry;
  @override
  String get engineId => entry.engine;
  @override
  bool get selectsModel => true;
  @override
  Set<EngineCapability> get capabilities =>
      LlamaCppAdapter(runtime).capabilities;
  @override
  AiTokenBudgetBackend get tokens => runtime;
  @override
  Future<void> verifyCheckpointIdentity() =>
      runtime.validateExecutionIdentity();
  @override
  Future<GenerationOutput> generate(GenerationRequest request) => runtime
      ._generate(request.task ?? ModelTask.review, request, bound: entry);
  @override
  Future<List<List<double>>> embed(List<String> texts) => runtime._with(
    ModelTask.embedding,
    (e) => e.embedMany(texts),
    bound: entry,
  );
  @override
  Future<List<AiRank>> rerank(String q, List<String> docs) =>
      runtime._with(ModelTask.rerank, (e) => e.rerank(q, docs), bound: entry);
  @override
  void cancel() => runtime.cancel();
  @override
  Future<void> stop() async {} // Borrowed; the task owns the engine.
}
