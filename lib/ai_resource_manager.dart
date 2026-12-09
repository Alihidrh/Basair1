import 'dart:async';
import 'dart:io';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'local_ai_engine.dart';
import 'local_ai_options.dart';

/// IA-05: ResourceManager — a *decision* layer, not an executor.
///
/// It answers: given what the machine reports right now and what the registry
/// knows about each model, may the operation plan run sequentially (one
/// resident model at a time, the default) or in parallel, and in which
/// load/unload order? It never loads, unloads, downloads or hashes anything,
/// never touches an index, Ollama or any weights file, and never raises the
/// context the engine's memory guard allows.
///
/// Honesty rules baked in:
///  * `null` means unknown; unknown is never guessed and never reported as OK.
///  * Only a need flagged `measured` may block a plan. Estimates only warn.
///  * Parallel is offered only when every needed figure is *measured* and the
///    sum fits; otherwise the default (sequential) is returned with the reason.
///  * The reserve below is a conservative policy constant, NOT a measurement.
///    Real numbers must come from the owner's machine.
const _mib = 1024 * 1024;

/// What the machine reports. All figures are bytes; null = unknown.
class ResourceSnapshot {
  ResourceSnapshot({
    this.totalRamBytes,
    this.availRamBytes,
    this.totalVramBytes,
    this.availVramBytes,
    this.cpuThreads,
    this.source = 'unknown',
    this.gpuSource = 'unknown',
    List<String> notes = const [],
    DateTime? at,
  }) : notes = List.unmodifiable(notes),
       at = at ?? DateTime.now() {
    for (final n in [
      totalRamBytes,
      availRamBytes,
      totalVramBytes,
      availVramBytes,
      cpuThreads,
    ]) {
      if (n != null && n < 0) {
        throw const FormatException('رقم سالب في لقطة الموارد');
      }
    }
    if (totalRamBytes != null &&
        availRamBytes != null &&
        availRamBytes! > totalRamBytes!) {
      throw const FormatException('ذاكرة متاحة أكبر من الإجمالية');
    }
    if (totalVramBytes != null &&
        availVramBytes != null &&
        availVramBytes! > totalVramBytes!) {
      throw const FormatException('VRAM متاحة أكبر من الإجمالية');
    }
  }

  final int? totalRamBytes, availRamBytes, totalVramBytes, availVramBytes;
  final int? cpuThreads;

  /// Where the RAM figures came from (e.g. `linux:/proc/meminfo`).
  final String source, gpuSource;
  final List<String> notes;
  final DateTime at;
  bool get ramKnown => availRamBytes != null;
  bool get vramKnown => availVramBytes != null;
}

/// Reads the machine. Implementations must never throw: failure = unknown.
abstract class ResourceProbe {
  Future<ResourceSnapshot> read();
}

/// A fixed snapshot (tests, or an owner-entered measurement).
class FixedResourceProbe implements ResourceProbe {
  FixedResourceProbe(this.snapshot);
  final ResourceSnapshot snapshot;
  @override
  Future<ResourceSnapshot> read() async => snapshot;
}

typedef TextRunner = Future<String?> Function(String exe, List<String> args);
typedef TextReader = Future<String?> Function(String path);

/// Pure parser: `/proc/meminfo` → (total, available) in bytes, or null.
({int total, int avail})? parseProcMeminfo(String text) {
  int? field(String name) {
    final m = RegExp(
      '^$name:\\s+(\\d+)\\s*kB\\s*\$',
      multiLine: true,
    ).firstMatch(text);
    return m == null ? null : int.parse(m.group(1)!) * 1024;
  }

  final total = field('MemTotal'), avail = field('MemAvailable');
  if (total == null || avail == null || avail > total || total == 0) {
    return null;
  }
  return (total: total, avail: avail);
}

/// Pure parser for the Windows command in [windowsRamCommand], whose output
/// is exactly `total=<bytes>;free=<bytes>`.
({int total, int avail})? parseWindowsRam(String text) {
  final m = RegExp(r'total=(\d+);free=(\d+)').firstMatch(text.trim());
  if (m == null) return null;
  final total = int.parse(m.group(1)!), avail = int.parse(m.group(2)!);
  if (total == 0 || avail > total) return null;
  return (total: total, avail: avail);
}

/// `nvidia-smi --query-gpu=memory.total,memory.free --format=csv,noheader,nounits`
/// prints MiB per GPU. Returns one record per GPU, or empty when unparsable.
List<({int total, int free})> parseNvidiaSmi(String text) {
  final out = <({int total, int free})>[];
  for (final line in text.split(RegExp(r'\r?\n'))) {
    final t = line.trim();
    if (t.isEmpty) continue;
    final m = RegExp(r'^(\d+)\s*,\s*(\d+)$').firstMatch(t);
    if (m == null) return const [];
    final total = int.parse(m.group(1)!) * _mib;
    final free = int.parse(m.group(2)!) * _mib;
    if (free > total) return const [];
    out.add((total: total, free: free));
  }
  return out;
}

const windowsRamCommand =
    r"$o=Get-CimInstance Win32_OperatingSystem; 'total='+($o.TotalVisibleMemorySize*1024)+';free='+($o.FreePhysicalMemory*1024)";

/// Reads RAM (Linux `/proc/meminfo`, Windows CIM through PowerShell), VRAM
/// only through `nvidia-smi` when present, and the logical CPU count.
/// Anything missing stays unknown with a note; it never throws.
///
/// Verification status: the Linux path is exercised in the sandbox; the
/// Windows and `nvidia-smi` paths are covered by parser tests on sample text
/// only and have NOT run on Windows or a GPU.
class SystemResourceProbe implements ResourceProbe {
  SystemResourceProbe({
    String? os,
    TextRunner? run,
    TextReader? readFile,
    int? cpuThreads,
    this.timeout = const Duration(seconds: 6),
  }) : os = os ?? Platform.operatingSystem,
       _run = run ?? _defaultRun,
       _read = readFile ?? _defaultRead,
       _cpu = cpuThreads ?? Platform.numberOfProcessors;
  final String os;
  final TextRunner _run;
  final TextReader _read;
  final int _cpu;
  final Duration timeout;

  static Future<String?> _defaultRun(String exe, List<String> args) async {
    final r = await Process.run(exe, args);
    return r.exitCode == 0 ? r.stdout.toString() : null;
  }

  static Future<String?> _defaultRead(String path) async {
    final f = File(path);
    return await f.exists() ? f.readAsString() : null;
  }

  Future<T?> _guard<T>(Future<T?> Function() job) async {
    try {
      return await job().timeout(timeout);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<ResourceSnapshot> read() async {
    final notes = <String>[];
    ({int total, int avail})? ram;
    var source = 'unknown';
    if (os == 'linux') {
      final text = await _guard(() => _read('/proc/meminfo'));
      ram = text == null ? null : parseProcMeminfo(text);
      source = 'linux:/proc/meminfo';
    } else if (os == 'windows') {
      final text = await _guard(
        () => _run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          windowsRamCommand,
        ]),
      );
      ram = text == null ? null : parseWindowsRam(text);
      source = 'windows:Win32_OperatingSystem';
    } else {
      notes.add('نظام غير مدعوم لقياس الذاكرة: $os');
    }
    if (ram == null && os != 'linux' && os != 'windows') {
      // note already added
    } else if (ram == null) {
      notes.add('تعذّر قراءة الذاكرة؛ تُعامل كغير معروفة');
    }
    final smi = await _guard(
      () => _run('nvidia-smi', [
        '--query-gpu=memory.total,memory.free',
        '--format=csv,noheader,nounits',
      ]),
    );
    final gpus = smi == null ? const <({int total, int free})>[] : parseNvidiaSmi(smi);
    int? vt, vf;
    var gpuSource = 'unknown';
    if (gpus.isEmpty) {
      notes.add('VRAM غير معروفة (nvidia-smi غير متاح أو لا خرج صالح)');
    } else {
      // Conservative: the largest single card; layer splitting across cards
      // is not assumed.
      final best = gpus.reduce((a, b) => a.free >= b.free ? a : b);
      vt = best.total;
      vf = best.free;
      gpuSource = 'nvidia-smi';
      if (gpus.length > 1) {
        notes.add('أكثر من بطاقة: يُستخدم أكبر متاح لبطاقة واحدة فقط');
      }
    }
    return ResourceSnapshot(
      totalRamBytes: ram?.total,
      availRamBytes: ram?.avail,
      totalVramBytes: vt,
      availVramBytes: vf,
      cpuThreads: _cpu,
      source: source,
      gpuSource: gpuSource,
      notes: notes,
    );
  }
}

/// Conservative headroom the plan keeps free. A policy constant, not a
/// measurement; the owner may change it. Defaults are intentionally cautious.
class ResourcePolicy {
  const ResourcePolicy({
    this.reserveRamBytes = 2048 * _mib,
    this.reserveVramBytes = 512 * _mib,
  });
  final int reserveRamBytes, reserveVramBytes;
}

/// One task the plan needs a model for.
class ResourceStage {
  const ResourceStage(this.task, this.entry);
  final ModelTask task;
  final ModelEntry entry;
}

/// Pipeline order a research question follows: understand, embed, rerank,
/// then the language tasks. Used only to order resident-model changes.
const pipelineOrder = <ModelTask>[
  ModelTask.classify,
  ModelTask.embedding,
  ModelTask.rerank,
  ModelTask.read,
  ModelTask.analyze,
  ModelTask.review,
  ModelTask.chat,
];

/// Turns an [OperationPlan] into ordered stages. Unassigned tasks are simply
/// absent here (IA-22 already reports them).
List<ResourceStage> stagesFromOperationPlan(OperationPlan plan) => [
  for (final t in pipelineOrder)
    if (plan.of(t).ok) ResourceStage(t, plan.of(t).entry!),
];

enum ResourceStrategy { sequential, parallel, blocked }

enum StepAction { load, keep, unload }

enum ResourceIssue {
  engineBusy,
  mixedEngines,
  ramWontFit,
  vramMayNotFit,
  ramUnknown,
  needUnknown,
  likelyTooLarge,
  parallelNotOffered,
  residencyMismatch,
  noLocalModels,
}

class ResourceStep {
  const ResourceStep(this.action, this.modelId, [this.task]);
  final StepAction action;
  final String modelId;
  final ModelTask? task;
  @override
  String toString() => '${action.name}:$modelId${task == null ? '' : '@${task!.name}'}';
}

class ResourceFinding {
  const ResourceFinding(this.issue, this.text, {this.modelId, this.blocking = false});
  final ResourceIssue issue;
  final String text;
  final String? modelId;
  final bool blocking;
}

class ResourcePlan {
  ResourcePlan(
    this.strategy,
    List<ResourceStep> steps,
    List<ResourceFinding> findings,
  ) : steps = List.unmodifiable(steps),
      findings = List.unmodifiable(findings);
  final ResourceStrategy strategy;
  final List<ResourceStep> steps;
  final List<ResourceFinding> findings;
  bool get blocked => strategy == ResourceStrategy.blocked;

  /// How many model loads the plan costs (reloads included).
  int get loadCount => steps.where((s) => s.action == StepAction.load).length;
  Iterable<ResourceFinding> get blockers => findings.where((f) => f.blocking);
}

AiInferenceEngine? _engineOf(String engine) => switch (engine) {
  engineLlamaCpp => AiInferenceEngine.llamaCpp,
  engineOllama => AiInferenceEngine.ollama,
  _ => null,
};

/// Pure decision. [activeEngine] is `AiInferenceCoordinator.activeEngine`
/// (read-only): the inference reservation is respected, never bypassed.
ResourcePlan planResources({
  required ResourceSnapshot snapshot,
  required List<ResourceStage> stages,
  required AiOptions options,
  ResourcePolicy policy = const ResourcePolicy(),
  AiInferenceEngine? activeEngine,
  bool preferParallel = false,
}) {
  final findings = <ResourceFinding>[];
  ResourcePlan blocked() =>
      ResourcePlan(ResourceStrategy.blocked, const [], findings);

  // External providers use no local resources (and never load).
  final local = [for (final s in stages) if (!s.entry.external) s];
  if (local.isEmpty) {
    findings.add(
      const ResourceFinding(
        ResourceIssue.noLocalModels,
        'لا نموذج محلي في الخطة؛ لا تحميل ولا موارد محلية مطلوبة',
      ),
    );
    return ResourcePlan(ResourceStrategy.sequential, const [], findings);
  }

  final engines = {for (final s in local) s.entry.engine};
  if (engines.length > 1) {
    findings.add(
      ResourceFinding(
        ResourceIssue.mixedEngines,
        'الخطة تخلط محركات (${engines.join('، ')}) والمنسّق لا يسمح بمحركين معًا',
        blocking: true,
      ),
    );
    return blocked();
  }
  final planned = _engineOf(engines.single);
  if (activeEngine != null && planned != null && activeEngine != planned) {
    findings.add(
      ResourceFinding(
        ResourceIssue.engineBusy,
        'محرك آخر محجوز الآن (${activeEngine.name}); لا يُشغَّل محرك ثانٍ قبل فراغه',
        blocking: true,
      ),
    );
    return blocked();
  }

  final distinct = <String, ModelEntry>{};
  for (final s in local) {
    distinct.putIfAbsent(s.entry.id, () => s.entry);
  }

  final ramBudget = snapshot.availRamBytes == null
      ? null
      : snapshot.availRamBytes! - policy.reserveRamBytes;
  final useGpu = options.gpuLayers > 0;
  final vramBudget = (!useGpu || snapshot.availVramBytes == null)
      ? null
      : snapshot.availVramBytes! - policy.reserveVramBytes;
  if (ramBudget == null) {
    findings.add(
      const ResourceFinding(
        ResourceIssue.ramUnknown,
        'الذاكرة المتاحة غير معروفة؛ لا يُحكم بالاتساع ولا يُعرض توازٍ',
      ),
    );
  }

  var anyBlocker = false;
  for (final e in distinct.values) {
    final ram = e.need.ramBytes, vram = e.need.vramBytes;
    if (ram == null) {
      final w = e.bytes;
      if (ramBudget != null && w != null && w > ramBudget) {
        findings.add(
          ResourceFinding(
            ResourceIssue.likelyTooLarge,
            '«${e.name}»: حجم الأوزان وحده أكبر من الذاكرة المتاحة بعد الاحتياطي (تقدير أدنى غير مقيس)',
            modelId: e.id,
          ),
        );
      } else {
        findings.add(
          ResourceFinding(
            ResourceIssue.needUnknown,
            '«${e.name}»: احتياج الذاكرة غير مقيس بعد',
            modelId: e.id,
          ),
        );
      }
    } else if (ramBudget != null && ram > ramBudget) {
      final hard = e.need.measured;
      anyBlocker = anyBlocker || hard;
      findings.add(
        ResourceFinding(
          hard ? ResourceIssue.ramWontFit : ResourceIssue.likelyTooLarge,
          hard
              ? '«${e.name}»: الاحتياج المقيس أكبر من المتاح بعد الاحتياطي'
              : '«${e.name}»: الاحتياج المقدَّر (غير مقيس) أكبر من المتاح بعد الاحتياطي',
          modelId: e.id,
          blocking: hard,
        ),
      );
    }
    if (vram != null && vramBudget != null && vram > vramBudget) {
      findings.add(
        ResourceFinding(
          ResourceIssue.vramMayNotFit,
          '«${e.name}»: قد لا يتسع كاملًا في VRAM؛ يقرر المحرك التفريغ الجزئي ولا يُمنع التشغيل',
          modelId: e.id,
        ),
      );
    }
  }
  if (anyBlocker) return blocked();

  // ---- strategy -----------------------------------------------------------
  var parallel = false;
  if (preferParallel) {
    String? why;
    if (distinct.length < 2) {
      why = 'نموذج محلي واحد فقط؛ لا معنى للتوازي';
    } else if (options.singleModel) {
      why = 'سياسة «نموذج واحد في الذاكرة» مفعّلة';
    } else if (ramBudget == null) {
      why = 'الذاكرة المتاحة غير معروفة';
    } else if (distinct.values.any((e) => e.need.ramBytes == null || !e.need.measured)) {
      why = 'احتياج بعض النماذج غير مقيس؛ لا يُعرض توازٍ على تقدير';
    } else {
      final sum = distinct.values.fold<int>(0, (a, e) => a + e.need.ramBytes!);
      if (sum > ramBudget) {
        why = 'مجموع الاحتياج المقيس يتجاوز المتاح بعد الاحتياطي';
      } else if (useGpu &&
          distinct.values.any((e) => e.need.vramBytes != null)) {
        final vsum = distinct.values.fold<int>(
          0,
          (a, e) => a + (e.need.vramBytes ?? 0),
        );
        if (vramBudget == null) {
          why = 'VRAM المتاحة غير معروفة';
        } else if (vsum > vramBudget) {
          why = 'مجموع VRAM المقيس يتجاوز المتاح بعد الاحتياطي';
        }
      }
    }
    if (why == null) {
      parallel = true;
    } else {
      findings.add(
        ResourceFinding(
          ResourceIssue.parallelNotOffered,
          'التوازي غير معروض: $why؛ يبقى التتابع',
        ),
      );
    }
  }

  final steps = <ResourceStep>[];
  if (parallel) {
    for (final e in distinct.values) {
      steps.add(ResourceStep(StepAction.load, e.id));
    }
    return ResourcePlan(ResourceStrategy.parallel, steps, findings);
  }

  if (!options.singleModel && distinct.length > 1) {
    findings.add(
      const ResourceFinding(
        ResourceIssue.residencyMismatch,
        'الإعداد singleModel=false يُبقي الجلسات في الذاكرة داخل المحرك؛ لن تُطبَّق خطة التفريغ التتابعية حتى يربطها منفّذ لاحقًا',
      ),
    );
  }
  String? resident;
  for (final s in local) {
    final id = s.entry.id;
    if (resident == id) {
      steps.add(ResourceStep(StepAction.keep, id, s.task));
      continue;
    }
    if (resident != null) steps.add(ResourceStep(StepAction.unload, resident));
    steps.add(ResourceStep(StepAction.load, id, s.task));
    resident = id;
  }
  if (resident != null) steps.add(ResourceStep(StepAction.unload, resident));
  return ResourcePlan(ResourceStrategy.sequential, steps, findings);
}

/// Derives a *measured* need from two snapshots taken before and after a real
/// model load on the same machine. Approximate: other processes also move
/// available memory. Returns null whenever the evidence is not clean (unknown
/// figures, different sources, shrinkage, or a change below [minRamBytes]).
/// Not wired to any UI yet; intended for the owner-machine measurement step.
ResourceNeed? measuredNeedFromSnapshots(
  ResourceSnapshot before,
  ResourceSnapshot after, {
  int minRamBytes = 64 * _mib,
}) {
  if (before.availRamBytes == null ||
      after.availRamBytes == null ||
      before.source != after.source ||
      before.source == 'unknown') {
    return null;
  }
  final ram = before.availRamBytes! - after.availRamBytes!;
  if (ram < minRamBytes) return null;
  int? vram;
  if (before.availVramBytes != null &&
      after.availVramBytes != null &&
      before.gpuSource == after.gpuSource) {
    final d = before.availVramBytes! - after.availVramBytes!;
    if (d > 0) vram = d;
  }
  return ResourceNeed(ramBytes: ram, vramBytes: vram, measured: true);
}

/// Facade: probe + pure plan. Read-only toward the registry and engine.
class ResourceManager {
  ResourceManager({ResourceProbe? probe, this.policy = const ResourcePolicy()})
    : probe = probe ?? SystemResourceProbe();
  final ResourceProbe probe;
  final ResourcePolicy policy;

  Future<ResourceSnapshot> snapshot() async {
    try {
      return await probe.read();
    } catch (_) {
      return ResourceSnapshot(notes: const ['فشل المسبار؛ كل الأرقام غير معروفة']);
    }
  }

  Future<({ResourceSnapshot snapshot, ResourcePlan plan})> plan(
    OperationPlan operation,
    AiOptions options, {
    AiInferenceEngine? activeEngine,
    bool preferParallel = false,
  }) async {
    final snap = await snapshot();
    return (
      snapshot: snap,
      plan: planResources(
        snapshot: snap,
        stages: stagesFromOperationPlan(operation),
        options: options,
        policy: policy,
        activeEngine: activeEngine,
        preferParallel: preferParallel,
      ),
    );
  }
}

/// IA-05 execution over the existing planner. The process/engine owns actual
/// load/unload and inference; this boundary admits or refuses it before loading.
/// Unknown or unscoped old measurements can never authorize parallel residency.
class RuntimeResourceScheduler {
  RuntimeResourceScheduler({required this.probe,required this.options,required this.onEvent,
    required this.measurementKey,this.maxParallelAdmissions=1});
  final ResourceProbe probe;
  final AiOptions options;
  final void Function(String,Map<String,Object?>) onEvent;
  final String Function(ModelEntry,ResourceSnapshot) measurementKey;
  final int maxParallelAdmissions;
  int _epoch=0;bool _busy=false;
  ResourceSnapshot? _lastSnapshot;
  void cancel(){_epoch++;}
  void _check(int epoch){if(epoch!=_epoch)throw AiCancelled();}
  ModelEntry _scoped(ModelEntry e,ResourceSnapshot snapshot)=>e.copyWith(need:ResourceNeed(
    ramBytes:e.need.ramBytes,vramBytes:e.need.vramBytes,
    measured:e.need.measured&&e.need.measurementKey==measurementKey(e,snapshot),measurementKey:e.need.measurementKey));
  Future<T> run<T>(ModelEntry entry,{required List<ModelEntry> resident,
    required Future<void> Function() evict,required Future<T> Function(bool retainOthers) execute,
    bool preferResidency=false,bool alreadyResident=false})async {
    if(_busy)throw StateError('يوجد تبديل أو تحميل نموذج جارٍ');
    final epoch=_epoch;_busy=true;final timer=Stopwatch()..start();
    try {
      final fresh=!alreadyResident||_lastSnapshot==null;
      var snapshot=fresh?await probe.read():_lastSnapshot!;_check(epoch);
      ResourcePlan decide(List<ModelEntry> residents)=>planResources(snapshot:snapshot,
        stages:[for(final e in {for(final e in residents)e.id:e,entry.id:entry}.values)ResourceStage(ModelTask.chat,_scoped(e,snapshot))],
        options:AiOptions.fromJson({...options.toJson(),'singleModel':false}),preferParallel:preferResidency);
      var plan=decide(resident);
      var retain=preferResidency&&plan.strategy==ResourceStrategy.parallel;
      if(!alreadyResident&&!retain) {
        // Current free memory already excludes resident processes. Confirm their
        // retirement, then measure again rather than invent reclaimed bytes.
        await evict();_check(epoch);snapshot=await probe.read();_check(epoch);
        plan=decide(const []);retain=false;
      }
      _lastSnapshot=snapshot;
      final selected=_scoped(entry,snapshot);
      if(plan.blocked)throw StateError(plan.findings.where((f)=>f.blocking).map((f)=>f.text).join('؛ '));
      onEvent('resource_admission',{'modelId':entry.id,'alreadyResident':alreadyResident,'newResourceMeasurement':fresh,'snapshotAt':snapshot.at.toUtc().toIso8601String(),
        'snapshot':{'availableRamBytes':snapshot.availRamBytes,'availableVramBytes':snapshot.availVramBytes,'cpuThreads':snapshot.cpuThreads,'source':snapshot.source},
        'needMeasuredForThisRuntime':selected.need.measured,'retainOtherModels':retain,
        'executedInferencePolicy':'sequential','findings':[for(final f in plan.findings){'issue':f.issue.name,'blocking':f.blocking,'detail':f.text}],
        'waitMs':timer.elapsedMilliseconds});
      _check(epoch);
      return await execute(retain);
    }finally {_busy=false;}
  }
  /// For an adapter with proven multiple admissions only. Dependent IA-11 nodes
  /// remain sequential. llama.cpp's existing global lease reports one slot.
  Future<List<T>> independent<T>(List<({ModelEntry entry,Future<T> Function() execute})> work,
    {bool preferParallel=false})async {
    if(_busy)throw StateError('مدير الموارد مشغول');_busy=true;final epoch=_epoch;
    try {
      final snapshot=await probe.read();_check(epoch);
      final plan=planResources(snapshot:snapshot,stages:[for(final w in work)ResourceStage(ModelTask.chat,_scoped(w.entry,snapshot))],
        options:options,preferParallel:preferParallel);
      if(plan.blocked)throw StateError('الموارد لا تسمح بتنفيذ المجموعة');
      final parallel=plan.strategy==ResourceStrategy.parallel&&maxParallelAdmissions>=work.length;
      onEvent('resource_schedule',{'parallelExecuted':parallel,'adapterAdmissions':maxParallelAdmissions,
        'reason':parallel?'measured scoped capacity and adapter admissions':'dependencies/capacity/adapter require sequential execution'});
      if(parallel)return await Future.wait([for(final w in work)w.execute()]);
      final out=<T>[];for(final w in work){_check(epoch);out.add(await w.execute());}return out;
    }finally {_busy=false;}
  }
}
