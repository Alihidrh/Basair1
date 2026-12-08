/// One original library paragraph and its navigation metadata.
class AiSource {
  const AiSource({
    required this.documentId,
    required this.sequence,
    required this.title,
    required this.body,
    required this.score,
    this.date = '',
  });
  final String documentId, sequence, title, body, date;
  final double score;
  Map<String, dynamic> toJson() => {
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
  );
}
