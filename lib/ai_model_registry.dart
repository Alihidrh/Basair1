import 'dart:convert';
import 'dart:math';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_model_catalog.dart';
import 'ai_model_identity.dart';

/// IA-02: engine-independent model registry.
///
/// This is a *definition* layer (what a model is, what it may be used for,
/// which one is the default per task, what state it is in). It never loads a
/// model, never touches weight files, never hashes, never deletes anything and
/// never changes the embedding index identity. File facts (paths, sizes, weight
/// SHA-256) stay in [ModelCatalog]/[CatalogModel]; the registry only references
/// them by `catalogId`. Nothing in this file names a concrete model.
const registryMetaKey = 'ai_model_registry_v1';
const maxRegistryEntries = 512;
const maxRegistryBytes = 4 * 1024 * 1024;
const maxTestRecords = 50;

const engineLlamaCpp = 'llama.cpp';
const engineOllama = 'ollama';
const engineExternal = 'external';

enum ModelOrigin { localFile, ollamaModel, externalProvider }

enum ModelKind { unknown, llm, embedding, reranker }

/// Tasks a model can be the default for. IA-22 maps operation modes onto these.
enum ModelTask { chat, read, analyze, classify, review, embedding, rerank,
  plan, query, extract, gap, synthesize, write, correct, languageCheck }

/// Legacy records retain their original task names and permissions. New roles
/// inherit the corresponding legacy capability only; this is not a quality claim.
ModelTask legacyTask(ModelTask task)=>switch(task) {
  ModelTask.plan||ModelTask.query||ModelTask.gap=>ModelTask.classify,
  ModelTask.extract=>ModelTask.read,
  ModelTask.synthesize=>ModelTask.analyze,
  ModelTask.write||ModelTask.correct=>ModelTask.chat,
  ModelTask.languageCheck=>ModelTask.review,
  _=>task,
};
const languageTasks=<ModelTask>{ModelTask.chat,ModelTask.read,ModelTask.analyze,ModelTask.classify,ModelTask.review,ModelTask.plan,ModelTask.query,ModelTask.extract,ModelTask.gap,ModelTask.synthesize,ModelTask.write,ModelTask.correct,ModelTask.languageCheck};


enum ModelState { registered, ready, loading, running, stopped, problem }

/// Evidence level of a recorded test, mirroring the six-level report key.
/// A scripted/simulated run is [automated] and is never evidence of quality.
enum EvidenceLevel { source, automated, realModel, realLibrary, windows }

const _kindTasks = <ModelKind, Set<ModelTask>>{
  ModelKind.unknown: <ModelTask>{},
  ModelKind.llm: {
    ModelTask.chat,
    ModelTask.read,
    ModelTask.analyze,
    ModelTask.classify,
    ModelTask.review,
    ModelTask.plan,ModelTask.query,ModelTask.extract,ModelTask.gap,ModelTask.synthesize,ModelTask.write,ModelTask.correct,ModelTask.languageCheck,
  },
  ModelKind.embedding: {ModelTask.embedding},
  ModelKind.reranker: {ModelTask.rerank},
};

const _transitions = <ModelState, Set<ModelState>>{
  ModelState.registered: {ModelState.ready, ModelState.problem},
  ModelState.ready: {
    ModelState.loading,
    ModelState.registered,
    ModelState.problem,
  },
  ModelState.loading: {
    ModelState.running,
    ModelState.stopped,
    ModelState.problem,
  },
  ModelState.running: {ModelState.stopped, ModelState.problem},
  ModelState.stopped: {
    ModelState.loading,
    ModelState.ready,
    ModelState.problem,
  },
  ModelState.problem: {ModelState.registered, ModelState.ready},
};

bool canTransition(ModelState from, ModelState to) =>
    from == to || (_transitions[from]?.contains(to) ?? false);

T _enum<T extends Enum>(List<T> values, Object? name, String what) {
  for (final v in values) {
    if (v.name == name) return v;
  }
  throw FormatException('قيمة غير معروفة في سجل النماذج: $what');
}

String _newRegistryId() => List.generate(
  16,
  (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

/// Resource estimates. `null` = unknown (never guessed). `measured` records
/// whether the number came from a real measurement on the owner's machine.
class ResourceNeed {
  const ResourceNeed({this.ramBytes, this.vramBytes, this.measured = false,this.measurementKey});
  final int? ramBytes, vramBytes;
  final bool measured;
  final String? measurementKey;
  Map<String, Object?> toJson() => {
    'ramBytes': ramBytes,
    'vramBytes': vramBytes,
    'measured': measured,
    'measurementKey':measurementKey,
  };
  factory ResourceNeed.fromJson(Map<String, dynamic> j) {
    final ram = j['ramBytes'], vram = j['vramBytes'], measured = j['measured'];
    if ((ram != null && (ram is! int || ram < 0)) ||
        (vram != null && (vram is! int || vram < 0)) ||
        measured is! bool) {
      throw const FormatException('متطلبات موارد غير صالحة');
    }
    return ResourceNeed(
      ramBytes: ram as int?,
      vramBytes: vram as int?,
      measured: measured,measurementKey:j['measurementKey'] as String?,
    );
  }
}

/// A *recorded* test result. Only what actually ran may be recorded.
class ModelTestRecord {
  ModelTestRecord({
    required this.task,
    required this.passed,
    required this.level,
    required this.at,
    this.note = '',
    this.weightsIdentity,this.engineIdentity,this.configurationIdentity,this.questionSetId,this.questionKind,
    this.qualityScore,this.humanReviewed=false,
  }) {
    if(qualityScore!=null&&(!qualityScore!.isFinite||qualityScore!<0||qualityScore!>100))throw const FormatException('درجة تقييم غير صالحة');
    if (note.length > 500) {
      throw const FormatException('ملاحظة نتيجة الاختبار أطول من الحد');
    }
  }
  final ModelTask task;
  final bool passed;
  final EvidenceLevel level;
  final DateTime at;
  final String note;
  final String? weightsIdentity,engineIdentity,configurationIdentity,questionSetId,questionKind;
  final double? qualityScore;
  final bool humanReviewed;
  Map<String, Object?> toJson() => {
    'task': task.name,
    'passed': passed,
    'level': level.name,
    'at': at.toUtc().toIso8601String(),
    'note': note,
    'weightsIdentity':weightsIdentity,'engineIdentity':engineIdentity,'configurationIdentity':configurationIdentity,
    'questionSetId':questionSetId,'questionKind':questionKind,'qualityScore':qualityScore,'humanReviewed':humanReviewed,
  };
  factory ModelTestRecord.fromJson(Map<String, dynamic> j) {
    final passed = j['passed'], at = j['at'], note = j['note'];
    if (passed is! bool || at is! String || note is! String) {
      throw const FormatException('نتيجة اختبار غير صالحة');
    }
    return ModelTestRecord(
      task: _enum(ModelTask.values, j['task'], 'task'),
      passed: passed,
      level: _enum(EvidenceLevel.values, j['level'], 'level'),
      at: DateTime.parse(at).toUtc(),
      note: note,
      weightsIdentity:j['weightsIdentity'] as String?,engineIdentity:j['engineIdentity'] as String?,
      configurationIdentity:j['configurationIdentity'] as String?,questionSetId:j['questionSetId'] as String?,questionKind:j['questionKind'] as String?,
      qualityScore:(j['qualityScore'] as num?)?.toDouble(),humanReviewed:j['humanReviewed']==true,
    );
  }
}

class ModelEntry {
  ModelEntry({
    required this.id,
    required this.name,
    this.version = '',
    required this.origin,
    this.catalogId,
    this.weightId,
    this.providerRef,
    this.kind = ModelKind.unknown,
    Set<ModelTask> tasks = const {},
    List<String> languages = const [],
    this.bytes,
    this.need = const ResourceNeed(),
    required this.engine,
    this.contextLength,
    this.maxNewTokens,
    this.indexId,
    this.state = ModelState.registered,
    this.stateNote = '',
    this.enabled = true,
    List<ModelTestRecord> tests = const [],
    Set<ModelTask> recommendedTasks = const {},
    this.recommendedKind = ModelKind.unknown,
  }) : tasks = Set.unmodifiable(tasks),
       languages = List.unmodifiable(languages),
       tests = List.unmodifiable(tests),
       recommendedTasks = Set.unmodifiable(recommendedTasks) {
    validate();
  }

  /// Registry identity only; NEVER an embedding-index or weight identity.
  final String id;
  final String name, version;
  final ModelOrigin origin;

  /// `CatalogModel.id` for local files (file facts live in the catalog).
  final String? catalogId;

  /// Historical weight identity id copied from the catalog (never recomputed).
  final String? weightId;

  /// Ollama model name or external provider label (no URL, no key stored).
  final String? providerRef;
  final ModelKind kind;
  final Set<ModelTask> tasks;
  final List<String> languages;
  final int? bytes;
  final ResourceNeed need;
  final String engine;
  final int? contextLength, maxNewTokens;

  /// For embedding models: the index identity this model produces vectors for.
  final String? indexId;
  final ModelState state;
  final String stateNote;

  /// External providers are created disabled; enabling is explicit.
  final bool enabled;
  final List<ModelTestRecord> tests;

  /// Hints only. They never become `tasks` without an explicit call.
  final Set<ModelTask> recommendedTasks;
  final ModelKind recommendedKind;

  bool get external => origin == ModelOrigin.externalProvider;
  bool supports(ModelTask task)=>tasks.contains(task)||tasks.contains(legacyTask(task));

  void validate() {
    if (id.isEmpty ||
        id.length > 200 ||
        id.trim() != id ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(id)) {
      throw const FormatException('معرّف نموذج السجل غير صالح');
    }
    if (name.trim().isEmpty || name.length > 200 || version.length > 100) {
      throw const FormatException('اسم أو إصدار النموذج غير صالح');
    }
    if (engine.isEmpty || engine.length > 60) {
      throw const FormatException('محرك النموذج غير صالح');
    }
    if (languages.length > 32 || languages.any((l) => l.isEmpty || l.length > 20)) {
      throw const FormatException('لغات النموذج غير صالحة');
    }
    for (final n in [bytes, contextLength, maxNewTokens]) {
      if (n != null && n < 0) {
        throw const FormatException('رقم سالب في سجل النموذج');
      }
    }
    if (stateNote.length > 500 || tests.length > maxTestRecords) {
      throw const FormatException('حقل حالة أو اختبارات أكبر من الحد');
    }
    switch (origin) {
      case ModelOrigin.localFile:
        if (catalogId == null || catalogId!.isEmpty || providerRef != null) {
          throw const FormatException('نموذج محلي يحتاج مرجع كتالوج فقط');
        }
        if (engine == engineExternal) {
          throw const FormatException('نموذج محلي لا يستخدم محركًا خارجيًا');
        }
      case ModelOrigin.ollamaModel:
        if (providerRef == null || providerRef!.isEmpty || catalogId != null) {
          throw const FormatException('نموذج Ollama يحتاج اسمه فقط');
        }
        if (engine != engineOllama) {
          throw const FormatException('محرك نموذج Ollama يجب أن يكون ollama');
        }
      case ModelOrigin.externalProvider:
        if (providerRef == null || providerRef!.isEmpty || catalogId != null) {
          throw const FormatException('مزود خارجي يحتاج وسمه فقط');
        }
        if (engine != engineExternal) {
          throw const FormatException('محرك المزود الخارجي يجب أن يكون external');
        }
        if (tasks.contains(ModelTask.embedding)) {
          // Would send library text off-device and change index identity.
          throw const FormatException('لا يجوز لمزود خارجي أن يكون نموذج تضمين');
        }
        if ({
          ModelState.loading,
          ModelState.running,
          ModelState.stopped,
        }.contains(state)) {
          throw const FormatException('المزود الخارجي لا يُحمَّل محليًا');
        }
    }
    final allowed = _kindTasks[kind]!;
    if (!tasks.every(allowed.contains)) {
      throw const FormatException('مهام النموذج لا تطابق نوعه');
    }
    if (tasks.contains(ModelTask.embedding) &&
        (indexId == null || indexId!.isEmpty)) {
      throw const FormatException('نموذج التضمين يحتاج هوية فهرس صريحة');
    }
    if (indexId != null && !tasks.contains(ModelTask.embedding)) {
      throw const FormatException('هوية فهرس لغير نموذج تضمين');
    }
  }

  ModelEntry copyWith({
    String? name,
    String? version,
    String? weightId,
    bool clearWeightId = false,
    ModelKind? kind,
    Set<ModelTask>? tasks,
    List<String>? languages,
    int? bytes,
    ResourceNeed? need,
    int? contextLength,
    int? maxNewTokens,
    String? indexId,
    bool clearIndexId = false,
    ModelState? state,
    String? stateNote,
    bool? enabled,
    List<ModelTestRecord>? tests,
    Set<ModelTask>? recommendedTasks,
    ModelKind? recommendedKind,
  }) => ModelEntry(
    id: id,
    name: name ?? this.name,
    version: version ?? this.version,
    origin: origin,
    catalogId: catalogId,
    weightId: clearWeightId ? null : (weightId ?? this.weightId),
    providerRef: providerRef,
    kind: kind ?? this.kind,
    tasks: tasks ?? this.tasks,
    languages: languages ?? this.languages,
    bytes: bytes ?? this.bytes,
    need: need ?? this.need,
    engine: engine,
    contextLength: contextLength ?? this.contextLength,
    maxNewTokens: maxNewTokens ?? this.maxNewTokens,
    indexId: clearIndexId ? null : (indexId ?? this.indexId),
    state: state ?? this.state,
    stateNote: stateNote ?? this.stateNote,
    enabled: enabled ?? this.enabled,
    tests: tests ?? this.tests,
    recommendedTasks: recommendedTasks ?? this.recommendedTasks,
    recommendedKind: recommendedKind ?? this.recommendedKind,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'version': version,
    'origin': origin.name,
    'catalogId': catalogId,
    'weightId': weightId,
    'providerRef': providerRef,
    'kind': kind.name,
    'tasks': (tasks.map((t) => t.name).toList()..sort()),
    'languages': languages,
    'bytes': bytes,
    'need': need.toJson(),
    'engine': engine,
    'contextLength': contextLength,
    'maxNewTokens': maxNewTokens,
    'indexId': indexId,
    'state': state.name,
    'stateNote': stateNote,
    'enabled': enabled,
    'tests': tests.map((t) => t.toJson()).toList(),
    'recommendedTasks': (recommendedTasks.map((t) => t.name).toList()..sort()),
    'recommendedKind': recommendedKind.name,
  };

  factory ModelEntry.fromJson(Map<String, dynamic> j) {
    String? str(String key) {
      final v = j[key];
      if (v != null && v is! String) {
        throw const FormatException('حقل نصي غير صالح في سجل النموذج');
      }
      return v as String?;
    }

    int? integer(String key) {
      final v = j[key];
      if (v != null && v is! int) {
        throw const FormatException('حقل رقمي غير صالح في سجل النموذج');
      }
      return v as int?;
    }

    Set<ModelTask> taskSet(String key) {
      final v = j[key];
      if (v is! List) throw const FormatException('قائمة مهام غير صالحة');
      return {for (final t in v) _enum(ModelTask.values, t, 'task')};
    }

    final languages = j['languages'], tests = j['tests'], need = j['need'];
    final enabled = j['enabled'];
    if (languages is! List ||
        tests is! List ||
        need is! Map ||
        enabled is! bool ||
        languages.any((l) => l is! String)) {
      throw const FormatException('سجل نموذج غير صالح');
    }
    return ModelEntry(
      id: str('id') ?? '',
      name: str('name') ?? '',
      version: str('version') ?? '',
      origin: _enum(ModelOrigin.values, j['origin'], 'origin'),
      catalogId: str('catalogId'),
      weightId: str('weightId'),
      providerRef: str('providerRef'),
      kind: _enum(ModelKind.values, j['kind'], 'kind'),
      tasks: taskSet('tasks'),
      languages: List<String>.from(languages),
      bytes: integer('bytes'),
      need: ResourceNeed.fromJson(Map<String, dynamic>.from(need)),
      engine: str('engine') ?? '',
      contextLength: integer('contextLength'),
      maxNewTokens: integer('maxNewTokens'),
      indexId: str('indexId'),
      state: _enum(ModelState.values, j['state'], 'state'),
      stateNote: str('stateNote') ?? '',
      enabled: enabled,
      tests: [
        for (final t in tests)
          ModelTestRecord.fromJson(Map<String, dynamic>.from(t as Map)),
      ],
      recommendedTasks: taskSet('recommendedTasks'),
      recommendedKind: _enum(
        ModelKind.values,
        j['recommendedKind'],
        'recommendedKind',
      ),
    );
  }
}

/// Outcome of a catalog synchronisation (nothing is ever deleted).
class RegistrySync {
  RegistrySync(this.registry, this.added, this.updated, this.missing);
  final ModelRegistry registry;
  final List<String> added, updated, missing;
}

/// Per-send external permission. The grant is a *parameter of one send*, never
/// persisted, so enabling a provider can never become a standing permission.
bool externalSendAllowed(ModelEntry entry, {required bool grantForThisSend}) =>
    entry.external &&
    entry.enabled &&
    entry.state != ModelState.problem &&
    grantForThisSend;

/// Immutable registry value. Every mutator returns a new registry or throws.
class ModelRegistry {
  ModelRegistry({
    this.revision = 0,
    List<ModelEntry> entries = const [],
    Map<ModelTask, String> defaults = const {},
  }) : entries = List.unmodifiable(entries),
       defaults = Map.unmodifiable(defaults) {
    if (entries.length > maxRegistryEntries ||
        entries.map((e) => e.id).toSet().length != entries.length) {
      throw const FormatException('حدود أو معرفات سجل النماذج غير صالحة');
    }
    for (final d in defaults.entries) {
      final e = _find(d.value);
      if (e == null || !e.supports(d.key)) {
        throw const FormatException('افتراضي مهمة يشير إلى نموذج غير صالح');
      }
    }
  }
  final int revision;
  final List<ModelEntry> entries;
  final Map<ModelTask, String> defaults;

  ModelEntry? _find(String id) {
    for (final e in entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  ModelEntry? byId(String id) => _find(id);
  ModelEntry? byCatalogId(String catalogId) {
    for (final e in entries) {
      if (e.catalogId == catalogId) return e;
    }
    return null;
  }

  ModelRegistry _with({List<ModelEntry>? entries, Map<ModelTask, String>? defaults}) =>
      ModelRegistry(
        revision: revision + 1,
        entries: entries ?? this.entries,
        defaults: defaults ?? this.defaults,
      );

  ModelEntry _require(String id) =>
      _find(id) ?? (throw const FormatException('نموذج غير موجود في السجل'));

  ModelRegistry add(ModelEntry entry) {
    if (_find(entry.id) != null) {
      throw const FormatException('معرّف مكرر في سجل النماذج');
    }
    if (entry.catalogId != null && byCatalogId(entry.catalogId!) != null) {
      throw const FormatException('مرجع الكتالوج مسجل لنموذج آخر');
    }
    return _with(entries: [...entries, entry]);
  }

  /// Registers an external provider reference: disabled until explicit enable.
  ModelRegistry addExternalProvider({
    required String name,
    required String providerRef,
    Set<ModelTask> tasks = const {},
    String Function()? newId,
  }) => add(
    ModelEntry(
      id: (newId ?? _newRegistryId)(),
      name: name,
      origin: ModelOrigin.externalProvider,
      providerRef: providerRef,
      engine: engineExternal,
      kind: tasks.isEmpty ? ModelKind.unknown : ModelKind.llm,
      tasks: tasks,
      enabled: false,
    ),
  );

  ModelRegistry replace(ModelEntry updated) {
    _require(updated.id);
    final list = [for (final e in entries) e.id == updated.id ? updated : e];
    final kept = {
      for (final d in defaults.entries)
        if (updated.id != d.value || updated.supports(d.key)) d.key: d.value,
    };
    return _with(entries: list, defaults: kept);
  }

  /// Removes the registry record only. Weights and catalog are untouched.
  ModelRegistry remove(String id) {
    _require(id);
    return _with(
      entries: entries.where((e) => e.id != id).toList(),
      defaults: {
        for (final d in defaults.entries)
          if (d.value != id) d.key: d.value,
      },
    );
  }

  ModelRegistry setState(String id, ModelState next, {String note = ''}) {
    final e = _require(id);
    if (!canTransition(e.state, next)) {
      throw FormatException('انتقال حالة غير مسموح: ${e.state.name} → ${next.name}');
    }
    if (next == ModelState.problem && note.trim().isEmpty) {
      throw const FormatException('حالة المشكلة تحتاج وصفًا');
    }
    return replace(e.copyWith(state: next, stateNote: next == ModelState.problem ? note : ''));
  }

  ModelRegistry setEnabled(String id, bool enabled) {
    final e = _require(id);
    final next = replace(e.copyWith(enabled: enabled));
    return enabled ? next : next._dropDefaultsOf(id);
  }

  ModelRegistry _dropDefaultsOf(String id) => _with(
    defaults: {
      for (final d in defaults.entries)
        if (d.value != id) d.key: d.value,
    },
  );

  /// Owner-confirmed assignment of kind/tasks. Embedding needs an explicit
  /// index identity and is therefore refused here without [indexId].
  ModelRegistry assign(
    String id, {
    required ModelKind kind,
    required Set<ModelTask> tasks,
    String? indexId,
    List<String>? languages,
  }) {
    final e = _require(id);
    return replace(
      e.copyWith(
        kind: kind,
        tasks: tasks,
        languages: languages,
        indexId: indexId,
        clearIndexId: !tasks.contains(ModelTask.embedding),
      ),
    );
  }

  /// Applies the recommendation hint of an entry (explicit call only).
  ModelRegistry applyRecommended(String id, {String? indexId}) {
    final e = _require(id);
    if (e.recommendedKind == ModelKind.unknown || e.recommendedTasks.isEmpty) {
      throw const FormatException('لا توصية متاحة لهذا النموذج');
    }
    return assign(id, kind: e.recommendedKind, tasks: e.recommendedTasks, indexId: indexId);
  }

  bool eligibleFor(ModelEntry e, ModelTask task) =>
      e.supports(task) &&
      e.enabled &&
      e.state != ModelState.problem &&
      (!e.external || e.enabled);

  /// [activeIndexId] is the identity of the live vector index. An embedding
  /// default whose index identity differs is refused (T14): switching it
  /// would silently mix indexes.
  ModelRegistry setDefault(String id, ModelTask task, {String? activeIndexId}) {
    final e = _require(id);
    if (!e.supports(task)) {
      throw const FormatException('النموذج غير مخصص لهذه المهمة');
    }
    if (!eligibleFor(e, task)) {
      throw const FormatException('النموذج غير صالح الآن كافتراضي (مشكلة أو مزود معطّل)');
    }
    if (task == ModelTask.embedding &&
        activeIndexId != null &&
        e.indexId != activeIndexId) {
      throw const FormatException(
        'هوية فهرس النموذج تختلف عن الفهرس الحالي؛ يلزم فهرس مستقل وقياس وموافقة',
      );
    }
    return _with(defaults: {...defaults, task: id});
  }

  ModelRegistry clearDefault(ModelTask task) =>
      _with(defaults: {
        for (final d in defaults.entries)
          if (d.key != task) d.key: d.value,
      });

  /// The default entry for a task, or null when none is set or it is no longer
  /// eligible (problem/disabled). Callers must handle null; there is no
  /// silent fallback to some other model.
  ModelEntry? defaultFor(ModelTask task) {
    final id = defaults[task];
    final e = id == null ? null : _find(id);
    return e != null && eligibleFor(e, task) ? e : null;
  }

  ModelRegistry recordTest(String id, ModelTestRecord record) {
    final e = _require(id);
    if (!e.supports(record.task)) {
      throw const FormatException('اختبار لمهمة غير مخصصة للنموذج');
    }
    final list = [...e.tests, record];
    return replace(
      e.copyWith(
        tests: list.length > maxTestRecords
            ? list.sublist(list.length - maxTestRecords)
            : list,
      ),
    );
  }

  /// Best real evidence level recorded as passed for a task (null = none).
  EvidenceLevel? bestPassedLevel(String id, ModelTask task) {
    EvidenceLevel? best;
    for (final t in _require(id).tests) {
      if (t.task == task && t.passed && (best == null || t.level.index > best.index)) {
        best = t.level;
      }
    }
    return best;
  }

  /// Reflects the file catalog into the registry. Adds entries for new catalog
  /// models (registered, no tasks), refreshes size/context, flags a changed
  /// weight identity or a vanished catalog record as `problem`. Never deletes.
  RegistrySync syncCatalog(ModelCatalog catalog, {String Function()? newId, String? onlyCatalogId}) {
    var next = this;
    final added = <String>[], updated = <String>[], missing = <String>[];
    final seen = <String>{};
    for (final m in catalog.models) {
      if (onlyCatalogId != null && m.id != onlyCatalogId) continue;
      seen.add(m.id);
      final weightId = m.complete ? m.identity?.id : null;
      final header = m.header;
      final hint = m.identity == null ? null : knownWeightRole(m.identity!);
      final existing = next.byCatalogId(m.id);
      if (existing == null) {
        final kind = switch (hint) {
          'jais3' || 'legacy' => ModelKind.llm,
          'embedding' => ModelKind.embedding,
          'reranker' => ModelKind.reranker,
          _ => ModelKind.unknown,
        };
        final tasks = switch (hint) {
          'jais3' => {ModelTask.chat, ModelTask.read, ModelTask.analyze},
          'legacy' => {ModelTask.chat},
          'embedding' => {ModelTask.embedding},
          'reranker' => {ModelTask.rerank},
          _ => <ModelTask>{},
        };
        next = next.add(
          ModelEntry(
            id: (newId ?? _newRegistryId)(),
            name: m.name,
            version: (m.metadata['general.version'] as String?) ?? '',
            origin: ModelOrigin.localFile,
            catalogId: m.id,
            weightId: weightId,
            bytes: m.bytes,
            engine: engineLlamaCpp,
            contextLength: header.context,
            state: m.complete ? ModelState.registered : ModelState.problem,
            stateNote: m.complete ? '' : 'أجزاء الملفات غير مكتملة في الكتالوج',
            recommendedKind: kind,
            recommendedTasks: tasks,
          ),
        );
        added.add(m.id);
        continue;
      }
      var e = existing;
      final changedIdentity =
          e.weightId != null && weightId != null && e.weightId != weightId;
      e = e.copyWith(
        bytes: m.bytes,
        contextLength: header.context,
        weightId: weightId,
      );
      if (changedIdentity) {
        e = e.copyWith(
          state: ModelState.problem,
          stateNote: 'تغيرت بصمة الأوزان؛ أعد التحقق والاعتماد',
        );
      } else if (!m.complete && e.state != ModelState.problem) {
        e = e.copyWith(
          state: ModelState.problem,
          stateNote: 'أجزاء الملفات غير مكتملة في الكتالوج',
        );
      }
      if (jsonEncode(e.toJson()) != jsonEncode(existing.toJson())) {
        next = next.replace(e);
        updated.add(m.id);
      }
    }
    for (final e in next.entries) {
      if (onlyCatalogId == null && e.origin == ModelOrigin.localFile &&
          !seen.contains(e.catalogId) &&
          e.state != ModelState.problem) {
        next = next.replace(
          e.copyWith(
            state: ModelState.problem,
            stateNote: 'سجل الكتالوج لهذا النموذج غير موجود',
          ),
        );
        missing.add(e.catalogId!);
      }
    }
    return RegistrySync(next, added, updated, missing);
  }

  String encode() => jsonEncode({
    'version': 1,
    'revision': revision,
    'entries': entries.map((e) => e.toJson()).toList(),
    'defaults': {for (final d in defaults.entries) d.key.name: d.value},
  });

  factory ModelRegistry.decode(String text) {
    if (text.length > maxRegistryBytes) {
      throw const FormatException('سجل النماذج أكبر من الحد الآمن');
    }
    final j = jsonDecode(text);
    if (j is! Map || j['version'] != 1) {
      throw const FormatException('إصدار سجل النماذج غير مدعوم');
    }
    final revision = j['revision'], list = j['entries'], defs = j['defaults'];
    if (revision is! int || revision < 0 || list is! List || defs is! Map) {
      throw const FormatException('سجل النماذج غير صالح');
    }
    return ModelRegistry(
      revision: revision,
      entries: [
        for (final e in list)
          ModelEntry.fromJson(Map<String, dynamic>.from(e as Map)),
      ],
      defaults: {
        for (final d in defs.entries)
          _enum(ModelTask.values, d.key, 'task'): d.value as String,
      },
    );
  }
}

/// Persists the registry under its own `local_meta` key, separate from the
/// file catalog. Writes are compare-and-swap on `revision` so a stale screen
/// cannot overwrite a newer registry.
class ModelRegistryStore {
  ModelRegistryStore(this.db);
  final Database db;

  Future<ModelRegistry> load() async {
    final rows = await db.query(
      'local_meta',
      where: 'key=?',
      whereArgs: [registryMetaKey],
    );
    return rows.isEmpty
        ? ModelRegistry()
        : ModelRegistry.decode(rows.single['value'] as String);
  }

  /// [base] is the registry the change was derived from. Saved only if the
  /// stored revision still equals `base.revision`.
  Future<void> save(ModelRegistry next, {required ModelRegistry base}) async {
    final encoded = next.encode();
    ModelRegistry.decode(encoded);
    await db.transaction((txn) async {
      final rows = await txn.query(
        'local_meta',
        where: 'key=?',
        whereArgs: [registryMetaKey],
      );
      final stored = rows.isEmpty
          ? 0
          : ModelRegistry.decode(rows.single['value'] as String).revision;
      if (stored != base.revision) {
        throw StateError('تغير سجل النماذج؛ أعد تحميله');
      }
      await txn.insert('local_meta', {
        'key': registryMetaKey,
        'value': encoded,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }
}
