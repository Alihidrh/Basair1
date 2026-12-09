import 'ai_answer_segments.dart';
import 'ai_source.dart';

/// IA-30: deterministic checks after the IA-28 parser. Neither citation
/// identity nor lexical overlap proves that a paraphrase or inference is true.
class AnswerTextCheck {
  const AnswerTextCheck({
    required this.answer,
    required this.failures,
    required this.lowCoverage,
  });
  final StructuredAnswer answer;
  final List<SegmentFailure> failures;

  /// Segment positions with little shared vocabulary. Synonyms and changes
  /// in wording can legitimately cause this warning; it is not a rejection.
  final List<int> lowCoverage;
}

const _wordChar = r'[\p{L}\p{M}\p{N}]';
final _hasWord = RegExp(_wordChar, unicode: true);
final _headingLine = RegExp(r'(?:^|\n)[\s\u200b-\u200f\ufeff]*#');
final _wordStart = RegExp('^$_wordChar', unicode: true);
final _wordEnd = RegExp('$_wordChar\$', unicode: true);

List<({int start,int end})> literalQuoteRanges(String quote,String body) {
  if(!_hasWord.hasMatch(quote))return const [];
  final start=_wordStart.hasMatch(quote)?r'(?:^|[^\p{L}\p{M}\p{N}])':'';
  final end=_wordEnd.hasMatch(quote)?r'(?=$|[^\p{L}\p{M}\p{N}])':'';
  return [for(final match in RegExp('$start${RegExp.escape(quote)}$end',unicode:true).allMatches(body))
    (start:match.end-quote.length,end:match.end)];
}
({int start,int end})? literalQuoteRange(String quote,String body)=>literalQuoteRanges(quote,body).firstOrNull;

String _searchForm(String text) => text
    .toLowerCase()
    .replaceAll(RegExp(r'[\u064b-\u065f\u0670\u0640]'), '')
    .replaceAll(RegExp('[أإآٱ]'), 'ا')
    .replaceAll('ى', 'ي');

final _words = RegExp(r'[\p{L}\p{N}]+', unicode: true);
const _stop = {
  'الى',
  'التي',
  'الذي',
  'هذا',
  'هذه',
  'ذلك',
  'تلك',
  'علي',
  'بين',
  'حيث',
  'بعد',
  'قبل',
  'وقد',
  'كان',
  'كما',
  'ولا',
  'انه',
  'انها',
  'ومن',
};
Set<String> _terms(String text) => {
  for (final m in _words.allMatches(_searchForm(text)))
    if (m[0]!.runes.length >= 3 && !_stop.contains(m[0]!)) m[0]!,
};

final _attribution = RegExp(
  r'(?:^|[^\p{L}\p{M}\p{N}])[وف]?(?:(?:قال|يقول|اكد|يؤكد|بين|يبين|صرح|يصرح|ذكر|يذكر|اوضح|يوضح|اشار)\s+(?:السيد(?:\s+القائد)?|القائد|المحاضر|المؤلف|المصدر|النص|المتحدث)|(?:بحسب|حسب|وفقا\s+ل)\s*(?:(?:قول|كلام|شرح)\s+)?(?:السيد|القائد|المحاضر|المصدر|النص|المحاضرة)|(?:ورد|جاء)\s+في\s+(?:المصدر|النص|المحاضرة))(?=$|[^\p{L}\p{M}\p{N}])',
  unicode: true,
);
final _inlineNumber = RegExp(
  r'\[\s*[0-9٠-٩۰-۹]+(?:\s*[,،;؛–—-]\s*[0-9٠-٩۰-۹]+)*\s*\]',
);

AnswerTextCheck verifyAnswerText(
  StructuredAnswer answer,
  List<AiSource> sources,
) {
  final issues = <SegmentFailure>[];
  final low = <int>[];
  final verified = <AnswerSegment>[];
  for (final segment in answer.segments) {
    void issue(SegmentFailureCode code, String detail, {int? reference}) =>
        issues.add(
          SegmentFailure(
            code,
            detail,
            segment: segment.index,
            reference: reference,
          ),
        );
    final bodies = <String>[];
    var unresolved = false;
    for (final ref in segment.refs) {
      final n = ref.number;
      final source = n >= 1 && n <= sources.length ? sources[n - 1] : null;
      if (source == null ||
          !ref.matches(source) ||
          source.body.trim().isEmpty ||
          _headingLine.hasMatch(source.body)) {
        unresolved = true;
        issue(
          SegmentFailureCode.unknownRef,
          'لم يتاح متن الفقرة الأصلية للمرجع [$n] أو لم تتطابق هويته',
          reference: n,
        );
        continue;
      }
      bodies.add(source.body);
    }

    var quoteMatched = false;
    var verifiedRefs = segment.refs;
    switch (segment.kind) {
      case SegmentKind.quote:
        if (!unresolved &&
            bodies.length == 1 &&
            literalQuoteRange(segment.text, bodies.single) != null) {
          quoteMatched = true;
          final ranges=literalQuoteRanges(segment.text,bodies.single);
          final ref=segment.refs.single;
          if(ranges.length==1){final range=ranges.single;verifiedRefs=[ref.withRange(range.start,range.end)];}
          else {final stored=ref.toJson()..remove('quoteStart')..remove('quoteEnd');verifiedRefs=[SegmentRef.fromJson(stored)];}
        } else if (!unresolved) {
          issue(
            SegmentFailureCode.quoteMismatch,
            'لم يطابق الاقتباس متن الفقرة المحددة حرفيًا',
            reference: segment.refs.length == 1
                ? segment.refs.single.number
                : null,
          );
        }
      case SegmentKind.paraphrase:
        if (bodies.isEmpty && !unresolved) {
          issue(
            SegmentFailureCode.missingRefs,
            'إعادة الصياغة بلا متن مستند إليه',
          );
        }
        if (!unresolved && bodies.isNotEmpty) {
          final terms = _terms(segment.text);
          final support = {for (final body in bodies) ..._terms(body)};
          final shared = terms.intersection(support).length;
          if (terms.length >= 3 && shared * 5 < terms.length) {
            low.add(segment.index);
          }
        }
      case SegmentKind.bridge:
      case SegmentKind.inference:
        if (_attribution.hasMatch(_searchForm(segment.text))) {
          issue(
            SegmentFailureCode.attributedAnalysis,
            'هذا ربط أو استنتاج؛ لا يجوز تقديمه على أنه قول المصدر',
          );
        }
        if (segment.kind == SegmentKind.inference && segment.refs.isEmpty) {
          issue(
            SegmentFailureCode.missingInferenceRefs,
            'الاستنتاج بلا مراجع صريحة',
          );
        }
    }
    // A bracketed number originating in a matched quotation is source text,
    // not a citation. All authored citations must use the validated refs list.
    if (segment.kind != SegmentKind.quote &&
        _inlineNumber.hasMatch(segment.text)) {
      issue(
        SegmentFailureCode.inlineCitation,
        'أرقام الاستشهاد توضع في قائمة المراجع فقط، لا داخل نص المقطع',
      );
    }
    verified.add(
      AnswerSegment(
        index: segment.index,
        kind: segment.kind,
        text: segment.text,
        refs: verifiedRefs,
        quoteMatched: quoteMatched,
      ),
    );
  }
  return AnswerTextCheck(
    answer: StructuredAnswer(
      lead: answer.lead,
      segments: List.unmodifiable(verified),
      failure: answer.failure,
      assessment: answer.assessment,
    ),
    failures: List.unmodifiable(issues),
    lowCoverage: List.unmodifiable(low),
  );
}
