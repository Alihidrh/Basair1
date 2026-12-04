import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_resource_manager.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';

const mib = 1024 * 1024;
const gib = 1024 * mib;

ModelEntry llm(
  String id, {
  int? ram,
  int? vram,
  bool measured = false,
  int? bytes,
  bool ext = false,
  String engine = engineLlamaCpp,
}) {
  final need = ResourceNeed(ramBytes: ram, vramBytes: vram, measured: measured);
  if (ext) {
    return ModelEntry(
      id: id,
      name: id,
      origin: ModelOrigin.externalProvider,
      providerRef: 'p',
      engine: engineExternal,
      kind: ModelKind.llm,
      tasks: {ModelTask.chat, ModelTask.read},
      enabled: true,
    );
  }
  return ModelEntry(
    id: id,
    name: id,
    origin: engine == engineOllama
        ? ModelOrigin.ollamaModel
        : ModelOrigin.localFile,
    catalogId: engine == engineOllama ? null : 'c-$id',
    providerRef: engine == engineOllama ? 'o-$id' : null,
    engine: engine,
    kind: ModelKind.llm,
    tasks: {ModelTask.chat, ModelTask.read, ModelTask.analyze},
    need: need,
    bytes: bytes,
  );
}

ModelEntry small(String id, ModelKind kind, ModelTask task,
    {int? ram, bool measured = false}) => ModelEntry(
  id: id,
  name: id,
  origin: ModelOrigin.localFile,
  catalogId: 'c-$id',
  engine: engineLlamaCpp,
  kind: kind,
  tasks: {task},
  indexId: task == ModelTask.embedding ? 'I' : null,
  need: ResourceNeed(ramBytes: ram, measured: measured),
);

ResourceSnapshot snap({int? ram, int? total, int? vram, int? vtotal}) =>
    ResourceSnapshot(
      totalRamBytes: total ?? ram,
      availRamBytes: ram,
      totalVramBytes: vtotal ?? vram,
      availVramBytes: vram,
      cpuThreads: 8,
      source: 'test',
      gpuSource: 'test',
    );

List<ResourceStage> stages(List<(ModelTask, ModelEntry)> l) => [
  for (final (t, e) in l) ResourceStage(t, e),
];

void main() {
  group('parsers (sample text only; not run on Windows/GPU)', () {
    test('proc meminfo', () {
      final r = parseProcMeminfo(
        'MemTotal:       16384000 kB\nMemFree: 1 kB\nMemAvailable:    8192000 kB\n',
      )!;
      expect(r.total, 16384000 * 1024);
      expect(r.avail, 8192000 * 1024);
    });
    test('proc meminfo rejects missing/inconsistent', () {
      expect(parseProcMeminfo('MemTotal: 10 kB\n'), isNull);
      expect(parseProcMeminfo('MemTotal: 10 kB\nMemAvailable: 20 kB\n'), isNull);
      expect(parseProcMeminfo('garbage'), isNull);
      expect(parseProcMeminfo('MemTotal: 0 kB\nMemAvailable: 0 kB\n'), isNull);
    });
    test('windows ram', () {
      final r = parseWindowsRam('total=17179869184;free=8589934592\r\n')!;
      expect(r.total, 17179869184);
      expect(r.avail, 8589934592);
      expect(parseWindowsRam('total=10;free=20'), isNull);
      expect(parseWindowsRam('nope'), isNull);
    });
    test('nvidia-smi MiB, multiple cards, bad input', () {
      final r = parseNvidiaSmi('8192, 6000\n12288, 100\n');
      expect(r.length, 2);
      expect(r[0].total, 8192 * mib);
      expect(r[0].free, 6000 * mib);
      expect(parseNvidiaSmi('8192, 9000'), isEmpty);
      expect(parseNvidiaSmi('abc'), isEmpty);
      expect(parseNvidiaSmi(''), isEmpty);
      // one bad line voids everything rather than half-trusting
      expect(parseNvidiaSmi('8192, 100\nbad'), isEmpty);
    });
  });

  group('SystemResourceProbe never throws, never guesses', () {
    test('linux with injected readers', () async {
      final p = SystemResourceProbe(
        os: 'linux',
        readFile: (path) async => path == '/proc/meminfo'
            ? 'MemTotal: 1000 kB\nMemAvailable: 400 kB\n'
            : null,
        run: (exe, args) async => '4096, 3000\n',
        cpuThreads: 6,
      );
      final s = await p.read();
      expect(s.totalRamBytes, 1000 * 1024);
      expect(s.availRamBytes, 400 * 1024);
      expect(s.availVramBytes, 3000 * mib);
      expect(s.gpuSource, 'nvidia-smi');
      expect(s.cpuThreads, 6);
    });
    test('windows command is passed and parsed', () async {
      String? seen;
      final p = SystemResourceProbe(
        os: 'windows',
        run: (exe, args) async {
          if (exe == 'powershell') {
            seen = args.last;
            return 'total=2000;free=500';
          }
          return null; // no nvidia-smi
        },
      );
      final s = await p.read();
      expect(seen, windowsRamCommand);
      expect(s.availRamBytes, 500);
      expect(s.vramKnown, isFalse);
      expect(s.notes.any((n) => n.contains('VRAM غير معروفة')), isTrue);
    });
    test('failures and timeouts become unknown', () async {
      final p = SystemResourceProbe(
        os: 'linux',
        readFile: (_) async => throw StateError('boom'),
        run: (_, _) async => throw StateError('boom'),
      );
      final s = await p.read();
      expect(s.ramKnown, isFalse);
      expect(s.vramKnown, isFalse);
      final slow = SystemResourceProbe(
        os: 'linux',
        timeout: const Duration(milliseconds: 20),
        readFile: (_) => Future.delayed(const Duration(seconds: 2), () => 'x'),
        run: (_, _) => Future.delayed(const Duration(seconds: 2), () => 'x'),
      );
      expect((await slow.read()).ramKnown, isFalse);
    });
    test('unsupported OS is unknown with a note', () async {
      final s = await SystemResourceProbe(
        os: 'fuchsia',
        run: (_, _) async => null,
      ).read();
      expect(s.ramKnown, isFalse);
      expect(s.notes.any((n) => n.contains('fuchsia')), isTrue);
    });
    test('real probe in this sandbox returns something sane', () async {
      final s = await SystemResourceProbe().read();
      if (Platform.isLinux) {
        expect(s.ramKnown, isTrue);
        expect(s.totalRamBytes! >= s.availRamBytes!, isTrue);
      }
      expect(s.cpuThreads, greaterThan(0));
    });
    test('snapshot rejects inconsistent figures', () {
      expect(
        () => ResourceSnapshot(totalRamBytes: 1, availRamBytes: 2),
        throwsFormatException,
      );
      expect(() => ResourceSnapshot(availRamBytes: -1), throwsFormatException);
    });
  });

  group('planResources: sequential default', () {
    test('sequential keeps one resident model, orders unload before load', () {
      final e = small('e', ModelKind.embedding, ModelTask.embedding, ram: 1 * gib, measured: true);
      final r = small('r', ModelKind.reranker, ModelTask.rerank, ram: 1 * gib, measured: true);
      final j = llm('j', ram: 5 * gib, measured: true);
      final p = planResources(
        snapshot: snap(ram: 16 * gib),
        stages: stages([
          (ModelTask.embedding, e),
          (ModelTask.rerank, r),
          (ModelTask.read, j),
          (ModelTask.chat, j),
        ]),
        options: const AiOptions(),
      );
      expect(p.strategy, ResourceStrategy.sequential);
      expect([for (final s in p.steps) s.toString()], [
        'load:e@embedding',
        'unload:e',
        'load:r@rerank',
        'unload:r',
        'load:j@read',
        'keep:j@chat',
        'unload:j',
      ]);
      expect(p.loadCount, 3);
      expect(p.blocked, isFalse);
    });

    test('same model for every task loads exactly once', () {
      final j = llm('j');
      final p = planResources(
        snapshot: snap(ram: 16 * gib),
        stages: stages([
          (ModelTask.read, j),
          (ModelTask.analyze, j),
          (ModelTask.chat, j),
        ]),
        options: const AiOptions(),
      );
      expect(p.loadCount, 1);
    });

    test('stagesFromOperationPlan follows pipeline order, skips unassigned', () {
      var reg = ModelRegistry()
          .add(llm('j'))
          .add(small('e', ModelKind.embedding, ModelTask.embedding))
          .add(small('r', ModelKind.reranker, ModelTask.rerank));
      // T14: embedding is never inferred; it needs an explicit default.
      reg = reg.setDefault('e', ModelTask.embedding, activeIndexId: 'I');
      final op = resolveOperation(reg, OperationSettings(), activeIndexId: 'I');
      final st = stagesFromOperationPlan(op);
      final order = [for (final s in st) s.task];
      // assigned tasks only, and in pipelineOrder order
      for (var i = 1; i < order.length; i++) {
        expect(pipelineOrder.indexOf(order[i - 1]) < pipelineOrder.indexOf(order[i]), isTrue);
      }
      expect({for (final s in st) s.entry.id}, {'j', 'e', 'r'});
    });

    test('external providers use no local resources and never load', () {
      final p = planResources(
        snapshot: snap(ram: 1 * gib),
        stages: stages([(ModelTask.chat, llm('x', ext: true))]),
        options: const AiOptions(),
      );
      expect(p.steps, isEmpty);
      expect(p.findings.single.issue, ResourceIssue.noLocalModels);
      expect(p.blocked, isFalse);
    });
  });

  group('planResources: honesty about unknowns', () {
    test('unknown RAM never blocks and is reported', () {
      final p = planResources(
        snapshot: snap(),
        stages: stages([(ModelTask.chat, llm('j', ram: 100 * gib, measured: true))]),
        options: const AiOptions(),
      );
      expect(p.blocked, isFalse);
      expect(p.findings.any((f) => f.issue == ResourceIssue.ramUnknown), isTrue);
    });

    test('measured need that cannot fit blocks; estimate only warns', () {
      final measured = planResources(
        snapshot: snap(ram: 8 * gib),
        stages: stages([(ModelTask.chat, llm('j', ram: 7 * gib, measured: true))]),
        options: const AiOptions(),
      );
      expect(measured.blocked, isTrue);
      expect(measured.blockers.single.issue, ResourceIssue.ramWontFit);
      final estimate = planResources(
        snapshot: snap(ram: 8 * gib),
        stages: stages([(ModelTask.chat, llm('j', ram: 7 * gib))]),
        options: const AiOptions(),
      );
      expect(estimate.blocked, isFalse);
      expect(estimate.findings.single.issue, ResourceIssue.likelyTooLarge);
    });

    test('unknown need is flagged, weights larger than RAM warn but never block', () {
      final unknown = planResources(
        snapshot: snap(ram: 8 * gib),
        stages: stages([(ModelTask.chat, llm('j'))]),
        options: const AiOptions(),
      );
      expect(unknown.findings.single.issue, ResourceIssue.needUnknown);
      final big = planResources(
        snapshot: snap(ram: 8 * gib),
        stages: stages([(ModelTask.chat, llm('j', bytes: 40 * gib))]),
        options: const AiOptions(),
      );
      expect(big.blocked, isFalse);
      expect(big.findings.single.issue, ResourceIssue.likelyTooLarge);
    });

    test('policy reserve is subtracted', () {
      final stg = stages([(ModelTask.chat, llm('j', ram: 7 * gib, measured: true))]);
      expect(
        planResources(
          snapshot: snap(ram: 8 * gib),
          stages: stg,
          options: const AiOptions(),
          policy: const ResourcePolicy(reserveRamBytes: 512 * mib),
        ).blocked,
        isFalse,
      );
      expect(
        planResources(
          snapshot: snap(ram: 8 * gib),
          stages: stg,
          options: const AiOptions(),
          policy: const ResourcePolicy(reserveRamBytes: 2 * gib),
        ).blocked,
        isTrue,
      );
    });

    test('VRAM shortfall is a finding, not a block; ignored when gpuLayers=0', () {
      final j = llm('j', ram: 2 * gib, vram: 7 * gib, measured: true);
      final gpu = planResources(
        snapshot: snap(ram: 16 * gib, vram: 6 * gib, vtotal: 8 * gib),
        stages: stages([(ModelTask.chat, j)]),
        options: const AiOptions(gpuLayers: 99),
      );
      expect(gpu.blocked, isFalse);
      expect(gpu.findings.any((f) => f.issue == ResourceIssue.vramMayNotFit), isTrue);
      final cpu = planResources(
        snapshot: snap(ram: 16 * gib, vram: 6 * gib, vtotal: 8 * gib),
        stages: stages([(ModelTask.chat, j)]),
        options: const AiOptions(gpuLayers: 0),
      );
      expect(cpu.findings.any((f) => f.issue == ResourceIssue.vramMayNotFit), isFalse);
    });
  });

  group('planResources: engine reservation', () {
    test('another active engine blocks (reservation respected)', () {
      final p = planResources(
        snapshot: snap(ram: 16 * gib),
        stages: stages([(ModelTask.chat, llm('j'))]),
        options: const AiOptions(),
        activeEngine: AiInferenceEngine.ollama,
      );
      expect(p.blocked, isTrue);
      expect(p.blockers.single.issue, ResourceIssue.engineBusy);
    });
    test('same engine active does not block', () {
      final p = planResources(
        snapshot: snap(ram: 16 * gib),
        stages: stages([(ModelTask.chat, llm('j'))]),
        options: const AiOptions(),
        activeEngine: AiInferenceEngine.llamaCpp,
      );
      expect(p.blocked, isFalse);
    });
    test('mixed engines in one plan are blocked', () {
      final p = planResources(
        snapshot: snap(ram: 16 * gib),
        stages: stages([
          (ModelTask.chat, llm('a')),
          (ModelTask.read, llm('b', engine: engineOllama)),
        ]),
        options: const AiOptions(),
      );
      expect(p.blocked, isTrue);
      expect(p.blockers.single.issue, ResourceIssue.mixedEngines);
    });
  });

  group('planResources: parallel only on measured evidence', () {
    final e = small('e', ModelKind.embedding, ModelTask.embedding, ram: 1 * gib, measured: true);
    final j = llm('j', ram: 5 * gib, measured: true);
    final st = stages([(ModelTask.embedding, e), (ModelTask.chat, j)]);

    test('default is sequential even when everything fits', () {
      final p = planResources(
        snapshot: snap(ram: 32 * gib),
        stages: st,
        options: const AiOptions(singleModel: false),
      );
      expect(p.strategy, ResourceStrategy.sequential);
    });

    test('offered when all measured, policy allows, and the sum fits', () {
      final p = planResources(
        snapshot: snap(ram: 32 * gib),
        stages: st,
        options: const AiOptions(singleModel: false),
        preferParallel: true,
      );
      expect(p.strategy, ResourceStrategy.parallel);
      expect(p.loadCount, 2);
    });

    test('refused with a stated reason in each failing case', () {
      String? whyText(ResourcePlan p) => p.findings
          .where((f) => f.issue == ResourceIssue.parallelNotOffered)
          .map((f) => f.text)
          .firstOrNull;
      ResourceIssue? issueOf(ResourcePlan p) =>
          whyText(p) == null ? null : ResourceIssue.parallelNotOffered;
      // singleModel policy
      var p = planResources(
        snapshot: snap(ram: 32 * gib),
        stages: st,
        options: const AiOptions(singleModel: true),
        preferParallel: true,
      );
      expect(p.strategy, ResourceStrategy.sequential);
      expect(issueOf(p), isNotNull);
      expect(whyText(p), contains('نموذج واحد'));
      // unknown RAM
      p = planResources(
        snapshot: snap(),
        stages: st,
        options: const AiOptions(singleModel: false),
        preferParallel: true,
      );
      expect(p.strategy, ResourceStrategy.sequential);
      // unmeasured need
      final est = stages([
        (ModelTask.embedding, small('e2', ModelKind.embedding, ModelTask.embedding, ram: 1 * gib)),
        (ModelTask.chat, j),
      ]);
      p = planResources(
        snapshot: snap(ram: 32 * gib),
        stages: est,
        options: const AiOptions(singleModel: false),
        preferParallel: true,
      );
      expect(p.strategy, ResourceStrategy.sequential);
      expect(whyText(p), contains('غير مقيس'));
      // sum too large (each fits alone)
      // budget = 7-2 = 5 GiB: j (5) fits alone, e+j (6) does not
      p = planResources(
        snapshot: snap(ram: 7 * gib),
        stages: st,
        options: const AiOptions(singleModel: false),
        preferParallel: true,
      );
      expect(p.strategy, ResourceStrategy.sequential);
      expect(whyText(p), contains('مجموع'));
      // single distinct model
      p = planResources(
        snapshot: snap(ram: 32 * gib),
        stages: stages([(ModelTask.chat, j)]),
        options: const AiOptions(singleModel: false),
        preferParallel: true,
      );
      expect(p.strategy, ResourceStrategy.sequential);
    });

    test('VRAM sum is checked when gpu is used', () {
      final a = llm('a', ram: 1 * gib, vram: 4 * gib, measured: true);
      final b = llm('b', ram: 1 * gib, vram: 4 * gib, measured: true);
      final two = stages([(ModelTask.read, a), (ModelTask.chat, b)]);
      final tight = planResources(
        snapshot: snap(ram: 32 * gib, vram: 6 * gib, vtotal: 8 * gib),
        stages: two,
        options: const AiOptions(singleModel: false),
        preferParallel: true,
      );
      expect(tight.strategy, ResourceStrategy.sequential);
      final cpuOnly = planResources(
        snapshot: snap(ram: 32 * gib, vram: 6 * gib, vtotal: 8 * gib),
        stages: two,
        options: const AiOptions(singleModel: false, gpuLayers: 0),
        preferParallel: true,
      );
      expect(cpuOnly.strategy, ResourceStrategy.parallel);
    });

    test('singleModel=false with sequential plan flags the engine residency gap', () {
      final p = planResources(
        snapshot: snap(ram: 32 * gib),
        stages: st,
        options: const AiOptions(singleModel: false),
      );
      expect(p.findings.any((f) => f.issue == ResourceIssue.residencyMismatch), isTrue);
    });
  });

  group('measuredNeedFromSnapshots', () {
    ResourceSnapshot s(int ram, {int? vram, String src = 'x', String g = 'g'}) =>
        ResourceSnapshot(
          totalRamBytes: 64 * gib,
          availRamBytes: ram,
          totalVramBytes: vram == null ? null : 16 * gib,
          availVramBytes: vram,
          source: src,
          gpuSource: g,
        );
    test('derives a measured need from a clean before/after pair', () {
      final n = measuredNeedFromSnapshots(
        s(20 * gib, vram: 10 * gib),
        s(15 * gib, vram: 7 * gib),
      )!;
      expect(n.measured, isTrue);
      expect(n.ramBytes, 5 * gib);
      expect(n.vramBytes, 3 * gib);
    });
    test('refuses unclean evidence', () {
      expect(measuredNeedFromSnapshots(s(20 * gib), s(20 * gib)), isNull);
      expect(measuredNeedFromSnapshots(s(15 * gib), s(20 * gib)), isNull);
      expect(measuredNeedFromSnapshots(s(20 * gib, src: 'a'), s(10 * gib, src: 'b')), isNull);
      expect(measuredNeedFromSnapshots(ResourceSnapshot(), s(10 * gib)), isNull);
      expect(
        measuredNeedFromSnapshots(
          s(20 * gib, src: 'unknown'),
          s(10 * gib, src: 'unknown'),
        ),
        isNull,
      );
    });
    test('vram omitted when sources differ or nothing was used', () {
      final n = measuredNeedFromSnapshots(
        s(20 * gib, vram: 10 * gib, g: 'a'),
        s(15 * gib, vram: 7 * gib, g: 'b'),
      )!;
      expect(n.vramBytes, isNull);
    });
    test('result is accepted by the registry entry', () {
      final n = measuredNeedFromSnapshots(s(20 * gib), s(15 * gib))!;
      final e = llm('j').copyWith(need: n);
      expect(e.need.measured, isTrue);
    });
  });

  group('ResourceManager facade', () {
    test('probe failure → unknown snapshot, plan still returned', () async {
      final m = ResourceManager(probe: _Throwing());
      final reg = ModelRegistry().add(llm('j'));
      final op = resolveOperation(reg, OperationSettings());
      final r = await m.plan(op, const AiOptions());
      expect(r.snapshot.ramKnown, isFalse);
      expect(r.plan.blocked, isFalse);
    });
    test('plan from a real OperationPlan with a fixed probe', () async {
      final m = ResourceManager(probe: FixedResourceProbe(snap(ram: 16 * gib)));
      final reg = ModelRegistry()
          .add(llm('j', ram: 15 * gib, measured: true))
          .add(small('e', ModelKind.embedding, ModelTask.embedding))
          .setDefault('e', ModelTask.embedding, activeIndexId: 'I');
      final op = resolveOperation(reg, OperationSettings(), activeIndexId: 'I');
      final r = await m.plan(op, const AiOptions());
      expect(r.plan.blocked, isTrue); // 15 GiB > 16 GiB - 2 GiB reserve
      expect(r.plan.blockers.single.issue, ResourceIssue.ramWontFit);
    });
  });

  group('boundaries', () {
    test('resource manager never imports Ollama modules or loads anything', () {
      final src = File('lib/ai_resource_manager.dart').readAsStringSync();
      expect(src.contains("import 'ollama_"), isFalse);
      expect(src.contains('ai_environment'), isFalse);
      expect(src.contains('Process.start'), isFalse);
      expect(src.contains('HttpClient'), isFalse);
    });
    test('policy constants are not presented as measurements', () {
      const p = ResourcePolicy();
      expect(p.reserveRamBytes, 2048 * mib);
      expect(p.reserveVramBytes, 512 * mib);
    });
  });
}

class _Throwing implements ResourceProbe {
  @override
  Future<ResourceSnapshot> read() async => throw StateError('x');
}
