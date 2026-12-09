import 'dart:math' as math;
import 'dart:io';

import 'ai_fidelity_policy.dart';

/// Performance choices do not alter the embedding model or invalidate V9 data.
class AiOptions {
  const AiOptions({
    this.profile = 'fast',
    this.chatModel = 'legacy',
    this.reranking = false,
    this.rerankCandidates = 32,
    this.analysisTokens = 1024,
    this.grounding = 'library',
    this.fidelity = FidelityPolicy.off,
    this.retrieval = 'hybrid',
    this.temperature = .1,
    this.minSimilarity = .25,
    this.diversify = true,
    this.strictCitations = true,
    this.threads = 0,
    this.gpuLayers = 99,
    this.embeddingBatch = 2,
    this.idleSeconds = 120,
    this.prefillSeconds = 180,
    this.cacheMegabytes = 64,
    this.singleModel = true,
    this.memorySafety = true,
    this.runtimeContext,this.runtimeOutputTokens,this.runtimeThreads,
  });
  final String profile, grounding, retrieval, chatModel;
  final bool reranking;
  final FidelityPolicy fidelity;
  final int rerankCandidates, analysisTokens;
  bool get usesJais => chatModel == 'jais3';

  /// A registered GGUF activated explicitly by the user; the engine requires a
  /// verified binding and refuses to guess a model from a name.
  bool get usesGeneric => chatModel == 'generic';
  final double temperature, minSimilarity;
  final bool diversify, strictCitations;
  final int threads,
      gpuLayers,
      embeddingBatch,
      idleSeconds,
      prefillSeconds,
      cacheMegabytes;
  final bool singleModel, memorySafety;
  final int? runtimeContext,runtimeOutputTokens,runtimeThreads;
  int get context => runtimeContext??switch (profile) {
    'thorough' => 16384,
    'balanced' => 8192,
    _ => 4096,
  };
  int get outputTokens => runtimeOutputTokens??switch (profile) {
    'thorough' => 768,
    'balanced' => 384,
    _ => 160,
  };
  int get evidenceCount => switch (profile) {
    'thorough' => 8,
    'balanced' => 4,
    _ => 2,
  };
  /// Most evidence TOKENS one answer prompt carries (also bounded by the real
  /// context). A budget, not a result count: the reader has already read the whole
  /// candidate pool and keeps what does not fit (IA-24).
  int get answerEvidenceTokens => switch (profile) {
    'thorough' => 7000,
    'balanced' => 3200,
    _ => 1400,
  };
  int get evidenceCharacters => profile == 'fast' ? 400 : 650;
  int get historyCharacters => profile == 'fast' ? 600 : 1600;
  int get effectiveThreads => runtimeThreads??(threads == 0
      ? math.max(1, math.min(8, Platform.numberOfProcessors))
      : threads.clamp(1, 32));
  Map<String, dynamic> toJson() => {
    'runtimeContext':runtimeContext,'runtimeOutputTokens':runtimeOutputTokens,'runtimeThreads':runtimeThreads,
    'grounding': grounding,
    'fidelity': fidelity.wire,
    'retrieval': retrieval,
    'temperature': temperature,
    'minSimilarity': minSimilarity,
    'diversify': diversify,
    'strictCitations': strictCitations,
    'profile': profile,
    'chatModel': chatModel,
    'reranking': reranking,
    'rerankCandidates': rerankCandidates,
    'analysisTokens': analysisTokens,
    'threads': threads,
    'gpuLayers': gpuLayers,
    'embeddingBatch': embeddingBatch,
    'idleSeconds': idleSeconds,
    'prefillSeconds': prefillSeconds,
    'cacheMegabytes': cacheMegabytes,
    'singleModel': singleModel,
    'memorySafety': memorySafety,
  };
  factory AiOptions.fromJson(Map<String, dynamic> json) {
    int number(String key, int fallback, int low, int high) =>
        ((json[key] as num?)?.toInt() ?? fallback).clamp(low, high);
    final profile = json['profile'];
    return AiOptions(
      runtimeContext:json['runtimeContext']==null?null:number('runtimeContext',4096,256,131072),
      runtimeOutputTokens:json['runtimeOutputTokens']==null?null:number('runtimeOutputTokens',1024,64,32768),
      runtimeThreads:json['runtimeThreads']==null?null:number('runtimeThreads',1,1,256),
      chatModel: json['chatModel'] == 'jais3'
          ? 'jais3'
          : json['chatModel'] == 'generic'
          ? 'generic'
          : 'legacy',
      reranking: json['reranking'] == true,
      rerankCandidates: number('rerankCandidates', 32, 8, 64),
      analysisTokens: number('analysisTokens', 1024, 256, 2048),
      grounding: json['grounding'] == 'evidence' ? 'evidence' : 'library',
      fidelity: FidelityPolicy.parse(json['fidelity']),
      retrieval: json['retrieval'] == 'semantic' ? 'semantic' : 'hybrid',
      temperature: ((json['temperature'] as num?)?.toDouble() ?? .1).clamp(
        0,
        1,
      ),
      minSimilarity: ((json['minSimilarity'] as num?)?.toDouble() ?? .25).clamp(
        0,
        1,
      ),
      diversify: json['diversify'] != false,
      strictCitations: json['strictCitations'] != false,
      profile: ['fast', 'balanced', 'thorough'].contains(profile)
          ? profile as String
          : 'fast',
      threads: number('threads', 0, 0, 32),
      gpuLayers: number('gpuLayers', 99, 0, 99),
      embeddingBatch: number('embeddingBatch', 2, 1, 4),
      idleSeconds: number('idleSeconds', 120, 15, 600),
      prefillSeconds: number('prefillSeconds', 180, 15, 900),
      cacheMegabytes: number('cacheMegabytes', 64, 0, 256),
      singleModel: json['singleModel'] != false,
      memorySafety: json['memorySafety'] != false,
    );
  }
}
