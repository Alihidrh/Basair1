import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_chat.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'package:albaynat_true_rebuild/ai_supplementary_search.dart';
import 'package:albaynat_true_rebuild/ai_answer_segments.dart';
import 'package:albaynat_true_rebuild/ai_evidence_reader.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart';
import 'package:albaynat_true_rebuild/ai_library_language.dart';
import 'package:albaynat_true_rebuild/ai_evidence_identity.dart';
import 'ai_answer_review_test.dart' show ReviewPipe;
import 'ai_evidence_reader_test.dart' show localOp;
import 'ai_supplementary_search_test.dart' show seed, qc, small;
import 'ai_synthesis_test.dart' show cfg2;

String goodAnswer({String inference = 'الفرق في الإلزام'}) => jsonEncode({
  'segments': [
    {
      'kind': 'quote',
      'text': 'الزكاة فريضة مالية مقدرة تجب في أموال مخصوصة',
      'refs': [1],
    },
    {
      'kind': 'inference',
      'text': inference,
      'refs': [1, 2, 3, 4, 5, 6],
    },
  ],
});

class ControlledReview extends ReviewPipe {
  ControlledReview({
    this.status = 'supported',
    this.qualifiers = true,
    this.attribution = true,
    this.conflict = false,
    this.fail = false,
    super.correction,
    super.onReview,
  }) : super(finalText: goodAnswer());
  String status;
  bool qualifiers, attribution, conflict, fail;
  @override
  Future<String> completeAnalysis(
    List<Map<String, String>> messages, {
    int maxTokens = 1024,
    void Function(String)? onText,
  }) async {
    if (messages.last['content']!.contains('<answer_review_data>') && fail) {
      throw StateError('synthetic review engine unavailable');
    }
    final raw = await super.completeAnalysis(
      messages,
      maxTokens: maxTokens,
      onText: onText,
    );
    if (!messages.last['content']!.contains('<answer_review_data>') ||
        !messages.last['content']!.contains('reviewContract')) {
      return raw;
    }
    final value = jsonDecode(raw) as Map<String, dynamic>;
    final assessment = value['assessment'] as Map;
    final supports = assessment['supports'] as List;
    final row = supports.last as Map;
    row['status'] = status;
    row['qualifiersPreserved'] = qualifiers;
    row['attributionCorrect'] = attribution;
    if (conflict) {
      final relation = (assessment['relations'] as List).first as Map;
      relation['type'] = 'conflicting';
      relation['handled'] = false;
    }
    // A negative finding must carry a negative overall verdict.
    // Inconsistent verdicts are tested separately.
    if (status != 'supported' || !qualifiers || !attribution || conflict) {
      value['approved'] = false;
    }
    return jsonEncode(value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late LibraryDatabase library;
  late LocalAiStore store;
  setUp(() async {
    root = await Directory(
      '.test-data',
    ).absolute.createTemp('semantic_integration_');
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
  LocalAiService service(
    ControlledReview ai, {
    int corrections = 0,
    PipelineProgress? progress,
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
  );
  test(
    'full review persists exact sources, typed segment assessment and export without claiming semantic certification',
    () async {
      final ai = ControlledReview(), svc = service(ControlledReview());
      await LocalAiChat(store, svc).send(qc, mode: 'reasoning');
      expect(
        svc.lastReply!.state,
        AnswerState.complete,
        reason: svc.lastReply!.text,
      );
      final snapshot = await store.chatSnapshot(
        (await store.sessions()).first['id'] as int,
      );
      final row = snapshot.messages.last;
      expect(row['role'], 'assistant');
      final structured = StructuredAnswer.decode(row['structured'])!;
      expect(structured.assessment!['semanticFidelityCertified'], false);
      expect(
        structured.segments.every(
          (s) => s.refs.every(
            (r) =>
                r.segmentId != null &&
                r.bodySha256 != null &&
                r.libraryId != null,
          ),
        ),
        true,
      );
      final exported = await svc.exportExecution(includeArtifacts: true);
      expect(jsonEncode(exported), contains('basair-semantic-review/1'));
      expect(
        ai.reviews,
        0,
      ); // No hidden independent evaluation or parallel model.
    },
  );
  for (final status in ['unsupported', 'partial', 'uncertain']) {
    test(
      '$status support cannot be approved or stored as an assistant answer',
      () async {
        final svc = service(ControlledReview(status: status));
        await LocalAiChat(store, svc).send(qc, mode: 'reasoning');
        expect(svc.lastReply!.state.approved, false);
        expect(svc.lastReview!.approved, false);
        final snapshot = await store.chatSnapshot(
          (await store.sessions()).first['id'] as int,
        );
        expect(snapshot.messages.last['role'], 'assistant_partial');
        expect(svc.lastReply!.sources, isNotEmpty);
        expect(svc.lastReply!.structured!.segments, isEmpty);
        expect(svc.lastReview!.check.answer!.segments, isNotEmpty);
        final events = svc.executionReport['events'] as List;
        expect(
          jsonEncode(events),
          contains(
            status == 'partial'
                ? 'partialSupport'
                : status == 'unsupported'
                ? 'unsupportedCitation'
                : 'semanticUncertain',
          ),
        );
      },
    );
  }
  test(
    'lost qualifiers, wrong attribution and unresolved conflict identify target stages',
    () async {
      for (final tuple in [
        (ControlledReview(qualifiers: false), 'qualifierLost', 'answer'),
        (ControlledReview(attribution: false), 'attributionMismatch', 'answer'),
        (ControlledReview(conflict: true), 'unresolvedConflict', 'synthesis'),
      ]) {
        final svc = service(tuple.$1);
        final reply = await svc.answer(qc, mode: 'reasoning');
        expect(reply.state.approved, false);
        final data = jsonEncode(svc.executionReport);
        expect(data, contains(tuple.$2));
        expect(data, contains('"returnTarget":"${tuple.$3}"'));
      }
    },
  );
  test('review engine failure keeps evidence and never approves', () async {
    final svc = service(ControlledReview(fail: true));
    final reply = await svc.answer(qc, mode: 'reasoning');
    expect(reply.state.approved, false);
    expect(reply.sources, isNotEmpty);
    expect(jsonEncode(svc.executionReport), contains('review_failed'));
  });
  test(
    'an effective policy change during review blocks final approval; an unrelated change does not',
    () async {
      for (final relevant in [false, true]) {
        final ai = ControlledReview();
        final svc = service(ai);
        ai.onReview = () async {
          final ls = LibraryLanguageStore(library.db),
              old = await LibraryLanguageStore(library.db).load();
          await ls.save(
            LibraryLanguagePolicy(
              terms: [
                LibraryTerm(
                  id: 'edit-${old.version}',
                  preferred: relevant ? 'اصطلاح معتمد جديد' : 'اصطلاح زراعي',
                  discouraged: [relevant ? 'الإلزام' : 'نبتة زراعية'],
                ),
              ],
            ),
            expectedVersion: old.version,
          );
        };
        final reply = await svc.answer(qc, mode: 'reasoning');
        expect(reply.state.approved, !relevant, reason: reply.text);
        if (relevant) {
          expect(
            reply.structured!.failure!.code,
            SegmentFailureCode.languagePolicy,
          );
          expect(svc.lastReview!.approved, false);
        }
      }
    },
  );
  test(
    'cancelled detailed review resumes completed verdict without repeating valid reader or model work',
    () async {
      final ai = ControlledReview();
      final svc = service(ai);
      ai.onReview = () => svc.cancel();
      await expectLater(
        svc.answer(qc, mode: 'reasoning'),
        throwsA(isA<AiCancelled>()),
      );
      final run = svc.lastReading!.runId;
      final readCalls = ai.researchCalls;
      ai.onReview = null;
      final reply = await svc.answer(
        qc,
        mode: 'reasoning',
        resumeReadingRun: run,
      );
      expect(reply.state.approved, true, reason: reply.text);
      expect(ai.reviews, 1);
      expect(ai.researchCalls, readCalls);
    },
  );
  test(
    'owner glossary violations request correction without touching matched quotations',
    () async {
      final ls = LibraryLanguageStore(library.db);
      final policy = await ls.save(
        LibraryLanguagePolicy(
          terms: [
            LibraryTerm(
              id: 'approved',
              preferred: 'الفريضة والتطوع',
              discouraged: ['الإلزام'],
            ),
          ],
        ),
        expectedVersion: 0,
      );
      final ai = ControlledReview(
        correction: goodAnswer(inference: 'التمييز بين الفريضة والتطوع'),
      );
      final svc = service(ai, corrections: 2);
      final reply = await svc.answer(qc, mode: 'reasoning');
      expect(reply.state.approved, true, reason: reply.text);
      expect(svc.lastReview!.corrections, 1);
      expect(reply.structured!.segments.first.quoteMatched, true);
      expect(
        reply.structured!.segments.first.text,
        'الزكاة فريضة مالية مقدرة تجب في أموال مخصوصة',
      );
      expect(
        reply.structured!.assessment!['languagePolicyVersion'],
        policy.version,
      );
      expect(jsonEncode(svc.executionReport), contains('languagePolicy'));
    },
  );
  test(
    'references survive closing and reopening the actual SQLite library',
    () async {
      final svc = service(ControlledReview());
      int? session;
      await LocalAiChat(
        store,
        svc,
      ).send(qc, mode: 'reasoning', onAccepted: (id) => session = id);
      final old = svc.lastReply!.structured!.segments.first.refs.first;
      store.closeSearch();
      await library.close();
      library = await LibraryDatabase.open(supportDirectory: root);
      store = LocalAiStore(library);
      await store.initialize();
      final message = (await store.messages(session!)).last;
      final restored = StructuredAnswer.decode(message['structured'])!;
      final sources = LocalAiService.messageSources(message['sources']);
      final ref = restored.segments.first.refs.first;
      expect(ref.segmentId, old.segmentId);
      expect(ref.bodySha256, old.bodySha256);
      expect(ref.libraryId, old.libraryId);
      final target = ref.resolve(sources);
      expect(
        (await EvidenceIdentityStore(library.db).resolve(target)).usable,
        true,
      );
      expect(
        target.body.substring(ref.quoteStart!, ref.quoteEnd!),
        restored.segments.first.text,
      );
    },
  );
  test(
    'a structured research answer without semantic review remains partial',
    () async {
      final ai = ControlledReview();
      final svc = LocalAiService(
        store,
        ai,
        options: const AiOptions(profile: 'thorough'),
        structuredAnswers: true,
        readerSetup: () async => EvidenceReaderSetup(
          operation: localOp(),
          planQuestion: false,
          config: small,
        ),
        synthesis: cfg2,
        supplementary: const SupplementaryConfig(),
      );
      final reply = await svc.answer(qc, mode: 'reasoning');
      expect(reply.state.approved, false);
      expect(reply.structured!.documented, true);
      expect(
        jsonEncode(svc.executionReport),
        contains('semantic_review_missing'),
      );
    },
  );
  test(
    'an unrelated glossary revision reuses the completed verdict and records its original policy version',
    () async {
      final ai = ControlledReview();
      final svc = service(ai);
      ai.onReview = () => svc.cancel();
      await expectLater(
        svc.answer(qc, mode: 'reasoning'),
        throwsA(isA<AiCancelled>()),
      );
      final run = svc.lastReading!.runId;
      final reads = ai.researchCalls;
      final store = LibraryLanguageStore(library.db);
      final policy = await store.save(
        LibraryLanguagePolicy(
          terms: [
            LibraryTerm(
              id: 'unrelated',
              preferred: 'مصطلح زراعي',
              discouraged: ['مفردة زراعية'],
            ),
          ],
        ),
        expectedVersion: 0,
      );
      ai.onReview = null;
      final reply = await svc.answer(
        qc,
        mode: 'reasoning',
        resumeReadingRun: run,
      );
      expect(reply.state.approved, true, reason: reply.text);
      expect(ai.reviews, 1);
      expect(ai.researchCalls, reads);
      expect(reply.structured!.assessment!['reviewPolicyVersion'], 0);
      expect(
        reply.structured!.assessment!['activeLanguagePolicyVersion'],
        policy.version,
      );
    },
  );
}
