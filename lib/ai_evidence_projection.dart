import 'ai_answer_segments.dart';
import 'ai_evidence_reader.dart';
import 'ai_source.dart';
import 'ai_synthesis.dart';

Map<String, Object?> _identity(AiSource source) => {
  'documentId': source.documentId,
  'sequence': source.sequence,
  'segmentId': source.segmentId,
  'bodySha256': source.bodySha256,
  'libraryId': source.libraryId,
  'libraryRevision': source.libraryRevision,
  'evidenceVersion': source.evidenceVersion,
};

bool _sameIdentity(Map<dynamic, dynamic> value, AiSource source) =>
    source.hasEvidenceIdentity &&
    _identity(source).entries.every((e) => value[e.key] == e.value);

Iterable<Map> _records(Object? value) sync* {
  if (value is List) {
    yield* value.whereType<Map>();
  }
}

/// X4-05: a read-only projection of the existing ledger, synthesis and review.
/// Reference numbers belong to one draft only. Synthesis numbers and library
/// row identifiers are never interpreted as draft references.
Map<String, Object?> projectEvidenceLedger({
  required EvidenceLedger ledger,
  required List<AiSource> sources,
  SynthesisResult? synthesis,
  StructuredAnswer? draft,
  required bool answerApproved,
}) {
  final candidateDigests = {
    for (final entry in ledger.entries)
      entry.candidate.segmentId: paragraphDigest(entry.candidate.body),
  };
  final sourceByNumber = <int, AiSource>{};
  final numbersByRow = <int, List<int>>{};
  for (var i = 0; i < sources.length; i++) {
    final source = sources[i];
    final entry = ledger.bySegment(source.segmentId ?? -1);
    if (entry == null || !source.hasEvidenceIdentity ||
        entry.candidate.documentId != source.documentId ||
        entry.candidate.sequence != source.sequence ||
        candidateDigests[source.segmentId] != source.bodySha256 ||
        (!source.bodyIsExcerpt && source.body != entry.candidate.body)) {
      continue;
    }
    sourceByNumber[i + 1] = source;
    (numbersByRow[entry.candidate.segmentId] ??= []).add(i + 1);
  }

  final citedByNumber = <int, Set<int>>{};
  final claimsByNumber = <int, List<Map<String, Object?>>>{};
  for (final segment in draft?.segments ?? const <AnswerSegment>[]) {
    for (final reference in segment.refs) {
      final source = sourceByNumber[reference.number];
      if (source != null && _sameIdentity(reference.toJson(), source)) {
        (citedByNumber[reference.number] ??= {}).add(segment.index);
        (claimsByNumber[reference.number] ??= []).add({
          'segment': segment.index, 'kind': segment.kind.wire,
          'text': segment.text,
        });
      }
    }
  }

  final support = <int, List<Map>>{}, relations = <int, List<Map>>{};
  final coverage = <int, List<Map>>{}, segmentPairs = <int, List<Map>>{};
  final assessment = draft?.assessment;
  final details = <Map>[
    if (assessment?['assessment'] is Map) assessment!['assessment'] as Map,
    for (final local in _records(assessment?['localAssessments']))
      if (local['assessment'] is Map) local['assessment'] as Map,
  ];
  for (final detail in details) {
    for (final row in _records(detail['supports'])) {
      final n = row['reference'];
      if (n is int && (citedByNumber[n]?.contains(row['segment']) ?? false)) {
        (support[n] ??= []).add(row);
      }
    }
    for (final row in _records(detail['relations'])) {
      final left = row['left'], right = row['right'];
      if (left is int && right is int && left != right &&
          citedByNumber.containsKey(left) && citedByNumber.containsKey(right)) {
        (relations[left] ??= []).add(row);
        (relations[right] ??= []).add(row);
      }
    }
  }
  for (final row in _records(assessment?['coverageAssessments'])) {
    final n = row['reference'], identity = row['sourceIdentity'];
    if (n is int && identity is Map && sourceByNumber.containsKey(n) &&
        _sameIdentity(identity, sourceByNumber[n]!)) {
      (coverage[n] ??= []).add(row);
    }
  }
  for (final row in _records(assessment?['relationAssessments'])) {
    final indices = row['segments'];
    if (indices is! List || indices.length != 2) {
      continue;
    }
    for (final number in citedByNumber.keys) {
      if (indices.any(citedByNumber[number]!.contains)) {
        (segmentPairs[number] ??= []).add(row);
      }
    }
  }

  final axesByRow = <int, List<Map<String, Object?>>>{};
  if (synthesis != null) {
    for (final axis in synthesis.all) {
      for (final e in axis.entries) {
        final id = e.candidate.segmentId;
        final original = ledger.bySegment(id)?.candidate;
        if (original == null ||
            original.documentId != e.candidate.documentId ||
            original.sequence != e.candidate.sequence ||
            original.body != e.candidate.body) {
          continue;
        }
        final global = synthesis.globalOf[id];
        (axesByRow[id] ??= []).add({
          'title': axis.title,
          'status': axis.status.wire,
          'citedInSynthesis': axis.ids.contains(global),
          'droppedInSynthesis': axis.dropped.contains(global),
        });
      }
    }
  }
  List<String> attention(int id, int number) {
    final flags = <String>[];
    final entry = ledger.bySegment(id);
    if (entry == null || !entry.covered) flags.add('reading_incomplete');
    if ((citedByNumber[number] ?? {}).isEmpty) flags.add('not_cited_in_draft');
    if (support[number]?.any((r) => r['status'] != 'supported' ||
        r['qualifiersPreserved'] == false ||
        r['attributionCorrect'] == false) == true) {
      flags.add('support_unresolved');
    }
    if (relations[number]?.any((r) => r['type'] == 'conflicting' &&
        r['handled'] != true || r['type'] == 'uncertain') == true) {
      flags.add('relation_unresolved');
    }
    if (segmentPairs[number]?.any((r) => r['approved'] == false) == true) {
      flags.add('cross_segment_unresolved');
    }
    if (coverage[number]?.any((r) => r['approved'] == false) == true) {
      flags.add('coverage_unresolved');
    }
    return flags;
  }
  return {
    'version': 1,
    'answerApproved': answerApproved,
    'semanticFidelityCertified': false,
    'draftAssessmentPresent': assessment != null,
    'entries': [
      for (final entry in ledger.entries)
        {
          ...entry.toJson(),
          'bodySha256': candidateDigests[entry.candidate.segmentId],
          'candidateFindings': entry.candidate.toJson(),
          'axes': axesByRow[entry.candidate.segmentId] ?? const [],
          'references': [
            for (final n in numbersByRow[entry.candidate.segmentId] ?? const <int>[])
              {
                'number': n,
                'sourceIdentity': _identity(sourceByNumber[n]!),
                'segments': (citedByNumber[n]?.toList() ?? <int>[])..sort(),
                'claims': claimsByNumber[n] ?? const [],
                'attention': attention(entry.candidate.segmentId, n),
                'supports': support[n] ?? const [],
                'relations': relations[n] ?? const [],
                'crossSegmentReviews': segmentPairs[n] ?? const [],
                'coverage': coverage[n] ?? const [],
              },
          ],
        },
    ],
  };
}
