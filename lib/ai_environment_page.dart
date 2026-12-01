import 'dart:async';
import 'dart:convert';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'ai_environment.dart';
import 'ai_model_identity.dart' show WeightCancelled, WeightHashControl;
import 'ai_model_storage.dart';
import 'ai_model_storage_page.dart';
import 'local_ai_engine.dart' show OllamaTextSubmission, OllamaTextPermit;
import 'ollama_dispatch_journal.dart';
import 'ollama_dispatch_recovery_gate.dart';
import 'ollama_send_readiness.dart';
import 'ollama_weights_binding.dart';

/// Future connector UI only; no live generation route calls this yet. A
/// decision covers this frozen request, never server identity or another send.
Future<OllamaTextPermit?> reviewOllamaTextSubmission(
  BuildContext context,
  OllamaTextSubmission submission,
) => submission.review((value) async {
  if (!context.mounted) return false;
  final yes = await showDialog<bool>(
    context: context,
    builder: (_) => _OllamaTextConsentDialog(submission: value),
  );
  return context.mounted && yes == true;
});

class _OllamaTextConsentDialog extends StatefulWidget {
  const _OllamaTextConsentDialog({required this.submission});
  final OllamaTextSubmission submission;
  @override
  State<_OllamaTextConsentDialog> createState() =>
      _OllamaTextConsentDialogState();
}

class _OllamaTextConsentDialogState extends State<_OllamaTextConsentDialog> {
  bool acknowledged = false;
  final starts = <int>[0];
  int page = 0;
  @override
  Widget build(BuildContext context) {
    final submission = widget.submission;
    final body = submission.wireJson;
    final start = starts[page];
    var end = (start + 2048).clamp(0, body.length);
    if (end < body.length &&
        body.codeUnitAt(end - 1) >= 0xd800 &&
        body.codeUnitAt(end - 1) <= 0xdbff) {
      end--;
    }
    return Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: const Text('إذن إرسال نصوص لطلب واحد'),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(
                  '${submission.target.generateUri}\nالنموذج: ${submission.model}\nالحجم الفعلي: ${submission.byteLength} بايت UTF-8',
                ),
                const Text(
                  'قد يكون الخادم خارج جهازك، وHTTP غير مشفر. الجسم أدناه قد يتضمن السؤال والسجل ونصوص المكتبة والمرفقات وsystem والقالب والخيارات. لا موافقة عامة أو حفظ دائم للإذن، ولا يعد هذا إثبات هوية الخادم أو الأوزان أو التعافي الآمن.',
                ),
                const SizedBox(height: 8),
                const Text('جسم الطلب المحدد — نص عادي دون تنفيذ:'),
                SizedBox(
                  height: 160,
                  child: SingleChildScrollView(
                    child: SelectableText(
                      body.substring(start, end),
                      key: const Key('ollama-text-preview'),
                      textDirection: TextDirection.ltr,
                    ),
                  ),
                ),
                Row(
                  children: [
                    TextButton(
                      key: const Key('ollama-text-previous'),
                      onPressed: page == 0
                          ? null
                          : () => setState(() => page--),
                      child: const Text('السابق'),
                    ),
                    Expanded(
                      child: Text(
                        '$start–$end / ${body.length}',
                        textAlign: TextAlign.center,
                      ),
                    ),
                    TextButton(
                      key: const Key('ollama-text-next'),
                      onPressed: end == body.length
                          ? null
                          : () => setState(() {
                              if (page + 1 == starts.length) starts.add(end);
                              page++;
                            }),
                      child: const Text('التالي'),
                    ),
                  ],
                ),
                CheckboxListTile(
                  key: const Key('ollama-text-acknowledge'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'أوافق على إرسال هذا الجسم المحدد إلى هذا العنوان مرة واحدة',
                  ),
                  value: acknowledged,
                  onChanged: (value) =>
                      setState(() => acknowledged = value == true),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('ollama-text-decline'),
            onPressed: () => Navigator.pop(context, false),
            child: const Text('رفض'),
          ),
          FilledButton(
            key: const Key('ollama-text-approve'),
            onPressed: acknowledged ? () => Navigator.pop(context, true) : null,
            child: const Text('منح الإذن لهذا الطلب'),
          ),
        ],
      ),
    );
  }
}

/// Outcome of one local weights re-check for a pending dispatch record.
///
/// Exactly one of [currentId] or [failure] is set. A failure (mismatch, missing
/// file, timeout, cancel, unexpected error) is never a match and never a
/// "changed" verdict: it only says nothing could be compared.
class OllamaRecoveryWeightsCheck {
  const OllamaRecoveryWeightsCheck.current(String this.currentId)
    : failure = null;
  const OllamaRecoveryWeightsCheck.failed(String this.failure)
    : currentId = null;
  final String? currentId;
  final String? failure;
}

/// Same shape as [bindOllamaWeightsToRegistration]; injectable for tests.
typedef OllamaWeightsBinder =
    Future<OllamaWeightsBinding> Function({
      required String storeRoot,
      required String model,
      required String registrationDigest,
      required WeightHashControl control,
      Duration timeout,
      void Function(int done, int total)? onProgress,
    });

/// Explicit decision surface for frozen dispatches left pending by an earlier
/// run. Returns true only when the gate has no unresolved record afterwards.
///
/// It shows the journal's text-free fields only, records one decision at a
/// time and never retries the earlier send. A failed or refused write keeps
/// the dialog open and the gate closed.
///
/// [currentWeightsBindingId], when the caller has re-bound the local weights,
/// lets the card compare each record's registered id with it. The comparison
/// is informational only: it never changes the decision, the gate or sending.
Future<bool> resolveOllamaDispatchRecovery(
  BuildContext context,
  OllamaDispatchRecoveryGate gate, {
  String? currentWeightsBindingId,
  Map<String, OllamaRecoveryWeightsCheck>? weightsChecks,
}) async {
  if (!gate.requiresDecision) return true;
  if (!context.mounted) return false;
  final done = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => OllamaDispatchRecoveryDialog(
      pending: gate.pending,
      currentWeightsBindingId: currentWeightsBindingId,
      weightsChecks: weightsChecks,
      onDecide: (entry, decision) async {
        await gate.decide(entry, decision);
      },
    ),
  );
  return done == true && !gate.requiresDecision;
}

/// One pending dispatch at a time, with an explicit sent/not-sent judgement.
///
/// [onDecide] owns persistence: the entry leaves the queue only after it
/// completes without error, so a failure never opens the gate.
class OllamaDispatchRecoveryDialog extends StatefulWidget {
  const OllamaDispatchRecoveryDialog({
    super.key,
    required this.pending,
    required this.onDecide,
    this.currentWeightsBindingId,
    this.weightsChecks,
  });

  final List<OllamaDispatchJournalEntry> pending;

  /// Weights binding id re-derived now, or null when it was not re-checked.
  final String? currentWeightsBindingId;

  /// Per-record re-check outcomes keyed by entry id; takes precedence over
  /// [currentWeightsBindingId]. A record without an entry here was not checked.
  final Map<String, OllamaRecoveryWeightsCheck>? weightsChecks;
  final Future<void> Function(
    OllamaDispatchJournalEntry entry,
    OllamaDispatchRecoveryDecision decision,
  )
  onDecide;

  @override
  State<OllamaDispatchRecoveryDialog> createState() =>
      _OllamaDispatchRecoveryDialogState();
}

class _OllamaDispatchRecoveryDialogState
    extends State<OllamaDispatchRecoveryDialog> {
  late final List<OllamaDispatchJournalEntry> queue = List.of(
    widget.pending,
  );
  OllamaDispatchRecoveryDecision? decision;
  bool busy = false;
  bool failed = false;
  String? error;

  Future<void> confirm() async {
    final choice = decision;
    if (choice == null || busy || failed || queue.isEmpty) return;
    final entry = queue.first;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.onDecide(entry, choice);
    } on FormatException {
      if (!mounted) return;
      setState(() {
        busy = false;
        failed = true;
        error = 'تعذّر تثبيت القرار في سجل التعافي؛ بقي الإرسال الجديد محجوبًا. أغلق وأعد فحص السجل.';
      });
      return;
    } on StateError {
      if (!mounted) return;
      setState(() {
        busy = false;
        failed = true;
        error = 'تغيّر سجل التعافي منذ فتح النافذة؛ بقي الإرسال الجديد محجوبًا. أغلق وأعد فحص السجل.';
      });
      return;
    }
    if (!mounted) return;
    if (queue.length == 1) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      busy = false;
      queue.removeAt(0);
      decision = null;
    });
  }

  /// Informational comparison only; never gates or changes the decision.
  Widget _weightsNotice(OllamaDispatchJournalEntry entry) {
    final recorded = entry.weightsBindingId;
    if (recorded == null) return const SizedBox.shrink();
    final check = widget.weightsChecks?[entry.id];
    final failure = check?.failure;
    final current = check?.currentId ?? widget.currentWeightsBindingId;
    if (failure != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          'تعذّر التحقق من الأوزان الحالية لهذا الإرسال: $failure. لا تُعد هذه مطابقة ولا تغيّرًا؛ لم تتم مقارنة. قرار التعافي لا يعتمد على هذا الفحص.',
          key: const Key('ollama-recovery-weights-check-failed'),
        ),
      );
    }
    if (current == null) {
      return const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Text(
          'لم تُعد هذه النافذة التحقق من الأوزان الحالية؛ لا مقارنة مع المسجل.',
          key: Key('ollama-recovery-weights-unchecked'),
        ),
      );
    }
    if (recorded == current) {
      return const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Text(
          'معرف الأوزان الحالي يطابق المسجل؛ هذا لا يثبت أن الخادم نفّذ هذه الأوزان.',
          key: Key('ollama-recovery-weights-match'),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        'تغيّر الأوزان: المعرف المسجل لهذا الإرسال يختلف عن معرف الأوزان الحالي ($current). راجع قرارك بحذر؛ لا يتغير القرار ولا الإرسال تلقائيًا.',
        key: const Key('ollama-recovery-weights-changed'),
        style: TextStyle(
          color: Theme.of(context).colorScheme.error,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (queue.isEmpty) return const SizedBox.shrink();
    final entry = queue.first;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        key: const Key('ollama-recovery-dialog'),
        title: const Text('إرسالات معلقة من جلسة سابقة'),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'المتبقي: ${queue.length}',
                  key: const Key('ollama-recovery-remaining'),
                ),
                const Text(
                  'بدأ إرسال ولم يُثبت اكتماله في جلسة سابقة. حدد ما حدث فعلًا لهذا الإرسال؛ لا يمكن بدء إرسال جديد قبل حسم كل السجلات. القرار يُسجَّل ولا يعيد الإرسال ولا يغيّر النتيجة البروتوكولية، ولا يثبت هوية الخادم أو الأوزان.',
                ),
                const SizedBox(height: 8),
                SelectableText(
                  'المعرّف: ${entry.id}\n'
                  'الجلسة: ${entry.sessionId}\n'
                  'النموذج: ${entry.model}\n'
                  'العنوان: ${entry.endpoint}\n'
                  'المسار: ${entry.targetUri}\n'
                  'ربط الأوزان: ${entry.weightsBindingId ?? 'غير مسجل (سجل قديم)'}\n'
                  'بصمة الجسم (SHA-256): ${entry.bodySha256}\n'
                  'حجم الجسم: ${entry.bodyBytes} بايت\n'
                  'الحالة: ${entry.state == OllamaDispatchJournalState.uncertain ? 'غير محسوم' : 'قيد الإرسال'}\n'
                  'الوقت (UTC): ${entry.createdAtUtc.toIso8601String()}',
                  key: const Key('ollama-recovery-details'),
                ),
                _weightsNotice(entry),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    ChoiceChip(
                      key: const Key('ollama-recovery-sent'),
                      label: const Text('تم الإرسال فعلًا'),
                      selected:
                          decision ==
                          OllamaDispatchRecoveryDecision.treatAsSent,
                      onSelected: busy || failed
                          ? null
                          : (_) => setState(
                              () => decision =
                                  OllamaDispatchRecoveryDecision.treatAsSent,
                            ),
                    ),
                    ChoiceChip(
                      key: const Key('ollama-recovery-not-sent'),
                      label: const Text('لم يُرسل'),
                      selected:
                          decision ==
                          OllamaDispatchRecoveryDecision.treatAsNotSent,
                      onSelected: busy || failed
                          ? null
                          : (_) => setState(
                              () => decision =
                                  OllamaDispatchRecoveryDecision.treatAsNotSent,
                            ),
                    ),
                  ],
                ),
                if (error != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    error!,
                    key: const Key('ollama-recovery-error'),
                    style: const TextStyle(color: Color(0xFFB3261E)),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('ollama-recovery-close'),
            onPressed: busy ? null : () => Navigator.pop(context, false),
            child: const Text('إغلاق'),
          ),
          FilledButton(
            key: const Key('ollama-recovery-confirm'),
            onPressed: decision == null || busy || failed ? null : confirm,
            child: const Text('تثبيت القرار لهذا الإرسال'),
          ),
        ],
      ),
    );
  }
}

enum _ProbeKind { inventory, model, profile, residency }

class AiEnvironmentPage extends StatefulWidget {
  const AiEnvironmentPage({
    super.key,
    required this.store,
    required this.openGguf,
    required this.openPaths,
    this.loadRecoveryGate,
    this.bindWeights = bindOllamaWeightsToRegistration,
    this.weightsTimeout = const Duration(minutes: 30),
  });
  final AiEnvironmentStore store;
  final Future<void> Function() openGguf, openPaths;

  /// Supplies the recovery gate for the dispatch journal. When null the page
  /// has no journal and shows no recovery action (current app behaviour).
  final Future<OllamaDispatchRecoveryGate> Function()? loadRecoveryGate;

  /// Local-only weights binder and its time limit for the recovery re-check.
  final OllamaWeightsBinder bindWeights;
  final Duration weightsTimeout;
  @override
  State<AiEnvironmentPage> createState() => _AiEnvironmentPageState();
}

class _AiEnvironmentPageState extends State<AiEnvironmentPage> {
  final fields = {
    for (final key in [
      'endpoint',
      'hfRoots',
      'ollamaStorage',
      'python',
      'downloads',
      'temporary',
    ])
      key: TextEditingController(),
  };
  EnvironmentRecord? record;
  OllamaInventory? inventory;
  OllamaProbeControl? control;
  WeightHashControl? weightsControl;
  // Read-only journal view for the readiness lines (null = not consulted).
  int? recoveryPending;
  String? recoveryError;
  bool busy = false;
  String status = 'قراءة إعدادات البيئة الاختيارية…';
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final saved = await widget.store.load();
      final history = await widget.store.inventory();
      await refreshRecovery();
      if (!mounted) return;
      final j = jsonDecode(saved.settings.encode()) as Map<String, dynamic>;
      setState(() {
        record = saved;
        inventory = history;
        for (final e in fields.entries) {
          e.value.text = e.key == 'hfRoots'
              ? saved.settings.hfRoots.join('\n')
              : j[e.key] as String;
        }
        status =
            'لا اتصال عند الفتح. llama.cpp الحالي باقٍ؛ Ollama وPython اختياريان.';
      });
    } catch (e) {
      if (mounted) {
        setState(() => status = 'تعذرت قراءة الإعدادات/السجل؛ لم يُستبدلا: $e');
      }
    }
  }

  /// Counts unresolved journal records for the readiness lines. Read-only: no
  /// resolution, no connection; an unreadable journal is kept as an error.
  Future<void> refreshRecovery() async {
    final load = widget.loadRecoveryGate;
    if (load == null) return;
    int? pending;
    String? error;
    try {
      pending = (await load()).pending.length;
    } catch (e) {
      error = '$e';
    }
    if (mounted) {
      setState(() {
        recoveryPending = pending;
        recoveryError = error;
      });
    }
  }

  /// Read-only readiness text for one discovered model. Gaps only: it never
  /// enables, authorises or starts anything, and an empty list is not a claim.
  String _readinessText(String model) {
    final result = assessOllamaSendReadiness(
      environment: record!.settings,
      inventory: inventory,
      model: model,
      pendingRecovery: recoveryPending,
      recoveryError: recoveryError,
    );
    if (!result.hasKnownGaps) {
      return 'جاهزية الإرسال (قراءة فقط): لا نواقص معروفة في الحالة المحفوظة؛ '
          'هذا لا يعني جاهزية — المرسل مجمّد وغير موصول، ولم تُجزّأ الأوزان '
          'ولم يُتصل بالخادم.';
    }
    return 'جاهزية الإرسال (قراءة فقط) — ينقص:\n'
        '${result.messages.map((m) => '• $m').join('\n')}';
  }

  AiEnvironment draft() => AiEnvironment.decode(
    jsonEncode({
      ...record!.settings.extra,
      'version': 1,
      for (final e in fields.entries)
        if (e.key != 'hfRoots') e.key: e.value.text.trim(),
      'hfRoots': fields['hfRoots']!.text
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(),
    }),
  );
  Future<void> save() async {
    setState(() => busy = true);
    try {
      final next = await widget.store.save(draft(), record!.raw);
      if (mounted) {
        setState(() {
          record = next;
          status =
              'حُفظت إعدادات البيئة فقط؛ لا تنزيل أو تفعيل أو تغيير مخزن Ollama أو نقل ملفات أو تشغيل Python أو تعديل الفهرس.';
        });
      }
    } catch (e) {
      if (mounted) setState(() => status = 'لم يُحفظ التعديل: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> probe({
    OllamaModelInfo? model,
    _ProbeKind kind = _ProbeKind.inventory,
  }) async {
    try {
      if (draft().encode() != record!.settings.encode()) {
        setState(
          () => status = 'احفظ إعدادات البيئة أولًا، ثم اطلب الاكتشاف صراحة.',
        );
        return;
      }
    } catch (e) {
      setState(() => status = 'إعداد غير صالح: $e');
      return;
    }
    final endpoint = record!.settings.endpoint;
    if (model != null && inventory?.endpoint != endpoint) {
      setState(
        () => status = 'السجل من خادم مختلف؛ أعد اكتشاف العنوان الحالي أولًا.',
      );
      return;
    }
    final token = OllamaProbeControl();
    setState(() => busy = true);
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('موافقة اتصال ببيئة اختيارية'),
          content: Text(
            'سيتصل بصائر بـ $endpoint لقراءة ${kind == _ProbeKind.residency
                ? 'النماذج المقيمة المعلنة عبر GET /api/ps واحد دون جسم طلب. قد يكشف أسماء نماذج ومقدار ذاكرة معلنًا لمستخدمين آخرين للخادم. تقرير مؤقت دون حفظ أو تفريغ نماذج؛ القائمة الفارغة ليست إيصال تفريغ أو إذن تحرير الحجز'
                : model == null
                ? 'إصدار Ollama وقائمة النماذج عبر /api/version و/api/tags'
                : kind == _ProbeKind.profile
                ? 'لقطة إعداد ${model.name} المعلنة: ستة طلبات version/tags/show، بما فيها القالب وsystem والخيارات والرسائل المضمنة. قد تتضمن بيانات خاصة أعدها صاحب النموذج؛ تعرض هنا في الذاكرة دون حفظها في قاعدة البيانات أو المحادثات'
                : 'بيانات ${model.name} عبر /api/show؛ يُرسل اسم النموذج فقط'}. قد يكون الخادم خارج جهازك، وHTTP غير مشفر. لا تُرسل نصوص المكتبة أو الأسئلة ولا يبدأ توليد أو تنزيل أو تفعيل. البيانات معلنة من الخادم وليست اختبار جودة أو قدرات فعلية.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              key: const Key('environment-consent'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('اتصال وقراءة البيانات'),
            ),
          ],
        ),
      );
      if (yes != true || !mounted) return;
      control = token;
      setState(() => status = 'اتصال فعلي محدود؛ يمكنك الإلغاء…');
      if (kind == _ProbeKind.residency) {
        final observed = await inspectOllamaResidency(endpoint, control: token);
        final current = await widget.store.load();
        token.check();
        if (current.raw != record!.raw) {
          throw StateError('تغيرت إعدادات البيئة؛ أعد فتح المركز قبل الفحص');
        }
        if (!mounted) return;
        setState(
          () => status =
              'قرئت قائمة إقامة معلنة من الخادم؛ ليست قياس موارد محليًا أو تأكيد تفريغ.',
        );
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('إقامة معلنة — ليست تأكيد تفريغ'),
            content: SizedBox(
              width: 650,
              child: SingleChildScrollView(
                child: SelectableText(
                  'المصدر: ${observed.endpoint}\nوقت الفحص: ${observed.checkedAt.toIso8601String()}\nعدد السجلات المعلنة: ${observed.models.length}\n\nقراءة لحظية من GET /api/ps، لا حجز للخادم أو قياس مستقل لـRAM/VRAM. size وsize_vram مقادير معلنة بالبايت، وليسا أحجام أوزان GGUF أو مساحة قابلة للتحرير. context_length سياق معلن فقط. expires_at توقع من الخادم وليس إثبات خروج عملية. الغائب غير معلوم ولا يعوّض بصفر. digest معرّف تسجيل لا بصمة GGUF. unhandled_fields أسماء حقول لم تُفسر قيمها. القائمة الفارغة لا تثبت انتهاء طلب معلّق أو تفريغًا ناجحًا، ولا تُحرر حجز الاستدلال. لا تفريغ/توليد أو حفظ في قاعدة البيانات.\n\n${const JsonEncoder.withIndent('  ').convert(observed.toJson())}',
                  key: const Key('environment-residency-report'),
                  textDirection: TextDirection.ltr,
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
      } else if (model == null) {
        final found = await discoverOllama(endpoint, control: token);
        token.check();
        if (!mounted) return;
        await widget.store.saveInventory(
          found,
          record!.raw,
          checkCancelled: token.check,
        );
        if (mounted) {
          setState(() {
            inventory = found;
            status =
                'اكتُشف ${found.models.length} نموذجًا؛ سجل تاريخي فقط، لا تفعيل أو اختبار inference.';
          });
        }
      } else if (kind == _ProbeKind.profile) {
        final captured = await captureOllamaDeclaredProfile(
          endpoint,
          model,
          control: token,
        );
        final current = await widget.store.load();
        token.check();
        if (current.raw != record!.raw) {
          throw StateError('تغيرت إعدادات البيئة؛ أعد فتح المركز قبل الفحص');
        }
        if (!mounted) return;
        setState(
          () => status =
              'قرئت لقطة إعداد معلنة متسقة في عينتين؛ ليست إثبات تشغيل أو أوزان.',
        );
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('لقطة إعداد معلنة — ليست هوية تشغيل'),
            content: SizedBox(
              width: 650,
              child: SingleChildScrollView(
                child: SelectableText(
                  'المصدر: ${captured.endpoint}\nالنموذج: ${captured.model}\nوقت الفحص: ${captured.checkedAt.toIso8601String()}\n${captured.id}\n\nالبصمة منفصلة عن هوية P6 وبصمة GGUF. تحقق عينتين لا يثبت حالة ذرية أو خادمًا صادقًا، ولا يربط المخزن المحلي بـendpoint أو يثبت الفرع المنفذ. الحقول الغائبة ليست قيمًا افتراضية. unhandled_fields حقول غير مغطاة. license/modelfile/tensors/modified_at خارج بصمة الإعداد؛ لا استنتاج تكافؤ قوالب أو جودة أو قدرة من هذه اللقطة. لا تحفظ في قاعدة البيانات.\n\n${const JsonEncoder.withIndent('  ').convert(jsonDecode(captured.canonical))}',
                  key: const Key('environment-profile-report'),
                  textDirection: TextDirection.ltr,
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
      } else {
        final info = await inspectOllamaModel(
          endpoint,
          model.name,
          control: token,
        );
        if (!mounted) return;
        setState(
          () => status = 'قرئت بيانات النموذج المعلنة؛ لم يختبر تشغيله.',
        );
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('بيانات معلنة — قدرات غير مختبرة'),
            content: SizedBox(
              width: 650,
              child: SingleChildScrollView(
                child: SelectableText(
                  'المصدر: $endpoint\nلا تثبت البيانات جودة أو توافق تشغيل أو RAM/سرعة أو ترخيص إعادة التوزيع.\n${const JsonEncoder.withIndent('  ').convert(info)}',
                  textDirection: TextDirection.ltr,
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
    } catch (e) {
      if (mounted) {
        setState(() => status = 'لم تعتمد نتيجة جديدة؛ السجل السابق باقٍ: $e');
      }
    } finally {
      control = null;
      if (mounted) setState(() => busy = false);
    }
  }

  static bool _sameEndpoint(String a, String b) {
    try {
      final x = Uri.parse(a), y = Uri.parse(b);
      int port(Uri u) => u.hasPort ? u.port : (u.scheme == 'https' ? 443 : 80);
      return x.scheme == y.scheme &&
          x.host.toLowerCase() == y.host.toLowerCase() &&
          port(x) == port(y);
    } on FormatException {
      return false;
    }
  }

  /// Re-derive the current weights binding for one pending record from local
  /// files only. Any problem is a [OllamaRecoveryWeightsCheck.failed] outcome:
  /// never a match, never a "changed" verdict, and never an exception.
  Future<OllamaRecoveryWeightsCheck> recheckWeights(
    OllamaDispatchJournalEntry entry,
    String storeRoot,
    WeightHashControl token,
  ) async {
    if (token.cancelled) {
      return const OllamaRecoveryWeightsCheck.failed('أُلغي الفحص');
    }
    if (storeRoot.isEmpty) {
      return const OllamaRecoveryWeightsCheck.failed(
        'مخزن Ollama المحلي غير محدد في الإعدادات',
      );
    }
    final seen = inventory;
    if (seen == null || !_sameEndpoint(seen.endpoint, entry.endpoint)) {
      return const OllamaRecoveryWeightsCheck.failed(
        'لا سجل اكتشاف محفوظ لعنوان هذا الإرسال',
      );
    }
    final known = seen.models.where((m) => m.name == entry.model).toList();
    if (known.length != 1) {
      return const OllamaRecoveryWeightsCheck.failed(
        'النموذج غير مسجل بدقة في آخر اكتشاف محفوظ',
      );
    }
    try {
      final binding = await widget.bindWeights(
        storeRoot: storeRoot,
        model: entry.model,
        registrationDigest: known.single.digest,
        control: token,
        timeout: widget.weightsTimeout,
      );
      if (token.cancelled) {
        return const OllamaRecoveryWeightsCheck.failed('أُلغي الفحص');
      }
      return OllamaRecoveryWeightsCheck.current(binding.id);
    } on TimeoutException {
      return const OllamaRecoveryWeightsCheck.failed('انتهت مهلة الفحص');
    } on WeightCancelled {
      return const OllamaRecoveryWeightsCheck.failed('أُلغي الفحص');
    } on FormatException catch (e) {
      return OllamaRecoveryWeightsCheck.failed(e.message);
    } catch (_) {
      return const OllamaRecoveryWeightsCheck.failed('خطأ غير متوقع أثناء الفحص');
    }
  }

  /// Open the pending-dispatch decision card. The optional local weights
  /// re-check only feeds an advisory note; it never changes a decision, the
  /// gate or sending, and the card opens even when every check fails.
  Future<void> reviewRecovery() async {
    final load = widget.loadRecoveryGate;
    final current = record;
    if (load == null || current == null || busy) return;
    final token = WeightHashControl();
    weightsControl = token;
    setState(() {
      busy = true;
      status = 'قراءة سجل التعافي وفحص الأوزان محليًا؛ لا اتصال بالخادم…';
    });
    try {
      final gate = await load();
      if (!mounted) return;
      if (!gate.requiresDecision) {
        setState(() => status = 'لا توجد إرسالات معلقة في سجل التعافي.');
        return;
      }
      final root = current.settings.ollamaStorage.trim();
      final checks = <String, OllamaRecoveryWeightsCheck>{};
      for (final entry in gate.pending) {
        if (entry.weightsBindingId == null) continue;
        checks[entry.id] = await recheckWeights(entry, root, token);
        if (!mounted) return;
      }
      final latest = await widget.store.load();
      if (!mounted) return;
      if (latest.raw != current.raw) {
        for (final id in checks.keys.toList()) {
          checks[id] = const OllamaRecoveryWeightsCheck.failed(
            'تغيرت إعدادات البيئة أثناء الفحص',
          );
        }
      }
      setState(() => status = 'سجلات تعافٍ معلقة تنتظر قرارك الصريح.');
      final done = await resolveOllamaDispatchRecovery(
        context,
        gate,
        weightsChecks: checks,
      );
      if (!mounted) return;
      setState(
        () => status = done
            ? 'حُسمت كل سجلات التعافي المعلقة؛ لم يُعد إرسال شيء.'
            : 'بقيت سجلات تعافٍ معلقة؛ الإرسال الجديد يبقى محجوبًا.',
      );
    } catch (e) {
      if (mounted) {
        setState(() => status = 'تعذرت قراءة سجل التعافي؛ بقي الإرسال محجوبًا: $e');
      }
    } finally {
      weightsControl = null;
      if (mounted) setState(() => busy = false);
      await refreshRecovery();
    }
  }

  @override
  void dispose() {
    control?.cancel();
    weightsControl?.cancel();
    for (final c in fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = record != null && !busy;
    const labels = {
      'endpoint': 'عنوان Ollama — المضيف والمنفذ',
      'hfRoots': 'مجلدات Hugging Face — مسار في كل سطر',
      'ollamaStorage': 'مخزن Ollama — مرجع فقط؛ لا يغير إعداد الخادم',
      'python': 'ملف Python الاختياري — لا يُشغل هنا',
      'downloads': 'مجلد التنزيل المقترح — لا يبدأ تنزيل',
      'temporary': 'مجلد العمل المؤقت المقترح — لا ينقل بيانات',
    };
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
        appBar: AppBar(title: const Text('مركز النماذج والمحركات')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'أساس المركز: البيئة والاكتشاف، وليس تفعيلًا عامًا للنماذج',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const Text(
              'المكونات الرئيسية: llama.cpp القائم، Ollama اختياري، Python واحدة اختيارية عند الحاجة. لا متطلبات أو مكتبات جديدة. يعمل المساعد المحلي دون فتح هذه الشاشة. المسارات النسبية مرجعية لمجلد التطبيق عند تنفيذ دعمها؛ HF/Python والتنزيل لم تُفعّل بعد.',
            ),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  key: const Key('environment-storage'),
                  onPressed: !enabled
                      ? null
                      : () async {
                          await Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => AiModelStoragePage(
                                service: ModelStorageService(widget.store.db),
                                openCatalog: widget.openGguf,
                              ),
                            ),
                          );
                        },
                  child: const Text('السجل الموحد وفحص تكرار النماذج'),
                ),
                OutlinedButton(
                  onPressed: enabled ? widget.openGguf : null,
                  child: const Text('سجل GGUF والاكتشاف وإعادة الربط'),
                ),
                OutlinedButton(
                  onPressed: enabled ? widget.openPaths : null,
                  child: const Text('مسارات llama.cpp والنماذج الحالية'),
                ),
              ],
            ),
            for (final e in fields.entries)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextField(
                        key: Key('environment-${e.key}'),
                        controller: e.value,
                        enabled: enabled,
                        textDirection: TextDirection.ltr,
                        minLines: e.key == 'hfRoots' ? 2 : 1,
                        maxLines: e.key == 'hfRoots' ? 4 : 1,
                        decoration: InputDecoration(
                          labelText: labels[e.key],
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    ),
                    if (e.key != 'endpoint')
                      IconButton(
                        tooltip: 'اختيار ${labels[e.key]}',
                        icon: const Icon(Icons.folder_open),
                        onPressed: !enabled
                            ? null
                            : () async {
                                final p = e.key == 'python'
                                    ? (await openFile())?.path
                                    : await getDirectoryPath();
                                if (p == null || !mounted) return;
                                if (e.key == 'hfRoots') {
                                  e.value.text = [
                                    e.value.text.trim(),
                                    p,
                                  ].where((s) => s.isNotEmpty).join('\n');
                                } else {
                                  e.value.text = p;
                                }
                              },
                      ),
                  ],
                ),
              ),
            const Text(
              'لن يغير بصائر OLLAMA_MODELS أو manifests/blobs. لضبط خادم خارجي استخدم إعداداته الموثقة بموافقتك، ثم اطلب الاكتشاف عبر API؛ لا يفحص هذا الحقل مجلدات Ollama أو ينقلها.',
            ),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  key: const Key('environment-save'),
                  onPressed: enabled ? save : null,
                  child: const Text('حفظ إعدادات البيئة'),
                ),
                OutlinedButton(
                  key: const Key('environment-discover'),
                  onPressed: enabled ? () => probe() : null,
                  child: const Text('اكتشاف Ollama — طلب اتصال'),
                ),
                OutlinedButton(
                  key: const Key('environment-residency'),
                  onPressed: enabled
                      ? () => probe(kind: _ProbeKind.residency)
                      : null,
                  child: const Text('فحص النماذج المقيمة — دون تفريغ أو توليد'),
                ),
                if (widget.loadRecoveryGate != null)
                  OutlinedButton(
                    key: const Key('environment-recovery'),
                    onPressed: enabled ? reviewRecovery : null,
                    child: const Text(
                      'مراجعة إرسالات التعافي المعلقة — فحص أوزان محلي',
                    ),
                  ),
                if (busy)
                  TextButton(
                    key: const Key('environment-cancel'),
                    onPressed: () {
                      control?.cancel();
                      weightsControl?.cancel();
                    },
                    child: const Text('إلغاء الاتصال'),
                  ),
                if (record == null)
                  TextButton(
                    onPressed: load,
                    child: const Text('إعادة القراءة'),
                  ),
              ],
            ),
            SelectableText(status, key: const Key('environment-status')),
            if (busy) const LinearProgressIndicator(),
            if (inventory != null) ...[
              const Divider(),
              SelectableText(
                'آخر اكتشاف محفوظ (ليس توفرًا حاليًا): ${inventory!.endpoint}\nالإصدار المعلن: ${inventory!.version} — ${inventory!.checkedAt}',
                key: const Key('environment-history'),
              ),
              for (final model in inventory!.models)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SelectableText(
                          model.name,
                          textDirection: TextDirection.ltr,
                        ),
                        SelectableText(
                          '${model.bytes} بايت على القرص — ليست RAM\n${model.details}\n${model.digest}',
                          textDirection: TextDirection.ltr,
                        ),
                        if (record != null)
                          SelectableText(
                            _readinessText(model.name),
                            key: Key('environment-readiness-${model.name}'),
                          ),
                        const Text(
                          'مصدر Ollama؛ غير مختبر للتوليد/التفكير/التضمين/الترتيب/الصور/الأدوات. لا يُفعّل بالاسم.',
                        ),
                        TextButton(
                          key: Key('environment-profile-${model.name}'),
                          onPressed: enabled
                              ? () => probe(
                                  model: model,
                                  kind: _ProbeKind.profile,
                                )
                              : null,
                          child: const Text(
                            'فحص القالب وإعداد النموذج المعلنة — دون توليد',
                          ),
                        ),
                        TextButton(
                          onPressed: enabled
                              ? () =>
                                    probe(model: model, kind: _ProbeKind.model)
                              : null,
                          child: const Text(
                            'قراءة بيانات النموذج المعلنة — اتصال اختياري',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
