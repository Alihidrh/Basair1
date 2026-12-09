import 'dart:convert';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_execution.dart' show executionHash;
import 'local_ai_engine.dart' show AiRank, parseAiRanks;

/// A runtime must prepare the actual reranker and prove its weights and engine
/// identity before a persistent score can be used. Declared names are insufficient.
abstract interface class RerankCacheBackend {
  bool get rerankAllowed;
  Future<Map<String, Object?>> prepareRerankCacheIdentity();
  RerankBatchCache get rerankBatchCache;
  void recordRerankCache(Map<String, Object?> observation);
}

/// IA-21-X4-R1. Whole identical batches only: no unproved assumption that an
/// engine's scores are independent of its other documents or token budget.
/// This is an execution checkpoint table; library and index rows are untouched.
class RerankBatchCache {
  RerankBatchCache(this.db);
  final Database db;
  Future<void>? _ready;
  Future<void> ensure() => _ready ??= db.execute(
    'CREATE TABLE IF NOT EXISTS ai_rerank_batches('
    'key TEXT PRIMARY KEY,input_hash TEXT NOT NULL,output_hash TEXT NOT NULL,output TEXT NOT NULL,created TEXT NOT NULL)',
  );
  static bool authoritative(Map<String, Object?> identity) =>
      identity['verifiedWeightsIdentity'] is String &&
      (identity['verifiedWeightsIdentity'] as String).startsWith(
        'basair-weights-v1:',
      ) &&
      identity['engineFilesIdentity'] is String &&
      (identity['engineFilesIdentity'] as String).isNotEmpty &&
      identity['settingsActual'] is Map;
  String key({
    required Map<String, Object?> identity,
    required String query,
    required List<String> fullBodies,
    required List<String> modelInputs,
    required Map<String, Object?> policy,
  }) {
    if (!authoritative(identity) || fullBodies.length != modelInputs.length) {
      throw const FormatException('لا سلطة تنفيذ فعلية لدرجات المرتّب');
    }
    return executionHash({
      'version': 'ia21-x4-r1/1',
      'identity': identity,
      'query': query,
      'fullBodies': fullBodies,
      'modelInputs': modelInputs,
      'orderedBatchPolicy': policy,
    });
  }

  Future<List<AiRank>?> read(String key, int count) async {
    await ensure();
    final rows = await db.query(
      'ai_rerank_batches',
      where: 'key=?',
      whereArgs: [key],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    try {
      final raw = jsonDecode(row['output'] as String);
      if (row['input_hash'] != key || executionHash(raw) != row['output_hash']) {
        return null;
      }
      return parseAiRanks(Map<String, dynamic>.from(raw as Map), count);
    } catch (_) {
      return null;
    }
  }

  Future<void> save(String key, List<AiRank> ranks, int count) async {
    final raw = {
      'results': [
        for (final rank in ranks)
          {'index': rank.index, 'relevance_score': rank.score},
      ],
    };
    parseAiRanks(raw, count);
    await ensure();
    await db.insert('ai_rerank_batches', {
      'key': key,
      'input_hash': key,
      'output_hash': executionHash(raw),
      'output': jsonEncode(raw),
      'created': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
