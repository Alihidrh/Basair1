import 'dart:convert';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_evidence_reader.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'ai_supplementary_search.dart';
import 'ai_synthesis.dart';
import 'local_ai_store.dart' show semanticModelId;

/// IA-27: how the page hands IA-22 (registry + operation mode), IA-24 (reader),
/// IA-25 (supplementary search) and IA-26 (synthesis) to [LocalAiService].
///
/// Nothing here loads a model, touches an index, a weight or the network: it only READS
/// the saved registry and operation settings and runs the pure resolver.

/// Where the two optional analysis stages are switched on/off. Stored under its own
/// `local_meta` key, so [AiOptions] (and every saved performance setting) is untouched.
const pipelineSettingsMetaKey = 'ai_pipeline_v1';

class PipelineSettings {
  const PipelineSettings({this.supplementary = true, this.synthesis = true});

  /// IA-25 loop after the first full reading (analysis / reasoning only).
  final bool supplementary;

  /// IA-26 map/reduce synthesis (analysis / reasoning only).
  final bool synthesis;

  PipelineSettings copyWith({bool? supplementary, bool? synthesis}) =>
      PipelineSettings(supplementary: supplementary ?? this.supplementary, synthesis: synthesis ?? this.synthesis);

  Map<String, Object?> toJson() => {'supplementary': supplementary, 'synthesis': synthesis};

  /// Lenient on purpose: an unreadable value falls back to the defaults (both on).
  factory PipelineSettings.fromJson(Object? json) {
    if (json is! Map) return const PipelineSettings();
    return PipelineSettings(supplementary: json['supplementary'] != false, synthesis: json['synthesis'] != false);
  }

  /// `null` means the stage is not wired at all for this run (the service then reports it as skipped).
  SupplementaryConfig? get supplementaryConfig => supplementary ? const SupplementaryConfig() : null;
  SynthesisConfig? get synthesisConfig => synthesis ? const SynthesisConfig() : const SynthesisConfig(enabled: false);
}

class PipelineSettingsStore {
  PipelineSettingsStore(this.db);
  final Database db;

  Future<PipelineSettings> load() async {
    try {
      final rows = await db.query('local_meta', where: 'key=?', whereArgs: [pipelineSettingsMetaKey]);
      if (rows.isEmpty) return const PipelineSettings();
      return PipelineSettings.fromJson(jsonDecode(rows.single['value'] as String));
    } catch (_) {
      return const PipelineSettings();
    }
  }

  Future<void> save(PipelineSettings settings) async {
    await db.insert('local_meta', {'key': pipelineSettingsMetaKey, 'value': jsonEncode(settings.toJson())},
        conflictAlgorithm: ConflictAlgorithm.replace);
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
}) async {
  final registry = await ModelRegistryStore(db).load();
  final settings = await OperationSettingsStore(db).load();
  final operation = resolveOperation(registry, settings, activeIndexId: activeIndexId);
  return EvidenceReaderSetup(operation: operation, config: config, planQuestion: planQuestion, planModes: const {'analysis', 'reasoning'});
}
