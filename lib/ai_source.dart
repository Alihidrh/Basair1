import 'dart:convert';
import 'package:crypto/crypto.dart';

String paragraphDigest(String body) =>
    sha256.convert(utf8.encode(body)).toString();

/// One original library paragraph and its navigation metadata.
class AiSource {
  const AiSource({
    required this.documentId,
    required this.sequence,
    required this.title,
    required this.body,
    required this.score,
    this.date = '',
    this.segmentId,
    this.bodySha256,
    this.libraryId,
    this.libraryRevision,
    this.evidenceVersion,
    this.quoteStart,
    this.quoteEnd,
    this.quoteText,
    this.bodyIsExcerpt=false,
  });
  final String documentId, sequence, title, body, date;
  final double score;
  final bool bodyIsExcerpt;
  String get referenceDescription=>'$title — $date — المادة $documentId، فقرة $sequence؛ صف ${segmentId??'غير محفوظ'}؛ بصمة متن ${bodySha256??'غير محفوظة'}؛ مكتبة ${libraryId??'غير محفوظة'}؛ مراجعة ${libraryRevision??'غير محفوظة'}؛ إصدار دليل ${evidenceVersion??'قديم'}${bodyIsExcerpt?'؛ النص المحفوظ مقتطف من الفقرة':''}';
  final int? segmentId, libraryRevision, evidenceVersion, quoteStart, quoteEnd;
  final String? bodySha256, libraryId, quoteText;
  bool get hasEvidenceIdentity =>
      segmentId != null &&
      bodySha256 != null &&
      libraryId != null &&
      libraryRevision != null &&
      evidenceVersion != null;
  AiSource copyBody(String value, {int? start, int? end}) => AiSource(
    documentId: documentId,
    sequence: sequence,
    title: title,
    body: value,
    score: score,
    date: date,
    segmentId: segmentId,
    bodySha256: bodySha256,
    libraryId: libraryId,
    libraryRevision: libraryRevision,
    evidenceVersion: evidenceVersion,
    quoteStart: start ?? quoteStart,
    quoteEnd: end ?? quoteEnd,
    quoteText: quoteText,bodyIsExcerpt:bodyIsExcerpt,
  );
  Map<String, dynamic> toJson() => {
    if (segmentId != null) 'segmentId': segmentId,
    if (bodySha256 != null) 'bodySha256': bodySha256,
    if (libraryId != null) 'libraryId': libraryId,
    if (libraryRevision != null) 'libraryRevision': libraryRevision,
    if (evidenceVersion != null) 'evidenceVersion': evidenceVersion,
    if (quoteStart != null) 'quoteStart': quoteStart,
    if (quoteEnd != null) 'quoteEnd': quoteEnd,
    if (quoteText != null) 'quoteText': quoteText,
    if(bodyIsExcerpt)'bodyIsExcerpt':true,
    'documentId': documentId,
    'sequence': sequence,
    'title': title,
    'body': body,
    'score': score,
    'date': date,
  };
  factory AiSource.fromJson(Map<String, dynamic> value) => AiSource(
    documentId: value['documentId'] as String,
    sequence: value['sequence'] as String,
    title: value['title'] as String,
    body: value['body'] as String,
    score: (value['score'] as num).toDouble(),
    date: value['date'] as String? ?? '',
    segmentId: value['segmentId'] as int?,
    bodySha256: value['bodySha256'] as String?,
    libraryId: value['libraryId'] as String?,
    libraryRevision: value['libraryRevision'] as int?,
    evidenceVersion: value['evidenceVersion'] as int?,
    quoteStart: value['quoteStart'] as int?,
    quoteEnd: value['quoteEnd'] as int?,
    quoteText: value['quoteText'] as String?,bodyIsExcerpt:value['bodyIsExcerpt']==true,
  );
}
