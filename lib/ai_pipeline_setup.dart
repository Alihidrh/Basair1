import 'dart:convert';
import 'ai_execution_event.dart';
import 'ai_model_identity.dart';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'ai_evidence_reader.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'ai_supplementary_search.dart';
import 'ai_synthesis.dart';
import 'ai_answer_review.dart';
import 'ai_engine_adapter.dart';
import 'ai_generic_activation.dart';
import 'ai_model_catalog.dart';
import 'local_ai_engine.dart';
import 'local_ai_store.dart' show semanticModelId;

/// IA-27: how the page hands IA-22 (registry + operation mode), IA-24 (reader),
/// IA-25 (supplementary search) and IA-26 (synthesis) to [LocalAiService].
///
/// Settings resolution reads saved state. createLocalReviewer binds verified
/// catalog weights temporarily when a distinct local review model is assigned.

/// Where the two optional analysis stages are switched on/off. Stored under its own
/// `local_meta` key, so [AiOptions] (and every saved performance setting) is untouched.
const pipelineSettingsMetaKey = 'ai_pipeline_v1';

class PipelineSettings {
  const PipelineSettings({
    this.supplementary = true,
    this.synthesis = true,
    this.reviewCorrections = 2,
  });
  final int reviewCorrections;
  AnswerReviewConfig get reviewConfig =>
      AnswerReviewConfig(maxCorrections: reviewCorrections);

  /// IA-25 loop after the first full reading (analysis / reasoning only).
  final bool supplementary;

  /// IA-26 map/reduce synthesis (analysis / reasoning only).
  final bool synthesis;

  PipelineSettings copyWith({
    bool? supplementary,
    bool? synthesis,
    int? reviewCorrections,
  }) => PipelineSettings(
    supplementary: supplementary ?? this.supplementary,
    synthesis: synthesis ?? this.synthesis,
    reviewCorrections: reviewCorrections ?? this.reviewCorrections,
  );

  Map<String, Object?> toJson() => {
    'supplementary': supplementary,
    'synthesis': synthesis,
    'reviewCorrections': reviewConfig.corrections,
  };

  /// Lenient on purpose: an unreadable value falls back to the defaults (both on).
  factory PipelineSettings.fromJson(Object? json) {
    if (json is! Map) return const PipelineSettings();
    final corrections = json['reviewCorrections'];
    return PipelineSettings(
      supplementary: json['supplementary'] != false,
      synthesis: json['synthesis'] != false,
      reviewCorrections: corrections is int ? corrections.clamp(0, 5) : 2,
    );
  }

  /// `null` means the stage is not wired at all for this run (the service then reports it as skipped).
  SupplementaryConfig? get supplementaryConfig =>
      supplementary ? const SupplementaryConfig() : null;
  SynthesisConfig? get synthesisConfig => synthesis
      ? const SynthesisConfig()
      : const SynthesisConfig(enabled: false);
}

class PipelineSettingsStore {
  PipelineSettingsStore(this.db);
  final Database db;

  Future<PipelineSettings> load() async {
    try {
      final rows = await db.query(
        'local_meta',
        where: 'key=?',
        whereArgs: [pipelineSettingsMetaKey],
      );
      if (rows.isEmpty) return const PipelineSettings();
      return PipelineSettings.fromJson(
        jsonDecode(rows.single['value'] as String),
      );
    } catch (_) {
      return const PipelineSettings();
    }
  }

  Future<void> save(PipelineSettings settings) async {
    await db.insert('local_meta', {
      'key': pipelineSettingsMetaKey,
      'value': jsonEncode(settings.toJson()),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}

/// Reads the registry and the saved operation mode and resolves the plan for the
/// ACTIVE embedding index ([semanticModelId]; the resolver refuses any other index).
/// Throws what the stores throw for a corrupt value; the service turns that into a visible
/// notice and reads the evidence without a model (nothing is deleted or rewritten here).
Future<EvidenceReaderSetup> loadReaderSetup(
  Database db, {
  String? activeIndexId = semanticModelId,
  EvidenceReaderConfig config = const EvidenceReaderConfig(),
  bool planQuestion = true,
  OperationPlan? operationOverride,Map<String,EngineAdapter> adapters=const {},
}) async {
  final registry = await ModelRegistryStore(db).load();
  final settings = await OperationSettingsStore(db).load();
  final operation = operationOverride??resolveOperation(
    registry,
    settings,
    activeIndexId: activeIndexId,
  );
  final reviewEntry = operation.of(ModelTask.review).entry;
  var reviewIdentity = '';
  if (reviewEntry?.catalogId != null) {
    try {
      final catalog = await ModelCatalogStore(db).load();
      final reviewModel = catalog.models
          .where((m) => m.id == reviewEntry!.catalogId)
          .firstOrNull;
      reviewIdentity = reviewModel == null
          ? 'missing'
          : jsonEncode(reviewModel.toJson());
    } catch (_) {
      reviewIdentity = 'catalog-unreadable';
    }
  }
  return EvidenceReaderSetup(
    operation: operation,adapters:adapters,
    reviewIdentity: reviewIdentity,
    config: config,
    planQuestion: planQuestion,
    planModes: const {'analysis', 'reasoning'},
  );
}

/// Bind a distinct local review assignment to its verified catalog weights.
/// The caller owns the temporary adapter and stops it after each verdict.
Future<EngineAdapter> createLocalReviewer(
  Database db,
  LocalAiEngine primary,
  ModelEntry entry,
) async {
  if (entry.external || entry.engine != engineLlamaCpp) {
    throw const FormatException('يلزم نموذج مراجعة محلي بمحرك llama.cpp');
  }
  final catalog = await ModelCatalogStore(db).load();
  final model = catalog.models
      .where((m) => m.id == entry.catalogId)
      .firstOrNull;
  if (model == null ||
      !model.complete ||
      model.identity == null ||
      (entry.weightId != null && entry.weightId != model.identity!.id)) {
    throw const FormatException(
      'لم تتوافر أوزان مراجعة كاملة ذات هوية متحققة مطابقة للسجل',
    );
  }
  final binding = AiGenericChatBinding.create(
    paths: model.paths,
    identity: model.identity!,
    registryId: entry.id,
  );
  return _LocalReviewer(primary, binding);
}

class _LocalReviewer implements EngineAdapter, ExecutionCheckpointGuard {
  _LocalReviewer(this.primary, this.binding);
  final LocalAiEngine primary;
  final AiGenericChatBinding binding;
  LocalAiEngine? active;
  WeightHashControl? _checkpointHash;
  @override Future<void> verifyCheckpointIdentity()async {
    final control=WeightHashControl();_checkpointHash=control;
    try {await verifyGenericChatBinding(binding,control:control);await primary.validateChatRuntime();}
    on WeightCancelled {throw AiCancelled();}
    finally {_checkpointHash=null;}
  }

  @override
  String get engineId => engineLlamaCpp;
  @override
  bool get selectsModel => true;
  @override
  Set<EngineCapability> get capabilities => {
    EngineCapability.generate,
    EngineCapability.analyze,
  };
  @override
  Future<GenerationOutput> generate(GenerationRequest request) =>
      primary.withReviewModel(binding, (engine) async {
        active = engine;
        try {
          await engine.prepareChatRuntime(includeRetrieval: false);
          final size = await engine.countPromptTokens(request.messages);
          if (size + (request.maxTokens ?? 768) + 64 >
              await engine.contextTokens()) {
            throw const FormatException(
              'سياق نموذج المراجعة المتخصص لا يتسع للطلب كاملًا',
            );
          }
          final result = await LlamaCppAdapter(engine).generate(request);
          await engine.validateChatRuntime();
          return result;
        } finally {
          engine.releaseChatRuntime();
          active = null;
        }
      });
  @override
  Future<List<List<double>>> embed(List<String> texts) =>
      throw EngineUnsupported(EngineCapability.embed, engineId);
  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) =>
      throw EngineUnsupported(EngineCapability.rerank, engineId);
  @override
  void cancel() {_checkpointHash?.cancel();active?.cancel();}
  @override
  Future<void> stop() async {
    _checkpointHash?.cancel();await active?.stop();
  }
}
