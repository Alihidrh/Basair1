import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'ai_model_catalog.dart';
import 'local_ai_engine.dart' show resolveAiPath;

/// Discovery and inventory only. This page cannot select an inference backend.
class AiModelCatalogPage extends StatefulWidget {
  const AiModelCatalogPage({
    super.key,
    required this.store,
    this.initialRoot = '',
  });
  final ModelCatalogStore store;
  final String initialRoot;
  @override
  State<AiModelCatalogPage> createState() => _AiModelCatalogPageState();
}

class _AiModelCatalogPageState extends State<AiModelCatalogPage> {
  ModelCatalog catalog = ModelCatalog();
  final input = TextEditingController();
  ModelScanControl? control;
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
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final blocked = loading || scanning || saving;
    return PopScope(
      canPop: !scanning,
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
        appBar: AppBar(title: const Text('سجل النماذج واكتشاف GGUF')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'هذا سجل اكتشاف، وليس اختيار نموذج للتوليد. اكتمال الأجزاء وبيانات الترويسة لا يثبتان سلامة الأوزان أو دعم المحرك أو التفكير أو الصور أو طول السياق الفعلي. لا تتغير إعدادات المحادثة أو التضمين أو الفهرس هنا.',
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
                if (loading)
                  TextButton(
                    onPressed: load,
                    child: const Text('إعادة قراءة السجل'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            SelectableText(status, key: const Key('catalog-status')),
            if (scanning || saving) const LinearProgressIndicator(),
            const Text(
              'حدود الفحص: 32 مسارًا، 512 ملفًا، 20000 عنصر، عمق 6، و30 ثانية تفحص بين عمليات الإدخال/الإخراج. لا تُتبع الروابط الرمزية. تُقرأ حتى 8MiB من كل ترويسة وتُحلل خارج خيط الواجهة. عند بلوغ حد اختر نطاقًا أصغر؛ لا تُعرض نتائج جزئية على أنها فحص شامل.',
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
                    SelectableText(
                      'معرف التسجيل فقط: ${model.id} — ليس بصمة أوزان ولا هوية فهرس.',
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
