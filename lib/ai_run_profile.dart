import 'dart:convert';
import 'dart:math' as math;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'local_ai_options.dart';

const runProfilesMetaKey = 'ai_run_profiles_x4_v1';

/// Independent of auto/single/manual. These are per-call technical budgets,
/// residency policy and thread settings, never a final answer-length ceiling.
class AiRunProfile {
  const AiRunProfile({
    required this.id,
    this.context = 4096,
    this.outputTokens = 1024,
    this.threads = 0,
    this.allowParallel = false,
    this.keepResident = true,
    this.reranker = 'enabled',
  });
  final String id, reranker;
  final int context, outputTokens, threads;
  final bool allowParallel, keepResident;
  static const defaults = {
    'fast': AiRunProfile(
      id: 'fast',
      context: 4096,
      outputTokens: 1024,
      reranker: 'bypass',
    ),
    'balanced': AiRunProfile(id: 'balanced', context: 8192, outputTokens: 2048),
    'thorough': AiRunProfile(
      id: 'thorough',
      context: 16384,
      outputTokens: 4096,
    ),
  };
  int threadCount(int? processors, {int manual = 0}) {
    // Honor manual preferences within the CPU capacity actually measured.
    // 32 threads on an 8-thread CPU can starve llama.cpp's prompt prefill.
    final ceiling = processors != null && processors > 0
        ? processors.clamp(1, 256)
        : 256;
    if (manual > 0) return manual.clamp(1, ceiling);
    if (threads > 0) return threads.clamp(1, ceiling);
    final available = math.max(1, processors ?? 1);
    return (id == 'fast'
            ? (available / 2).ceil()
            : id == 'thorough'
            ? available
            : math.max(1, available - 1))
        .clamp(1, 256);
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'context': context,
    'outputTokens': outputTokens,
    'threads': threads,
    'allowParallel': allowParallel,
    'keepResident': keepResident,
    'reranker': reranker,
  };
  factory AiRunProfile.fromJson(Map<String, dynamic> j) {
    final id = j['id'],
        context = j['context'],
        output = j['outputTokens'],
        threads = j['threads'];
    if (id is! String ||
        !defaults.containsKey(id) ||
        context is! int ||
        context < 256 ||
        context > 131072 ||
        output is! int ||
        output < 64 ||
        output > 32768 ||
        threads is! int ||
        threads < 0 ||
        threads > 256 ||
        j['allowParallel'] is! bool ||
        j['keepResident'] is! bool ||
        !{'enabled', 'bypass', 'disabled'}.contains(j['reranker'])) {
      throw const FormatException('ملف تشغيل غير صالح');
    }
    return AiRunProfile(
      id: id,
      context: context,
      outputTokens: output,
      threads: threads,
      allowParallel: j['allowParallel'] as bool,
      keepResident: j['keepResident'] as bool,
      reranker: j['reranker'] as String,
    );
  }
  AiOptions apply(AiOptions options, {int? processors, int? modelContext}) =>
      AiOptions.fromJson({
        ...options.toJson(),
        'runtimeContext': math.min(context, modelContext ?? context),
        'runtimeOutputTokens': outputTokens,
        'runtimeThreads': threadCount(processors, manual: options.threads),
      });
}

class RunProfileStore {
  RunProfileStore(this.db);
  final Database db;
  Future<Map<String, AiRunProfile>> load() async {
    final rows = await db.query(
      'local_meta',
      where: 'key=?',
      whereArgs: [runProfilesMetaKey],
    );
    if (rows.isEmpty) return AiRunProfile.defaults;
    final j = jsonDecode(rows.single['value'] as String) as Map;
    if (j['version'] != 1 || j['profiles'] is! List) {
      throw const FormatException('إصدار ملفات التشغيل غير صالح');
    }
    return {
      ...AiRunProfile.defaults,
      for (final raw in j['profiles'] as List)
        (raw as Map)['id'] as String: AiRunProfile.fromJson(
          Map<String, dynamic>.from(raw),
        ),
    };
  }

  Future<void> save(Map<String, AiRunProfile> profiles) async {
    final checked = [
      for (final p in profiles.values)
        AiRunProfile.fromJson(Map<String, dynamic>.from(p.toJson())).toJson(),
    ];
    await db.insert('local_meta', {
      'key': runProfilesMetaKey,
      'value': jsonEncode({'version': 1, 'profiles': checked}),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
