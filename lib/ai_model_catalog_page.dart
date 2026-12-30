import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'ai_model_catalog.dart';
import 'ai_model_identity.dart';
import 'local_ai_engine.dart' show resolveAiPath;

/// Discovery is passive. Only freshly verified, pinned bundle roles can be
/// activated explicitly through the owning page's atomic settings callback.
class AiModelCatalogPage extends StatefulWidget {
  const AiModelCatalogPage({
    super.key,
    required this.store,
    this.initialRoot = '',
    this.onActivate,
  });
  final ModelCatalogStore store;
  final String initialRoot;
  final Future<void> Function(CatalogModel model, ModelCatalog next)?
  onActivate;
  @override
  State<AiModelCatalogPage> createState() => _AiModelCatalogPageState();
}

class _AiModelCatalogPageState extends State<AiModelCatalogPage> {
  ModelCatalog catalog = ModelCatalog();
  final input = TextEditingController();
  ModelScanControl? control;
  WeightHashControl? weightControl;
  int weightDone = 0, weightTotal = 0;
  bool verifying = false;
  bool loading = true, scanning = false, saving = false;
  String status = 'قراءة سجل النماذج…';
  List<String> issues = [];
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final saved = await widget.store.load();
      if (!mounted) return;
      setState(() {
        catalog = saved;
        status =
            'السجل محفوظ محليًا. اضغط تحديث الاكتشاف لفحص المسارات؛ لا يُفعّل أي نموذج تلقائيًا.';
        if (catalog.roots.isEmpty && widget.initialRoot.isNotEmpty) {
          input.text = widget.initialRoot;
        }
        loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => status = 'تعذر قراءة السجل؛ لم يُحذف أو يُستبدل: $e');
      }
    }
  }

  Future<bool> save(ModelCatalog next) async {
    setState(() => saving = true);
    try {
      await widget.store.save(next);
      if (mounted) setState(() => catalog = next);
      return true;
    } catch (e) {
      if (mounted) setState(() => status = 'تعذر الحفظ؛ السجل السابق باقٍ: $e');
      return false;
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> addRoot([String? chosen]) async {
    final text = (chosen ?? input.text).trim();
    if (text.isEmpty) return;
    final path = resolveAiPath(
      text,
      File(Platform.resolvedExecutable).parent.path,
    );
    final key = Platform.isWindows ? path.toLowerCase() : path;
    if (catalog.roots.any(
      (r) => (Platform.isWindows ? r.toLowerCase() : r) == key,
    )) {
      return;
    }
    if (catalog.roots.length >= 32) {
      setState(
        () => status = 'الحد الحالي 32 مسارًا؛ احذف مسارًا قديمًا أولًا.',
      );
      return;
    }
    final stored = await save(
      ModelCatalog(roots: [...catalog.roots, path], models: catalog.models),
    );
    if (stored && mounted) input.clear();
  }

  Future<void> scan() async {
    final token = ModelScanControl();
    control = token;
    setState(() {
      scanning = true;
      issues = [];
      status = 'اكتشاف الملفات وقراءة بياناتها — دون تحميل الأوزان أو تشغيلها…';
    });
    try {
      final result = await scanGgufModels(
        catalog.roots,
        control: token,
        onProgress: (visited, files) {
          if (mounted) {
            setState(
              () => status =
                  'فحص $visited عنصرًا؛ قرئت بيانات $files ملف GGUF. يمكنك الإلغاء.',
            );
          }
        },
      );
      if (!mounted) return;
      issues = result.issues;
      if (result.cancelled) {
        setState(
          () => status =
              'أُلغي الاكتشاف؛ لم تُكتب النتائج الجزئية فوق السجل السابق.',
        );
      } else {
        final next = catalog.merge(result.models);
        final stored = await save(next);
        if (mounted && stored) {
          setState(
            () => status =
                'نتائج الفحص: ${result.models.length} سجل. ${result.limited ? 'بلغ الفحص أحد حدوده؛ النتائج جزئية.' : 'انتهى الفحص ضمن المسارات المحددة.'} السجلات القديمة لا تُحذف عند غياب قرص.',
          );
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => status = 'لم يكتمل الاكتشاف: $e؛ السجل السابق باقٍ.');
      }
    } finally {
      if (mounted) setState(() => scanning = false);
    }
  }

  Future<void> weights(
    CatalogModel model, {
    bool relink = false,
    bool activate = false,
    bool generic = false,
  }) async {
    String? path;
    if (relink) {
      var candidate = '';
      path = await showDialog<String>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) => AlertDialog(
            title: const Text('إعادة الربط بعد نقل الأوزان'),
            content: SizedBox(
              width: 600,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'اختر الملف الجديد، أو الجزء الأول إذا كان النموذج مجزأً. ستُقرأ الأوزان كاملة ويُرفض الربط إن اختلفت عن البصمة المحفوظة. لا نقل أو نسخ أو تعديل للفهرس. الربط في السجل لا يغير المسار التشغيلي النشط؛ فعّله صراحة بعد الربط.',
                  ),
                  TextFormField(
                    key: ValueKey('weight-new-path-$candidate'),
                    initialValue: candidate,
                    textDirection: TextDirection.ltr,
                    onChanged: (v) => candidate = v,
                    decoration: const InputDecoration(
                      labelText: 'مسار ملف GGUF الجديد',
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      final file = await openFile(
                        acceptedTypeGroups: [
                          const XTypeGroup(label: 'GGUF', extensions: ['gguf']),
                        ],
                      );
                      if (file != null && ctx.mounted) {
                        update(() => candidate = file.path);
                      }
                    },
                    child: const Text('اختيار ملف'),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('إلغاء'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, candidate),
                child: const Text('فحص وربط'),
              ),
            ],
          ),
        ),
      );
      if (path == null || path.trim().isEmpty || !mounted) return;
      path = resolveAiPath(
        path.trim(),
        File(Platform.resolvedExecutable).parent.path,
      );
    } else {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            generic
                ? 'تفعيل نموذج محادثة عام'
                : activate
                ? 'تفعيل نموذج الحزمة المطابق'
                : 'فحص SHA256 كامل',
          ),
          content: Text(
            'ستُقرأ ${(model.bytes / 1048576).toStringAsFixed(1)} MiB كاملة في عامل مستقل، بلا نسخة إضافية. يمكنك الإلغاء. ${generic ? 'هذا النموذج ليس ضمن حزمة الأدوار المثبتة؛ سيُربط كنموذج محادثة عام ببصمة أوزان تُعاد قراءتها قبل كل تحميل. التفعيل لا يعني توافقًا أو جودة مثبتة: القالب والنمط والقدرات تحتاج اختبارًا فعليًا على أسئلتك. لا تضمين ولا فهرسة تضمين تتغير، وقد تتوقف النماذج المحملة، ولا يبدأ التحميل إلا عند طلبك.' : activate ? 'سيعاد فحص الملفات قبل ربط نموذج الحزمة المطابق بدوره المعروف فقط. قد تتوقف النماذج المحملة، ولا يبدأ تحميل الأوزان إلا عند طلبك. لا ضمان لجودة النموذج أو GPU.' : 'البصمة تثبت محتوى الملفات وقت الفحص، لا سلامة المصدر أو قدرات النموذج. تحديث الاكتشاف يمسح اعتماد البصمة السابقة بدل إبقائها صامتًا.'}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('بدء الفحص'),
            ),
          ],
        ),
      );
      if (yes != true || !mounted) return;
    }
    final token = WeightHashControl();
    weightControl = token;
    setState(() {
      verifying = true;
      weightDone = 0;
      weightTotal = 0;
      status = 'قراءة الأوزان كاملة وحساب SHA256…';
    });
    try {
      void progress(int done, int total) {
        if (mounted) {
          setState(() {
            weightDone = done;
            weightTotal = total;
            status = 'فحص الأوزان: $done / $total بايت — لا نسخ للملفات';
          });
        }
      }

      final checked = relink
          ? await relinkCatalogWeights(
              model,
              path!,
              control: token,
              onProgress: progress,
            )
          : await verifyCatalogWeights(
              model,
              control: token,
              onProgress: progress,
            );
      if (!mounted || token.cancelled) return;
      final next = catalog.replace(
        checked,
      ); // Reject a duplicate destination before any activation.
      if (activate || generic) {
        final known = knownWeightRole(checked.identity!);
        if (widget.onActivate == null || (known == null && !generic)) {
          throw const FormatException(
            'الأوزان غير معروفة للحزمة؛ حُظر التفعيل دون توافق مثبت',
          );
        }
        setState(
          () => saving = true,
        ); // Cancellation is unavailable during the atomic settings change.
        await widget.onActivate!(checked, next);
        if (!mounted) return;
        setState(() {
          catalog = next;
          status = generic
              ? 'تم ربط النموذج العام كنموذج محادثة بأوزان مفحوصة. يُعاد فحص البصمة قبل كل تحميل؛ لا تحميل الآن، والفهرس لم يتغير.'
              : 'تم حفظ السجل والربط التشغيلي معًا. لا تحميل حتى الطلب؛ الفهرس لم يتغير.';
        });
        return;
      }
      final stored = await save(next);
      if (mounted && stored) {
        setState(
          () => status = activate
              ? 'تم ربط نموذج الحزمة بدوره المعروف. لا تحميل حتى الطلب؛ لا تغيير للفهرس.'
              : relink
              ? 'تطابقت الأوزان كاملة وحُفظ الموقع الجديد بنفس معرف التسجيل والهوية. المسار التشغيلي السابق لم يتغير تلقائيًا.'
              : 'حُفظت بصمة الأوزان الكاملة. لا تفعيل تلقائي ولا إثبات لقدرات النموذج.',
        );
      }
    } catch (e) {
      if (mounted) setState(() => status = 'لم تُعتمد العملية: $e');
    } finally {
      if (mounted) {
        setState(() {
          verifying = false;
          saving = false;
        });
      }
    }
  }

  Future<void> remove(CatalogModel model) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('حذف التسجيل فقط'),
        content: Text(
          'إزالة ${model.name} من السجل؟ لن يُحذف أي ملف GGUF أو فهرس أو محادثة. سيظهر مجددًا إذا فُحص مساره.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('إزالة التسجيل'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await save(
        ModelCatalog(
          roots: catalog.roots,
          models: catalog.models.where((m) => m.id != model.id).toList(),
        ),
      );
    }
  }

  @override
  void dispose() {
    control?.cancel();
    weightControl?.cancel();
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final blocked = loading || scanning || verifying || saving;
    return PopScope(
      canPop: !scanning && !verifying && !saving,
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
        appBar: AppBar(title: const Text('سجل النماذج واكتشاف GGUF')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'الاكتشاف وحده لا يغير النموذج النشط أو الفهرس. بيانات الترويسة لا تثبت سلامة الأوزان أو قدرات التفكير أو الصور أو السياق الفعلي. يمكن فحص SHA256 كاملًا وإعادة ربط الأوزان؛ التفعيل زر صريح لا يظهر إلا لنماذج الحزمة المطابقة ببصمتها، وليس لأي نموذج يحمل الاسم نفسه.',
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('catalog-root-input'),
                    controller: input,
                    enabled: !blocked,
                    textDirection: TextDirection.ltr,
                    decoration: const InputDecoration(
                      labelText:
                          'مسار مجلد أو ملف GGUF — النسبي من مجلد التطبيق',
                    ),
                  ),
                ),
                IconButton(
                  key: const Key('catalog-add-root'),
                  tooltip: 'حفظ المسار',
                  onPressed: blocked ? null : () => addRoot(),
                  icon: const Icon(Icons.add),
                ),
                IconButton(
                  tooltip: 'اختيار مجلد نماذج',
                  onPressed: blocked
                      ? null
                      : () async {
                          final path = await getDirectoryPath();
                          if (path != null && mounted) await addRoot(path);
                        },
                  icon: const Icon(Icons.folder_open),
                ),
                IconButton(
                  tooltip: 'إضافة ملف GGUF',
                  onPressed: blocked
                      ? null
                      : () async {
                          final f = await openFile(
                            acceptedTypeGroups: [
                              const XTypeGroup(
                                label: 'GGUF',
                                extensions: ['gguf'],
                              ),
                            ],
                          );
                          if (f != null && mounted) await addRoot(f.path);
                        },
                  icon: const Icon(Icons.note_add_outlined),
                ),
              ],
            ),
            for (final root in catalog.roots)
              ListTile(
                dense: true,
                title: SelectableText(root, textDirection: TextDirection.ltr),
                trailing: IconButton(
                  tooltip: 'إزالة مسار البحث فقط',
                  onPressed: blocked
                      ? null
                      : () => save(
                          ModelCatalog(
                            roots: catalog.roots
                                .where((r) => r != root)
                                .toList(),
                            models: catalog.models,
                          ),
                        ),
                  icon: const Icon(Icons.remove_circle_outline),
                ),
              ),
            Wrap(
              spacing: 12,
              children: [
                FilledButton.icon(
                  key: const Key('catalog-scan'),
                  onPressed: blocked || catalog.roots.isEmpty ? null : scan,
                  icon: const Icon(Icons.refresh),
                  label: const Text('تحديث الاكتشاف'),
                ),
                if (scanning)
                  OutlinedButton(
                    key: const Key('catalog-cancel'),
                    onPressed: saving
                        ? null
                        : () {
                            control?.cancel();
                            setState(
                              () => status =
                                  'طلب الإلغاء… ينتظر اكتمال قراءة الملف الجاري دون اعتماد النتائج.',
                            );
                          },
                    child: const Text('إلغاء الاكتشاف'),
                  ),
                if (verifying)
                  OutlinedButton(
                    key: const Key('weight-cancel'),
                    onPressed: saving
                        ? null
                        : () {
                            weightControl?.cancel();
                          },
                    child: const Text('إلغاء فحص الأوزان'),
                  ),
                if (loading)
                  TextButton(
                    onPressed: load,
                    child: const Text('إعادة قراءة السجل'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            SelectableText(status, key: const Key('catalog-status')),
            if (scanning || saving || verifying)
              LinearProgressIndicator(
                value: verifying && !saving && weightTotal > 0
                    ? weightDone / weightTotal
                    : null,
              ),
            const Text(
              'حدود الفحص: 32 مسارًا، 512 ملفًا، 20000 عنصر، عمق 6، و30 ثانية تفحص بين عمليات الإدخال/الإخراج. لا تُتبع الروابط الرمزية. تُقرأ الترويسة تدريجيًا من 8MiB حتى 64MiB عند الحاجة، وتُحلل خارج خيط الواجهة. عند بلوغ حد اختر نطاقًا أصغر؛ لا تُعرض نتائج جزئية على أنها فحص شامل.',
            ),
            if (issues.isNotEmpty)
              ExpansionTile(
                title: Text('ملاحظات الاكتشاف (${issues.length})'),
                children: [
                  for (final issue in issues)
                    ListTile(dense: true, title: SelectableText(issue)),
                ],
              ),
            const Divider(),
            Text(
              'السجلات المحفوظة من آخر فحص — ليست إثبات توفر حالي: ${catalog.models.length}',
            ),
            for (final model in catalog.models)
              Card(
                key: ValueKey('catalog-model-${model.id}'),
                child: ExpansionTile(
                  title: Text(model.name),
                  subtitle: Text(
                    '${model.header.architecture.isEmpty ? 'معمارية غير معلنة' : model.header.architecture} • ${model.header.quantization} • ${(model.bytes / 1048576).toStringAsFixed(1)} MiB • أجزاء ${model.paths.length}/${model.expectedParts}',
                  ),
                  children: [
                    ListTile(
                      title: Text(
                        model.complete
                            ? 'الأجزاء المكتشفة مكتملة بلا تعارض ظاهر؛ سلامة الأوزان غير مفحوصة.'
                            : 'تنبيه: بيانات جزئية أو أجزاء ناقصة/متعارضة.',
                      ),
                      subtitle: Text(
                        'سياق معلن: ${model.header.context ?? 'غير متاح'}؛ معاملات معلنة: ${model.metadata['general.parameter_count'] ?? model.metadata['general.size_label'] ?? 'غير متاح'}. القدرات والتوافق: غير مختبرة.',
                      ),
                    ),
                    SelectableText('معرف التسجيل: ${model.id}'),
                    if (model.identity != null)
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: SelectableText(
                          'آخر بصمة كاملة: ${model.identity!.id}\nوقت الفحص: ${model.identity!.verifiedAt.toLocal()}\nهذه نتيجة تاريخية؛ يعاد الفحص عند التفعيل أو الربط، ولا تثبت قدرات النموذج.',
                        ),
                      ),
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          key: ValueKey('weight-verify-${model.id}'),
                          onPressed: blocked || !model.complete
                              ? null
                              : () => weights(model),
                          child: const Text('فحص SHA256 كامل'),
                        ),
                        TextButton(
                          key: ValueKey('weight-relink-${model.id}'),
                          onPressed: blocked || model.identity == null
                              ? null
                              : () => weights(model, relink: true),
                          child: const Text('إعادة ربط الأوزان المنقولة'),
                        ),
                        if (model.identity != null &&
                            knownWeightRole(model.identity!) != null &&
                            widget.onActivate != null)
                          FilledButton(
                            key: ValueKey('weight-activate-${model.id}'),
                            onPressed: blocked
                                ? null
                                : () => weights(model, activate: true),
                            child: Text(
                              'فحص وتفعيل دور الحزمة: ${knownWeightRole(model.identity!)}',
                            ),
                          ),
                        if (model.identity != null &&
                            knownWeightRole(model.identity!) == null &&
                            widget.onActivate != null)
                          FilledButton.tonal(
                            key: ValueKey('weight-activate-generic-${model.id}'),
                            onPressed: blocked || !model.complete
                                ? null
                                : () => weights(model, generic: true),
                            child: const Text(
                              'فحص وتفعيل كنموذج محادثة عام — ليس ضمن حزمة الأدوار',
                            ),
                          ),
                      ],
                    ),
                    for (final path in model.paths)
                      Padding(
                        padding: const EdgeInsets.all(6),
                        child: SelectableText(
                          path,
                          textDirection: TextDirection.ltr,
                        ),
                      ),
                    for (final warning in model.warnings)
                      ListTile(
                        dense: true,
                        leading: const Icon(Icons.warning_amber),
                        title: Text(warning),
                      ),
                    TextButton.icon(
                      key: ValueKey('catalog-remove-${model.id}'),
                      onPressed: blocked ? null : () => remove(model),
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('حذف التسجيل فقط — دون الأوزان'),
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
