import 'package:flutter/material.dart';
import 'ai_engine_probe.dart';
import 'local_ai_engine.dart' show AiCancelled, AiProcessLauncher;

const _labels = {
  'cpu': 'CPU القديم — التضمين والمحادثة القديمة',
  'vulkan': 'Vulkan القديم',
  'modernCpu': 'CPU الحديث — Jais والترتيب',
  'modernVulkan': 'Vulkan الحديث',
};

class AiEngineProbePage extends StatefulWidget {
  const AiEngineProbePage({
    super.key,
    required this.paths,
    required this.store,
    this.launch,
  });
  final Map<String, String> paths;
  final AiEngineProbeStore store;
  final AiProcessLauncher? launch;
  @override
  State<AiEngineProbePage> createState() => _AiEngineProbePageState();
}

class _AiEngineProbePageState extends State<AiEngineProbePage> {
  Map<String, AiEngineIdentity> records = {};
  bool loading = true, busy = false, saving = false;
  String slot = 'cpu', status = 'قراءة نتائج الفحص السابقة…';
  AiEngineProbeControl? control;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final saved = await widget.store.load();
      if (mounted) {
        setState(() {
          records = saved;
          status = 'لا يبدأ الفحص أو التشغيل تلقائيًا.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => status = 'تعذرت قراءة سجل الفحص؛ لم يُحذف: $e');
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> probe() async {
    if (busy || loading) return;
    final path = widget.paths[slot];
    if (path == null) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('تشغيل ملف تنفيذي موثوق فقط'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'سيُفحص SHA256 لملف المحرك ثم يُشغّل بالأمر --version فقط ويعاد فحصه. لا تُحمّل أوزان ولا تتغير إعداداتك. مهلة الأمر 8 ثوانٍ، والفحص كله 30 ثانية، والخرج حتى 32KiB. هذا ليس عزلًا أمنيًا: الملف التنفيذي وملحقاته يستطيعون العمل بصلاحياتك؛ لا تشغّل مصدرًا غير موثوق. قد يهيئ محرك Vulkan تعريف الرسوميات حتى مع --version.',
              ),
              SelectableText(path, textDirection: TextDirection.ltr),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            key: const Key('engine-probe-consent'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('أثق بالملف — ابدأ الفحص'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    final token = AiEngineProbeControl(), target = slot;
    control = token;
    setState(() {
      busy = true;
      status = 'فحص الملف وتشغيل --version؛ لا تحميل للنماذج…';
    });
    try {
      final identity = await (widget.launch == null
          ? probeAiEngine(path, control: token)
          : probeAiEngine(path, control: token, launch: widget.launch!));
      token.check();
      if (!mounted) return;
      setState(() => saving = true);
      await widget.store.save(target, identity);
      if (mounted) {
        setState(() {
          records = {...records, target: identity};
          status =
              'حُفظت هوية الملف وإصداره المعلن وقت الفحص. الإعدادات والفهرس لم يتغيرا؛ لم تختبر قدرات النموذج.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => status = e is AiCancelled
              ? 'أُلغي الفحص؛ لا نتيجة جزئية ولا تغيير في السجل السابق.'
              : 'لم يُعتمد الفحص: $e',
        );
      }
    } finally {
      control = null;
      if (mounted) {
        setState(() {
          busy = false;
          saving = false;
        });
      }
    }
  }

  @override
  void dispose() {
    control?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final path = widget.paths[slot] ?? '', result = records[slot];
    return PopScope(
      canPop: !busy,
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
        appBar: AppBar(title: const Text('هوية المحركات وإصداراتها الفعلية')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'فحص اختياري لمحركات llama.cpp المحددة في المسارات الحالية، وليس اختيارًا لمحرك بديل. لا تشغيل تلقائي ولا تحميل أوزان. نتيجة --version تصريح من البرنامج، وليست شهادة ثقة أو اختبار توافق.',
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              key: const Key('engine-probe-slot'),
              initialValue: slot,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'ملف المحرك المراد فحصه',
              ),
              items: [
                for (final key in engineProbeSlots)
                  DropdownMenuItem(value: key, child: Text(_labels[key]!)),
              ],
              onChanged: busy || loading
                  ? null
                  : (value) {
                      if (value != null) setState(() => slot = value);
                    },
            ),
            const SizedBox(height: 12),
            SelectableText(path, textDirection: TextDirection.ltr),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              children: [
                FilledButton(
                  key: const Key('engine-probe-start'),
                  onPressed: busy || loading || path.isEmpty ? null : probe,
                  child: const Text('فحص البصمة والإصدار — بعد موافقتك'),
                ),
                if (busy && !saving)
                  OutlinedButton(
                    key: const Key('engine-probe-cancel'),
                    onPressed: () => control?.cancel(),
                    child: const Text('إلغاء الفحص'),
                  ),
              ],
            ),
            if (busy || loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: LinearProgressIndicator(),
              ),
            SelectableText(status, key: const Key('engine-probe-status')),
            if (result != null) ...[
              const Divider(),
              const Text(
                'آخر نتيجة محفوظة — تاريخية وليست إثباتًا للملف الحالي',
              ),
              if (result.path != path)
                const Text(
                  'تنبيه: تغير المسار المحدد منذ هذه النتيجة؛ أعد الفحص.',
                ),
              SelectableText(
                'الإصدار المعلن: ${result.version}\nهوية الملف: ${result.id}\nالحجم: ${result.bytes} بايت\nوقت الفحص: ${result.checkedAt.toLocal()}',
                key: const Key('engine-probe-result'),
              ),
              SelectableText(result.path, textDirection: TextDirection.ltr),
            ],
            const Divider(),
            const Text(
              'الهوية تخص ملف EXE فقط؛ تغيير DLL أو تعريف GPU قد يغير السلوك دون تغييرها. لا تعتمد النتيجة لكل المحادثات أو البحوث تلقائيًا، ولا تغير semanticModelId أو أوزان التضمين. ربط بيئة التنفيذ الكاملة بكل مهمة ما زال متبقيًا. الإلغاء يوقف العملية المباشرة التي بدأناها؛ ليس ضمانًا لإيقاف أبناء برنامج غير موثوق.',
            ),
          ],
        ),
      ),
    );
  }
}
