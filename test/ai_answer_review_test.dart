import 'support/semantic_review_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_source.dart' show paragraphDigest;
import 'package:albaynat_true_rebuild/ai_candidate_pool.dart';
import 'package:albaynat_true_rebuild/ai_engine_adapter.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/ai_fidelity_policy.dart';
import 'package:albaynat_true_rebuild/ai_generic_activation.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_setup.dart';
import 'package:albaynat_true_rebuild/ai_synthesis.dart';
import 'package:albaynat_true_rebuild/ai_supplementary_search.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_chat.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';

import 'ai_evidence_reader_test.dart' show localOp, readerModel;
import 'ai_pipeline_integration_test.dart' show PipeAi;
import 'ai_supplementary_search_test.dart' show seed, qc, small;
import 'ai_synthesis_test.dart' show cfg2;
import 'local_ai_test.dart' show FakeAi;

const approve = '{"approved":true,"issues":[],"missingAxes":[]}';
const reject =
    '{"approved":false,"issues":["راجع قيد الإلزام"],"missingAxes":[]}';
const sources = [
  AiSource(
    documentId: 'a',
    sequence: '1',
    title: 'بيانات تنقل',
    body: 'الزكاة فريضة مالية.',
    score: 1,
  ),
  AiSource(
    documentId: 'a',
    sequence: '2',
    title: 'بيانات تنقل',
    body: 'الصدقة تطوع.',
    score: 1,
  ),
];
String draft({String quote = 'الزكاة فريضة مالية.'}) => jsonEncode({
  'segments': [
    {
      'kind': 'quote',
      'text': quote,
      'refs': [1],
    },
    {
      'kind': 'quote',
      'text': 'الصدقة تطوع.',
      'refs': [2],
    },
  ],
});

SynthesisResult synthesis({bool complete = true}) {
  final entries = [
    for (var i = 0; i < sources.length; i++)
      EvidenceEntry(
        Candidate(
          segmentId: i + 1,
          documentId: sources[i].documentId,
          sequence: sources[i].sequence,
          title: sources[i].title,
          date: '',
          body: sources[i].body,
          lexicalScore: 1,
        ),
      ),
  ];
  final axes = [
    for (var i = 0; i < entries.length; i++)
      AxisSynthesis('محور ${i + 1}')
        ..entries.add(entries[i])
        ..ids.add(i + 1)
        ..status = AxisStatus.covered,
  ];
  return SynthesisResult(
    skip: null,
    skipDetail: '',
    axes: axes,
    general: null,
    usable: entries,
    globalOf: {1: 1, 2: 2},
    reasons: complete ? [] : ['لم تكتمل القراءة'],
    notes: [],
    modelCalls: 2,
    reusedStages: 0,
    cancelled: false,
    callLimitHit: false,
  );
}

class Judge extends FakeAi {
  Judge({this.verdict = approve, this.onCall});
  String verdict;
  int calls = 0;
  List<Map<String, String>>? lastMessages;
  FutureOr<void> Function()? onCall;
  @override
  Future<String> complete(
    List<Map<String, String>> messages, {
    int maxTokens = 700,
  }) async {
    calls++;
    lastMessages = messages;
    await onCall?.call();
    return verdict;
  }
}

/// Force only the complete review outside the context window. All local
/// calls still use the production prompt, parser, and checkpoint path.
class BoundedJudge extends Judge implements AiTokenBudgetBackend {
  BoundedJudge({this.rejectPart = false, this.rejectPair = false,
    this.rejectCoverage = false, this.splitCoverage = false,
    this.pairRequiresChange = false, this.coverageRequiresText});
  final bool rejectPart, rejectPair, rejectCoverage, splitCoverage, pairRequiresChange;
  final String? coverageRequiresText;
  final localCalls = <int>[];
  int pairCalls = 0, coverageCalls = 0;
  @override
  Future<int> contextTokens() async => 4096;
  @override
  Future<int> countText(String text) async => text.length;
  @override
  Future<int> countPromptTokens(List<Map<String, String>> messages) async {
    final user = messages.last['content']!;
    if (user.contains('<answer_review_data>') && user.contains('"draft":"')) {
      return 100000;
    }
    if (splitCoverage && user.contains('<answer_coverage_data>')) {
      return 100000;
    }
    return 100;
  }

  @override
  Future<String> complete(List<Map<String, String>> messages, {
    int maxTokens = 700,
  }) async {
    final user = messages.last['content']!;
    if (user.contains('<answer_review_data>')) {
      final raw = jsonDecode(semanticReviewFixture(messages)) as Map;
      final support = ((raw['assessment'] as Map)['supports'] as List).first as Map;
      final index = support['segment'] as int;
      localCalls.add(index);
      if (rejectPart && index == 0 && user.contains('الزكاة فريضة مالية.')) {
        final payload = jsonDecode(user.split('<answer_review_data>\n').last
          .split('\n</answer_review_data>').first) as Map;
        final segment = ((payload['draft'] as Map)['segments'] as List).single as Map;
        if (segment['text'] == 'الزكاة فريضة مالية.') {
          support['status'] = 'partial';
          raw['approved'] = false;
        }
      }
      return jsonEncode(raw);
    }
    if (user.contains('<answer_relation_data>')) {
      pairCalls++;
      final data = jsonDecode(user.split('<answer_relation_data>\n').last
        .split('\n</answer_relation_data>').first) as Map;
      final segments = data['segments'] as List;
      final oldQuote = segments.any((s) => (s as Map)['text'] == 'الزكاة فريضة مالية.');
      return rejectPair || (pairRequiresChange && oldQuote) ? reject : approve;
    }
    if (user.contains('<answer_coverage_data>')) {
      coverageCalls++;
      final data = jsonDecode(user.split('<answer_coverage_data>\n').last
        .split('\n</answer_coverage_data>').first) as Map;
      final source = data['source'] as Map;
      final rows = (jsonDecode(data['draft'] as String) as Map)['segments'] as List;
      final requiredText = coverageRequiresText;
      final missing = requiredText != null && source['number'] == 1 &&
        !rows.any((s) => (s as Map)['text'] == requiredText);
      return rejectCoverage || missing ? reject : approve;
    }
    if (splitCoverage) {
      final payload = jsonDecode(user) as Map;
      if (payload.containsKey('obligations')) return approve;
      if (!payload.containsKey('obligation')) {
        return '{"obligations":["مضمون لازم"]}';
      }
      // The model reports coverage only in the segment which lacks the
      // paragraph's citation. That must never count as covered.
      final segment = payload['segment'] as Map;
      final refs = segment['refs'] as List;
      final body = payload['body'] as String;
      final expected = body.contains('الزكاة') ? 1 : 2;
      return jsonEncode({'status': refs.contains(expected) ? 'absent' : 'covered'});
    }
    throw StateError('Unexpected bounded review prompt');
  }
}

final identifiedSources = [
  for (var i = 0; i < sources.length; i++)
    AiSource.fromJson({
      ...sources[i].toJson(),
      'segmentId': i + 1,
      'bodySha256': paragraphDigest(sources[i].body),
      'libraryId': 'fixture-library',
      'libraryRevision': 1,
      'evidenceVersion': 1,
    }),
];

class ReviewPipe extends PipeAi {
  ReviewPipe({
    required super.finalText,
    this.verdict = approve,
    this.correction,
    this.onReview,
  });
  String verdict;
  final String? correction;
  FutureOr<void> Function()? onReview;
  int reviews = 0, repairs = 0;
  @override
  Future<String> completeAnalysis(
    List<Map<String, String>> messages, {
    int maxTokens = 1024,
    void Function(String)? onText,
  }) async {
    final text = messages.last['content']!;
    if (text.contains('<answer_review_data>')) {
      reviews++;
      await onReview?.call();
      return semanticReviewFixture(messages,verdict:verdict);
    }
    if (text.contains('<answer_correction_data>')) {
      repairs++;
      return correction ?? finalText;
    }
    return super.completeAnalysis(
      messages,
      maxTokens: maxTokens,
      onText: onText,
    );
  }
}

void main() {
  group('bounded semantic coverage contract', () {
    test('accepts distinct obligations and explicit irrelevance', () {
      expect(parseCoverageObligations('{"obligations":["شرط","استثناء"]}'), ['شرط', 'استثناء']);
      expect(parseCoverageObligations('{"obligations":[]}'), isEmpty);
    });
    test('rejects malformed, duplicate and empty obligations', () {
      for (final raw in ['{}', '{"obligations":[1]}', '{"obligations":[" "]}', '{"obligations":["a"," a "]}', '{"obligations":[],"extra":true}']) {
        expect(() => parseCoverageObligations(raw), throwsFormatException);
      }
    });
    test('requires an explicit supported coverage status', () {
      for (final status in ['covered', 'absent', 'contradicted', 'uncertain']) {
        expect(parseCoverageStatus('{"status":"$status"}'), status);
      }
      for (final raw in ['{}', '{"status":true}', '{"status":"partial"}', '{"status":"covered","extra":true}']) {
        expect(() => parseCoverageStatus(raw), throwsFormatException);
      }
    });
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  group('original IA-27 review loop with real checkpoints', () {
    late Database db;
    late SynthesisCheckpoints cps;
    setUp(() async {
      sqfliteFfiInit();
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      cps = SynthesisCheckpoints(db);
    });
    tearDown(() => db.close());

    Future<AnswerReviewResult> run({
      String? raw,
      Judge? judge,
      AnswerReviewConfig config = const AnswerReviewConfig(),
      Future<String> Function(List<Map<String, String>>)? correct,
      bool Function()? cancelled,
      Future<bool> Function()? unchanged,
      OperationPlan? operation,
      Map<String, EngineAdapter>? adapters,
      bool resume = false,
      bool covered = true,
      FidelityPolicy policy = FidelityPolicy.off,
      ReviewAdapterFactory? factory,
      int context = 16384,
      PipelineProgress? progress,
      List<AiSource> reviewSources = sources,
      Future<List<SegmentFailure>> Function(StructuredAnswer?)? evidenceCheck,
    }) => reviewAnswer(
      question: 'سؤال فقهي',
      userInput: 'مدخل المستخدم',
      draft: raw ?? draft(),
      sources: reviewSources,
      fidelity: policy,
      requireCitation: true,
      synthesis: synthesis(complete: covered),
      operation: operation ?? localOp(),
      adapters: adapters ?? {engineLlamaCpp: LlamaCppAdapter(judge ?? Judge())},
      session: AnswerReviewSession(cps, {
        'fixture': true,
        'policy': policy.wire,
      }, resume: resume),
      config: config,
      correct: correct ?? (_) async => draft(),
      libraryUnchanged: unchanged ?? () async => true,
      checkCancelled: () {
        if (cancelled?.call() == true) throw AiCancelled();
      },
      context: context,
      outputTokens: 1024,
      reviewerFor: factory,
      progress: progress,
      evidenceCheck: evidenceCheck,
    );

    test('bounded negative review keeps typed findings and checks all pairs and sources', () async {
      for (final judge in [
        BoundedJudge(rejectPart: true),
        BoundedJudge(rejectPair: true),
        BoundedJudge(rejectCoverage: true),
        BoundedJudge(splitCoverage: true),
      ]) {
        final r = await run(judge: judge, reviewSources: identifiedSources,
          config: const AnswerReviewConfig(maxCorrections: 0));
        expect(r.approved, isFalse, reason: r.stop);
        expect(judge.localCalls, [0, 1]);
        expect(judge.pairCalls, 1);
        if (!judge.splitCoverage) expect(judge.coverageCalls, 2);
        expect(r.check.findings, isNotEmpty);
        expect(r.check.failure!.code, judge.rejectPart
          ? SegmentFailureCode.partialSupport : SegmentFailureCode.semanticUncertain);
        expect(r.check.failure!.responsibleStage, judge.rejectPart ? 'answer' : 'synthesis');
        expect(r.check.answer!.assessment!['globalReviewComplete'], isTrue);
        expect(r.check.answer!.assessment!['modelApproved'], isFalse);
        final coverage = r.check.answer!.assessment!['coverageAssessments'] as List;
        expect(coverage.length, 2);
        for (var i = 0; i < coverage.length; i++) {
          final row = coverage[i] as Map;
          final identity = row['sourceIdentity'] as Map;
          expect(identity['segmentId'], identifiedSources[i].segmentId);
          expect(identity['bodySha256'], identifiedSources[i].bodySha256);
          expect(identity['libraryId'], identifiedSources[i].libraryId);
          expect(row['method'], judge.splitCoverage ? 'bounded_obligations' : 'full_draft');
          if (judge.splitCoverage) {
            expect(row['extractionApproved'], isTrue);
            final obligation = (row['obligations'] as List).single as Map;
            expect(obligation['text'], 'مضمون لازم');
            expect(obligation['modelApproved'], isFalse);
            expect(obligation['citedSegments'], isEmpty);
            expect(obligation['uncitedSegments'], [1 - i]);
          } else {
            expect(row.containsKey('obligations'), isFalse);
          }
        }
      }
    });

    test('bounded selective correction rechecks edited segment and reuses unchanged one', () async {
      final judge = BoundedJudge(rejectPart: true);
      var corrections = 0;
      final r = await run(judge: judge, reviewSources: identifiedSources,
        correct: (messages) async {
          corrections++;
          final user = messages.last['content']!;
          expect(user, contains('الزكاة'));
          expect(user, isNot(contains('الصدقة')));
          return jsonEncode({'segments': [
            {'kind': 'quote', 'text': 'الزكاة فريضة مالية', 'refs': [1]},
          ]});
        });
      expect(r.approved, isTrue, reason: r.stop);
      expect(corrections, 1);
      expect(judge.localCalls, [0, 1, 0]);
      expect(r.check.answer!.segments[1].text, 'الصدقة تطوع.');
      expect(r.check.answer!.assessment!['globalReviewComplete'], isTrue);
      expect(r.check.findings, isEmpty);
    });

    test('bounded pair repair edits only the failed pair and rechecks it', () async {
      final judge = BoundedJudge(pairRequiresChange: true);
      var calls = 0;
      final r = await run(judge: judge, reviewSources: identifiedSources,
        correct: (messages) async {
          calls++;
          final user = messages.last['content']!;
          expect(user, contains('الزكاة'));
          expect(user, contains('الصدقة'));
          return draft(quote: 'الزكاة فريضة مالية');
        });
      expect(r.approved, isTrue, reason: r.stop);
      expect(calls, 1);
      expect(judge.pairCalls, 2);
      expect(r.check.answer!.segments.map((s) => s.refs.single.number), [1, 2]);
      expect(r.check.answer!.segments[1].text, 'الصدقة تطوع.');
    });

    test('duplicate coverage additions do not grow the draft or count as progress', () async {
      final judge = BoundedJudge(rejectCoverage: true);
      final progress = PipelineProgress()..start('analysis');
      var calls = 0;
      final r = await run(judge: judge, reviewSources: identifiedSources,
        progress: progress, correct: (messages) async {
          calls++;
          final user = messages.last['content']!;
          final data = jsonDecode(user.split('<answer_correction_data>\n').last
            .split('\n</answer_correction_data>').first) as Map;
          final source = (data['sources'] as List).single as Map;
          final n = source['number'] as int;
          return jsonEncode({'segments': [
            {'kind': 'quote', 'text': sources[n - 1].body, 'refs': [n]},
          ]});
        });
      expect(r.approved, isFalse);
      expect(r.corrections, 0);
      expect(r.raw, draft());
      expect(calls, 2);
      expect(r.check.answer!.segments.length, 2);
    });

    test('a new cited coverage segment is appended once and the expanded answer rechecked', () async {
      final judge = BoundedJudge(coverageRequiresText: 'فريضة مالية');
      var calls = 0;
      final r = await run(judge: judge, reviewSources: identifiedSources,
        raw: draft(quote: 'الزكاة'),
        correct: (_) async {
          calls++;
          return jsonEncode({'segments': [
            {'kind': 'quote', 'text': 'فريضة مالية', 'refs': [1]},
            {'kind': 'quote', 'text': 'فريضة مالية', 'refs': [1]},
          ]});
        });
      expect(r.approved, isTrue, reason: r.stop);
      expect(calls, 1);
      expect(r.corrections, 1);
      expect(r.check.answer!.segments.length, 3);
      expect(r.check.answer!.segments.last.refs.single.number, 1);
      expect(judge.localCalls, [0, 1, 2]);
      expect(judge.pairCalls, 3);
    });

    test('evidence identity is checked against the corrected draft, not the old references', () async {
      final judge = Judge(verdict: reject);
      final checkedReferences = <int>[];
      final rows = (jsonDecode(draft()) as Map)['segments'] as List;
      final r = await run(judge: judge,
        correct: (_) async => jsonEncode({'segments': rows.reversed.toList()}),
        evidenceCheck: (answer) async {
          final number = answer!.segments.first.refs.first.number;
          checkedReferences.add(number);
          return number == 2
            ? [const SegmentFailure(SegmentFailureCode.evidenceChanged,
                'synthetic changed evidence', segment: 0, reference: 2,
                responsibleStage: 'search')]
            : [];
        });
      expect(checkedReferences, [1, 2]);
      expect(judge.calls, 1);
      expect(r.approved, isFalse);
      expect(r.check.failure!.reference, 2);
    });

    test(
      'first valid draft passes text, axes, policy and model review',
      () async {
        final judge = Judge();
        final p = PipelineProgress()..start('analysis');
        final r = await run(
          judge: judge,
          policy: FidelityPolicy.expandedQuotes,
          progress: p,
        );
        expect(r.approved, isTrue);
        expect(judge.calls, 1);
        expect(judge.lastMessages!.last['content'], contains('سؤال فقهي'));
        expect(judge.lastMessages!.last['content'], contains('مدخل المستخدم'));
        expect(r.corrections, 0);
        expect(r.check.answer!.segments.every((s) => s.quoteMatched), isTrue);
        expect(p.stateOf(StageId.review), StageState.done);
        expect(p.stateOf(StageId.correct), StageState.skipped);
      },
    );
    test(
      'model approval cannot override fabricated quote; repair is rechecked',
      () async {
        final judge = Judge();
        final r = await run(
          raw: draft(quote: 'قول مخترع'),
          judge: judge,
        );
        expect(r.approved, isTrue);
        expect(r.corrections, 1);
        expect(judge.calls, 2);
        expect(
          (await cps.stages(
            AnswerReviewSession(cps, {
              'fixture': true,
              'policy': 'off',
            }, resume: true).key,
          )),
          contains('correction-1'),
        );
      },
    );
    test('faithful policy is enforced after each rewrite', () async {
      final raw = jsonEncode({
        'segments': [
          {
            'kind': 'quote',
            'text': 'الزكاة فريضة مالية.',
            'refs': [1],
          },
          {
            'kind': 'inference',
            'text': 'استنتاج',
            'refs': [2],
          },
        ],
      });
      final r = await run(raw: raw, policy: FidelityPolicy.faithful);
      expect(r.approved, isTrue);
      expect(r.corrections, 1);
    });
    test(
      'model concerns trigger correction of structurally valid text',
      () async {
        final judge = Judge(verdict: reject);
        final r = await run(
          judge: judge,
          correct: (_) async {
            judge.verdict = approve;
            return '${draft()} ';
          },
        );
        expect(r.approved, isTrue);
        expect(r.corrections, 1);
      },
    );
    test(
      'zero corrections still reviews and refuses a failed answer',
      () async {
        final r = await run(
          raw: draft(quote: 'مختلق'),
          config: const AnswerReviewConfig(maxCorrections: 0),
        );
        expect(r.approved, isFalse);
        expect(r.check.failure!.code, SegmentFailureCode.quoteMismatch);
        expect(r.corrections, 0);
      },
    );
    test('config clamps correction attempts and old settings get defaults', () {
      expect(const AnswerReviewConfig(maxCorrections: 100).corrections, 5);
      expect(const AnswerReviewConfig(maxCorrections: -1).corrections, 0);
      expect(
        PipelineSettings.fromJson({'reviewCorrections': 'x'}).reviewCorrections,
        2,
      );
      expect(
        PipelineSettings.fromJson({'reviewCorrections': -5}).reviewCorrections,
        0,
      );
      expect(
        PipelineSettings.fromJson(
          const PipelineSettings(reviewCorrections: 4).toJson(),
        ).reviewCorrections,
        4,
      );
    });
    test('unchanged draft stops without spending remaining attempts', () async {
      final r = await run(
        judge: Judge(verdict: reject),
        correct: (_) async => draft(),
      );
      expect(r.approved, isFalse);
      expect(r.corrections, 1);
      expect(r.stop, contains('تكرر'));
    });
    test(
      'each correction is bounded even if model keeps changing whitespace',
      () async {
        var n = 0;
        final r = await run(
          judge: Judge(verdict: reject),
          config: const AnswerReviewConfig(maxCorrections: 2),
          correct: (_) async => '${draft()}${List.filled(++n, ' ').join()}',
        );
        expect(r.approved, isFalse);
        expect(r.corrections, 2);
        expect(r.stop, contains('استُنفدت'));
      },
    );
    test('detailed approval contradicting semantic findings is rejected', () {
      final answer = parseAnswerSegments(draft(), sources).answer!;
      final raw = jsonEncode({
        'approved': true,
        'issues': [],
        'missingAxes': [],
        'assessment': {
          'version': 1,
          'supports': [
            for (var i = 0; i < 2; i++)
              {
                'segment': i,
                'reference': i + 1,
                'status': i == 0 ? 'partial' : 'supported',
                'qualifiersPreserved': true,
                'attributionCorrect': true,
                'detail': 'test finding',
              },
          ],
          'relations': [],
        },
      });
      expect(
        () => parseReviewVerdict(raw, 2, answer: answer, requireDetailed: true),
        throwsFormatException,
      );
    });
    test('malformed or contradictory verdict fails closed', () async {
      for (final bad in [
        'x',
        '{}',
        '{"approved":true,"issues":["bad"],"missingAxes":[]}',
        '{"approved":true,"issues":[],"missingAxes":[999]}',
        '{"approved":false,"issues":[],"missingAxes":[]}',
      ]) {
        final r = await run(judge: Judge(verdict: bad));
        expect(r.approved, isFalse, reason: bad);
        expect(r.stop, contains('تعذرت'));
      }
    });
    test(
      'upstream coverage failure cannot be repaired by a positive verdict',
      () async {
        final r = await run(covered: false);
        expect(r.approved, isFalse);
        expect(r.corrections, 0);
        expect(r.notes.join(), contains('تغطية'));
      },
    );
    test(
      'final answer must carry references for each evidenced axis',
      () async {
        final raw = jsonEncode({
          'segments': [
            {
              'kind': 'quote',
              'text': 'الزكاة فريضة مالية.',
              'refs': [1],
            },
          ],
        });
        final r = await run(raw: raw);
        expect(r.corrections, 1);
        expect(r.approved, isTrue);
      },
    );
    test('changed library stops before sending passages to reviewer', () async {
      final judge = Judge();
      final r = await run(judge: judge, unchanged: () async => false);
      expect(r.approved, isFalse);
      expect(judge.calls, 0);
      expect(r.check.failure!.code, SegmentFailureCode.corpusChanged);
    });
    test(
      'small review context preserves draft and makes no model call',
      () async {
        final judge = Judge();
        final r = await run(judge: judge, context: 512);
        expect(r.approved, isFalse);
        expect(judge.calls, 0);
        expect(r.raw, draft());
      },
    );
    test('cancelled verdict is saved and reused on explicit resume', () async {
      var cancelled = false;
      final judge = Judge(onCall: () => cancelled = true);
      await expectLater(
        run(judge: judge, cancelled: () => cancelled),
        throwsA(isA<AiCancelled>()),
      );
      judge.onCall = null;
      cancelled = false;
      final r = await run(judge: judge, resume: true);
      expect(r.approved, isTrue);
      expect(judge.calls, 1);
      expect(r.reused, 1);
    });
    test('changed checkpoint snapshot cannot reuse an old verdict', () async {
      final session = AnswerReviewSession(cps, {
        'policy': 'faithful',
      }, resume: true);
      await session.step('one', 'input', () async => 'old', () {});
      var calls = 0;
      final other = AnswerReviewSession(cps, {
        'policy': 'organized',
      }, resume: true);
      expect(
        await other.step('one', 'input', () async {
          calls++;
          return 'new';
        }, () {}),
        'new',
      );
      expect(calls, 1);
    });
    test('a distinct review assignment needs a model-bound adapter', () async {
      final specialist = ModelEntry(
        id: 'specialist',
        name: 'مراجع',
        origin: ModelOrigin.localFile,
        catalogId: 'special',
        engine: engineLlamaCpp,
        kind: ModelKind.llm,
        tasks: {ModelTask.review},
      );
      final registry = ModelRegistry()
          .add(readerModel())
          .add(specialist)
          .setDefault('specialist', ModelTask.review);
      final operation = resolveOperation(registry, OperationSettings());
      final primary = Judge(), reviewer = Judge();
      final unavailable = await run(operation: operation, judge: primary);
      expect(unavailable.approved, isFalse);
      expect(primary.calls, 0);
      final r = await run(
        operation: operation,
        adapters: {
          engineLlamaCpp: LlamaCppAdapter(primary),
          'model:specialist': LlamaCppAdapter(reviewer),
        },
      );
      expect(r.approved, isTrue);
      expect(reviewer.calls, 1);
      expect(primary.calls, 0);
    });
    test('single mode uses its one model for review', () async {
      final operation = resolveOperation(
        ModelRegistry().add(readerModel()),
        OperationSettings(
          mode: AiOperationMode.single,
          singleModelId: 'reader',
        ),
      );
      final judge = Judge();
      expect((await run(operation: operation, judge: judge)).approved, isTrue);
      expect(judge.calls, 1);
    });
    test('external review assignment sends no library text', () async {
      final registry = ModelRegistry().addExternalProvider(
        name: 'remote',
        providerRef: 'remote',
        tasks: {ModelTask.review},
      );
      // A failed manual assignment is refused before the adapter can see text.
      final operation = resolveOperation(
        registry,
        OperationSettings(
          mode: AiOperationMode.manual,
          manual: {ModelTask.review: registry.entries.single.id},
        ),
      );
      final judge = Judge();
      final r = await run(operation: operation, judge: judge);
      expect(r.approved, isFalse);
      expect(judge.calls, 0);
    });
    test(
      'enabled external reviewer still cannot receive library text',
      () async {
        final registry = ModelRegistry().add(
          ModelEntry(
            id: 'external-review',
            name: 'remote',
            origin: ModelOrigin.externalProvider,
            providerRef: 'remote',
            engine: engineExternal,
            kind: ModelKind.llm,
            tasks: {ModelTask.review},
            enabled: true,
          ),
        );
        final operation = resolveOperation(
          registry,
          OperationSettings(
            mode: AiOperationMode.manual,
            manual: {ModelTask.review: 'external-review'},
          ),
        );
        expect(operation.of(ModelTask.review).ok, isTrue);
        final judge = Judge();
        final r = await run(
          operation: operation,
          adapters: {engineExternal: LlamaCppAdapter(judge)},
        );
        expect(r.approved, isFalse);
        expect(judge.calls, 0);
      },
    );
    test(
      'positive model verdict cannot override weak lexical support or source attribution',
      () async {
        for (final kind in ['paraphrase', 'bridge']) {
          final raw = jsonEncode({
            'segments': [
              {
                'kind': kind,
                'text': kind == 'bridge'
                    ? 'قال المصدر إن هذا الاستنتاج صحيح'
                    : 'هاجرت الطيور فوق الأنهار البعيدة',
                'refs': [1, 2],
              },
            ],
          });
          final r = await run(
            raw: raw,
            config: const AnswerReviewConfig(maxCorrections: 0),
          );
          expect(r.approved, isFalse);
        }
      },
    );
    test('correction exception retains original draft and evidence', () async {
      final r = await run(
        judge: Judge(verdict: reject),
        correct: (_) async => throw StateError('offline'),
      );
      expect(r.approved, isFalse);
      expect(r.raw, draft());
      expect(r.check.answer!.segments.length, 2);
      expect(r.stop, contains('تعذر التصحيح'));
    });
  });

  group('service, chat, progress and cancellation', () {
    late Directory root;
    late LibraryDatabase library;
    late LocalAiStore store;
    setUp(() async {
      root = await Directory('.test-data').absolute.createTemp('review_');
      library = await LibraryDatabase.open(supportDirectory: root);
      store = LocalAiStore(library);
      await store.initialize();
      await seed(library);
      await store.ensureLexicalIndex();
    });
    tearDown(() async {
      store.closeSearch();
      await library.close();
      await root.delete(recursive: true);
    });
    String answer() => jsonEncode({
      'segments': [
        {
          'kind': 'quote',
          'text': 'الزكاة فريضة مالية مقدرة تجب في أموال مخصوصة',
          'refs': [1],
        },
        {
          'kind': 'inference',
          'text': 'الفرق في الإلزام',
          'refs': [1, 2, 3, 4, 5, 6],
        },
      ],
    });
    LocalAiService service(
      ReviewPipe ai, {
      PipelineProgress? progress,
      int corrections = 2,
      int automaticReturns = 0,
    }) => LocalAiService(
      store,
      ai,
      options: const AiOptions(profile: 'thorough'),
      readerSetup: () async => EvidenceReaderSetup(
        operation: localOp(),
        planQuestion: false,
        config: small,
      ),
      supplementary: const SupplementaryConfig(),
      synthesis: cfg2,
      progress: progress,
      review: AnswerReviewConfig(maxCorrections: corrections),
      automaticReturnLimit: automaticReturns,
    );

    test(
      'normal service waits for review; initial draft is not streamed',
      () async {
        final ai = ReviewPipe(finalText: answer());
        final p = PipelineProgress()..start('reasoning');
        final pieces = <String>[];
        final r = await service(
          ai,
          progress: p,
        ).answer(qc, mode: 'reasoning', onText: pieces.add);
        expect(r.state, AnswerState.complete, reason: r.text);
        expect(ai.reviews, 1);
        expect(pieces, isEmpty);
        expect(p.stateOf(StageId.review), StageState.done);
        expect(p.stateOf(StageId.result), StageState.done);
      },
    );
    test('one automatic directed retry stays in the task and reuses upstream checkpoints', () async {
      final ai=ReviewPipe(finalText:answer(),verdict:reject);
      ai.onReview=() {if(ai.reviews>1)ai.verdict=approve;};
      final svc=service(ai,corrections:0,automaticReturns:1);
      final r=await svc.answer(qc,mode:'reasoning',executionIdentity:'directed-return-fixture');
      expect(r.state,AnswerState.complete,reason:r.text);
      expect(ai.reviews,2);
      final report=await svc.exportExecution(includeArtifacts:true);
      final task=report['task'] as Map;
      expect(task['attempt'],2);
      final events=(report['events'] as List).cast<Map>();
      expect(events.where((e)=>e['type']=='automatic_return_started').length,1);
      expect(events.any((e)=>e['attempt']==2&&e['type']=='checkpoint_reused'&&e['stage']=='search'),isTrue);
      expect((report['artifactHistory'] as List).any((row)=>(row as Map)['stage']=='result'),isTrue);
    });

    test('automatic directed retry limit preserves rejection if review still fails', () async {
      final ai=ReviewPipe(finalText:answer(),verdict:reject);
      final svc=service(ai,corrections:0,automaticReturns:1);
      final r=await svc.answer(qc,mode:'reasoning',executionIdentity:'directed-return-rejected-fixture');
      expect(r.state.approved,isFalse);
      expect(ai.reviews,2);
      final report=await svc.exportExecution(includeArtifacts:true);
      expect((report['task'] as Map)['attempt'],2);
    });

    test(
      'failed review is stored as unapproved with sources and excluded from assistant history',
      () async {
        final ai = ReviewPipe(finalText: answer(), verdict: reject);
        final svc = service(ai, corrections: 0);
        await LocalAiChat(store, svc).send(qc, mode: 'analysis');
        final rows = await library.db.query('ai_messages', orderBy: 'id');
        expect(rows.last['role'], 'assistant_partial');
        expect(LocalAiService.messageSources(rows.last['sources']), isNotEmpty);
        expect(svc.lastReply!.state, AnswerState.partial);
        expect(svc.lastReview!.approved, isFalse);
      },
    );
    test('service fixes fabricated quote before persistence', () async {
      final ai = ReviewPipe(
        finalText: '{"segments":[{"kind":"quote","text":"مختلق","refs":[1]}]}',
        correction: answer(),
      );
      final svc = service(ai);
      await LocalAiChat(store, svc).send(qc, mode: 'reasoning');
      expect(ai.repairs, 1, reason: svc.lastReply!.text);
      expect(svc.lastReply!.state, AnswerState.complete);
      final rows = await library.db.query('ai_messages', orderBy: 'id');
      expect(rows.last['role'], 'assistant');
      expect(rows.last['content'].toString(), isNot(contains('مختلق')));
    });
    test(
      'cancel and resume service reuses draft and completed verdict',
      () async {
        final ai = ReviewPipe(finalText: answer());
        final svc = service(ai);
        ai.onReview = svc.cancel;
        await expectLater(
          svc.answer(qc, mode: 'analysis'),
          throwsA(isA<AiCancelled>()),
        );
        final run = svc.lastReading!.runId;
        expect(ai.finals, 1);
        ai.onReview = null;
        final r = await svc.answer(qc, mode: 'analysis', resumeReadingRun: run);
        expect(r.state, AnswerState.complete, reason: r.text);
        expect(ai.finals, 1);
        expect(ai.reviews, 1);
        expect(svc.lastReview!.reused, greaterThanOrEqualTo(2));
      },
    );
    test(
      'chat resumption keeps the original preceding context and draft',
      () async {
        final ai = ReviewPipe(finalText: answer());
        final svc = service(ai);
        final chat = LocalAiChat(store, svc);
        int? session;
        ai.onReview = chat.cancel;
        await expectLater(
          chat.send(qc, mode: 'analysis', onAccepted: (id) => session = id),
          throwsA(isA<AiCancelled>()),
        );
        final run = svc.lastReading!.runId;
        ai.onReview = null;
        await chat.send(
          qc,
          mode: 'analysis',
          session: session,
          resumeReadingRun: run,
        );
        expect(ai.finals, 1);
        expect(ai.reviews, 1);
        expect(svc.lastReply!.state, AnswerState.complete);
      },
    );
  });

  group('specialist model handoff with verified fixture files', () {
    late Directory root;
    late LocalAiEngine primary;
    late AiInferenceCoordinator coordinator;
    late AiGenericChatBinding first, second;
    final launched = <String>[];
    setUp(() async {
      root = await Directory('.test-data').absolute.createTemp('review_model_');
      Future<AiGenericChatBinding> bind(String name) async {
        final file = await File(
          '${root.path}/$name.gguf',
        ).writeAsString('GGUF-$name');
        final identity = await hashModelWeights([
          file.path,
        ], control: WeightHashControl());
        return AiGenericChatBinding.create(
          paths: [file.path],
          identity: identity,
          registryId: name,
        );
      }

      first = await bind('first');
      second = await bind('second');
      final bin = await Directory(
        '${root.path}/engine-modern/cpu',
      ).create(recursive: true);
      await File(
        '${bin.path}/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
      ).writeAsString('fixture-engine');
      coordinator = AiInferenceCoordinator();
      launched.clear();
      primary = LocalAiEngine(
        directory: root,
        applicationRoot: root.path,
        acceleration: 'cpu',
        genericChatBinding: first,
        options: const AiOptions(chatModel: 'generic'),
        inferenceCoordinator: coordinator,
        launchProcess: (path, args, cwd, env) async {
          launched.add(args[args.indexOf('--model') + 1]);
          throw StateError('fixture stops at process launch');
        },
      );
    });
    tearDown(() async {
      await primary.stop();
      await root.delete(recursive: true);
    });
    test(
      'specialist binds distinct weights and primary stays usable with its original runtime pin',
      () async {
        await primary.prepareChatRuntime(includeRetrieval: false);
        final messages = [
          {'role': 'user', 'content': 'سؤال'},
        ];
        await expectLater(
          primary.withReviewModel(
            second,
            (engine) => engine.complete(messages),
          ),
          throwsA(isA<AiEngineLoadFailure>()),
        );
        expect(launched, contains(second.firstPath));
        expect(coordinator.activeEngine, AiInferenceEngine.llamaCpp);
        await primary.validateChatRuntime();
        await expectLater(
          primary.complete(messages),
          throwsA(isA<AiEngineLoadFailure>()),
        );
        expect(launched, contains(first.firstPath));
        await primary.validateChatRuntime();
      },
    );
    test(
      'cancellation during handoff releases the temporary model and preserves cancellation',
      () async {
        await primary.prepareChatRuntime(includeRetrieval: false);
        await expectLater(
          primary.withReviewModel(second, (_) async {
            primary.cancel();
            return 'unused';
          }),
          throwsA(isA<AiCancelled>()),
        );
        primary.releaseChatRuntime();
        expect(coordinator.activeEngine, isNull);
      },
    );
    test(
      'catalog reviewer factory binds the assigned verified weights through the shared handoff',
      () async {
        sqfliteFfiInit();
        final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
        try {
          await db.execute(
            'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)',
          );
          await ModelCatalogStore(db).save(
            ModelCatalog(
              models: [
                CatalogModel(
                  id: 'c-specialist',
                  paths: second.paths,
                  bytes: second.totalBytes,
                  expectedParts: 1,
                  metadata: const {},
                  warnings: const [],
                  identity: second.identity,
                ),
              ],
            ),
          );
          final entry = ModelEntry(
            id: 'specialist',
            name: 'مراجع متخصص',
            origin: ModelOrigin.localFile,
            catalogId: 'c-specialist',
            weightId: second.identity.id,
            engine: engineLlamaCpp,
            kind: ModelKind.llm,
            tasks: {ModelTask.review},
          );
          await primary.prepareChatRuntime(includeRetrieval: false);
          final adapter = await createLocalReviewer(db, primary, entry);
          expect(adapter.selectsModel, isTrue);
          await expectLater(
            adapter.generate(
              GenerationRequest([
                {'role': 'user', 'content': 'مراجعة'},
              ], kind: GenerationKind.analysis),
            ),
            throwsA(isA<AiEngineLoadFailure>()),
          );
          expect(launched, contains(second.firstPath));
          await primary.validateChatRuntime();
          expect(coordinator.activeEngine, AiInferenceEngine.llamaCpp);
          await adapter.stop();
        } finally {
          await db.close();
        }
      },
    );
  });
}
