import 'package:flutter/material.dart';
import 'ai_model_identity.dart';
import 'ai_model_storage.dart';

class AiModelStoragePage extends StatefulWidget {
  const AiModelStoragePage({
    super.key,
    required this.service,
    required this.openCatalog,
  });
  final ModelStorageService service;
  final Future<void> Function() openCatalog;
  @override
  State<AiModelStoragePage> createState() => _AiModelStoragePageState();
}

class _AiModelStoragePageState extends State<AiModelStoragePage> {
  ModelRegistrySnapshot? snapshot;
  StorageAudit? report;
  WeightHashControl? control;
  bool busy = false;
  int done = 0, total = 0;
  String status = 'قراءة السجل المركزي…';
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      busy = true;
      report = null;
      snapshot = null;
    });
    try {
      final loaded = await widget.service.snapshot();
      if (mounted) {
        setState(() {
          snapshot = loaded;
          status =
              'عرض تاريخي من المصادر الحالية؛ لا فحص أوزان أو اتصال أو تفعيل عند الفتح.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => status = 'لم يُحذف أو يُستبدل السجل التالف: $e');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> audit() async {
    setState(() => busy = true);
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('فحص تكرار SHA256 كامل — قراءة فقط'),
          content: Text(
            'ستُقرأ جميع أجزاء ${snapshot!.catalog.models.length} تسجيل محلي، بمجموع معلن ${snapshot!.catalog.models.fold<int>(0, (n, m) => n + m.bytes)} بايت (قد تكرر القراءة للمسارات المشتركة). قد يستغرق طويلًا ويمكن الإلغاء. لا نسخ أو نقل أو حذف أو تشغيل نماذج أو تغيير الفهرس. تسجيلات Ollama لا تفحص كأوزان محلية هنا، ولا تثبت بياناتها وحدها تكرارها مع GGUF.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              key: const Key('storage-audit-consent'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('فحص للقراءة فقط'),
            ),
          ],
        ),
      );
      if (yes != true || !mounted) return;
      final token = WeightHashControl();
      control = token;
      setState(() {
        report = null;
        done = 0;
        total = 0;
        status = 'قراءة الترويسات وبصمات الأجزاء كاملة؛ لا حذف…';
      });
      final result = await widget.service.audit(
        snapshot!,
        control: token,
        onProgress: (d, t) {
          if (mounted) {
            setState(() {
              done = d;
              total = t;
            });
          }
        },
      );
      if (mounted) {
        setState(() {
          report = result;
          status =
              'اكتمل فحص محلي عند ${result.checkedAt.toIso8601String()}؛ ليس تفويض حذف أو ضمان توفر لاحق.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          report = null;
          status = 'لم يعتمد تقرير جزئي ولم تتغير الملفات أو التسجيلات: $e';
        });
      }
    } finally {
      control = null;
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    control?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final registry = report?.registry ?? snapshot?.registry;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
        appBar: AppBar(title: const Text('السجل الموحد وفحص تكرار النماذج')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'llama.cpp المضمّن هو الأساس — ملفات GGUF الأصلية دون استيراد أو نسخة إضافية',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const Text(
              'كل هوية أوزان محلية تعريف واحد وله مصادر متعددة. البصمات المحفوظة تاريخية حتى إعادة الفحص؛ الاسم أو التكميم وحده لا يكفي. المحرك المناسب مرشح فقط حتى اختبار توافق النموذج؛ التفعيل المقيد الحالي وإعادة الربط في سجل GGUF.',
            ),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: busy ? null : load,
                  child: const Text('تحديث عرض السجل'),
                ),
                OutlinedButton(
                  key: const Key('storage-open-catalog'),
                  onPressed: busy
                      ? null
                      : () async {
                          await widget.openCatalog();
                          if (mounted) await load();
                        },
                  child: const Text('إدارة مصادر GGUF وإعادة الربط دون نسخ'),
                ),
                FilledButton(
                  key: const Key('storage-audit'),
                  onPressed:
                      busy ||
                          snapshot == null ||
                          snapshot!.catalog.models.isEmpty
                      ? null
                      : audit,
                  child: const Text('فحص البصمات والتكرار المحلي'),
                ),
                if (control != null)
                  TextButton(
                    key: const Key('storage-cancel'),
                    onPressed: control!.cancel,
                    child: const Text('إلغاء الفحص'),
                  ),
              ],
            ),
            SelectableText(status, key: const Key('storage-status')),
            if (control != null) ...[
              LinearProgressIndicator(
                value: total > 0 ? (done / total).clamp(0, 1) : null,
              ),
              Text('$done / $total بايت مقروءة'),
            ],
            if (report != null)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(
                    'تقرير قراءة كامل وقت الفحص\nمجموع أحجام المسارات الفريدة منطقيًا: ${report!.uniquePathBytes} بايت\nأحجام تعريفات الأوزان المختلفة: ${report!.distinctWeightBytes} بايت (قد تتشارك أجزاء)\nمجموعات نسخ أوزان متطابقة: ${report!.duplicates.length}\nحد أعلى منطقي للتكرار المثبت: ${report!.logicalDuplicateUpperBound} بايت\nليست مساحة فعلية قابلة للتحرير: قد توجد hardlinks أو ضغط أو ملفات مشتركة. لم يفحص تخصيص القرص أو جميع المستهلكين.\nتسجيلات تغيرت عن بصمتها التاريخية: ${report!.changedSources.length}؛ لم تُستبدل بصماتها في المصدر.',
                    key: const Key('storage-report'),
                  ),
                ),
              ),
            const Text(
              'المعالجة الآمنة الآن: راجع المصادر واربط الملف الموجود من سجل GGUF دون نسخ. لا حذف أو إعادة تسمية أو دمج تسجيلات تلقائيًا. الحذف الفعلي معطل حتى فحص المراجع وmanifests/blobs والمحادثات/البحوث/الفهارس وموافقة مستقلة؛ إعادة الربط ليست إذنًا بحذف المصدر القديم.',
            ),
            if (registry != null) ...[
              Text(
                'تعريفات الأوزان المحلية: ${registry.local.length} — تسجيلات المصدر: ${snapshot!.catalog.models.length}',
              ),
              for (final entry in registry.local)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SelectableText(
                          entry.sources.map((s) => s.name).toSet().join(' / '),
                        ),
                        SelectableText(
                          entry.id,
                          textDirection: TextDirection.ltr,
                        ),
                        Text(
                          '${entry.sources.first.header.architecture} — ${entry.sources.first.header.quantization} — ${entry.bytes} بايت',
                        ),
                        Text(
                          'المحرك المرشح: llama.cpp إذا توافق؛ ${entry.hasWeightIdentity
                              ? report == null
                                    ? 'بصمة محفوظة تاريخية'
                                    : 'بصمة أعيدت قراءتها في هذه الجولة'
                              : 'هوية غير مثبتة، لا دمج بالاسم'}',
                        ),
                        Text(
                          'مصادر: ${entry.locations.length}؛ تسجيلات: ${entry.sources.length}؛ تعارض metadata: ${entry.metadataConflict ? 'نعم، راجع الاكتشاف' : 'لا'}',
                        ),
                        for (final source in entry.sources)
                          SelectableText(
                            '${source.id}\n${source.paths.join('\n')}',
                            textDirection: TextDirection.ltr,
                          ),
                      ],
                    ),
                  ),
                ),
              if (registry.ollama != null) ...[
                const Divider(),
                SelectableText(
                  'Ollama اختياري — سجل تاريخي من ${registry.ollama!.endpoint} عند ${registry.ollama!.checkedAt}. لا اتصال من هذه الشاشة.',
                ),
                const Text(
                  'manifest digest ليس SHA256 مثبتًا لملف GGUF؛ لا مقارنة مباشرة ولا جمع لمساحته مع المحلي كمساحة فعلية. لا تفحص blobs أو تحذفها يدويًا؛ قد تخدم عدة تسجيلات.',
                ),
                for (final model in registry.ollama!.models)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: SelectableText(
                        '${model.name}\n${registry.ollamaReferenceId(model)}\nحجم معلن ${model.bytes} بايت — ${model.details}\nmanifest: ${model.digest}\nهوية الأوزان المشتركة مع المحلي غير مثبتة؛ لا دمج أو حذف.',
                        textDirection: TextDirection.ltr,
                      ),
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
