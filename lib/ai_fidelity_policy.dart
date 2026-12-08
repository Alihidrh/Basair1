import 'ai_answer_segments.dart';

/// IA-29. Independent of grounding, engine choice, and the search index.
enum FidelityPolicy {
  off('off', 'إيقاف وضع الالتزام'),
  faithful('faithful', 'نقل أمين'),
  organized('organized', 'تحليل منظم'),
  expandedQuotes('expanded_quotes', 'اقتباسات موسعة');

  const FidelityPolicy(this.wire, this.label);
  final String wire;
  final String label;

  bool get enabled => this != off;
  bool get originalFirst => this == faithful || this == expandedQuotes;
  static FidelityPolicy parse(Object? value) {
    for (final policy in values) {
      if (policy.wire == value) return policy;
    }
    return off;
  }

  FidelityPolicy forMode(String mode) =>
      mode == 'analysis' || mode == 'reasoning' ? this : off;

  /// Old checkpoint keys do not change with the feature disabled.
  String scope(String baseline) =>
      enabled ? '$baseline|fidelity=$wire' : baseline;

  String get readerRule => switch (this) {
    off => '',
    faithful =>
      'ميّز الدليل الصريح من المعنى المستنبط، ولا تسقط فقرة معارضة أو قيدًا يغيّر المعنى.',
    organized =>
      'ميّز المقدّمات والتعارض وحدود الاستدلال، وسجّل ما يحتاج سياقًا.',
    expandedQuotes =>
      'ميّز الفقرات التي تعطي اقتباسًا متصلًا صالحًا للسؤال مع سياقه، ولا تسقط نصًا معارضًا.',
  };

  String get synthesisRule => switch (this) {
    off => '',
    faithful =>
      'رتّب مضامين الفقرات ومراجعها بألفاظ المكتبة دون توليد استنتاج جديد أو محو قيد.',
    organized =>
      'رتّب الأدلة بحسب المحاور، وافصل الدليل الصريح عن الربط والاستنتاج ومقدماته.',
    expandedQuotes =>
      'اعتمد المتون الأصلية أولًا. في الاختزال أبقِ إحالات المقاطع الملائمة للاقتباس ولا تقدم ملخصك بصفته اقتباسًا.',
  };

  String get answerRule => switch (this) {
    off => '',
    faithful =>
      'استخدم اقتباسًا مطابقًا أو إعادة صياغة موثقة دون استنتاج جديد. يجوز الربط الانتقالي المحايد دون نسبته للمصدر.',
    organized =>
      'نظّم الجواب وأثبت مادته باقتباس أو إعادة صياغة موثقة. ميّز الاستنتاج واربطه بمراجعه.',
    expandedQuotes =>
      'اجعل الاقتباسات الأصلية في صلب الجواب. أدرج اقتباسًا حرفيًا واحدًا على الأقل مع مرجعه وسياقه المناسب؛ زد بحسب الحاجة لا بحشو.',
  };

  /// Smaller reading batches reserve more context for exact source passages.
  /// This changes packing, not the number of paragraphs read.
  int readerBatchItems(int configured) {
    final limit = switch (this) {
      faithful => 10,
      expandedQuotes => 8,
      _ => configured,
    };
    return configured < limit ? configured : limit;
  }

  /// Advisory priority only; the ledger never loses an entry.
  int evidencePriority(String classification, int original) => switch (this) {
    faithful => switch (classification) {
      'direct' => 0,
      'conflicting' => 1,
      'needs_context' => 2,
      'supplementary' => 3,
      'interpretive' => 4,
      _ => original,
    },
    expandedQuotes => switch (classification) {
      'direct' => 0,
      'conflicting' => 1,
      'example' => 2,
      'needs_context' => 3,
      'supplementary' => 4,
      'interpretive' => 5,
      _ => original,
    },
    _ => original,
  };

  /// Put reference-worthy original text before model summaries when requested.
  /// This only apportions the existing prompt budget, not answer length.
  int reserveForOriginal(int budget) => originalFirst ? budget ~/ 2 : 0;

  /// A deterministic acceptance gate, applied after IA-30. Numeric references
  /// alone do not certify a paraphrase or the reasoning behind an inference.
  SegmentFailure? verify(StructuredAnswer answer) {
    if (!enabled) return null;
    final evidence = answer.segments.any(
      (s) =>
          s.refs.isNotEmpty &&
          (s.kind == SegmentKind.paraphrase ||
              (s.kind == SegmentKind.quote && s.quoteMatched)),
    );
    if (!evidence) {
      return const SegmentFailure(
        SegmentFailureCode.fidelityPolicy,
        'يلزم اقتباس مطابق أو إعادة صياغة موثقة من متن المكتبة',
      );
    }
    if (this == faithful) {
      for (final s in answer.segments) {
        if (s.kind == SegmentKind.inference) {
          return SegmentFailure(
            SegmentFailureCode.fidelityPolicy,
            'أسلوب النقل الأمين لا يجيز إدخال استنتاج جديد',
            segment: s.index,
          );
        }
      }
    }
    if (this == expandedQuotes &&
        !answer.segments.any(
          (s) =>
              s.kind == SegmentKind.quote &&
              s.quoteMatched &&
              s.refs.isNotEmpty,
        )) {
      return const SegmentFailure(
        SegmentFailureCode.fidelityPolicy,
        'أسلوب الاقتباسات الموسعة يتطلب اقتباسًا مطابقًا على الأقل',
      );
    }
    return null;
  }
}
