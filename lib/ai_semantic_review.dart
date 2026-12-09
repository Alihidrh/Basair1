import 'ai_answer_segments.dart';

/// A strict assessment contract consumed by IA-27; it does not run a second
/// verifier/model. Structural completeness is deterministic; meaning is judged
/// by the assigned review model and is never certified as semantic truth.
class SemanticAssessment {
  SemanticAssessment(this.data, this.findings);
  final Map<String, dynamic> data;
  final List<SegmentFailure> findings;
  bool get passed => findings.isEmpty;
}

const semanticReviewInstruction =
    '''أضف assessment إلى قرار المراجعة، بإصدار 1 وبنيتين supports وrelations فقط:
"assessment":{"version":1,"supports":[{"segment":0,"reference":1,"status":"supported","qualifiersPreserved":true,"attributionCorrect":true,"detail":"سبب الحكم مستند إلى متن الفقرة"}],"relations":[]}
أصدر صف supports لكل زوج (مقطع، مرجع) موجود بالمسودة دون إسقاط أي زوج. segment يبدأ من 0، reference من 1؛ المقطع الذي لا يحمل إحالة يتطلب صفًا برقم 0 لتقييم كونه ربطًا غير منسوب أو انتقالًا بلا دعوى مصدرية، لا لإعطائه مرجعًا مختلقًا. status أحد supported/partial/unsupported/uncertain. افحص كل مضمون وجزء من الجملة، لا مجرد اشتراك الألفاظ. qualifiersPreserved يشمل النفي والشروط والاستثناءات والحدود والنطاق، حتى مع الاقتباس الجزئي. attributionCorrect يفصل قول المتحدث عن استنتاج بصائر. لا تستعمل العناوين دليلاً.
في relations سجل العلاقة لكل زوج مراجع يستشهد بهما المقطع نفسه، وأي تعارض تكتشفه بين الأدلة المستخدمة: {"left":1,"right":2,"type":"complementary|conflicting|independent|uncertain","handled":true,"detail":"تفسير العلاقة وكيف عرضت دون خلط أو إسقاط"}. التعارض غير المعالج أو الدعم الجزئي أو المجهول يمنع الموافقة. لا تقدير النموذج ولا التطابق اللفظي شهادة أمانة قطعية.''';
SemanticAssessment parseSemanticAssessment(
  Object? raw,
  StructuredAnswer answer,
) {
  if (raw is! Map ||
      raw.length != 3 ||
      raw['version'] != 1 ||
      raw['supports'] is! List ||
      raw['relations'] is! List) {
    throw const FormatException('تقييم الدعم الدلالي غير مكتمل');
  }
  final expected = {
    for (final s in answer.segments)
      for (final n in s.refs.isEmpty ? <int>[0] : s.refs.map((r) => r.number))
        '${s.index}:$n': s.index,
  };
  final allRefs = {
    for (final s in answer.segments)
      for (final r in s.refs) r.number,
  };
  final findings = <SegmentFailure>[], seen = <String>{};
  for (final value in raw['supports'] as List) {
    if (value is! Map ||
        value.length != 6 ||
        value['segment'] is! int ||
        value['reference'] is! int ||
        value['qualifiersPreserved'] is! bool ||
        value['attributionCorrect'] is! bool ||
        value['detail'] is! String ||
        (value['detail'] as String).trim().isEmpty ||
        !{
          'supported',
          'partial',
          'unsupported',
          'uncertain',
        }.contains(value['status'])) {
      throw const FormatException('صف دعم دلالي غير صالح');
    }
    final key = '${value['segment']}:${value['reference']}';
    if (!expected.containsKey(key) || !seen.add(key)) {
      throw const FormatException('تقييم مرجع غير مستخدم أو مكرر');
    }
    void fail(SegmentFailureCode code, String phase) => findings.add(
      SegmentFailure(
        code,
        value['detail'] as String,
        segment: value['segment'] as int,
        reference: value['reference'] as int,
        responsibleStage: phase,
      ),
    );
    switch (value['status']) {
      case 'partial':
        fail(SegmentFailureCode.partialSupport, 'answer');
      case 'unsupported':
        fail(SegmentFailureCode.unsupportedCitation, 'answer');
      case 'uncertain':
        fail(SegmentFailureCode.semanticUncertain, 'review');
    }
    if (value['qualifiersPreserved'] == false) {
      fail(SegmentFailureCode.qualifierLost, 'answer');
    }
    if (value['attributionCorrect'] == false) {
      fail(SegmentFailureCode.attributionMismatch, 'answer');
    }
  }
  if (seen.length != expected.length) {
    throw const FormatException('أسقط المراجع مقاطع أو مراجع من فحص الدعم');
  }
  String pair(int a, int b) => a < b ? '$a:$b' : '$b:$a';
  final relations = <String>{};
  for (final value in raw['relations'] as List) {
    if (value is! Map ||
        value.length != 5 ||
        value['left'] is! int ||
        value['right'] is! int ||
        value['handled'] is! bool ||
        value['detail'] is! String ||
        (value['detail'] as String).trim().isEmpty ||
        !{
          'complementary',
          'conflicting',
          'independent',
          'uncertain',
        }.contains(value['type'])) {
      throw const FormatException('علاقة أدلة غير صالحة');
    }
    final a = value['left'] as int, b = value['right'] as int;
    if (a == b ||
        !allRefs.contains(a) ||
        !allRefs.contains(b) ||
        !relations.add(pair(a, b))) {
      throw const FormatException('علاقة أدلة مكررة أو خارج المراجع المستخدمة');
    }
    if (value['type'] == 'conflicting' && value['handled'] == false ||
        value['type'] == 'uncertain') {
      findings.add(
        SegmentFailure(
          value['type'] == 'uncertain'
              ? SegmentFailureCode.semanticUncertain
              : SegmentFailureCode.unresolvedConflict,
          value['detail'] as String,
          reference: a,
          responsibleStage: 'synthesis',
        ),
      );
    }
  }
  for (final s in answer.segments) {
    for (var i = 0; i < s.refs.length; i++) {
      for (var j = i + 1; j < s.refs.length; j++) {
        if (!relations.contains(pair(s.refs[i].number, s.refs[j].number))) {
          throw const FormatException(
            'لم يوضح المراجع علاقة أدلة المقطع متعدد المراجع',
          );
        }
      }
    }
  }
  return SemanticAssessment({
    'contract': 'basair-semantic-review/1',
    'semanticFidelityCertified': false,
    'causalOriginCertified': false,
    'decision': findings.isEmpty
        ? 'model_review_passed'
        : 'model_review_failed',
    'assessment': Map<String, dynamic>.from(raw),
  }, findings);
}
