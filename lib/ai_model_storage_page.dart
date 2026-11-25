import 'package:flutter/material.dart';
import 'ai_model_identity.dart';
import 'ai_environment.dart';
import 'ai_ollama_storage.dart';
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
  OllamaStorageAudit? ollamaReport;
  EnvironmentRecord? environment;
  late final ollamaService = OllamaStorageService(widget.service);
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
      ollamaReport = null;
      environment = null;
      snapshot = null;
    });
    try {
      final loaded = await widget.service.snapshot();
      final settings = await AiEnvironmentStore(widget.service.db).load();
      if (mounted) {
        setState(() {
          snapshot = loaded;
          environment = settings;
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

  Future<void> audit({bool ollama = false}) async {
    setState(() => busy = true);
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            ollama
                ? 'فحص مخزن Ollama المحلي — قراءة فقط'
                : 'فحص تكرار SHA256 كامل — قراءة فقط',
          ),
          content: Text(
            ollama
                ? 'المجلد الذي حددته: ${environment!.settings.ollamaStorage}\nستقرأ manifests المسطحة وقوائم Ollama ذات مستوى واحد وجميع أبنائها المضمنين أو المشار إليهم ببصمة، وملفات blobs المشار إليها كاملة، ثم جميع أوزان GGUF المسجلة. الحجم الكلي يعرف بعد قراءة المراجع؛ قد يستغرق طويلًا ويمكن الإلغاء. لا اتصال بخادم أو إرسال نصوص. المسار المرجعي ليس إثباتًا أنه مخزن endpoint النشط. لا نسخ أو حذف أو تشغيل أو تغيير فهرس. القوائم المتداخلة وسلاسل المراجع والصيغ غير المدعومة ترفض الجولة كاملة؛ لا فحص لكل المستهلكين ولا صلاحية تنظيف.'
                : 'ستُقرأ جميع أجزاء ${snapshot!.catalog.models.length} تسجيل محلي، بمجموع معلن ${snapshot!.catalog.models.fold<int>(0, (n, m) => n + m.bytes)} بايت (قد تكرر القراءة للمسارات المشتركة). قد يستغرق طويلًا ويمكن الإلغاء. لا نسخ أو نقل أو حذف أو تشغيل نماذج أو تغيير الفهرس. تسجيلات Ollama لا تفحص كأوزان محلية هنا، ولا تثبت بياناتها وحدها تكرارها مع GGUF.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              key: Key(
                ollama ? 'storage-ollama-consent' : 'storage-audit-consent',
              ),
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
        ollamaReport = null;
        done = 0;
        total = 0;
        status = 'قراءة الترويسات وبصمات الأجزاء كاملة؛ لا حذف…';
      });
      void progress(int d, int t) {
        if (mounted) {
          setState(() {
            done = d;
            total = t;
          });
        }
      }

      final OllamaStorageAudit? external;
      final StorageAudit result;
      if (ollama) {
        external = await ollamaService.audit(
          snapshot!,
          environment!,
          control: token,
          onProgress: progress,
        );
        result = external.local;
      } else {
        external = null;
        result = await widget.service.audit(
          snapshot!,
          control: token,
          onProgress: progress,
        );
      }
      if (mounted) {
        setState(() {
          report = result;
          ollamaReport = external;
          status =
              'اكتمل فحص محلي عند ${result.checkedAt.toIso8601String()}؛ ليس تفويض حذف أو ضمان توفر لاحق.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          report = null;
          ollamaReport = null;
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
                      : () => audit(),
                  child: const Text('فحص البصمات والتكرار المحلي'),
                ),
                OutlinedButton(
                  key: const Key('storage-ollama-audit'),
                  onPressed:
                      busy ||
                          snapshot == null ||
                          environment == null ||
                          environment!.settings.ollamaStorage.isEmpty
                      ? null
                      : () => audit(ollama: true),
                  child: const Text('فحص blobs ومطابقتها مع GGUF'),
                ),
                if (control != null)
                  TextButton(
                    key: const Key('storage-cancel'),
                    onPressed: control!.cancel,
                    child: const Text('إلغاء الفحص'),
                  ),
              ],
            ),
            Text(
              'مخزن Ollama المحلي المرجعي: ${environment?.settings.ollamaStorage.isNotEmpty == true ? environment!.settings.ollamaStorage : 'غير محدد؛ اختر المجلد من مركز البيئة ثم حدّث العرض'}. لا اتصال تلقائي أو تغيير OLLAMA_MODELS.',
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
            if (ollamaReport != null) ...[
              SelectableText(
                'تقرير مخزن محلي للقراءة فقط عند ${ollamaReport!.checkedAt.toIso8601String()}\n${ollamaReport!.root}\nملفات manifests مقروءة: ${ollamaReport!.manifests.length} — مسماة: ${ollamaReport!.namedManifests} — روابط أبناء: ${ollamaReport!.children.length}\nblobs طبقات فريدة موثقة: ${ollamaReport!.blobs.length}\nأحجام blobs منطقيًا: ${ollamaReport!.uniqueBlobBytes} بايت؛ ليست مساحة قابلة للتحرير.\nblobs لطبقة model ذات أجزاء محلية متطابقة: ${ollamaReport!.matchedBlobs}\nالمطابقة بايتات أجزاء فقط؛ ليست تكافؤ نموذج كامل متعدد الطبقات أو إعدادات/template/system/thinking أو جودة. لا ربط تلقائي بخادم inventory أو دمج/تفعيل أو سلطة حذف.',
                key: const Key('storage-ollama-report'),
              ),
              if (ollamaReport!.children.isNotEmpty) ...[
                const Text(
                  'كل فروع القائمة مفحوصة؛ runner/format بيانات معلنة فقط، لا اختيار محرك أو تفعيل. ملفات manifests الابن منفصلة عن أحجام blobs الطبقات.',
                ),
                for (final child in ollamaReport!.children)
                  SelectableText(
                    '${child.parent} [child ${child.index + 1}]\n${child.digest == null ? 'inline — no invented canonical digest' : child.path}\n${child.digest ?? ''}\nrunner: ${child.runner} — format: ${child.format}',
                    textDirection: TextDirection.ltr,
                  ),
              ],
              for (final blob in ollamaReport!.blobs)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SelectableText(
                          '${blob.path}\nsha256:${blob.weight.sha256} — ${blob.weight.bytes} bytes',
                          textDirection: TextDirection.ltr,
                        ),
                        for (final ref in blob.references)
                          SelectableText(
                            '${ref.origin.isEmpty ? '' : '${ref.origin}\n'}${ref.manifest}\n${ref.index < 0 ? 'config' : 'layer ${ref.index}'} — ${ref.mediaType}',
                            textDirection: TextDirection.ltr,
                          ),
                        for (final match in blob.matches)
                          SelectableText(
                            'تطابق محتوى لطبقات model فقط: جزء ${match.part + 1}/${match.parts}\n${match.sourceId}\n${match.weightId}\n${match.path}',
                          ),
                        if (blob.matches.isEmpty)
                          const Text(
                            'لا تطابق أوزان model محلية مثبت هنا؛ config/adapter/template ليست أوزان نموذج مستقل.',
                          ),
                      ],
                    ),
                  ),
                ),
            ],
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
                  'manifest digest ليس SHA256 مثبتًا لملف GGUF؛ لا مقارنة مباشرة ولا جمع لمساحته مع المحلي كمساحة فعلية. فحص المخزن المحلي الصريح أعلاه مستقل عن هذا endpoint؛ لا تحذف blobs يدويًا فقد تخدم عدة تسجيلات.',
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
