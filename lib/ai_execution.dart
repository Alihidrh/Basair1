import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_execution_event.dart';
import 'ai_pipeline_progress.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'local_ai_engine.dart' show AiCancelled;

/// Canonical JSON fingerprint; dictionary insertion order is not an input.
String executionHash(Object? value) {
  Object? sorted(Object? v) => v is Map
      ? {
          for (final k in v.keys.map((k) => k.toString()).toList()..sort())
            k: sorted(v[k]),
        }
      : v is Iterable
      ? v.map(sorted).toList()
      : v;
  return sha256.convert(utf8.encode(jsonEncode(sorted(value)))).toString();
}

class ExecutionNode {
  const ExecutionNode(this.stage, this.dependencies, {this.role});
  final StageId stage;
  final List<StageId> dependencies;
  final ModelTask? role;
  Map<String, Object?> toJson() => {
    'stage': stage.name,
    'dependencies': dependencies.map((s) => s.name).toList(),
    'role': role?.name,
  };
}

/// IA-11 reuses the question planner. This is the execution/dependency plan,
/// not a second linguistic planner. Review/correction have repeated invocations;
/// verify is executed again after every correction and before final delivery.
class ExecutionPlan {
  ExecutionPlan(this.mode, this.nodes);
  final String mode;
  final List<ExecutionNode> nodes;
  factory ExecutionPlan.forMode(String mode, {bool attachedInput = false}) {
    final stages = mode == 'free'
        ? [if (attachedInput) StageId.read, StageId.answer, StageId.result]
        : PipelineProgress.stagesFor(mode);
    final prior = <StageId>[];
    return ExecutionPlan(mode, [
      for (final s in stages)
        ExecutionNode(s, [if (prior.isNotEmpty) prior.last], role: roleOf(s,mode:mode))
          .._record(prior),
    ]);
  }
  static ModelTask? roleOf(StageId s,{String? mode}) => switch (s) {
    StageId.understand => ModelTask.plan,
    StageId.supplementary =>ModelTask.query,
    StageId.read => ModelTask.read,
    StageId.synthesis => ModelTask.synthesize,
    StageId.answer =>mode=='chat'||mode=='free'?ModelTask.chat:ModelTask.write,
    StageId.correct=>ModelTask.correct,
    StageId.review => ModelTask.review,
    _ => null,
  };
  Map<String, Object?> toJson() => {
    'mode': mode,
    'nodes': nodes.map((n) => n.toJson()).toList(),
  };
  Set<StageId> affectedBy(StageId origin) {
    final affected = <StageId>{origin};
    var changed = true;
    while (changed) {
      changed = false;
      for (final n in nodes) {
        if (n.dependencies.any(affected.contains) && affected.add(n.stage)) {
          changed = true;
        }
      }
    }
    return affected;
  }
}

extension on ExecutionNode {
  void _record(List<StageId> prior) => prior.add(stage);
}

/// Narrow persistence boundary: only AI run metadata/outputs, never library,
/// embedding/index or model-registry mutations. Large evidence stays in the
/// existing reader/synthesis checkpoints or a stage artifact, not event text.
class ExecutionStore {
  ExecutionStore(this.db);
  final Database db;
  Future<void>? _ready;
  Future<void> ensure() => _ready ??= () async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS ai_execution_tasks('
      'id TEXT PRIMARY KEY,input_hash TEXT NOT NULL,plan TEXT NOT NULL,created TEXT NOT NULL,'
      'attempt INTEGER NOT NULL,state TEXT NOT NULL,active_ms INTEGER NOT NULL DEFAULT 0,reading_id TEXT,input_json TEXT NOT NULL)',
    );
    final columns = (await db.rawQuery(
      'PRAGMA table_info(ai_execution_tasks)',
    )).map((r) => r['name']).toSet();
    if (!columns.contains('input_json')) {
      await db.execute(
        "ALTER TABLE ai_execution_tasks ADD COLUMN input_json TEXT NOT NULL DEFAULT '{}'",
      );
    }
    await db.execute(
      'CREATE TABLE IF NOT EXISTS ai_execution_artifact_history('
      'id INTEGER PRIMARY KEY AUTOINCREMENT,task_id TEXT NOT NULL,stage TEXT NOT NULL,input_hash TEXT NOT NULL,'
      'output_hash TEXT NOT NULL,state TEXT NOT NULL,output TEXT NOT NULL,reason TEXT NOT NULL)',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS ai_execution_events('
      'task_id TEXT NOT NULL,attempt INTEGER NOT NULL,sequence INTEGER NOT NULL,event TEXT NOT NULL,'
      'PRIMARY KEY(task_id,attempt,sequence))',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS ai_execution_artifacts('
      'task_id TEXT NOT NULL,stage TEXT NOT NULL,input_hash TEXT NOT NULL,output_hash TEXT NOT NULL,'
      'state TEXT NOT NULL,output TEXT NOT NULL,component_hash TEXT,PRIMARY KEY(task_id,stage))',
    );
    final artifactColumns = (await db.rawQuery(
      'PRAGMA table_info(ai_execution_artifacts)',
    )).map((r) => r['name']).toSet();
    if (!artifactColumns.contains('component_hash')) {
      await db.execute(
        'ALTER TABLE ai_execution_artifacts ADD COLUMN component_hash TEXT',
      );
    }
    final historyColumns = (await db.rawQuery(
      'PRAGMA table_info(ai_execution_artifact_history)',
    )).map((r) => r['name']).toSet();
    if (!historyColumns.contains('component_hash')) {
      await db.execute(
        'ALTER TABLE ai_execution_artifact_history ADD COLUMN component_hash TEXT',
      );
    }
  }();
  Future<Map<String, Object?>?> task(String id) async {
    await ensure();
    final r = await db.query(
      'ai_execution_tasks',
      where: 'id=?',
      whereArgs: [id],
    );
    return r.firstOrNull;
  }

  Future<String?> taskForReading(String reading) async {
    await ensure();
    final r = await db.query(
      'ai_execution_tasks',
      columns: ['id'],
      where: 'reading_id=?',
      whereArgs: [reading],
      orderBy: 'created DESC',
      limit: 1,
    );
    return r.firstOrNull?['id'] as String?;
  }

  Future<List<Map<String, Object?>>> pending() async {
    await ensure();
    return db.query(
      'ai_execution_tasks',
      where: "state IN ('running','cancelled','failed','interrupted')",
      orderBy: 'created DESC',
      limit: 30,
    );
  }

  Future<void> append(ExecutionEvent e) async {
    await ensure();
    await db.insert('ai_execution_events', {
      'task_id': e.taskId,
      'attempt': e.attempt,
      'sequence': e.sequence,
      'event': e.encode(),
    });
  }

  /// The persisted return request is read on resume; successful upstream
  /// checkpoints remain available while downstream review checkpoints cannot
  /// silently reapprove an old verdict.
  Future<StageId?> lastReturnTarget(String taskId) async =>
      (await lastReturn(taskId))?.target;

  Future<ExecutionReturn?> lastReturn(String taskId) async {
    await ensure();
    final rows=await db.query('ai_execution_events',columns:['event'],where:'task_id=?',
      whereArgs:[taskId],orderBy:'attempt DESC,sequence DESC');
    for(final row in rows) {
      final event=ExecutionEvent.fromJson(Map<String,dynamic>.from(jsonDecode(row['event'] as String) as Map));
      if(event.type=='directed_return') {
        final name=event.data['target'];
        for(final stage in StageId.values) {
          if(stage.name==name) {
            return ExecutionReturn(stage,
            event.data['code'] as String? ?? 'review_rejected',
            segment:event.data['segment'] as int?,
            reference:event.data['reference'] as int?,
            detail:event.data['detail'] as String? ?? '',
            sourceIdentity:event.data['sourceIdentity'] is Map
              ?Map<String,Object?>.from(event.data['sourceIdentity'] as Map):null);
          }
        }
        return null;
      }
    }
    return null;
  }

  Future<Map<String, Object?>?> artifact(
    String id,
    StageId stage, {
    String? slot,
  }) async {
    await ensure();
    final r = await db.query(
      'ai_execution_artifacts',
      where: 'task_id=? AND stage=?',
      whereArgs: [id, slot ?? stage.name],
    );
    return r.firstOrNull;
  }

  Future<void> save(
    String id,
    StageId stage,
    String input,
    Object? output,
    StageState state, {
    String? slot,
    int? expectedAttempt,
    String? componentHash,
  }) async {
    await ensure();
    await db.transaction((tx) async {
      if (expectedAttempt != null) {
        final owner = await tx.query(
          'ai_execution_tasks',
          columns: ['attempt'],
          where: 'id=?',
          whereArgs: [id],
        );
        if (owner.isEmpty || owner.single['attempt'] != expectedAttempt) {
          throw StateError('تغير مالك محاولة التنفيذ؛ لم يُكتب ناتج متأخر');
        }
      }
      final old = await tx.query(
        'ai_execution_artifacts',
        where: 'task_id=? AND stage=?',
        whereArgs: [id, slot ?? stage.name],
      );
      for (final row in old) {
        await tx.insert('ai_execution_artifact_history', {
          ...row,
          'reason': 'superseded',
        });
      }
      await tx.insert('ai_execution_artifacts', {
        'task_id': id,
        'stage': slot ?? stage.name,
        'input_hash': input,
        'output_hash': executionHash(output),
        'component_hash': componentHash,
        'state': state.name,
        'output': jsonEncode(output),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> invalidate(String id, StageId stage, String reason) async {
    await db.transaction((tx) async {
      final rows = await tx.query(
        'ai_execution_artifacts',
        where: 'task_id=? AND (stage=? OR stage LIKE ?)',
        whereArgs: [id, stage.name, '${stage.name}/%'],
      );
      for (final row in rows) {
        await tx.insert('ai_execution_artifact_history', {
          ...row,
          'reason': reason,
        });
      }
      await tx.delete(
        'ai_execution_artifacts',
        where: 'task_id=? AND (stage=? OR stage LIKE ?)',
        whereArgs: [id, stage.name, '${stage.name}/%'],
      );
    });
  }

  Future<Map<String, Object?>> export(
    String id, {
    bool includeArtifacts = false,
  }) async {
    final t = await task(id);
    if (t == null) throw StateError('لا مهمة بهذا المعرف');
    final events = await db.query(
      'ai_execution_events',
      where: 'task_id=?',
      whereArgs: [id],
      orderBy: 'attempt,sequence',
    );
    final decoded = [
      for (final e in events)
        jsonDecode(e['event'] as String) as Map<String, dynamic>,
    ];
    final linked = <String, Object?>{};
    if (includeArtifacts) {
      final tables = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'",
      )).map((r) => r['name']).toSet();
      final reading = t['reading_id'];
      if (reading != null && tables.contains('ai_reader_runs')) {
        linked['reader'] = await db.query(
          'ai_reader_runs',
          where: 'id=?',
          whereArgs: [reading],
        );
        linked['marks'] = await db.query(
          'ai_reader_marks',
          where: 'run_id=?',
          whereArgs: [reading],
        );
        if (tables.contains('ai_supplementary_queries')) {
          linked['supplementary'] = await db.query(
            'ai_supplementary_queries',
            where: 'run_id=?',
            whereArgs: [reading],
          );
        }
      }
      final keys = {
        for (final e in decoded)
          if (e['type'] == 'checkpoint_linked' &&
              (e['data'] as Map)['reviewKey'] is String)
            (e['data'] as Map)['reviewKey'] as String,
      };
      if (tables.contains('ai_synthesis_stages')) {
        linked['reviewDraftsAndVerdicts'] = [
          for (final key in keys)
            ...await db.query(
              'ai_synthesis_stages',
              where: 'key=?',
              whereArgs: [key],
            ),
        ];
      }
    }
    return {
      'schema': 'basair-execution-report/1',
      'task': {
        for (final e in t.entries)
          if (includeArtifacts || e.key != 'input_json') e.key: e.value,
      },
      'events': [
        for (final e in decoded)
          if (includeArtifacts || e['type'] != 'question_plan') e,
      ],
      if (includeArtifacts) 'existingCheckpoints': linked,
      if (includeArtifacts)
        'artifacts': await db.query(
          'ai_execution_artifacts',
          where: 'task_id=?',
          whereArgs: [id],
        ),
      if (includeArtifacts)
        'artifactHistory': await db.query(
          'ai_execution_artifact_history',
          where: 'task_id=?',
          whereArgs: [id],
        ),
      'artifactsIncluded': includeArtifacts,
      'semanticFidelityCertified': false,
    };
  }
}

class ExecutionInputChanged extends StateError {
  final String code;
  ExecutionInputChanged([this.code = 'inputs_changed'])
    : super(
        'تغيرت مدخلات المهمة أو المكتبة أو هوية التشغيل؛ لا تُستأنف نتائج قديمة. ابدأ مهمة جديدة؛ السجل السابق محفوظ.',
      );
}

/// A directed return contract for IA-12/X4-08. It invalidates exactly the
/// dependent products; it does not silently rerun the whole question or weaken
/// the IA-27/28/29/30 acceptance gates.
class ExecutionReturn {
  const ExecutionReturn(this.target, this.code, {this.segment, this.reference,
    this.detail='', this.sourceIdentity});
  final StageId target;
  final String code, detail;
  final int? segment, reference;
  final Map<String,Object?>? sourceIdentity;
  /// A bounded retry is allowed only inside a stable execution. Corpus and
  /// identity errors must remain explicit; changing the library is not repair.
  bool get mayRetryAutomatically =>
      {StageId.answer,StageId.review,StageId.synthesis,StageId.supplementary}.contains(target) &&
      !{'corpusChanged','evidenceChanged','missingEvidence','ambiguousEvidence',
        'libraryMismatch','evidenceIdentity','languagePolicy'}.contains(code);
  Map<String, Object?> toJson() => {
    'target': target.name,
    'code': code,
    'segment': segment,
    'reference': reference,
    if(detail.isNotEmpty)'detail':detail,
    if(sourceIdentity!=null)'sourceIdentity':sourceIdentity,
  };
}

class TaskCoordinator {
  TaskCoordinator(
    this.store,
    this.progress, {
    this.checkCancelled,
    this.validateInputs,
  });
  final ExecutionStore store;
  final PipelineProgress progress;
  final void Function()? checkCancelled;
  final Future<void> Function()? validateInputs;
  late String id;
  late ExecutionPlan plan;
  int attempt = 0;
  bool resumed = false;
  final _pendingEvents = <ExecutionEvent>[];
  Future<void>? _flushing;
  Object? _persistenceFailure;
  void notePersistenceFailure(Object failure) {
    _persistenceFailure ??= failure;
  }

  final _products = <StageId, String>{};
  final _componentCompatibility = <String, bool>{};
  bool componentReusable(StageId stage, {String? checkpoint}) =>
      _componentCompatibility[checkpoint == null
          ? stage.name
          : '${stage.name}/$checkpoint'] ??
      false;
  bool _closed = false;
  StageId? returnTarget;
  ExecutionReturn? previousReturn, requestedReturn;
  Future<void> open({
    required Object input,
    required ExecutionPlan plan,
    String? resumeId,
  }) async {
    await store.ensure();
    this.plan = plan;
    final hash = executionHash({
      'contract': executionContractVersion,
      'sourceCommit': executionSourceCommit,
      'input': input,
      'plan': plan.toJson(),
    });
    final old = resumeId == null ? null : await store.task(resumeId);
    if (resumeId != null && (old == null || old['input_hash'] != hash)) {
      if (old != null) {
        id = resumeId;
        attempt = (old['attempt'] as int) + 1;
        await store.db.update(
          'ai_execution_tasks',
          {'attempt': attempt},
          where: 'id=?',
          whereArgs: [id],
        );
        progress.attachTask(id, attempt, onEvent: _pendingEvents.add);
        progress.start(
          plan.mode,
          stageOrder: plan.nodes.map((n) => n.stage).toList(),
        );
        progress.event(
          'resume_rejected',
          data: {
            'code': 'inputs_changed',
            'savedInputHash': old['input_hash'],
            'requestedInputHash': hash,
            'outputsPreserved': true,
          },
        );
        await flush();
        progress.detachTask();
      }
      throw ExecutionInputChanged();
    }
    resumed = old != null;
    id = resumeId ?? 'task-${DateTime.now().microsecondsSinceEpoch}';
    previousReturn=old==null?null:await store.lastReturn(id);
    returnTarget=previousReturn?.target;
    attempt = (old?['attempt'] as int? ?? 0) + 1;
    await store.db.insert('ai_execution_tasks', {
      'id': id,
      'input_hash': hash,
      'plan': jsonEncode(plan.toJson()),
      'created': old?['created'] ?? DateTime.now().toUtc().toIso8601String(),
      'attempt': attempt,
      'state': 'running',
      'active_ms': old?['active_ms'] ?? 0,
      'reading_id': old?['reading_id'],
      'input_json': jsonEncode(input),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    progress.attachTask(id, attempt, onEvent: _pendingEvents.add);
    progress.start(
      plan.mode,
      stageOrder: plan.nodes.map((n) => n.stage).toList(),
    );
    if (resumed) {
      progress.notice(
        'استئناف من نقطة حفظ سابقة: يُعاد استخدام ما بقيت مدخلاته صالحًا، وتُحفظ المراحل المرفوضة دون اعتمادها.',
      );
    }
    progress.event(
      'task_started',
      data: {
        'resumed': resumed,
        'sourceCommit': executionSourceCommit,
        'contract': executionContractVersion,
        'plan': plan.toJson(),
        'resourcePolicy':
            'existing exclusive inference gate; sequential stages',
      },
    );
  }

  Future<void> refineQuestionPlan(
    Map<String, Object?> questionPlan,
    Map<String, Object?> conditions,
  ) async {
    final refined = {
      ...plan.toJson(),
      'questionPlan': questionPlan,
      'conditions': conditions,
      'questionShape': (questionPlan['axes'] as List).length > 1
          ? 'multiple_axes'
          : 'single_or_whole_question',
    };
    await store.db.update(
      'ai_execution_tasks',
      {'plan': jsonEncode(refined)},
      where: 'id=?',
      whereArgs: [id],
    );
    progress.event(
      'plan_refined',
      data: {
        'axisCount': (questionPlan['axes'] as List).length,
        'conditions': conditions,
      },
    );
  }

  void assignments(OperationPlan? operation) {
    if (operation == null) return;
    for (final node in plan.nodes) {
      final role = node.role;
      if (role == null) continue;
      final assignment = operation.of(role);
      progress.requested(node.stage, {
        'role': role.name,
        'mode': operation.mode.name,
        'modelId': assignment.entry?.id,
        'engine': assignment.entry?.engine,
        'expectedWeightsIdentity': assignment.entry?.weightId,
        'failure': assignment.failure?.name,
        'actualExecutionProven': false,
      });
    }
  }

  Future<T> run<T>(
    StageId stage, {
    required Object? input,
    required Future<T> Function() action,
    required Object? Function(T) encode,
    required T Function(Object?) decode,
    bool cacheable = true,
    bool reusePartial = false,
    StageState Function(T)? outcome,
    String? checkpoint,
    Object? componentInput,
  }) async {
    await validate();
    final node = plan.nodes.where((n) => n.stage == stage).firstOrNull;
    if (node == null) {
      throw StateError('المرحلة ليست في خطة التنفيذ: ${stage.name}');
    }
    for (final d in node.dependencies) {
      final state = progress.stateOf(d);
      if (state == null ||
          state == StageState.pending ||
          state == StageState.running ||
          state == StageState.failed ||
          state == StageState.cancelled) {
        throw StateError('لم تكتمل اعتمادية ${d.name} قبل ${stage.name}');
      }
    }
    final fingerprint = executionHash({
      'input': input,
      'dependencies': {for (final d in node.dependencies) d.name: _products[d]},
    });
    final slot = checkpoint == null ? stage.name : '${stage.name}/$checkpoint';
    final componentHash = componentInput == null
        ? fingerprint
        : executionHash(componentInput);
    final old = resumed ? await store.artifact(id, stage, slot: slot) : null;
    _componentCompatibility[slot] =
        old != null && old['component_hash'] == componentHash;
    if (cacheable &&
        old != null &&
        old['input_hash'] == fingerprint &&
        (old['state'] == 'done' ||
            old['state'] == 'skipped' ||
            (reusePartial && old['state'] == 'partial'))) {
      final raw = jsonDecode(old['output'] as String);
      if (executionHash(raw) != old['output_hash']) {
        throw StateError('تلف ناتج مرحلة محفوظ؛ لم يُعتمد');
      }
      checkCancelled?.call();
      progress.begin(stage, 'استعادة ناتج صالح من نقطة الحفظ');
      final value = decode(raw);
      _products[stage] = old['output_hash'] as String;
      progress.end(
        stage,
        StageState.values.byName(old['state'] as String),
        'استعيدت المرحلة؛ لم يُشغّل نموذج',
      );
      progress.event(
        'checkpoint_reused',
        stage: stage,
        data: {'outputHash': old['output_hash'], 'actualModel': null},
      );
      return value;
    }
    progress.begin(stage);
    await store.save(
      id,
      stage,
      fingerprint,
      null,
      StageState.running,
      slot: slot,
      expectedAttempt: attempt,
      componentHash: componentHash,
    );
    await flush();
    try {
      final value = await action();
      await validate();
      if (progress.assignmentViolations.isNotEmpty) {
        throw StateError(
          'نُفذت أوزان مختلفة عن الإسناد المتحقق؛ لم يُعتمد الناتج',
        );
      }
      if (progress.stateOf(stage) == StageState.running) {
        progress.end(stage, outcome?.call(value) ?? StageState.done);
      }
      final raw = encode(value);
      _products[stage] = executionHash(raw);
      await store.save(
        id,
        stage,
        fingerprint,
        raw,
        progress.stateOf(stage) ?? StageState.done,
        slot: slot,
        expectedAttempt: attempt,
        componentHash: componentHash,
      );
      progress.event(
        'checkpoint_saved',
        stage: stage,
        data: {'outputHash': _products[stage]},
      );
      await flush();
      return value;
    } on AiCancelled {
      progress.cancelRunning();
      rethrow;
    } catch (e) {
      progress.end(stage, StageState.failed, e.toString());
      progress.failure(
        stage,
        e is ExecutionInputChanged
            ? e.code
            : e is ExecutionBudgetFailure
            ? (e.measured
                  ? 'context_budget_exhausted'
                  : 'context_budget_estimate')
            : 'stage_exception',
        e.toString(),
      );
      await flush();
      rethrow;
    }
  }

  Future<void> validate() async {
    final owner = await store.task(id);
    if (owner == null || owner['attempt'] != attempt) {
      throw StateError('المهمة استؤنفت بمحاولة أخرى؛ لا تعتمد نتيجة متأخرة');
    }
    checkCancelled?.call();
    await validateInputs?.call();
    checkCancelled?.call();
    if (progress.assignmentViolations.isNotEmpty) {
      throw StateError('اختلاف هوية أوزان منفذة عن الإسناد؛ لا اعتماد');
    }
  }

  Future<void> preserveResult(Object output, StageState state) async {
    await store.save(
      id,
      StageId.result,
      executionHash({'attempt': attempt}),
      output,
      state,
      expectedAttempt: attempt,
    );
    progress.event(
      'result_preserved',
      stage: StageId.result,
      data: {'outputHash': executionHash(output)},
    );
    await flush();
  }

  Future<void> readingCheckpoint(String reading) async {
    if (reading.isEmpty) return;
    await store.db.update(
      'ai_execution_tasks',
      {'reading_id': reading},
      where: 'id=?',
      whereArgs: [id],
    );
    progress.event(
      'checkpoint_linked',
      stage: StageId.read,
      data: {'readerRunId': reading},
    );
  }

  Future<void> returnTo(ExecutionReturn request) async {
    checkCancelled?.call();
    requestedReturn=request;
    returnTarget=request.target;
    final affected = plan.affectedBy(request.target);
    for (final s in affected) {
      _products.remove(s);
      await store.invalidate(id, s, request.code);
    }
    progress.event(
      'directed_return',
      stage: request.target,
      data: {
        ...request.toJson(),
        'invalidated': affected.map((s) => s.name).toList(),
      },
    );
    await flush();
  }

  Future<void> flush() {
    if (_persistenceFailure != null) {
      return Future<void>.error(_persistenceFailure!);
    }
    if (_flushing != null) return _flushing!;
    final operation = () async {
      while (_pendingEvents.isNotEmpty) {
        final pending = List<ExecutionEvent>.of(_pendingEvents);
        _pendingEvents.clear();
        final batch = store.db.batch();
        for (final e in pending) {
          batch.insert('ai_execution_events', {
            'task_id': e.taskId,
            'attempt': e.attempt,
            'sequence': e.sequence,
            'event': e.encode(),
          });
        }
        await batch.commit(noResult: true);
      }
    }();
    _flushing = operation;
    return operation.whenComplete(() => _flushing = null);
  }

  Future<void> finish(String state) async {
    if (_closed) return;
    _closed = true;
    progress.event(
      'task_finished',
      data: {'state': state, 'attemptElapsedMs': progress.elapsedMilliseconds},
    );
    await flush();
    await store.db.rawUpdate(
      'UPDATE ai_execution_tasks SET state=?,active_ms=active_ms+? WHERE id=? AND attempt=?',
      [state, progress.elapsedMilliseconds, id, attempt],
    );
    progress.detachTask();
  }
}
