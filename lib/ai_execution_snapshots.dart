// IA-11 codecs over existing result types. No second reader, coverage matcher,
// synthesis, reviewer or citation verifier. These are private local artifacts.
import 'ai_candidate_pool.dart';
import 'ai_evidence_reader.dart';
import 'ai_supplementary_search.dart';
import 'ai_synthesis.dart';

Map<String, dynamic> _m(Object? x) => Map<String, dynamic>.from(x as Map);
List<dynamic> _l(Object? x) => x as List;
List<String> _strings(Object? x) => List<String>.from(_l(x));
Map<String, Object?> poolCheckpoint(CandidatePool pool) => {
  'notes': pool.notes,
  'duplicatesMerged': pool.duplicatesMerged,
  'runs': pool.runs.map((r) => r.toJson()).toList(),
  'candidates': [
    for (final c in pool.candidates)
      {...c.toJson(), 'title': c.title, 'date': c.date, 'body': c.body},
  ],
};
CandidatePool restorePool(Object? raw) {
  final j = _m(raw), pool = CandidatePool();
  for (final item in _l(j['candidates'])) {
    final c = _m(item);
    final findings = _l(c['findings']);
    Candidate? candidate;
    for (final f in findings) {
      candidate = pool.add(
        segmentId: c['segmentId'] as int,
        documentId: c['documentId'] as String,
        sequence: c['sequence'] as String,
        title: c['title'] as String,
        date: c['date'] as String,
        body: c['body'] as String,
        lexicalScore: (c['lexicalScore'] as num).toDouble(),
        finding: CandidateFinding(
          method: f['method'] as String,
          query: f['query'] as String,
          rank: f['rank'] as int,
          score: (f['score'] as num?)?.toDouble(),
        ),
      );
    }
    if (candidate == null) throw const FormatException('مرشح محفوظ بلا منشأ');
    candidate.cosine = (c['cosine'] as num?)?.toDouble();
    candidate.duplicateSegmentIds.addAll(List<int>.from(_l(c['duplicates'])));
    if (c['hint'] != null) {
      final h = _m(c['hint']);
      candidate.hint = RerankHint(
        score: (h['score'] as num).toDouble(),
        rank: h['rank'] as int,
        query: h['query'] as String,
        partial: h['partial'] as bool,
      );
    }
  }
  for (final r in _l(j['runs'])) {
    pool.recordRun(
      PoolRun(
        method: r['method'] as String,
        query: r['query'] as String,
        limit: r['limit'] as int,
        returned: r['returned'] as int,
        truncated: r['truncated'] as bool,
        excludedHeadings: r['excludedHeadings'] as int,
        added: r['added'] as int,
      ),
    );
  }
  pool.notes.addAll(_strings(j['notes']));
  pool.duplicatesMerged = j['duplicatesMerged'] as int;
  return pool;
}

Map<String, Object?> readingCheckpoint(EvidenceReading r) => {
  'pool': poolCheckpoint(r.pool),
  'report': {...r.report.toJson(), 'cancelled': r.report.cancelled},
  'entries': [for (final e in r.ledger.entries) e.toJson()],
};
EvidenceReading restoreReading(Object? raw) {
  final j = _m(raw), pool = restorePool(j['pool']), rp = _m(j['report']);
  final entries = _l(j['entries']);
  final ledger = EvidenceLedger([
    for (final e in entries) pool.bySegment(e['segmentId'] as int)!,
  ]);
  for (var i = 0; i < entries.length; i++) {
    for (final mark in _l(entries[i]['marks'])) {
      ledger.entries[i].put(
        EvidenceMark(
          mark['start'] as int,
          mark['end'] as int,
          EvidenceClass.values.firstWhere((c) => c.wire == mark['class']),
          note: mark['note'] as String,
          batch: mark['batch'] as int,
        ),
      );
    }
  }
  final report = ReadingReport(rp['runId'] as String)
    ..state = rp['state'] as String
    ..skipDetail = rp['skipDetail'] as String
    ..batchesPlanned = rp['batchesPlanned'] as int
    ..batchesRun = rp['batchesRun'] as int
    ..modelCalls = rp['modelCalls'] as int
    ..failedGroups = rp['failedGroups'] as int
    ..resumedMarks = rp['resumedMarks'] as int
    ..tokenChecks = rp['tokenChecks'] as int
    ..splitRounds = rp['splitRounds'] as int
    ..stoppedByLimit = rp['stoppedByLimit'] as bool
    ..cancelled = rp['cancelled'] as bool
    ..notes.addAll(_strings(rp['notes']));
  if (rp['skip'] != null) {
    report.skip = ReaderSkipReason.values.byName(rp['skip'] as String);
  }
  if (rp['budget'] != null) {
    final b = _m(rp['budget']);
    report.budget = ReaderBudget(
      mode: b['mode'] as String,
      context: b['context'] as int,
      overhead: b['overhead'] as int,
      outputReserve: b['outputReserve'] as int,
      batchBudget: b['batchBudget'] as int,
    );
  }
  report.notes.add(
    'تقرير القراءة الأصلي محفوظ؛ أعيد استعمال العلامات دون استدعاء نموذج جديد',
  );
  report.resumedMarks = ledger.entries.fold(
    0,
    (n, e) =>
        n + e.marks.where((m) => m.cls != EvidenceClass.unclassified).length,
  );
  report.modelCalls = 0;
  report.batchesRun = 0;
  return EvidenceReading(ledger, report, pool);
}

Map<String, Object?> _gap(AxisGap g) => {...g.toJson(), 'queries': g.queries};
AxisGap _restoreGap(Object? raw) {
  final g = _m(raw);
  return AxisGap(
    title: g['title'] as String,
    kind: GapKind.values.firstWhere((k) => k.wire == g['kind']),
    matched: g['matched'] as int,
    useful: g['useful'] as int,
    strong: g['strong'] as int,
    isQuestion: g['isQuestion'] as bool,
    queries: _strings(g['queries']),
  );
}

Map<String, Object?> supplementaryCheckpoint(SupplementaryResult r) => {
  ...r.toJson(),
  'reading': readingCheckpoint(r.reading),
  'remainingGaps': r.remaining.map(_gap).toList(),
  'rounds': [
    for (final round in r.rounds)
      {...round.toJson(), 'gaps': round.gaps.map(_gap).toList()},
  ],
  'attributed': {
    for (final e in r.attributed.entries) e.key: e.value.toList()..sort(),
  },
};
SupplementaryResult restoreSupplementary(Object? raw) {
  final j = _m(raw);
  final rounds = <SupplementaryRound>[];
  for (final r in _l(j['rounds'])) {
    rounds.add(
      SupplementaryRound(r['round'] as int, [
          for (final g in _l(r['gaps'])) _restoreGap(g),
        ], r['poolBefore'] as int)
        ..poolAfter = r['poolAfter'] as int
        ..newCandidates = r['newCandidates'] as int
        ..usefulNew = r['usefulNew'] as int
        ..source = r['source'] as String
        ..widened = r['widened'] as bool
        ..queries.addAll(_strings(r['queries']))
        ..notes.addAll(_strings(r['notes'])),
    );
  }
  return SupplementaryResult(
    stop: SupplementaryStop.values.firstWhere((s) => s.wire == j['stop']),
    detail: j['detail'] as String,
    rounds: rounds,
    reading: restoreReading(j['reading']),
    remaining: [for (final g in _l(j['remainingGaps'])) _restoreGap(g)],
    queries: _strings(j['queries']),
    modelCalls: 0,
    pending: j['pending'] as int,
    resumedQueries: j['resumedQueries'] as int,
    notes: _strings(j['notes']),
    attributed: {
      for (final e in _m(j['attributed']).entries)
        e.key: _strings(e.value).toSet(),
    },
  );
}

Map<String, Object?> synthesisCheckpoint(SynthesisResult r) => {
  ...r.toJson(),
  'cancelled': r.cancelled,
  'callLimitHit': r.callLimitHit,
  'notes': r.notes,
  'usableEntries': [for (final e in r.usable) e.candidate.segmentId],
  'globalOf': {for (final e in r.globalOf.entries) e.key.toString(): e.value},
  'axes': [
    for (final a in r.all)
      {
        ...a.toJson(),
        'isQuestion': a.isQuestion,
        'text': a.text,
        'entryIds': a.entries.map((e) => e.candidate.segmentId).toList(),
        'mapNotes': [
          for (final n in a.mapNotes) {...n.toJson(), 'text': n.text},
        ],
      },
  ],
};
SynthesisResult restoreSynthesis(Object? raw, EvidenceReading reading) {
  final j = _m(raw);
  final byId = {
    for (final e in reading.ledger.entries) e.candidate.segmentId: e,
  };
  final all = <AxisSynthesis>[];
  for (final value in _l(j['axes'])) {
    final a = _m(value);
    all.add(
      AxisSynthesis(
          a['title'] as String,
          isQuestion: a['isQuestion'] as bool,
          isGeneral: a['general'] as bool,
        )
        ..status = AxisStatus.values.firstWhere((s) => s.wire == a['status'])
        ..entries.addAll([for (final id in _l(a['entryIds'])) byId[id]!])
        ..batchesPlanned = a['batchesPlanned'] as int
        ..batchesDone = a['batchesDone'] as int
        ..failures = a['failures'] as int
        ..reduceCalls = a['reduceCalls'] as int
        ..reusedStages = a['reusedStages'] as int
        ..invalidCitations = a['invalidCitations'] as int
        ..text = a['text'] as String
        ..ids = List<int>.from(_l(a['cited'])).toSet()
        ..dropped.addAll(List<int>.from(_l(a['dropped'])))
        ..notes.addAll(_strings(a['notes']))
        ..mapNotes.addAll([
          for (final n in _l(a['mapNotes']))
            SynthNote(
              n['stage'] as String,
              n['text'] as String,
              List<int>.from(_l(n['ids'])).toSet(),
              n['invalid'] as int,
              reused: n['reused'] as bool,
              fallback: n['fallback'] as bool,
            ),
        ]),
    );
  }
  return SynthesisResult(
    skip: j['skip'] == null
        ? null
        : SynthesisSkip.values.byName(j['skip'] as String),
    skipDetail: j['skipDetail'] as String,
    axes: all.where((a) => !a.isGeneral).toList(),
    general: all.where((a) => a.isGeneral).firstOrNull,
    usable: [for (final id in _l(j['usableEntries'])) byId[id]!],
    globalOf: {
      for (final e in _m(j['globalOf']).entries)
        int.parse(e.key): e.value as int,
    },
    reasons: _strings(j['reasons']),
    notes: _strings(j['notes']),
    modelCalls: 0,
    reusedStages: (j['reusedStages'] as int) + (j['modelCalls'] as int),
    cancelled: j['cancelled'] as bool,
    callLimitHit: j['callLimitHit'] as bool,
  );
}

/// Semantic stage inputs exclude diagnostic call counters and resume notes.
Map<String, Object?> readingSemanticInput(EvidenceReading r) => {
  'runId': r.runId,
  'entries': [
    for (final e in r.ledger.entries)
      {
        'segmentId': e.candidate.segmentId,
        'body': e.candidate.body,
        'documentId': e.candidate.documentId,
        'sequence': e.candidate.sequence,
        'marks': e.marks.map((m) => m.toJson()).toList(),
      },
  ],
  'poolCandidates': [
    for (final c in r.pool.candidates)
      {'id': c.segmentId, 'body': c.body, 'hint': c.hint?.toJson()},
  ],
  'poolRuns': r.pool.runs.map((r) => r.toJson()).toList(),
};

Map<String, Object?> axisAssessmentCheckpoint(AxisAssessment a) => {
  'gaps': a.gaps.map(_gap).toList(),
  'covered': a.covered,
  'unassessable': a.unassessable,
};
AxisAssessment restoreAxisAssessment(Object? raw) {
  final j = _m(raw);
  return AxisAssessment(
    [for (final g in _l(j['gaps'])) _restoreGap(g)],
    _strings(j['covered']),
    _strings(j['unassessable']),
  );
}
