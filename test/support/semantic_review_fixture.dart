import 'dart:convert';

/// Scripted protocol fixture only: these are NOT semantic model judgments.
/// The existing tests still assert the deterministic gates and stage outcomes.
String semanticReviewFixture(
  List<Map<String, String>> messages, {
  String verdict = '{"approved":true,"issues":[],"missingAxes":[]}',
}) {
  final user = messages.last['content']!;
  if (!user.contains('"reviewContract":"basair-semantic-review/1"')) {
    return verdict;
  }
  final data =
      jsonDecode(
            user
                .split('<answer_review_data>\n')
                .last
                .split('\n</answer_review_data>')
                .first,
          )
          as Map;
  final wireDraft = data['draft'];
  final draft = (wireDraft is String ? jsonDecode(wireDraft) : wireDraft) as Map;
  final segments = draft['segments'] as List;
  final pairs = <String, List<int>>{};
  for (final s in segments) {
    final refs = (s as Map)['refs'] as List? ?? [];
    for (var i = 0; i < refs.length; i++) {
      for (var j = i + 1; j < refs.length; j++) {
        final a = refs[i] as int, b = refs[j] as int;
        final sorted = a < b ? [a, b] : [b, a];
        pairs['${sorted[0]}:${sorted[1]}'] = sorted;
      }
    }
  }
  return jsonEncode({
    ...jsonDecode(verdict) as Map,
    'assessment': {
      'version': 1,
      'supports': [
        for (var i = 0; i < segments.length; i++)
          for (final ref
              in ((segments[i] as Map)['refs'] as List? ?? []).isEmpty
                  ? <int>[0]
                  : ((segments[i] as Map)['refs'] as List))
            {
              'segment': (segments[i] as Map)['index'] ?? i,
              'reference': ref,
              'status': 'supported',
              'qualifiersPreserved': true,
              'attributionCorrect': true,
              'detail':
                  'scripted assessment fixture; not real semantic evidence',
            },
      ],
      'relations': [
        for (final pair in pairs.values)
          {
            'left': pair[0],
            'right': pair[1],
            'type': 'complementary',
            'handled': true,
            'detail': 'scripted relation fixture',
          },
      ],
    },
  });
}
