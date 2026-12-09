import 'dart:convert';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_model_registry.dart';

/// IA-22: the three operation modes and a pure assignment resolver.
///
/// Naming (kept apart on purpose):
///  * `AiOptions.singleModel` = memory policy: how many sessions the engine
///    keeps resident. Untouched here.
///  * `AiOptions.mode`/chat kinds = conversation type. Untouched here.
///  * [AiOperationMode] (setting `aiOperationMode`) = who decides which
///    registered model serves which task.
///
/// Nothing here loads a model, touches weights, an index, or Ollama; there are
/// no model names. The resolver reads only the [ModelRegistry] and settings.
typedef TaskRole = ModelTask;

const operationModeMetaKey = 'ai_operation_mode_v1';

enum AiOperationMode { auto, single, manual }

/// Language-model tasks (the ones a "single model" mode must serve alone).
const generativeTasks = languageTasks;

class OperationSettings {
  OperationSettings({
    this.mode = AiOperationMode.auto,
    this.singleModelId,
    Map<ModelTask, String> manual = const {},
  }) : manual = Map.unmodifiable(manual) {
    if (singleModelId != null &&
        (singleModelId!.isEmpty || singleModelId!.length > 200)) {
      throw const FormatException('معرّف نموذج الوضع الواحد غير صالح');
    }
    for (final id in manual.values) {
      if (id.isEmpty || id.length > 200) {
        throw const FormatException('معرّف نموذج الإسناد اليدوي غير صالح');
      }
    }
  }
  final AiOperationMode mode;
  final String? singleModelId;
  final Map<ModelTask, String> manual;

  OperationSettings copyWith({
    AiOperationMode? mode,
    String? singleModelId,
    bool clearSingle = false,
    Map<ModelTask, String>? manual,
  }) => OperationSettings(
    mode: mode ?? this.mode,
    singleModelId: clearSingle ? null : (singleModelId ?? this.singleModelId),
    manual: manual ?? this.manual,
  );

  String encode() => jsonEncode({
    'version': 1,
    'aiOperationMode': mode.name,
    'singleModelId': singleModelId,
    'manual': {
      for (final k in (manual.keys.toList()..sort((a, b) => a.name.compareTo(b.name))))
        k.name: manual[k],
    },
  });

  factory OperationSettings.decode(String text) {
    if (text.length > 64 * 1024) {
      throw const FormatException('إعداد وضع التشغيل أكبر من الحد');
    }
    final j = jsonDecode(text);
    if (j is! Map || j['version'] != 1) {
      throw const FormatException('إصدار إعداد وضع التشغيل غير مدعوم');
    }
    final mode = j['aiOperationMode'], single = j['singleModelId'], man = j['manual'];
    if (mode is! String || (single != null && single is! String) || man is! Map) {
      throw const FormatException('إعداد وضع التشغيل غير صالح');
    }
    final m = AiOperationMode.values.where((v) => v.name == mode);
    if (m.isEmpty) {
      throw const FormatException('وضع تشغيل غير معروف');
    }
    final manual = <ModelTask, String>{};
    for (final e in man.entries) {
      final t = ModelTask.values.where((v) => v.name == e.key);
      if (t.isEmpty || e.value is! String) {
        throw const FormatException('إسناد يدوي غير صالح');
      }
      manual[t.single] = e.value as String;
    }
    return OperationSettings(
      mode: m.single,
      singleModelId: single as String?,
      manual: manual,
    );
  }
}

enum AssignmentSource { registryDefault, inferredSole, singleChoice, manualChoice, evaluated, compatibleResources }

enum AssignmentFailure {
  noDefault,
  ambiguous,
  notAssigned,
  unknownModel,
  ineligible,
  taskNotSupported,
  indexMismatch,
  noSingleChoice,
  notALanguageModel,
}

class TaskAssignment {
  const TaskAssignment.ok(this.task, ModelEntry this.entry, this.source)
    : failure = null,
      reason = '';
  const TaskAssignment.failed(this.task, AssignmentFailure this.failure, this.reason)
    : entry = null,
      source = null;
  final ModelTask task;
  final ModelEntry? entry;
  final AssignmentSource? source;
  final AssignmentFailure? failure;
  final String reason;
  bool get ok => failure == null;

  /// External providers still require an explicit per-send grant at send time.
  bool get requiresSendGrant => entry?.external ?? false;
}

class OperationPlan {
  OperationPlan(this.mode, Map<ModelTask, TaskAssignment> assignments)
    : assignments = Map.unmodifiable(assignments);
  final AiOperationMode mode;
  final Map<ModelTask, TaskAssignment> assignments;
  TaskAssignment of(ModelTask task) => assignments[task]??assignments[legacyTask(task)]??TaskAssignment.failed(task,AssignmentFailure.notAssigned,'لا إسناد لهذا الدور');

  /// Distinct registry ids of language models used by this plan.
  Set<String> get languageModelIds => {
    for (final a in assignments.values)
      if (a.ok && generativeTasks.contains(a.task)) a.entry!.id,
  };

  /// Everything the plan would put in memory, support models included.
  Set<String> get allModelIds => {
    for (final a in assignments.values)
      if (a.ok) a.entry!.id,
  };
  List<ModelTask> get unassigned => [
    for (final t in ModelTask.values)
      if (!assignments[t]!.ok) t,
  ];
}

String _failureText(AssignmentFailure f) => switch (f) {
  AssignmentFailure.noDefault => 'لا نموذج افتراضي لهذه المهمة',
  AssignmentFailure.ambiguous => 'أكثر من نموذج صالح ولا افتراضي محدد؛ اختر افتراضيًا',
  AssignmentFailure.notAssigned => 'لم يُسنَد نموذج لهذه المهمة يدويًا',
  AssignmentFailure.unknownModel => 'النموذج المحدد غير موجود في السجل',
  AssignmentFailure.ineligible => 'النموذج غير صالح الآن (مشكلة أو مزود معطّل)',
  AssignmentFailure.taskNotSupported => 'النموذج غير مخصص لهذه المهمة',
  AssignmentFailure.indexMismatch => 'هوية فهرس نموذج التضمين تختلف عن الفهرس الحالي',
  AssignmentFailure.noSingleChoice => 'لم يُختر النموذج الوحيد',
  AssignmentFailure.notALanguageModel => 'النموذج المختار ليس نموذج لغة',
};

TaskAssignment _fail(ModelTask t, AssignmentFailure f) =>
    TaskAssignment.failed(t, f, _failureText(f));

/// Validates that [entry] may serve [task]. Shared by every mode so no mode can
/// bypass the T14 index guard or the eligibility rules.
AssignmentFailure? _check(
  ModelRegistry registry,
  ModelEntry entry,
  ModelTask task,
  String? activeIndexId,
) {
  if (!entry.supports(task)) return AssignmentFailure.taskNotSupported;
  if (!registry.eligibleFor(entry, task)) return AssignmentFailure.ineligible;
  if (task == ModelTask.embedding &&
      activeIndexId != null &&
      entry.indexId != activeIndexId) {
    return AssignmentFailure.indexMismatch;
  }
  return null;
}

/// Pure. Never loads, never falls back across modes, never invents a model.
///
/// * auto: registry default; else the single eligible LOCAL model for the task
///   (never for embedding — T14 — and never an external provider); else a
///   named failure.
/// * single: the chosen language model serves every task it is registered for;
///   a task it does not support is unassigned, never given to a second
///   language model. Embedding/rerank (support models) follow the auto rule.
/// * manual: only explicit choices; no defaults, no inference.
OperationPlan resolveOperation(
  ModelRegistry registry,
  OperationSettings settings, {
  String? activeIndexId,
  RoutingContext? routing,
}) {
  final out = <ModelTask, TaskAssignment>{};

  TaskAssignment viaAuto(ModelTask task) {
    if(routing!=null&&task!=ModelTask.embedding) {
      final proven=[for(final e in registry.entries)if(!e.external&&_check(registry,e,task,activeIndexId)==null&&routing.incompatible(e,task)==null)e];
      if(proven.any((e)=>routing.score(e,task)!=null))return routing.choose(task,proven);
    }
    final d = registry.defaults[task]??registry.defaults[legacyTask(task)];
    if (d != null) {
      final e = registry.byId(d);
      if (e == null) return _fail(task, AssignmentFailure.unknownModel);
      final f = _check(registry, e, task, activeIndexId);
      if(f==null&&routing?.incompatible(e,task)!=null)return TaskAssignment.failed(task,AssignmentFailure.ineligible,routing!.incompatible(e,task)!);
      return f == null
          ? TaskAssignment.ok(task, e, AssignmentSource.registryDefault)
          : _fail(task, f);
    }
    if (task == ModelTask.embedding) {
      return _fail(task, AssignmentFailure.noDefault);
    }
    final candidates = [
      for (final e in registry.entries)
        if (!e.external && _check(registry, e, task, activeIndexId) == null) e,
    ];
    if(routing!=null&&candidates.isNotEmpty) {return routing.choose(task,candidates);}
    if (candidates.length == 1) {
      return TaskAssignment.ok(task, candidates.single, AssignmentSource.inferredSole);
    }
    return _fail(
      task,
      candidates.isEmpty ? AssignmentFailure.noDefault : AssignmentFailure.ambiguous,
    );
  }

  for (final task in ModelTask.values) {
    switch (settings.mode) {
      case AiOperationMode.auto:
        out[task] = viaAuto(task);
      case AiOperationMode.single:
        if (!generativeTasks.contains(task)) {
          out[task] = viaAuto(task);
          break;
        }
        final id = settings.singleModelId;
        if (id == null) {
          out[task] = _fail(task, AssignmentFailure.noSingleChoice);
          break;
        }
        final e = registry.byId(id);
        if (e == null) {
          out[task] = _fail(task, AssignmentFailure.unknownModel);
        } else if (e.kind != ModelKind.llm) {
          out[task] = _fail(task, AssignmentFailure.notALanguageModel);
        } else {
          var f = _check(registry, e, task, activeIndexId);
          // In operational single mode the owner's one language-model choice
          // authorizes all linguistic calls supported by the real adapter.
          // Task declarations remain strict for manual mode and legacy API use.
          if(routing!=null&&generativeTasks.contains(task)&&e.tasks.any(generativeTasks.contains)&&e.enabled&&e.state!=ModelState.problem&&!e.external)f=null;
          out[task] = f == null
              ? TaskAssignment.ok(task, e, AssignmentSource.singleChoice)
              : _fail(task, f);
        }
      case AiOperationMode.manual:
        final id = settings.manual[task]??settings.manual[legacyTask(task)];
        if (id == null) {
          out[task] = _fail(task, AssignmentFailure.notAssigned);
          break;
        }
        final e = registry.byId(id);
        if (e == null) {
          out[task] = _fail(task, AssignmentFailure.unknownModel);
        } else {
          final f = _check(registry, e, task, activeIndexId);
          out[task] = f == null
              ? TaskAssignment.ok(task, e, AssignmentSource.manualChoice)
              : _fail(task, f);
        }
    }
  }
  if(routing!=null) {
    for(final task in out.keys.toList()) {final a=out[task]!;if(a.entry!=null) {final why=routing.incompatible(a.entry!,task);if(why!=null)out[task]=TaskAssignment.failed(task,AssignmentFailure.ineligible,why);}}
  }
  return OperationPlan(settings.mode, out);
}

/// Persists only the operation-mode setting under its own `local_meta` key.
/// Switching mode never touches the registry, the catalog or any index table.
class OperationSettingsStore {
  OperationSettingsStore(this.db);
  final Database db;

  Future<OperationSettings> load() async {
    final rows = await db.query(
      'local_meta',
      where: 'key=?',
      whereArgs: [operationModeMetaKey],
    );
    return rows.isEmpty
        ? OperationSettings()
        : OperationSettings.decode(rows.single['value'] as String);
  }

  Future<void> save(OperationSettings settings) async {
    final encoded = settings.encode();
    OperationSettings.decode(encoded);
    await db.transaction((txn) async {
      await txn.insert('local_meta', {
        'key': operationModeMetaKey,
        'value': encoded,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }
}

/// IA-22 consumes existing registry test records (IA-01/17 bridge), not a new
/// evaluator. A score has no routing authority without exact runtime provenance
/// and a human-reviewed real-library question set.
class RoutingContext {
  const RoutingContext({required this.questionKind,required this.configurationIdentity,
    this.engineIdentities=const {},this.compatibility=const {},this.availableRamBytes});
  final String questionKind,configurationIdentity;
  final Map<String,String> engineIdentities,compatibility;
  final int? availableRamBytes;
  String? incompatible(ModelEntry entry,ModelTask task)=>compatibility[entry.id];
  double? score(ModelEntry entry,ModelTask task) {
    final records=entry.tests.where((t)=>t.passed&&t.humanReviewed&&t.task==task&&t.qualityScore!=null&&
      t.weightsIdentity==entry.weightId&&t.weightsIdentity!=null&&
      t.engineIdentity==engineIdentities[entry.engine]&&t.engineIdentity!=null&&
      t.configurationIdentity==configurationIdentity&&t.questionKind==questionKind&&
      t.questionSetId!=null&&t.questionSetId!.isNotEmpty&&
      {EvidenceLevel.realLibrary,EvidenceLevel.windows}.contains(t.level)).toList()..sort((a,b)=>b.at.compareTo(a.at));
    return records.firstOrNull?.qualityScore;
  }
  TaskAssignment choose(ModelTask task,List<ModelEntry> entries) {
    final viable=entries.where((e)=>incompatible(e,task)==null).toList();
    if(viable.isEmpty)return TaskAssignment.failed(task,AssignmentFailure.ineligible,'لا نموذج متوافق مع ملفات التشغيل الحالية');
    final graded={for(final e in viable)if(score(e,task)!=null)e.id:score(e,task)!};
    viable.sort((a,b){
      if(graded.isNotEmpty){final cmp=(graded[b.id]??-1).compareTo(graded[a.id]??-1);if(cmp!=0)return cmp;}
      int fit(ModelEntry e)=>availableRamBytes!=null&&e.need.ramBytes!=null&&e.need.ramBytes!>availableRamBytes!?1:0;
      final fitOrder=fit(a).compareTo(fit(b));if(fitOrder!=0)return fitOrder;
      final bytes=(a.bytes??(1<<62)).compareTo(b.bytes??(1<<62));return bytes!=0?bytes:a.id.compareTo(b.id);
    });
    return TaskAssignment.ok(task,viable.first,graded.containsKey(viable.first.id)?AssignmentSource.evaluated:AssignmentSource.compatibleResources);
  }
}
