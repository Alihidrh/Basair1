import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_engine_adapter.dart';
import 'ai_model_catalog.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'local_ai_engine.dart';

const _modeText = {
  AiOperationMode.auto: 'تلقائي — افتراضي السجل، وإلا النموذج الوحيد الصالح',
  AiOperationMode.single: 'نموذج واحد — نموذج لغوي واحد يخدم كل مهام اللغة',
  AiOperationMode.manual: 'يدوي — لا إسناد إلا ما تحدده بنفسك',
};
const _taskText = {
  ModelTask.chat: 'المحادثة',
  ModelTask.read: 'قراءة الأدلة',
  ModelTask.analyze: 'التحليل',
  ModelTask.classify: 'تصنيف الأسئلة',
  ModelTask.review: 'المراجعة',
  ModelTask.embedding: 'التضمين',
  ModelTask.rerank: 'إعادة الترتيب',
};
const _stateText = {
  ModelState.registered: 'مسجّل',
  ModelState.ready: 'جاهز',
  ModelState.loading: 'قيد التحميل',
  ModelState.running: 'يعمل',
  ModelState.stopped: 'متوقف',
  ModelState.problem: 'مشكلة',
};

/// Connects the registry (IA-02), the engine adapter (IA-03) and the operation
/// mode (IA-22) to the real library database. It never loads a model, hashes a
/// file, edits the catalog, or touches an index. [activeIndexId] is the live
/// index identity used by the T14 guard.
class AiOperationPage extends StatefulWidget {
  const AiOperationPage({
    super.key,
    required this.db,
    required this.activeIndexId,
    this.backend,
  });
  final Database db;
  final String activeIndexId;

  /// Used only to report which tasks the adapter can serve; never invoked.
  final AiBackend? backend;
  @override
  State<AiOperationPage> createState() => _AiOperationPageState();
}

class _AiOperationPageState extends State<AiOperationPage> {
  late final ModelRegistryStore registryStore = ModelRegistryStore(widget.db);
  late final OperationSettingsStore settingsStore = OperationSettingsStore(
    widget.db,
  );
  ModelRegistry registry = ModelRegistry();
  OperationSettings settings = OperationSettings();
  bool loading = true, busy = false, failed = false;
  String status = 'قراءة السجل…';

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final r = await registryStore.load();
      final s = await settingsStore.load();
      if (!mounted) return;
      setState(() {
        registry = r;
        settings = s;
        loading = false;
        status = r.entries.isEmpty
            ? 'السجل فارغ. اضغط «مزامنة من كتالوج GGUF» لتسجيل النماذج المكتشفة؛ لا إسناد تلقائي لأي مهمة.'
            : 'السجل محفوظ محليًا.';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          failed = true;
          loading = false;
          status = 'تعذر قراءة السجل أو الإعداد؛ لم يُحذف أو يُستبدل: $e';
        });
      }
    }
  }

  Future<void> _commit(
    ModelRegistry Function(ModelRegistry) change,
    String ok,
  ) async {
    if (busy || failed) return;
    setState(() => busy = true);
    try {
      final base = registry;
      final next = change(base);
      await registryStore.save(next, base: base);
      if (mounted) {
        setState(() {
          registry = next;
          status = ok;
        });
      }
    } catch (e) {
      if (mounted) setState(() => status = 'لم يُحفظ التغيير؛ السجل السابق باقٍ: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _saveSettings(OperationSettings next, String ok) async {
    if (busy || failed) return;
    setState(() => busy = true);
    try {
      await settingsStore.save(next);
      if (mounted) {
        setState(() {
          settings = next;
          status = ok;
        });
      }
    } catch (e) {
      if (mounted) setState(() => status = 'لم يُحفظ الإعداد: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> sync() async {
    if (busy || failed) return;
    setState(() => busy = true);
    try {
      final catalog = await ModelCatalogStore(widget.db).load();
      final base = registry;
      final result = base.syncCatalog(catalog);
      await registryStore.save(result.registry, base: base);
      if (mounted) {
        setState(() {
          registry = result.registry;
          status =
              'المزامنة: أُضيف ${result.added.length}، حُدّث ${result.updated.length}، مفقود ${result.missing.length}. لا شيء حُذف ولا نموذج عُيّن لمهمة.';
        });
      }
    } catch (e) {
      if (mounted) setState(() => status = 'تعذرت المزامنة؛ السجل السابق باقٍ: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  OperationPlan get plan => resolveOperation(
    registry,
    settings,
    activeIndexId: widget.activeIndexId,
  );

  List<ModelEntry> _choices(ModelTask task) => [
    for (final e in registry.entries)
      if (e.tasks.contains(task) && registry.eligibleFor(e, task)) e,
  ];

  String _adapterNote(ModelTask task, TaskAssignment a) {
    final backend = widget.backend;
    if (!a.ok || backend == null) return '';
    final adapter = LlamaCppAdapter(backend);
    if (a.entry!.engine != engineLlamaCpp) return ' — لا محوّل لهذا المحرك';
    return adapter.capabilities.contains(capabilityForTask(task))
        ? ' — المحوّل يدعم المهمة'
        : ' — المحوّل الحالي لا يدعم المهمة';
  }

  @override
  Widget build(BuildContext context) {
    final p = loading || failed ? null : plan;
    return PopScope(
      canPop: !busy,
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
        appBar: AppBar(title: const Text('أوضاع التشغيل وإسناد النماذج')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'يحدد الوضع من يقرر أي نموذج مسجّل يخدم أي مهمة. لا يحمّل نموذجًا ولا يغيّر الفهرس أو نموذج التضمين. المحرك الحالي ما زال يربط كل دور بملفات الحزمة المثبتة، فالإسناد هنا يُستهلك لاحقًا في مسار القراءة والتحليل ولا يغيّر وحده ما يعمل الآن. هذا غير «نموذج واحد في الذاكرة» في إعدادات السرعة.',
            ),
            const SizedBox(height: 12),
            SelectableText(status, key: const Key('op-status')),
            const SizedBox(height: 8),
            FilledButton(
              key: const Key('op-sync'),
              onPressed: loading || busy || failed ? null : sync,
              child: const Text('مزامنة من كتالوج GGUF'),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<AiOperationMode>(
              key: const Key('op-mode'),
              initialValue: settings.mode,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'وضع التشغيل'),
              items: [
                for (final m in AiOperationMode.values)
                  DropdownMenuItem(value: m, child: Text(_modeText[m]!)),
              ],
              onChanged: loading || busy || failed
                  ? null
                  : (m) {
                      if (m != null) {
                        _saveSettings(
                          settings.copyWith(mode: m),
                          'وضع التشغيل: ${_modeText[m]}',
                        );
                      }
                    },
            ),
            if (settings.mode == AiOperationMode.single) ...[
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                key: const Key('op-single'),
                initialValue:
                    registry.byId(settings.singleModelId ?? '') == null
                    ? null
                    : settings.singleModelId,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'النموذج اللغوي الوحيد',
                ),
                items: [
                  for (final e in registry.entries)
                    if (e.kind == ModelKind.llm)
                      DropdownMenuItem(value: e.id, child: Text(e.name)),
                ],
                onChanged: busy || failed
                    ? null
                    : (id) {
                        if (id != null) {
                          _saveSettings(
                            settings.copyWith(singleModelId: id),
                            'اختير النموذج الوحيد.',
                          );
                        }
                      },
              ),
            ],
            const SizedBox(height: 16),
            Text('الإسناد الحالي', style: Theme.of(context).textTheme.titleMedium),
            if (p != null)
              for (final task in ModelTask.values)
                _taskRow(task, p.of(task)),
            const SizedBox(height: 16),
            Text('النماذج المسجّلة', style: Theme.of(context).textTheme.titleMedium),
            if (!loading && registry.entries.isEmpty)
              const Text('لا نماذج مسجّلة.'),
            for (final e in registry.entries) _entryCard(e),
          ],
        ),
      ),
    );
  }

  Widget _taskRow(ModelTask task, TaskAssignment a) {
    final choices = _choices(task);
    final manual = settings.mode == AiOperationMode.manual;
    return Padding(
      key: ValueKey('op-task-${task.name}'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${_taskText[task]}: ${a.ok ? '${a.entry!.name}${a.requiresSendGrant ? ' (خارجي: يلزم إذن لكل إرسال)' : ''}' : 'غير مُسنَد — ${a.reason}'}${_adapterNote(task, a)}',
          ),
          if (manual && choices.isNotEmpty)
            DropdownButtonFormField<String>(
              key: ValueKey('op-manual-${task.name}'),
              initialValue: settings.manual[task] != null &&
                      choices.any((e) => e.id == settings.manual[task])
                  ? settings.manual[task]
                  : null,
              isExpanded: true,
              decoration: InputDecoration(labelText: 'إسناد يدوي: ${_taskText[task]}'),
              items: [
                for (final e in choices)
                  DropdownMenuItem(value: e.id, child: Text(e.name)),
              ],
              onChanged: busy || failed
                  ? null
                  : (id) {
                      if (id != null) {
                        _saveSettings(
                          settings.copyWith(manual: {...settings.manual, task: id}),
                          'أُسندت ${_taskText[task]} يدويًا.',
                        );
                      }
                    },
            ),
          if (!manual && choices.isNotEmpty)
            Wrap(
              spacing: 8,
              children: [
                for (final e in choices)
                  if (registry.defaults[task] != e.id)
                    TextButton(
                      key: ValueKey('op-default-${task.name}-${e.id}'),
                      onPressed: busy || failed
                          ? null
                          : () => _commit(
                              (r) => r.setDefault(
                                e.id,
                                task,
                                activeIndexId: widget.activeIndexId,
                              ),
                              '«${e.name}» افتراضي لـ${_taskText[task]}.',
                            ),
                      child: Text('اجعل «${e.name}» افتراضيًا'),
                    ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _entryCard(ModelEntry e) {
    final canRecommend =
        e.tasks.isEmpty &&
        e.recommendedKind != ModelKind.unknown &&
        e.recommendedTasks.isNotEmpty;
    final embeddingHint = e.recommendedKind == ModelKind.embedding;
    return Card(
      key: ValueKey('op-entry-${e.id}'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(e.name, style: const TextStyle(fontWeight: FontWeight.bold)),
            Text(
              'الحالة: ${_stateText[e.state]}${e.stateNote.isEmpty ? '' : ' — ${e.stateNote}'} · المحرك: ${e.engine} · المهام: ${e.tasks.isEmpty ? 'لم تُسنَد' : e.tasks.map((t) => _taskText[t]).join('، ')}',
            ),
            if (canRecommend)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'توصية من بصمة الحزمة المثبتة (تلميح غير مُطبَّق): ${e.recommendedTasks.map((t) => _taskText[t]).join('، ')}${embeddingHint ? ' — يربطه بهوية الفهرس الحالية دون إعادة فهرسة' : ''}',
                    ),
                    OutlinedButton(
                      key: ValueKey('op-apply-${e.id}'),
                      onPressed: busy || failed
                          ? null
                          : () => _commit(
                              (r) => r.applyRecommended(
                                e.id,
                                indexId: embeddingHint ? widget.activeIndexId : null,
                              ),
                              'طُبّقت التوصية على «${e.name}».',
                            ),
                      child: const Text('اعتماد التوصية'),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
