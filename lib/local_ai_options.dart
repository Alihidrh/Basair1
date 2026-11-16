import 'dart:math' as math;
import 'dart:io';

/// Performance choices do not alter the embedding model or invalidate V9 data.
class AiOptions {
  const AiOptions({
    this.profile = 'fast',
    this.threads = 0,
    this.gpuLayers = 99,
    this.embeddingBatch = 2,
    this.idleSeconds = 120,
    this.prefillSeconds = 180,
    this.cacheMegabytes = 64,
    this.singleModel = true,
    this.memorySafety = true,
  });
  final String profile;
  final int threads,
      gpuLayers,
      embeddingBatch,
      idleSeconds,
      prefillSeconds,
      cacheMegabytes;
  final bool singleModel, memorySafety;
  int get context => switch (profile) {
    'thorough' => 16384,
    'balanced' => 8192,
    _ => 4096,
  };
  int get outputTokens => switch (profile) {
    'thorough' => 768,
    'balanced' => 384,
    _ => 160,
  };
  int get evidenceCount => switch (profile) {
    'thorough' => 8,
    'balanced' => 4,
    _ => 2,
  };
  int get evidenceCharacters => profile == 'fast' ? 400 : 650;
  int get historyCharacters => profile == 'fast' ? 600 : 1600;
  int get effectiveThreads => threads == 0
      ? math.max(1, math.min(8, Platform.numberOfProcessors))
      : threads.clamp(1, 32);
  Map<String, dynamic> toJson() => {
    'profile': profile,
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
