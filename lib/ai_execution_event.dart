import 'dart:convert';

const executionContractVersion = 'ia11-ia32/1';
const executionSourceCommit = String.fromEnvironment(
  'BASAIR_SOURCE_COMMIT',
  defaultValue: 'development-ia11-ia32-v1',
);

/// IA-32: an observation, never a model assignment masquerading as execution.
/// Nullable measurements mean unavailable. No prompt, secret or fabricated
/// token count is required by this event contract.
class ExecutionEvent {
  const ExecutionEvent({
    required this.taskId,
    required this.attempt,
    required this.sequence,
    required this.type,
    required this.at,
    required this.attemptElapsedMs,
    this.stage,
    this.invocation,
    this.stageElapsedMs,
    this.data = const {},
  });
  final String taskId, type;
  final int attempt, sequence, attemptElapsedMs;
  final DateTime at;
  final String? stage;
  final int? invocation, stageElapsedMs;
  final Map<String, Object?> data;
  Map<String, Object?> toJson() => {
    'schema': 'basair-execution-event/1',
    'taskId': taskId,
    'attempt': attempt,
    'sequence': sequence,
    'type': type,
    'at': at.toUtc().toIso8601String(),
    'attemptElapsedMs': attemptElapsedMs,
    'stage': stage,
    'invocation': invocation,
    'stageElapsedMs': stageElapsedMs,
    'data': data,
  };
  factory ExecutionEvent.fromJson(Map<String, dynamic> j) => ExecutionEvent(
    taskId: j['taskId'] as String,
    attempt: j['attempt'] as int,
    sequence: j['sequence'] as int,
    type: j['type'] as String,
    at: DateTime.parse(j['at'] as String),
    attemptElapsedMs: j['attemptElapsedMs'] as int,
    stage: j['stage'] as String?,
    invocation: j['invocation'] as int?,
    stageElapsedMs: j['stageElapsedMs'] as int?,
    data: Map<String, Object?>.from(j['data'] as Map),
  );
  String encode() => jsonEncode(toJson());
}

/// Engines publish only what they actually observed. A stat-derived or pinned
/// expected hash must not be put in `verifiedWeightsIdentity`.
abstract interface class ExecutionTelemetryBackend {
  Stream<Map<String, Object?>> get executionTelemetry;
}

/// A fresh, run-scoped authority for checkpoint reuse, separate from UI names.
/// Existing runtime/file guards remain responsible for detecting changes.
abstract interface class ExecutionIdentityBackend {
  Future<String> prepareExecutionIdentity({
    required bool retrieval,
    required bool reranker,
  });
  Future<void> validateExecutionIdentity();
}

abstract interface class ExecutionCheckpointGuard {
  Future<void> verifyCheckpointIdentity();
}

class ExecutionBudgetFailure implements Exception {
  const ExecutionBudgetFailure(this.detail, {this.measured = true});
  final String detail;
  final bool measured;
  @override
  String toString() => detail;
}
