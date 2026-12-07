/// IA-27: real stage progress of an answer run.
///
/// Every state here is written by the code that actually did (or skipped, or failed) the
/// work; nothing is derived from a timer or a guessed percentage. A stage that has not
/// started stays `pending`; a stage that did not run says why (`skipped`); a stage that
/// ran into trouble says so (`partial` / `failed` / `cancelled`). Counts in
/// [PipelineStage.detail] come from the real reading / supplementary / synthesis results.
enum StageId { understand, search, read, gaps, supplementary, synthesis, answer, verify, result }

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

  /// The run produced a reply: the «result» stage is shown (partial when the reply is flagged incomplete).
  void finishRun({required int sources, required bool incomplete}) {
    final r = stage(StageId.result);
    if (r == null) return;
    r.state = incomplete ? StageState.partial : StageState.done;
    r.detail = incomplete
        ? 'عُرض ما اكتمل ($sources مقطعًا) وهو مُعلَّم غير مكتمل'
        : '$sources مقطعًا في قائمة المراجع';
    onChange?.call();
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
