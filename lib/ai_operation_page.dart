import 'ai_run_profile.dart';
import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_engine_adapter.dart';
import 'ai_model_catalog.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';
import 'ai_resource_manager.dart';
import 'local_ai_options.dart';
import 'local_ai_engine.dart';

const _modeText = {
  AiOperationMode.auto: 'تلقائي — توافق وموارد وتقييم موثّق عند توفره',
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
  ModelTask.plan:'التخطيط والمحاور',ModelTask.query:'توليد الاستعلامات',ModelTask.extract:'استخلاص المضامين',ModelTask.gap:'اكتشاف الفجوات',ModelTask.synthesize:'تركيب المضامين',ModelTask.write:'صياغة الإجابة',ModelTask.correct:'التصحيح',ModelTask.languageCheck:'التحقق اللغوي',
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
    this.options = const AiOptions(),
    this.probe,
  });
  final Database db;

  /// Live performance options (read only here): `singleModel`, `gpuLayers`.
  final AiOptions options;

  /// Injectable for tests; defaults to the real system probe.
  final ResourceProbe? probe;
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
  ({ResourceSnapshot snapshot, ResourcePlan plan})? resources;
  bool measuring = false;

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

  Future<void> checkResources() async {
    if (measuring || loading || failed) return;
    setState(() => measuring = true);
    try {
      final manager = ResourceManager(probe: widget.probe);
      final r = await manager.plan(
        plan,
        widget.options,
        activeEngine: AiInferenceCoordinator.shared.activeEngine,
      );
      if (mounted) setState(() => resources = r);
    } catch (e) {
      if (mounted) setState(() => status = 'تعذّر فحص الموارد: $e');
    } finally {
      if (mounted) setState(() => measuring = false);
    }
  }

  static String _gib(int? b) =>
      b == null ? 'غير معروف' : '${(b / 1073741824).toStringAsFixed(1)} GiB';

  Widget _resourcesSection() {
    final r = resources;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('الموارد وخطة التحميل', style: Theme.of(context).textTheme.titleMedium),
        const Text(
          'قراءة فقط: لا تحميل ولا تفريغ ولا تعديل إعداد. الاحتياطي (2 GiB ذاكرة، 512 MiB VRAM) سياسة حذرة وليست قياسًا. الأرقام غير المقيسة على جهازك تظهر كتقدير أو غير معروفة، ولا يُعرض توازٍ إلا على أرقام مقيسة.',
        ),
        OutlinedButton(
          key: const Key('op-resources'),
          onPressed: loading || failed || measuring ? null : checkResources,
          child: Text(measuring ? 'جارٍ الفحص…' : 'فحص الموارد'),
        ),
        if (r != null) ...[
          SelectableText(
            'الذاكرة المتاحة ${_gib(r.snapshot.availRamBytes)} من ${_gib(r.snapshot.totalRamBytes)} (${r.snapshot.source}) — VRAM ${_gib(r.snapshot.availVramBytes)} (${r.snapshot.gpuSource}) — خيوط المعالج ${r.snapshot.cpuThreads ?? 'غير معروف'}',
            key: const Key('op-res-snapshot'),
          ),
          for (final n in r.snapshot.notes) Text('• $n'),
          SelectableText(
            r.plan.blocked
                ? 'الخطة محجوبة'
                : r.plan.strategy == ResourceStrategy.parallel
                ? 'الخطة: توازٍ (على أرقام مقيسة)'
                : 'الخطة: تتابع — ${r.plan.loadCount} تحميل',
            key: const Key('op-res-strategy'),
          ),
          for (final f in r.plan.findings)
            Text('${f.blocking ? '⛔' : '•'} ${f.text}'),
        ],
      ],
    );
  }

  OperationPlan get plan => resolveOperation(
    registry,
    settings,
    activeIndexId: widget.activeIndexId,
  );

  List<ModelEntry> _choices(ModelTask task) => [
    for (final e in registry.entries)
      if (e.supports(task) && registry.eligibleFor(e, task)) e,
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
              'يحدد الوضع من يقرر أي نموذج مسجّل يخدم أي مهمة. لا يحمّل نموذجًا ولا يغيّر الفهرس أو نموذج التضمين. يربط التنفيذ المحلي الأوزان المسندة ويتحقق من هويتها والتوافق عند التشغيل؛ هذه الصفحة تعرض خطة إسناد ولا تثبت وحدها تشغيل النموذج. هذا غير «نموذج واحد في الذاكرة» في إعدادات السرعة.',
            ),
            const SizedBox(height: 12),
            OutlinedButton(key:const Key('op-profiles'),onPressed:loading||busy||failed?null:editProfiles,child:const Text('تخصيص ملفات السرعة والبحث')),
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
            _resourcesSection(),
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

  Future<void> editRoles(ModelEntry entry)async {
    var kind=entry.kind;var tasks=Set<ModelTask>.of(entry.tasks);
    final accepted=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,update)=>AlertDialog(
      title:Text('أدوار ${entry.name}'),content:SizedBox(width:540,height:430,child:SingleChildScrollView(child:Column(children:[
        const Text('الأدوار المعلنة لا تثبت جودة النموذج. يفحص التنفيذ الأوزان والمحرك والقالب والعداد عند التشغيل.'),
        DropdownButtonFormField<ModelKind>(initialValue:kind,decoration:const InputDecoration(labelText:'نوع النموذج'),items:[
          for(final k in ModelKind.values)DropdownMenuItem(value:k,child:Text(switch(k){ModelKind.unknown=>'غير محدد',ModelKind.llm=>'نموذج لغوي',ModelKind.embedding=>'تضمين',ModelKind.reranker=>'إعادة ترتيب'}))],
          onChanged:(value){if(value!=null)update((){kind=value;tasks=kind==ModelKind.llm?Set.of(languageTasks):kind==ModelKind.embedding?{ModelTask.embedding}:kind==ModelKind.reranker?{ModelTask.rerank}:{};});}),
        if(kind==ModelKind.llm)for(final role in languageTasks)CheckboxListTile(dense:true,title:Text(_taskText[role]!),value:tasks.contains(role),onChanged:(v)=>update(()=>v==true?tasks.add(role):tasks.remove(role))),
        if(kind==ModelKind.embedding)const Text('هوية الفهرس الحالية تبقى ثابتة. يرفض التنفيذ أوزان تضمين تختلف عن الأوزان التي أنشأت الفهرس.'),
      ]))),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ الأدوار'))])));
    if(accepted!=true)return;
    final catalog=await ModelCatalogStore(widget.db).load();
    final model=catalog.models.where((m)=>m.id==entry.catalogId).firstOrNull;
    await _commit((r){var next=r.assign(entry.id,kind:kind,tasks:tasks,indexId:kind==ModelKind.embedding?widget.activeIndexId:null);
      if(model?.complete==true&&model?.identity!=null){final e=next.byId(entry.id)!;next=next.replace(e.copyWith(weightId:model!.identity!.id,state:ModelState.registered,stateNote:''));}
      return next;},'حُفظت الأدوار؛ التحقق التشغيلي والجودة مستقلان عن التسجيل.');
  }
  Future<void> editProfiles()async {
    final profiles=Map<String,AiRunProfile>.of(await RunProfileStore(widget.db).load());
    if(!mounted)return;
    var id=AiRunProfile.defaults.containsKey(widget.options.profile)?widget.options.profile:'balanced';
    var current=profiles[id]!;
    var contextText='${current.context}',output='${current.outputTokens}',threads='${current.threads}';
    var keep=current.keepResident,parallel=current.allowParallel,reranker=current.reranker;
    String error='';
    final result=await showDialog<AiRunProfile>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,update)=>AlertDialog(
        title:const Text('ملفات تشغيل مستقلة عن وضع الإسناد'),content:SizedBox(key:ValueKey('profile-$id'),width:520,child:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
          const Text('تُطبق هذه القيم عند اختيار سريع/متوازن/بحث معمق في إعدادات المحادثة. ميزانية التوليد لكل استدعاء؛ لا تحدد طول الإجابة النهائي.'),
          DropdownButtonFormField<String>(initialValue:id,isExpanded:true,items:[for(final key in profiles.keys)DropdownMenuItem(value:key,child:Text(switch(key){'fast'=>'سريع','balanced'=>'متوازن',_=>'بحث معمق'}))],onChanged:(value){if(value!=null)update((){id=value;current=profiles[id]!;contextText='${current.context}';output='${current.outputTokens}';threads='${current.threads}';keep=current.keepResident;parallel=current.allowParallel;reranker=current.reranker;error='';});}),
          TextFormField(key:const Key('op-profile-context'),initialValue:contextText,onChanged:(v)=>contextText=v,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'السياق المطلوب — تقيده الذاكرة والمحرك')),
          TextFormField(initialValue:output,onChanged:(v)=>output=v,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'ميزانية التوليد لكل استدعاء')),
          TextFormField(initialValue:threads,onChanged:(v)=>threads=v,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'خيوط المعالجة — 0 تلقائي، أو تخصيص يدوي')),
          DropdownButtonFormField<String>(initialValue:reranker,isExpanded:true,items:const[DropdownMenuItem(value:'enabled',child:Text('المرتّب مفعل عند طلبه')),DropdownMenuItem(value:'bypass',child:Text('تجاوز المرتّب')),DropdownMenuItem(value:'disabled',child:Text('تعطيل المرتّب'))],onChanged:(v){if(v!=null)update(()=>reranker=v);}),
          CheckboxListTile(title:const Text('الاحتفاظ بالنموذج للمرحلة التالية عند الأمان'),value:keep,onChanged:(v)=>update(()=>keep=v==true)),
          CheckboxListTile(title:const Text('طلب التوازي عند ثبوت السعة ودعم المحوّل'),value:parallel,onChanged:(v)=>update(()=>parallel=v==true)),
          if(error.isNotEmpty)Text(error),
        ]))),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),FilledButton(onPressed:(){try{final profile=AiRunProfile.fromJson({'id':id,'context':int.parse(contextText),'outputTokens':int.parse(output),'threads':int.parse(threads),'keepResident':keep,'allowParallel':parallel,'reranker':reranker});Navigator.pop(ctx,profile);}catch(e){update(()=>error='راجع القيم: $e');}},child:const Text('حفظ ملف التشغيل'))])));
      if(result!=null){profiles[result.id]=result;await RunProfileStore(widget.db).save(profiles);if(mounted)setState(()=>status='حُفظ ملف التشغيل؛ وضع الإسناد والفهرس لم يتغيرا.');}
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
            OutlinedButton(key:ValueKey('op-edit-${e.id}'),onPressed:busy||failed?null:()=>editRoles(e),child:const Text('تحديد النوع والأدوار')),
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
