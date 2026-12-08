/// IA-27: real stage progress of an answer run.
///
/// Every state here is written by the code that actually did (or skipped, or failed) the
/// work; nothing is derived from a timer or a guessed percentage. A stage that has not
/// started stays `pending`; a stage that did not run says why (`skipped`); a stage that
/// ran into trouble says so (`partial` / `failed` / `cancelled`). Counts in
/// [PipelineStage.detail] come from the real reading / supplementary / synthesis results.
/// IA-27 (correction): the one state of a finished answer, shared by the service, the chat record, the page and the
/// result stage. Only [complete] is an approved answer; every other state is kept with its evidence but never
/// reused as assistant history.
enum AnswerState {
  /// Passed the app's own conditions (reference numbers valid, coverage check ran and passed where required).
  complete,
  /// Missing evidence or an incomplete / disabled / skipped / failed synthesis: the coverage check did not pass.
  partial,
  /// The reference-number check failed: the text is not approved.
  unverified,
  /// The final generation did not finish; the evidence and axis summaries that did complete are kept.
  interrupted,
  /// IA-28: the structured answer could not be parsed, or its segment structure / references failed verification.
  /// «غير موثقة»: the raw model text and the evidence are kept for review, but it is never presented as documented.
  undocumented,
}

/// The ONE place where the final answer state is normalised. A «complete» answer can never sit next to a verify stage
/// that ended partial (→ [AnswerState.partial]) or failed (→ [AnswerState.unverified]); every other state, and a
/// missing / skipped / done verify stage (free chat, semantic list, no-evidence reply), is returned unchanged.
/// The service calls it before the reply is returned, so the reply, the chat record, the page message and the result
/// stage all read the same value.
AnswerState reconcileAnswerState(AnswerState state, StageState? verify) {
  if (state != AnswerState.complete) return state;
  return switch (verify) {
    StageState.failed => AnswerState.unverified,
    StageState.partial => AnswerState.partial,
    _ => state,
  };
}

extension AnswerStateText on AnswerState {
  bool get approved => this == AnswerState.complete;
  String get label => switch (this) {
        AnswerState.complete => 'مكتملة',
        AnswerState.partial => 'جزئية غير مكتملة',
        AnswerState.unverified => 'غير معتمدة (لم تجتز فحص المراجع)',
        AnswerState.interrupted => 'لم يكتمل توليدها النهائي',
        AnswerState.undocumented => 'غير موثقة (لم تجتز المقاطع فحص البنية أو المراجع أو النص)',
      };

  /// Marker stored in front of a non-approved chat turn (null for a complete answer).
  String? get chatPrefix => switch (this) {
        AnswerState.complete => null,
        AnswerState.partial => '[إجابة جزئية غير معتمدة كاملة — لم تكتمل التغطية أو التحقق؛ ما اكتمل محفوظ]',
        AnswerState.unverified => '[إجابة غير معتمدة — لم تجتز فحص أرقام المراجع؛ المقاطع محفوظة للمراجعة]',
        AnswerState.interrupted => '[إجابة غير مكتملة وغير معتمدة — لم يكتمل التوليد النهائي؛ ما اكتمل محفوظ]',
        AnswerState.undocumented => '[إجابة غير موثقة — لم تجتز المقاطع فحص البنية أو المراجع أو النص؛ النص والأدلة محفوظان للمراجعة فقط]',
      };

  /// Message the page shows after a finished run.
  String get pageStatus => switch (this) {
        AnswerState.complete => 'اكتملت الإجابة محليًا. راجع المصادر وحدود الاستنتاج.',
        AnswerState.partial => 'الإجابة جزئية وغير مكتملة (التغطية أو التحقق غير مكتمل)؛ حُفظت مُعلَّمة غير معتمدة مع ما اكتمل من الأدلة. راجع مراحل التنفيذ.',
        AnswerState.unverified => 'الإجابة غير معتمدة: لم تجتز فحص أرقام المراجع؛ حُفظت مُعلَّمة مع المقاطع للمراجعة. راجع مراحل التنفيذ.',
        AnswerState.interrupted => 'لم تكتمل الإجابة النهائية؛ حُفظ ما اكتمل من الأدلة والملخصات مُعلَّمًا غير مكتمل. راجع مراحل التنفيذ.',
        AnswerState.undocumented => 'الإجابة غير موثقة: لم تجتز المقاطع فحص البنية أو المراجع أو النص؛ حُفظ نص النموذج والأدلة مُعلَّمين غير موثقين. راجع مراحل التنفيذ.',
      };
}

enum StageId { understand, search, read, gaps, supplementary, synthesis, answer, review, correct, verify, result }

enum StageState {
  pending('لم تبدأ'),
  running('جارية'),
  done('اكتملت'),
  partial('اكتملت جزئيًا'),
  skipped('تُخطيت'),
  failed('أخفقت'),
  cancelled('أُوقفت');

  const StageState(this.label);
  final String label;
}

const _labels = {
  StageId.understand: 'فهم السؤال وتحديد المحاور',
  StageId.search: 'البحث الأولي وجمع المرشحين',
  StageId.read: 'قراءة الأدلة',
  StageId.gaps: 'تحديد المحاور والفجوات',
  StageId.supplementary: 'البحث التكميلي',
  StageId.synthesis: 'التركيب التحليلي',
  StageId.answer: 'توليد الإجابة',
  StageId.review: 'مراجعة الإجابة قبل التسليم',
  StageId.correct: 'تصحيح الإجابة وإعادة صياغتها',
  StageId.verify: 'فحص المراجع والاكتمال',
  StageId.result: 'عرض النتيجة',
};

class PipelineStage {
  PipelineStage(this.id) : label = _labels[id]!;
  final StageId id;
  final String label;
  StageState state = StageState.pending;
  String detail = '';
  bool get finished => state != StageState.pending && state != StageState.running;
}

class PipelineProgress {
  PipelineProgress({this.onChange});

  /// Called after every change (the page repaints from it).
  void Function()? onChange;
  final stages = <PipelineStage>[];

  /// Run-wide remarks (e.g. the model assignment could not be read).
  final notices = <String>[];
  String mode = '';
  bool get active => stages.isNotEmpty;

  /// Which stages a mode has. Quick chat has no gap / supplementary / synthesis stage at all
  /// (they never apply to it); analysis and reasoning list them, as skipped when switched off.
  static List<StageId> stagesFor(String mode) => switch (mode) {
        'analysis' || 'reasoning' => StageId.values,
        'semantic' => const [StageId.search, StageId.result],
        'free' => const [],
        _ => const [StageId.understand, StageId.search, StageId.read, StageId.answer, StageId.verify, StageId.result],
      };

  void start(String mode) {
    this.mode = mode;
    stages
      ..clear()
      ..addAll([for (final id in stagesFor(mode)) PipelineStage(id)]);
    notices.clear();
    onChange?.call();
  }

  void clear() {
    stages.clear();
    notices.clear();
    mode = '';
    onChange?.call();
  }

  PipelineStage? stage(StageId id) {
    for (final s in stages) {
      if (s.id == id) return s;
    }
    return null;
  }

  StageState? stateOf(StageId id) => stage(id)?.state;

  void begin(StageId id, [String detail = '']) {
    final s = stage(id);
    if (s == null) return;
    s.state = StageState.running;
    s.detail = detail;
    onChange?.call();
  }

  /// Live remark of the stage that is running now (the engine's own status line).
  void note(String text) {
    for (final s in stages) {
      if (s.state == StageState.running) {
        s.detail = text;
        onChange?.call();
        return;
      }
    }
  }

  void end(StageId id, StageState state, [String detail = '']) {
    final s = stage(id);
    if (s == null) return;
    s.state = state;
    s.detail = detail;
    onChange?.call();
  }

  void notice(String text) {
    if (text.isEmpty || notices.contains(text)) return;
    notices.add(text);
    onChange?.call();
  }

  /// A cancel reached the running stage: it is marked cancelled, finished stages stay as they were.
  void cancelRunning() {
    for (final s in stages) {
      if (s.state == StageState.running) {
        s.state = StageState.cancelled;
        s.detail = s.detail.isEmpty ? 'أُوقفت قبل الاكتمال؛ ما حُفظ من نقاط القراءة باقٍ' : '${s.detail} — أُوقفت قبل الاكتمال';
      }
    }
    onChange?.call();
  }

  void failRunning(String error) {
    for (final s in stages) {
      if (s.state == StageState.running) {
        s.state = StageState.failed;
        s.detail = error.length > 220 ? '${error.substring(0, 220)}…' : error;
      }
    }
    onChange?.call();
  }

  /// The run produced a reply: the «result» stage RENDERS exactly the final [AnswerState] it is given (the one the
  /// service already reconciled with [reconcileAnswerState] and put in the reply); it never decides a state of its own.
  /// It returns the state it rendered. If the given state is not consistent with the verify stage it renders and
  /// returns the reconciled one, so the caller can re-adopt it: no component can end up with a different state.
  AnswerState finishRun({required int sources, required AnswerState state}) {
    final effective = reconcileAnswerState(state, stateOf(StageId.verify));
    final r = stage(StageId.result);
    if (r == null) return effective;
    r.state = effective == AnswerState.complete ? StageState.done : StageState.partial;
    r.detail = switch (effective) {
      AnswerState.complete => '$sources مقطعًا في قائمة المراجع',
      AnswerState.partial => 'إجابة جزئية غير مكتملة؛ عُرض ما اكتمل ($sources مقطعًا) وهو مُعلَّم غير مكتمل',
      AnswerState.unverified => 'إجابة غير معتمدة: لم تجتز فحص أرقام المراجع؛ عُرضت المقاطع ($sources) للمراجعة',
      AnswerState.interrupted => 'لم يكتمل التوليد النهائي؛ عُرض ما اكتمل ($sources مقطعًا) وهو مُعلَّم غير مكتمل',
      AnswerState.undocumented => 'إجابة غير موثقة: فشل تحليل المقاطع المهيكلة أو التحقق من مراجعها؛ عُرضت الأدلة ($sources) للمراجعة',
    };
    onChange?.call();
    return effective;
  }

  /// One line for the panel header: only real counts of what each stage did.
  String summary() {
    int n(StageState s) => stages.where((e) => e.state == s).length;
    final parts = <String>[
      if (n(StageState.done) > 0) '${n(StageState.done)} اكتملت',
      if (n(StageState.partial) > 0) '${n(StageState.partial)} جزئية',
      if (n(StageState.skipped) > 0) '${n(StageState.skipped)} تُخطيت',
      if (n(StageState.failed) > 0) '${n(StageState.failed)} أخفقت',
      if (n(StageState.cancelled) > 0) '${n(StageState.cancelled)} أُوقفت',
      if (n(StageState.running) > 0) '${n(StageState.running)} جارية',
      if (n(StageState.pending) > 0) '${n(StageState.pending)} لم تبدأ',
    ];
    return parts.join(' • ');
  }
}
