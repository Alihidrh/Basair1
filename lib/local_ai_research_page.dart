import 'dart:async';
import 'dart:convert';
import 'ai_scope.dart';
import 'ai_scope_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart';
import 'local_ai_engine.dart';
import 'local_ai_store.dart';
import 'local_ai_research.dart';
import 'research_export.dart';
import 'original_theme.dart';

class LocalAiResearchPage extends StatefulWidget {
  const LocalAiResearchPage({
    super.key,
    required this.store,
    required this.backend,
    required this.onOpenSource,
    this.cacheMegabytes = 64,
    this.initialDocumentIds,this.initialGrounding='library',this.initialReranking=false,
  });
  final LocalAiStore store;
  final AiBackend backend;
  final int cacheMegabytes;
  final List<String>? initialDocumentIds;
  final String initialGrounding;
  final bool initialReranking;
  final Future<void> Function(AiSource) onOpenSource;
  @override
  State<LocalAiResearchPage> createState() => _LocalAiResearchPageState();
}

class _LocalAiResearchPageState extends State<LocalAiResearchPage> {
  final topic = TextEditingController(), plan = TextEditingController();
  late final research = LocalAiResearch(
    widget.store,
    widget.backend,
    onStatus: statusUpdate,
    cacheMegabytes: widget.cacheMegabytes,
    checkCancelled: () {
      if (cancelled || !mounted) throw AiCancelled();
    },
  );
  List<Map<String, Object?>> jobs = [];
  List<AiSource> evidence = [];
  int? job;
  bool busy = false, cancelled = false, ready = false;
  ResearchOptions options = const ResearchOptions();
  String status = 'تهيئة دفتر البحوث المحلي…', report = '';
  Timer? timer;
  DateTime lastPaint = DateTime.fromMillisecondsSinceEpoch(0);
  final watch = Stopwatch();
  @override
  void initState() {
    super.initState();
    options=options.copyWith(documentIds:widget.initialDocumentIds,grounding:widget.initialGrounding,reranking:widget.initialReranking);
    unawaited(initialize());
  }

  void statusUpdate(String text) {
    if (mounted) setState(() => status = text);
  }

  Future<void> initialize() async {
    try {
      final saved = await research.jobs();
      if (mounted) {
        setState(() {
          jobs = saved;
          ready = true;
          status =
              'البحث الموسع مستقل عن حد الدردشة السريعة. اختر العمق وطول الأقسام قبل البدء.';
        });
      }
    } catch (e) {
      statusUpdate('تعذر فتح دفتر البحوث: $e');
    }
  }

  Future<void> choose(int? id) async {
    if (busy) return;
    if (id == null) {
      setState(() {
        job = null;
        report = '';
        evidence = [];
        plan.clear();
        options = options.copyWith(plan: const [],clearRuntimeIdentity:true);
      });
      return;
    }
    try {
      final result = await research.draft(id);
      final data = jobs.firstWhere((r) => r['id'] == id);
      if (mounted) {
        setState(() {
          job = id;
          report = result.text;
          evidence = result.sources;
          topic.text = data['question'] as String;
          options = ResearchOptions.fromJson(
            jsonDecode(data['options'] as String) as Map<String, dynamic>,
          );
          plan.text = options.plan.join('\n');
          status = options.runtimeIdentity==null
              ? 'بحث قديم بلا بصمة ملفات تشغيل؛ يمكن عرضه وتصديره، لكن المحرك المحلي يتطلب بحثًا جديدًا لتوثيق البيئة.'
              : 'بحث محفوظ — يتطلب الاستكمال ثبات المكتبة وملفات المحركات وDLL المجاورة وإعدادات التشغيل.';
        });
      }
    } catch (e) {
      statusUpdate('$e');
    }
  }

  Future<void> execute() async {
    if (busy || !ready) return;
    if (job == null &&
        (topic.text.trim().isEmpty || topic.text.runes.length > 800)) {
      statusUpdate('اكتب موضوع بحث بين 1 و800 حرف');
      return;
    }
    if (job == null) {
      final titles = plan.text
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (titles.isNotEmpty &&
          (titles.length < 4 ||
              titles.length > 24 ||
              titles.any((s) => s.runes.length > 120))) {
        statusUpdate('الخطة: من 4 إلى 24 عنوانًا، كل عنوان حتى 120 حرفًا.');
        return;
      }
      options = options.copyWith(plan: titles);
    }
    if (job == null && options.exhaustive) {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('مراجعة كل المكتبة بالنموذج'),
          content: const Text(
            'سيمر النموذج على كل أجزاء النصوص، حتى غير المفهرسة، دون حد مرشحين. قد يستغرق ذلك ساعات أو أيامًا للمكتبة الكبيرة حسب العتاد. تُحفظ كل خطوة ويمكن الإيقاف والاستكمال. هذا ليس ضمانًا لصحة الفهم أو الاستنتاج. هل تبدأ؟',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('ابدأ المراجعة الشاملة'),
            ),
          ],
        ),
      );
      if (yes != true || !mounted) {
        return;
      }
    }
    cancelled = false;
    setState(() => busy = true);
    watch
      ..reset()
      ..start();
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    try {
      if (job == null) {
        job = await research.start(topic.text, options);
        final saved = await research.jobs();
        if (mounted) {
          setState(() {
          jobs = saved;
          options = ResearchOptions.fromJson(jsonDecode(saved.firstWhere((r)=>r['id']==job)['options'] as String) as Map<String,dynamic>);
        });
        }
      }
      final result = await research.run(
        job!,
        onText: (s) {
          report = s;
          if (mounted &&
              DateTime.now().difference(lastPaint) >
                  const Duration(milliseconds: 750)) {
            lastPaint = DateTime.now();
            setState(() {});
          }
        },
      );
      if (mounted) {
        setState(() {
          report = result.text;
          evidence = result.sources;
          status =
              'اكتملت صياغة البحث. راجع سجل الأدلة وحدود الاختزال والاستنتاج قبل اعتماده.';
        });
      }
    } catch (e) {
      if (job != null) {
        try {
          final saved = await research.draft(job!);
          if (mounted) {
            setState(() {
              report = saved.text;
              evidence = saved.sources;
            });
          }
        } catch (_) {}
      }
      statusUpdate(
        e is AiCancelled
            ? 'أُوقف البحث؛ الخطوات والأقسام المكتملة محفوظة. اضغط استكمال لاحقًا.'
            : 'لم يكتمل البحث: $e',
      );
    } finally {
      timer?.cancel();
      watch.stop();
      if (mounted) {
        final saved = await research.jobs();
        if (mounted) {
          setState(() {
            jobs = saved;
            busy = false;
          });
        }
      }
    }
  }

  Future<void> suggest() async {
    if (busy || job != null) return;
    cancelled = false;
    setState(() => busy = true);
    try {
      final titles = await research.suggestPlan(topic.text.trim());
      if (mounted) {
        setState(() => plan.text = titles.join('\n'));
        statusUpdate(
          'خطة مقترحة؛ عدّل العناوين قبل بدء البحث، فهي ليست نتائج أو إثبات توفر مصادر.',
        );
      }
    } catch (e) {
      statusUpdate('لم يكتمل اقتراح الخطة: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> export({bool html = false}) async {
    if (report.isEmpty) return;
    try {
      final location = await getSaveLocation(
        suggestedName:
            'Basair_Research_${job ?? 'draft'}.${html ? 'html' : 'md'}',
        acceptedTypeGroups: [
          html
              ? const XTypeGroup(label: 'بحث A4 منسق', extensions: ['html'])
              : const XTypeGroup(label: 'بحث نصي', extensions: ['md', 'txt']),
        ],
      );
      if (location == null) return;
      await XFile.fromData(
        utf8.encode(
          html
              ? researchHtml(
                  topic.text,
                  report,
                  targetPages: options.targetPages,
                )
              : '\uFEFF$report',
        ),
        mimeType: html ? 'text/html' : 'text/plain',
        name: 'research.md',
      ).saveTo(location.path);
      statusUpdate(
        html
            ? 'حُفظ HTML محلي منسق A4؛ افتحه بالمتصفح ثم طباعة/حفظ PDF. الصفحات الفعلية يحددها التنسيق.'
            : 'حُفظ البحث النصي مع سجل مراجع الأقسام المكتملة.',
      );
    } catch (e) {
      statusUpdate('تعذر التصدير: $e');
    }
  }

  Future<void> openEvidence() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'سجل الأدلة: ${evidence.length} جزء — ليس كل دليل مستشهدًا به',
        ),
        content: SizedBox(
          width: 780,
          height: 480,
          child: ListView.builder(
            itemCount: evidence.length,
            itemBuilder: (_, i) => ExpansionTile(
              title: Text(
                '[${i + 1}] ${evidence[i].title} — فقرة ${evidence[i].sequence}',
              ),
              children: [
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: SelectableText(evidence[i].body),
                ),
                TextButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    unawaited(widget.onOpenSource(evidence[i]));
                  },
                  child: const Text('فتح الفقرة الأصلية'),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إغلاق'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    cancelled = true;
    timer?.cancel();
    if (busy) widget.backend.cancel();
    topic.dispose();
    plan.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Theme(
      data: originalTheme(),
      child: Scaffold(
        backgroundColor: originalBlue,
        appBar: AppBar(
          title: const Text('بصائر • مختبر البحث والمقارنة',maxLines:1,overflow:TextOverflow.ellipsis,style:TextStyle(fontSize:18)),
          actions: [
            IconButton(key:const Key('research-engine-diagnostic'),tooltip:'نسخ تشخيص المحرك دون نص البحث',onPressed:widget.backend is LocalAiEngine?()=>Clipboard.setData(ClipboardData(text:(widget.backend as LocalAiEngine).diagnosticReport())):null,icon:const Icon(Icons.bug_report)),
            IconButton(
              key: const Key('research-html-export'),
              tooltip: 'تصدير A4 منسق للطباعة / PDF عبر المتصفح',
              onPressed: report.isEmpty || busy
                  ? null
                  : () => export(html: true),
              icon: const Icon(Icons.print),
            ),
            IconButton(
              tooltip: 'نسخ البحث',
              onPressed: report.isEmpty || busy
                  ? null
                  : () => Clipboard.setData(ClipboardData(text: report)),
              icon: const Icon(Icons.copy),
            ),
            IconButton(
              key: const Key('research-export'),
              tooltip: 'تصدير البحث TXT / Markdown',
              onPressed: report.isEmpty || busy ? null : export,
              icon: const Icon(Icons.save_alt),
            ),
          ],
        ),
        body: Column(
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .50,
              ),
              child: SingleChildScrollView(
                child: Material(
                  color: originalCard,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: DropdownButton<int>(
                                key: const Key('research-jobs'),
                                value: job,
                                isExpanded: true,
                                hint: const Text(
                                  'البحوث المحفوظة ونقاط الاستكمال',
                                ),
                                items: jobs
                                    .map(
                                      (j) => DropdownMenuItem(
                                        value: j['id'] as int,
                                        child: Text(
                                          '#${j['id']} ${j['question']} — ${j['state']}',
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    )
                                    .toList(),
                                onChanged: busy ? null : choose,
                              ),
                            ),
                            TextButton(
                              onPressed: busy ? null : () => choose(null),
                              child: const Text('بحث جديد'),
                            ),
                            IconButton(
                              tooltip: 'حذف البحث وملاحظاته فقط',
                              onPressed: busy || job == null
                                  ? null
                                  : () async {
                                      final yes = await showDialog<bool>(
                                        context: context,
                                        builder: (ctx) => AlertDialog(
                                          title: const Text(
                                            'حذف هذا البحث وملاحظاته؟',
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, false),
                                              child: const Text('إلغاء'),
                                            ),
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, true),
                                              child: const Text('حذف'),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (yes == true) {
                                        await research.delete(job!);
                                        await choose(null);
                                        await initialize();
                                      }
                                    },
                              icon: const Icon(Icons.delete_outline),
                            ),
                          ],
                        ),
                        Wrap(spacing:8,crossAxisAlignment:WrapCrossAlignment.center,children:[
                          TextButton.icon(key:const Key('research-sources'),onPressed:busy||job!=null?null:()async{
                            final selected=await chooseAiScope(context,widget.store.library,AiScope(restricted:options.documentIds!=null,documentIds:options.documentIds??const []));
                            if(selected==null||!mounted)return;final ids=await selected.resolve(widget.store.library);if(mounted)setState(()=>options=options.copyWith(documentIds:ids,allDocuments:ids==null));
                          },icon:const Icon(Icons.filter_alt_outlined),label:Text(options.documentIds==null?'المصادر: كل المكتبة':'المصادر: ${options.documentIds!.length} مواد (لقطة ثابتة)')),
                          DropdownButton<String>(value:options.grounding,items:const [DropdownMenuItem(value:'library',child:Text('الالتزام بمرجعية المكتبة')),DropdownMenuItem(value:'evidence',child:Text('وصف الأدلة فقط'))],onChanged:busy||job!=null?null:(v)=>setState(()=>options=options.copyWith(grounding:v))),
                        ]),
                        TextField(
                          key: const Key('research-topic'),
                          controller: topic,
                          enabled: !busy && job == null,
                          maxLines: 2,
                          decoration: const InputDecoration(
                            labelText: 'موضوع البحث وأسئلته — حتى 800 حرف',
                          ),
                        ),
                        Wrap(
                          spacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            SizedBox(
                              width: 340,
                              child: DropdownButtonFormField<bool>(
                                key: const Key('research-scope'),
                                isExpanded: true,
                                initialValue: options.exhaustive,
                                decoration: const InputDecoration(
                                  labelText: 'عمق المراجعة',
                                ),
                                items: const [
                                  DropdownMenuItem(
                                    value: false,
                                    child: Text(
                                      'موسع: مسح كل المكتبة وانتقاء الأدلة',
                                    ),
                                  ),
                                  DropdownMenuItem(
                                    value: true,
                                    child: Text(
                                      'شامل: عرض كل الأجزاء على النموذج',
                                    ),
                                  ),
                                ],
                                onChanged: busy || job != null
                                    ? null
                                    : (v) => setState(
                                        () => options = options.copyWith(
                                          exhaustive: v!,
                                        ),
                                      ),
                              ),
                            ),
                            SizedBox(
                              width: 180,
                              child: DropdownButtonFormField<int>(
                                key: const Key('research-candidates'),
                                isExpanded: true,
                                initialValue: options.candidates,
                                decoration: const InputDecoration(
                                  labelText: 'فقرات مرشحة (الموسع)',
                                ),
                                items: [
                                  for (final n in {
                                    24,
                                    96,
                                    240,
                                    options.candidates,
                                  })
                                    DropdownMenuItem(
                                      value: n,
                                      child: Text('$n'),
                                    ),
                                ],
                                onChanged:
                                    busy || job != null || options.exhaustive
                                    ? null
                                    : (v) => setState(
                                        () => options = options.copyWith(
                                          candidates: v!,
                                        ),
                                      ),
                              ),
                            ),
                            SizedBox(
                              width: 140,
                              child: DropdownButtonFormField<int>(
                                key: const Key('research-sections'),
                                isExpanded: true,
                                initialValue: options.sections,
                                decoration: const InputDecoration(
                                  labelText: 'عدد أقسام البحث',
                                ),
                                items: [
                                  for (final n in {4, 8, 12, options.sections})
                                    DropdownMenuItem(
                                      value: n,
                                      child: Text('$n أقسام'),
                                    ),
                                ],
                                onChanged: busy || job != null
                                    ? null
                                    : (v) => setState(
                                        () => options = options.copyWith(
                                          sections: v!,
                                        ),
                                      ),
                              ),
                            ),
                            SizedBox(
                              width: 180,
                              child: DropdownButtonFormField<int>(
                                key: const Key('research-length'),
                                isExpanded: true,
                                initialValue: options.sectionTokens,
                                decoration: const InputDecoration(
                                  labelText: 'حد رموز كل قسم',
                                ),
                                items: [
                                  for (final n in {
                                    256,
                                    768,
                                    1024,
                                    options.sectionTokens,
                                  })
                                    DropdownMenuItem(
                                      value: n,
                                      child: Text('$n رمز'),
                                    ),
                                ],
                                onChanged: busy || job != null
                                    ? null
                                    : (v) => setState(
                                        () => options = options.copyWith(
                                          sectionTokens: v!,
                                        ),
                                      ),
                              ),
                            ),
                          ],
                        ),
                        Wrap(
                          spacing: 8,
                          children: [
                            SizedBox(
                              width: 300,
                              child: DropdownButtonFormField<int>(
                                key: const Key('research-page-goal'),
                                isExpanded: true,
                                initialValue: options.targetPages,
                                decoration: const InputDecoration(
                                  labelText:
                                      'حجم البحث المستهدف — ليس ضمان صفحات',
                                ),
                                items: [
                                  for (final n in {
                                    0,
                                    30,
                                    60,
                                    options.targetPages,
                                  })
                                    DropdownMenuItem(
                                      value: n,
                                      child: Text(
                                        n == 0
                                            ? 'بحث عادي / مخصص'
                                            : 'نحو $n صفحة (${n * 300} كلمة هدفًا)',
                                      ),
                                    ),
                                ],
                                onChanged: busy || job != null
                                    ? null
                                    : (v) => setState(
                                        () => options = options.copyWith(
                                          targetPages: v!,
                                          sections: v == 0 ? 8 : 12,
                                          sectionTokens: v == 0 ? 768 : 1024,
                                          passes: v == 0
                                              ? 1
                                              : v <= 30
                                              ? 3
                                              : 6,
                                        ),
                                      ),
                              ),
                            ),
                            SizedBox(
                              width: 210,
                              child: DropdownButtonFormField<int>(
                                key: const Key('research-passes'),
                                isExpanded: true,
                                initialValue: options.passes,
                                decoration: const InputDecoration(
                                  labelText: 'دفعات كتابة لكل فصل',
                                ),
                                items: [
                                  for (var n = 1; n <= 6; n++)
                                    DropdownMenuItem(
                                      value: n,
                                      child: Text('$n دفعة'),
                                    ),
                                ],
                                onChanged: busy || job != null
                                    ? null
                                    : (v) => setState(
                                        () => options = options.copyWith(
                                          passes: v!,
                                        ),
                                      ),
                              ),
                            ),
                          ],
                        ),
                        ExpansionTile(
                          title: Text(
                            'خطة البحث القابلة للمراجعة — ${options.plan.isEmpty ? 'اختيارية' : options.plan.length}',
                          ),
                          children: [
                            TextField(
                              key: const Key('research-plan'),
                              controller: plan,
                              enabled: !busy && job == null,
                              minLines: 3,
                              maxLines: 8,
                              decoration: const InputDecoration(
                                hintText:
                                    'كل عنوان في سطر؛ 4 إلى 24 فصلًا، حتى 120 حرفًا للعنوان. اتركها فارغة للخطة العامة.',
                              ),
                            ),
                            TextButton.icon(
                              key: const Key('research-suggest-plan'),
                              onPressed: busy || job != null ? null : suggest,
                              icon: const Icon(Icons.account_tree),
                              label: const Text('اقتراح خطة محلية ثم مراجعتها'),
                            ),
                          ],
                        ),
                        Text(
                          'طول البحث مستقل عن «سريع»: ${options.plan.isEmpty ? options.sections : options.plan.length} فصلًا × ${options.passes} دفعات × ${options.sectionTokens} رمز كحدود طلبات. ${options.targetPages > 0 ? 'الهدف ${options.targetWords} كلمة، وليس صفحات مضمونة. ' : ''}المراجعة الشاملة قد تستغرق ساعات أو أيامًا. احفظ الهدف والخطة قبل البدء.',
                        ),
                        Wrap(
                          spacing: 10,
                          children: [
                            FilledButton.icon(
                              key: const Key('research-start'),
                              onPressed: busy || !ready ? null : execute,
                              icon: const Icon(Icons.auto_stories),
                              label: Text(
                                job == null
                                    ? 'بدء البحث'
                                    : 'استكمال / فتح النتيجة',
                              ),
                            ),
                            if (busy)
                              FilledButton.icon(
                                key: const Key('research-stop'),
                                onPressed: () {
                                  cancelled = true;
                                  widget.backend.cancel();
                                  statusUpdate('جارٍ الإيقاف — المكتمل محفوظ…');
                                },
                                icon: const Icon(Icons.stop),
                                label: const Text('إيقاف وحفظ'),
                              ),
                            TextButton(
                              onPressed: busy || evidence.isEmpty
                                  ? null
                                  : openEvidence,
                              child: Text('فتح الأدلة (${evidence.length})'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (busy) const LinearProgressIndicator(color: originalGold),
            if (report.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text(
                  researchSizeSummary(report, targetPages: options.targetPages),
                  key: const Key('research-word-count'),
                  style: const TextStyle(color: originalGold),
                ),
              ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 80),
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: SelectableText(
                    '$status${options.runtimeIdentity==null?'':'\nبصمة ملفات التشغيل والإعدادات: ${options.runtimeIdentity} — ليست هوية تعريف GPU أو اعتماد جودة'}${busy ? '\nالزمن: ${watch.elapsed.inSeconds} ثانية' : ''}',
                    key: const Key('research-status'),
                    style: const TextStyle(color: originalGold),
                  ),
                ),
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(18),
                child: SelectableText(
                  report.isEmpty
                      ? 'اختر «موسع» لجمع أدلة متنوعة من المكتبة، أو «شامل» لمراجعة كل جزء بالنموذج مع الاستكمال.\nيفصل البحث بين عرض الأدلة والمقارنة والاستنتاج والحدود؛ طول الإجابة وحده لا يثبت صحتها.'
                      : busy&&report.length>16000?'[معاينة نهاية البحث أثناء الكتابة؛ النص الكامل محفوظ ويظهر بعد الإيقاف أو الاكتمال]\n${report.substring(report.length-16000)}':report,
                  key: const Key('research-report'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 21,
                    height: 1.6,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
