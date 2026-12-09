import 'package:flutter/material.dart';

import 'ai_answer_segments.dart';
import 'local_ai_store.dart' show AiSource;

/// IA-28: renders a [StructuredAnswer]. Each segment is its own block with its kind's label, colour and icon, and its
/// references sit INSIDE that block, directly under the text they support, each one a button that opens the exact
/// original paragraph (document id + sequence). A quote is shown between «» with its source; a bridge and an inference
/// carry an explicit «ليس من المصدر» line and are never shown as a quotation.
///
/// A structured answer that failed (parse / structure / references) renders NO segments: only the «غير موثقة» banner
/// with the reason; the page shows the saved raw text and the evidence list around it.
class AnswerSegmentsView extends StatelessWidget {
  const AnswerSegmentsView({super.key, required this.answer, required this.sources, required this.onOpen, this.textColor = const Color(0xFF12303A)});
  final StructuredAnswer answer;

  /// The sources saved with the message (used to resolve a reference to its full paragraph).
  final List<AiSource> sources;

  /// Opens the original paragraph; null disables the buttons (e.g. while a run is busy).
  final void Function(AiSource)? onOpen;
  final Color textColor;

  static const _style = {
    SegmentKind.quote: (Color(0xFF1B7F5C), Icons.format_quote),
    SegmentKind.paraphrase: (Color(0xFF2D6CB5), Icons.swap_horiz),
    SegmentKind.bridge: (Color(0xFF7A5BB5), Icons.link),
    SegmentKind.inference: (Color(0xFFC77A12), Icons.lightbulb_outline),
  };

  @override
  Widget build(BuildContext context) {
    if (answer.failure != null || answer.segments.isEmpty) return undocumentedBanner(answer.failure);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, key: const Key('answer-segments'), children: [
      if(answer.assessment!=null)Text('تقدير نموذج المراجعة — ليس شهادة قطعية للأمانة الدلالية. سياسة اللغة: ${answer.assessment!['languagePolicyVersion']??'غير محفوظة'}',key:const Key('semantic-review-not-certification')),
      for (final s in answer.segments) segment(s),
    ]);
  }

  static Widget undocumentedBanner(SegmentFailure? failure) => Container(
        key: const Key('seg-undocumented'),
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(color: const Color(0xFFFDECEA), borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFD9534F))),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Icon(Icons.gpp_maybe_outlined, color: Color(0xFFB02A25), size: 20),
          const SizedBox(width: 8),
          Expanded(
              child: Text(
            'غير موثقة — ${failure?.message ?? 'لا مقاطع مهيكلة صالحة'}. لم تُعتمد هذه الإجابة؛ النص والأدلة محفوظان للمراجعة فقط.',
            style: const TextStyle(color: Color(0xFFB02A25), fontWeight: FontWeight.w700, fontSize: 14, height: 1.5),
          )),
        ]),
      );

  Widget segment(AnswerSegment s) {
    final (color, icon) = _style[s.kind]!;
    return Container(
      key: Key('seg-${s.index}'),
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .07),
        borderRadius: BorderRadius.circular(8),
        border: BorderDirectional(start: BorderSide(color: color, width: 4)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(icon, size: 17, color: color),
          const SizedBox(width: 6),
          Text(s.displayLabel, key: Key('seg-kind-${s.index}'), style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w800)),
          const SizedBox(width: 8),
          Expanded(child: Text(s.displayProvenance, style: const TextStyle(color: Colors.black54, fontSize: 11))),
        ]),
        const SizedBox(height: 4),
        SelectableText(
          s.kind.isQuotation ? '«${s.text}»' : s.text,
          key: Key('seg-text-${s.index}'),
          style: TextStyle(color: textColor, fontSize: 17, height: 1.55, fontStyle: s.kind.isQuotation ? FontStyle.italic : FontStyle.normal),
        ),
        if (s.refs.isNotEmpty) ...[
          const SizedBox(height: 4),
          Wrap(key: Key('seg-refs-${s.index}'), spacing: 6, runSpacing: 2, children: [
            for (final r in s.refs)
              ActionChip(
                key: Key('seg-ref-${s.index}-${r.number}'),
                visualDensity: VisualDensity.compact,
                tooltip: r.segmentId==null?'مرجع قديم؛ تفحص الهوية قبل الفتح':'فحص وفتح صف الفقرة الأصلي وبصمته',
                avatar: const Icon(Icons.menu_book_outlined, size: 15),
                label: Text('[${r.number}] ${r.title} — فقرة ${r.sequence}', style: const TextStyle(fontSize: 12)),
                onPressed: onOpen == null ? null : () {final target=r.resolve(sources);onOpen!(s.kind==SegmentKind.quote?AiSource.fromJson({...target.toJson(),'quoteText':s.text}):target);},
              ),
          ]),
        ],
      ]),
    );
  }
}
