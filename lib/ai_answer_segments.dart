/// IA-28: the structured answer — a sequence of typed [AnswerSegment]s instead of one text blob — and the strict
/// parser that turns the model's output into it.
///
/// Four kinds (see [SegmentKind]): a verbatim quote, a paraphrase, an analytical bridge, an inference. Every segment
/// keeps its order, its text and the identity of the library paragraphs it rests on ([SegmentRef]: evidence number,
/// document id, paragraph sequence, title), so the page can put the reference right after the segment and open the exact
/// original paragraph.
///
/// The parser never repairs: unknown kinds, missing fields, unknown / duplicate references and corrupt or truncated JSON
/// are REJECTED with a [SegmentFailure] that says why. A rejected output is never turned into an approved answer; the
/// caller marks it «غير موثقة» and keeps the evidence.
///
/// NOT in this file (later tasks): checking that a «quote» really is verbatim and measuring coverage (IA-30), the
/// fidelity policy (IA-29), the full reference format (IA-31). A segment's kind is what the MODEL claimed.
library;

import 'dart:convert';

import 'ai_source.dart';

enum SegmentKind { quote, paraphrase, bridge, inference }

extension SegmentKindText on SegmentKind {
  /// The value the model writes in `kind`.
  String get wire => name;

  /// Short Arabic label shown on the segment.
  String get label => switch (this) {
    SegmentKind.quote => 'اقتباس لم تُفحص حرفيته',
    SegmentKind.paraphrase => 'إعادة صياغة لمضمون المكتبة',
    SegmentKind.bridge => 'ربط تحليلي',
    SegmentKind.inference => 'استنتاج',
  };

  /// What the reader should understand about the origin of the text.
  String get provenance => switch (this) {
    SegmentKind.quote =>
      'صنّفه النموذج اقتباسًا؛ لم يُطابق بعد بنص الفقرة الأصلية',
    SegmentKind.paraphrase => 'صياغة النموذج لمضمون الفقرة، وليست نصها',
    SegmentKind.bridge => 'ربط من النموذج بين الأدلة، وليس من المصدر',
    SegmentKind.inference => 'استنتاج من النموذج، وليس من المصدر',
  };

  /// quote / paraphrase restate the library, so they MUST name their source; bridge / inference may stand without one.
  bool get requiresRefs =>
      this == SegmentKind.quote || this == SegmentKind.paraphrase;

  /// Only a quote is presented between quotation marks; a bridge or an inference never is.
  bool get isQuotation => this == SegmentKind.quote;

  static SegmentKind? fromWire(Object? value) {
    if (value is! String) return null;
    for (final k in SegmentKind.values) {
      if (k.name == value) return k;
    }
    return null;
  }
}

/// One reference of a segment: which evidence number the model cited AND the identity of that paragraph, copied from the
/// provided source (never from the model).
class SegmentRef {
  const SegmentRef({
    required this.number,
    required this.documentId,
    required this.sequence,
    required this.title,
    this.segmentId,
    this.bodySha256,
    this.libraryId,
    this.libraryRevision,
    this.evidenceVersion,
    this.date = '',
    this.quoteStart,
    this.quoteEnd,
  });
  factory SegmentRef.fromSource(int number, AiSource s) => SegmentRef(
    number: number,
    documentId: s.documentId,
    sequence: s.sequence,
    title: s.title,
    date: s.date,
    segmentId: s.segmentId,
    bodySha256: s.bodySha256,
    libraryId: s.libraryId,
    libraryRevision: s.libraryRevision,
    evidenceVersion: s.evidenceVersion,
    quoteStart: s.quoteStart,
    quoteEnd: s.quoteEnd,
  );
  final int number;
  final String documentId, sequence, title, date;
  final int? segmentId, libraryRevision, evidenceVersion, quoteStart, quoteEnd;
  final String? bodySha256, libraryId;
  Map<String, dynamic> toJson() => {
    'n': number,
    'documentId': documentId,
    'sequence': sequence,
    'title': title,
    if (date.isNotEmpty) 'date': date,
    if (segmentId != null) 'segmentId': segmentId,
    if (bodySha256 != null) 'bodySha256': bodySha256,
    if (libraryId != null) 'libraryId': libraryId,
    if (libraryRevision != null) 'libraryRevision': libraryRevision,
    if (evidenceVersion != null) 'evidenceVersion': evidenceVersion,
    if (quoteStart != null) 'quoteStart': quoteStart,
    if (quoteEnd != null) 'quoteEnd': quoteEnd,
  };
  factory SegmentRef.fromJson(Map<String, dynamic> j) => SegmentRef(
    number: j['n'] as int,
    documentId: j['documentId'] as String,
    sequence: j['sequence'] as String,
    title: j['title'] as String,
    date: j['date'] as String? ?? '',
    segmentId: j['segmentId'] as int?,
    bodySha256: j['bodySha256'] as String?,
    libraryId: j['libraryId'] as String?,
    libraryRevision: j['libraryRevision'] as int?,
    evidenceVersion: j['evidenceVersion'] as int?,
    quoteStart: j['quoteStart'] as int?,
    quoteEnd: j['quoteEnd'] as int?,
  );
  bool matches(AiSource s) => !s.bodyIsExcerpt&&
      s.documentId == documentId &&
      s.sequence == sequence &&
      (segmentId == null || s.segmentId == segmentId) &&
      (bodySha256 == null ||
          s.bodySha256 == bodySha256 &&
              paragraphDigest(s.body) == bodySha256) &&
      (libraryId == null || s.libraryId == libraryId) &&
      (libraryRevision == null || s.libraryRevision == libraryRevision) &&
      (evidenceVersion == null || s.evidenceVersion == evidenceVersion);
  AiSource resolve(List<AiSource> sources) {
    final matchesList = sources.where(matches).toList();
    if (matchesList.length == 1) {
      return matchesList.single.copyBody(
        matchesList.single.body,
        start: quoteStart,
        end: quoteEnd,
      );
    }
    // Never choose the first of ambiguous twins, and never manufacture a row id.
    return AiSource(
      documentId: documentId,
      sequence: sequence,
      title: title,
      date: date,
      body: '',
      score: 0,
      segmentId: segmentId,
      bodySha256: bodySha256,
      libraryId: libraryId,
      libraryRevision: libraryRevision,
      evidenceVersion: evidenceVersion,
      quoteStart: quoteStart,
      quoteEnd: quoteEnd,
    );
  }

  SegmentRef withRange(int start, int end) => SegmentRef(
    number: number,
    documentId: documentId,
    sequence: sequence,
    title: title,
    date: date,
    segmentId: segmentId,
    bodySha256: bodySha256,
    libraryId: libraryId,
    libraryRevision: libraryRevision,
    evidenceVersion: evidenceVersion,
    quoteStart: start,
    quoteEnd: end,
  );
}

class AnswerSegment {
  const AnswerSegment({
    required this.index,
    required this.kind,
    required this.text,
    this.refs = const [],
    this.quoteMatched = false,
  });

  /// Position inside the answer (0-based), as the model ordered them.
  final int index;
  final SegmentKind kind;
  final String text;
  final List<SegmentRef> refs;

  /// Written by IA-30, never read from the model's output. Old records omit it.
  final bool quoteMatched;

  String get displayLabel =>
      kind.isQuotation && quoteMatched ? 'اقتباس مطابق حرفيًا' : kind.label;
  String get displayProvenance => kind.isQuotation && quoteMatched
      ? 'طابق نص الاقتباس متن الفقرة الأصلية حرفيًا'
      : kind.provenance;

  Map<String, dynamic> toJson() => {
    'i': index,
    'kind': kind.wire,
    'text': text,
    if (kind.isQuotation && quoteMatched) 'quoteMatched': true,
    'refs': [for (final r in refs) r.toJson()],
  };
  factory AnswerSegment.fromJson(Map<String, dynamic> j) {
    final kind = SegmentKindText.fromWire(j['kind']);
    if (kind == null) throw FormatException('نوع مقطع غير معروف: ${j['kind']}');
    return AnswerSegment(
      index: j['i'] as int,
      kind: kind,
      text: j['text'] as String,
      quoteMatched: kind.isQuotation && j['quoteMatched'] == true,
      refs: [
        for (final r in (j['refs'] as List))
          SegmentRef.fromJson(r as Map<String, dynamic>),
      ],
    );
  }

  /// Plain-text form (history, copy): the kind label first, the reference numbers right after the text.
  String get plain =>
      '$displayLabel: ${kind.isQuotation ? '«$text»' : text}${[for (final r in refs) ' [${r.number}]'].join()}';
}

enum SegmentFailureCode {
  empty,
  notJson,
  incomplete,
  wrongShape,
  tooMany, // Kept to decode failure records written by earlier IA-28 builds.
  unknownKind,
  missingField,
  badField,
  unknownField,
  unknownRef,
  duplicateRef,
  missingRefs,
  noCitation,
  quoteMismatch,
  attributedAnalysis,
  missingInferenceRefs,
  inlineCitation,
  corpusChanged,
  fidelityPolicy,
  evidenceIdentity,
  missingEvidence,
  ambiguousEvidence,
  evidenceChanged,
  libraryMismatch,
  unsupportedCitation,
  partialSupport,
  semanticUncertain,
  qualifierLost,
  attributionMismatch,
  unresolvedConflict,
  languagePolicy,
}

class SegmentFailure {
  const SegmentFailure(
    this.code,
    this.detail, {
    this.segment,
    this.reference,
    this.responsibleStage,
  });
  final SegmentFailureCode code;
  final String detail;

  /// 0-based index of the offending segment, when the failure belongs to one.
  final int? segment;
  final int? reference;
  final String? responsibleStage;

  String get message {
    final head = switch (code) {
      SegmentFailureCode.empty => 'مخرجات فارغة',
      SegmentFailureCode.notJson => 'مخرجات غير منظمة (ليست JSON صالحًا)',
      SegmentFailureCode.incomplete => 'مخرجات ناقصة (انقطع JSON قبل اكتماله)',
      SegmentFailureCode.wrongShape => 'بنية غير صحيحة',
      SegmentFailureCode.tooMany => 'عدد مقاطع يتجاوز الحد',
      SegmentFailureCode.unknownKind => 'نوع مقطع غير معروف',
      SegmentFailureCode.missingField => 'حقل مطلوب مفقود',
      SegmentFailureCode.badField => 'قيمة حقل غير صالحة',
      SegmentFailureCode.unknownField => 'حقل غير معروف',
      SegmentFailureCode.unknownRef => 'مرجع ليس ضمن المصادر المقدمة',
      SegmentFailureCode.duplicateRef => 'مرجع مكرر في مقطع واحد',
      SegmentFailureCode.missingRefs => 'مقطع اقتباس/إعادة صياغة بلا مرجع',
      SegmentFailureCode.noCitation => 'لا مرجع في أي مقطع',
      SegmentFailureCode.quoteMismatch => 'اقتباس غير مطابق لمتن الفقرة',
      SegmentFailureCode.attributedAnalysis =>
        'ربط أو استنتاج منسوب إلى المصدر',
      SegmentFailureCode.missingInferenceRefs => 'استنتاج بلا مراجع',
      SegmentFailureCode.inlineCitation => 'استشهاد رقمي داخل نص المقطع',
      SegmentFailureCode.corpusChanged => 'تغيرت المكتبة بعد جمع الأدلة',
      SegmentFailureCode.fidelityPolicy =>
        'لم يتحقق أسلوب الالتزام بنصوص المكتبة',
      SegmentFailureCode.evidenceIdentity => 'لم تثبت هوية الدليل',
      SegmentFailureCode.missingEvidence => 'الفقرة الأصلية غير موجودة',
      SegmentFailureCode.ambiguousEvidence => 'هوية فقرة ملتبسة',
      SegmentFailureCode.evidenceChanged => 'تغير متن الفقرة',
      SegmentFailureCode.libraryMismatch => 'مكتبة المرجع مختلفة',
      SegmentFailureCode.unsupportedCitation =>
        'المتن لا يدعم المضمون وفق المراجعة',
      SegmentFailureCode.partialSupport => 'المتن يدعم جزءًا من المضمون فقط',
      SegmentFailureCode.semanticUncertain => 'لم تحسم المراجعة الدعم الدلالي',
      SegmentFailureCode.qualifierLost =>
        'فقد شرط أو استثناء أو نفي أو قيد مؤثر',
      SegmentFailureCode.attributionMismatch =>
        'نسبة المضمون إلى صاحبه غير صحيحة',
      SegmentFailureCode.unresolvedConflict => 'تعارض أدلة لم يعالج',
      SegmentFailureCode.languagePolicy => 'مخالفة سياسة لغة المكتبة',
    };
    return '$head${segment == null ? '' : ' (المقطع ${segment! + 1})'}: $detail';
  }

  Map<String, dynamic> toJson() => {
    'code': code.name,
    'detail': detail,
    'segment': segment,
    if (reference != null) 'reference': reference,
    if (responsibleStage != null) 'responsibleStage': responsibleStage,
  };
  factory SegmentFailure.fromJson(Map<String, dynamic> j) => SegmentFailure(
    SegmentFailureCode.values.byName(j['code'] as String),
    j['detail'] as String,
    segment: j['segment'] as int?,
    reference: j['reference'] as int?,
    responsibleStage: j['responsibleStage'] as String?,
  );
}

/// The structured answer as it is stored with a chat message: the lead text (coverage / reading notes the app wrote),
/// the ordered segments, and — when parsing or verification failed — the failure. [documented] is true only when there
/// is no failure and at least one segment.
class StructuredAnswer {
  const StructuredAnswer({
    this.lead = '',
    this.segments = const [],
    this.failure,
    this.assessment,
  });
  final String lead;
  final List<AnswerSegment> segments;
  final SegmentFailure? failure;
  final Map<String, dynamic>? assessment;

  bool get documented => failure == null && segments.isNotEmpty;
  String get plainText => segments.map((s) => s.plain).join('\n\n');

  Map<String, dynamic> toJson() => {
    'version': 1,
    'lead': lead,
    'status': documented ? 'documented' : 'undocumented',
    'failure': failure?.toJson(),
    if (assessment != null) 'assessment': assessment,
    'segments': [for (final s in segments) s.toJson()],
  };

  /// Reads what [toJson] wrote. Returns null for an empty / corrupt / unknown value (the caller then shows the plain
  /// message text, which always exists) — it never invents segments.
  static StructuredAnswer? decode(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    try {
      final j = jsonDecode(raw);
      if (j is! Map<String, dynamic> || j['version'] != 1) return null;
      final failure = j['failure'];
      final out = StructuredAnswer(
        lead: j['lead'] as String? ?? '',
        assessment: j['assessment'] == null
            ? null
            : Map<String, dynamic>.from(j['assessment'] as Map),
        segments: [
          for (final s in (j['segments'] as List))
            AnswerSegment.fromJson(s as Map<String, dynamic>),
        ],
        failure: failure == null
            ? null
            : SegmentFailure.fromJson(failure as Map<String, dynamic>),
      );
      // A stored «documented» marker must agree with what was actually stored.
      if ((j['status'] == 'documented') != out.documented) return null;
      return out;
    } catch (_) {
      return null;
    }
  }
}

class SegmentParseResult {
  const SegmentParseResult.ok(StructuredAnswer this.answer) : failure = null;
  const SegmentParseResult.failed(SegmentFailure this.failure) : answer = null;
  final StructuredAnswer? answer;
  final SegmentFailure? failure;
  bool get ok => answer != null;
}

/// Strict parser of the model's structured output.
///
/// Expected format (nothing else is accepted, except that the WHOLE output may sit inside one ```json fence):
/// ```
/// {"segments":[
///   {"kind":"quote","text":"…","refs":[1]},
///   {"kind":"paraphrase","text":"…","refs":[1,2]},
///   {"kind":"bridge","text":"…"},
///   {"kind":"inference","text":"…","refs":[2]}
/// ]}
/// ```
/// `refs` are 1-based evidence numbers into [sources] (the numbers the prompt gave). A quote cites exactly one paragraph;
/// a paraphrase at least one; bridge / inference may have none. When [requireCitation] is true at least one segment must
/// cite a source. Anything else → a [SegmentFailure]; there is no repair and no partial acceptance.
SegmentParseResult parseAnswerSegments(
  String raw,
  List<AiSource> sources, {
  bool requireCitation = false,
  String lead = '',
}) {
  SegmentParseResult fail(
    SegmentFailureCode c,
    String d, {
    int? segment,
    int? reference,
  }) => SegmentParseResult.failed(
    SegmentFailure(c, d, segment: segment, reference: reference),
  );
  var text = raw.trim();
  if (text.isEmpty) return fail(SegmentFailureCode.empty, 'لم يُولَّد أي نص');
  final fence = RegExp(
    r'^```(?:json)?[ \t]*\r?\n([\s\S]*?)\r?\n?```$',
  ).firstMatch(text);
  if (fence != null) text = fence.group(1)!.trim();
  Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException catch (e) {
    final atEnd = e.offset != null && e.offset! >= text.length;
    return fail(
      atEnd ? SegmentFailureCode.incomplete : SegmentFailureCode.notJson,
      e.message,
    );
  }
  if (decoded is! Map) {
    return fail(
      SegmentFailureCode.wrongShape,
      'الجذر يجب أن يكون كائنًا فيه المفتاح segments',
    );
  }
  final extraRoot = decoded.keys.where((k) => k != 'segments').toList();
  if (extraRoot.isNotEmpty) {
    return fail(
      SegmentFailureCode.unknownField,
      'مفتاح جذر غير معروف: ${extraRoot.first}',
    );
  }
  final list = decoded['segments'];
  if (list is! List) {
    return fail(SegmentFailureCode.wrongShape, 'segments يجب أن تكون قائمة');
  }
  if (list.isEmpty) {
    return fail(SegmentFailureCode.empty, 'قائمة segments فارغة');
  }
  final segments = <AnswerSegment>[];
  var anyRef = false;
  for (var i = 0; i < list.length; i++) {
    final item = list[i];
    if (item is! Map) {
      return fail(SegmentFailureCode.wrongShape, 'عنصر ليس كائنًا', segment: i);
    }
    for (final k in item.keys) {
      if (k != 'kind' && k != 'text' && k != 'refs') {
        return fail(SegmentFailureCode.unknownField, 'الحقل «$k»', segment: i);
      }
    }
    if (!item.containsKey('kind')) {
      return fail(SegmentFailureCode.missingField, 'kind', segment: i);
    }
    if (!item.containsKey('text')) {
      return fail(SegmentFailureCode.missingField, 'text', segment: i);
    }
    final kindValue = item['kind'];
    if (kindValue is! String) {
      return fail(
        SegmentFailureCode.badField,
        'kind يجب أن يكون نصًا',
        segment: i,
      );
    }
    final kind = SegmentKindText.fromWire(kindValue);
    if (kind == null) {
      return fail(
        SegmentFailureCode.unknownKind,
        '«$kindValue» (المعروف: ${SegmentKind.values.map((k) => k.wire).join('، ')})',
        segment: i,
      );
    }
    final body = item['text'];
    if (body is! String || body.trim().isEmpty) {
      return fail(
        SegmentFailureCode.badField,
        'text يجب أن يكون نصًا غير فارغ',
        segment: i,
      );
    }
    final rawRefs = item['refs'];
    if (rawRefs == null && item.containsKey('refs')) {
      return fail(
        SegmentFailureCode.badField,
        'refs لا يجوز أن تكون null',
        segment: i,
      );
    }
    if (rawRefs != null && rawRefs is! List) {
      return fail(
        SegmentFailureCode.badField,
        'refs يجب أن تكون قائمة أرقام',
        segment: i,
      );
    }
    final numbers = <int>[];
    for (final r in (rawRefs as List? ?? const [])) {
      if (r is! int) {
        return fail(
          SegmentFailureCode.badField,
          'رقم مرجع غير صحيح: $r',
          segment: i,
        );
      }
      if (r < 1 || r > sources.length) {
        return fail(
          SegmentFailureCode.unknownRef,
          'المرجع [$r] خارج المقاطع المقدمة (1–${sources.length})',
          segment: i,
          reference: r,
        );
      }
      if (numbers.contains(r)) {
        return fail(SegmentFailureCode.duplicateRef, 'المرجع [$r]', segment: i);
      }
      numbers.add(r);
    }
    if (kind.requiresRefs && numbers.isEmpty) {
      return fail(
        SegmentFailureCode.missingRefs,
        'نوع «${kind.wire}» يتطلب مرجعًا',
        segment: i,
      );
    }
    if (kind == SegmentKind.quote && numbers.length != 1) {
      return fail(
        SegmentFailureCode.badField,
        'الاقتباس الحرفي يستند إلى فقرة واحدة (وردت ${numbers.length})',
        segment: i,
      );
    }
    if (numbers.isNotEmpty) anyRef = true;
    segments.add(
      AnswerSegment(
        index: i,
        kind: kind,
        text: body.trim(),
        refs: [
          for (final n in numbers) SegmentRef.fromSource(n, sources[n - 1]),
        ],
      ),
    );
  }
  if (requireCitation && !anyRef) {
    return fail(
      SegmentFailureCode.noCitation,
      'لا يستند أي مقطع إلى مرجع من المصادر المقدمة',
    );
  }
  return SegmentParseResult.ok(
    StructuredAnswer(lead: lead, segments: segments),
  );
}

/// The part of the system prompt that asks for the structured format (the parser above is what enforces it).
String structuredAnswerInstruction(int sourceCount) =>
    '''أخرج الإجابة بصيغة JSON فقط، دون أي نص قبلها أو بعدها، بهذه البنية:
{"segments":[{"kind":"quote","text":"…","refs":[1]},{"kind":"paraphrase","text":"…","refs":[1]},{"kind":"bridge","text":"…"},{"kind":"inference","text":"…","refs":[1]}]}
- kind أحد: quote (نص حرفي منقول من فقرة واحدة، وref واحد بالضبط) | paraphrase (إعادة صياغة لمضمون فقرة أو أكثر، مع refs) | bridge (ربط تحليلي بين الأدلة) | inference (استنتاج مبني على الأدلة وليس اقتباسًا).
- refs أرقام صحيحة من 1 إلى $sourceCount تطابق ترقيم المقاطع المرفقة؛ لا تكتب أرقام المراجع داخل text، ولا تخترع رقمًا غير مرفق.
- لا تضع في quote إلا نصًا موجودًا حرفيًا في الفقرة المذكورة. ما كان ربطًا أو استنتاجًا فاكتبه bridge أو inference ولا تنسبه للمصدر. أرفق مرجعًا واحدًا على الأقل لكل استنتاج.
- رتّب المقاطع كما تُقرأ الإجابة. لا حقول أخرى غير kind وtext وrefs.''';
