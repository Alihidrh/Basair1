// Source/simulated execution tests, not real model quality measurements.
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_execution.dart';
import 'package:albaynat_true_rebuild/ai_execution_event.dart';
import 'package:albaynat_true_rebuild/ai_answer_review.dart';
import 'package:albaynat_true_rebuild/ai_synthesis.dart';
import 'package:albaynat_true_rebuild/ai_pipeline_progress.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late ExecutionStore store;
  setUp(() async {
    sqfliteFfiInit();
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    store = ExecutionStore(db);
  });
  tearDown(() async {
    await db.close();
  });
  Future<String> step(
    TaskCoordinator c,
    StageId s,
    String value, {
    Object? input = 'same',
    void Function()? called,
  }) => c.run(
    s,
    input: input,
    action: () async {
      called?.call();
      return value;
    },
    encode: (v) => v,
    decode: (v) => v as String,
  );
  Future<TaskCoordinator> start({
    String? resume,
    Object input = 'question',
    String mode = 'free',
    void Function()? check,
  }) async {
    final c = TaskCoordinator(store, PipelineProgress(), checkCancelled: check);
    await c.open(
      input: input,
      plan: ExecutionPlan.forMode(mode),
      resumeId: resume,
    );
    return c;
  }

  test(
    'correction checkpoint retains an engine-reported generation limit on reuse',
    () async {
      final checkpoints = SynthesisCheckpoints(db);
      var calls = 0;
      Map<String, dynamic>? metadata;
      final first = AnswerReviewSession(
        checkpoints,
        {'fixture': 'generation-limit'},
        resume: false,
        observe: (_) => {'finishReason': 'length'},
      );
      await first.step('correction-1', 'same input', () async {
        calls++;
        return '{"segments":[]}';
      }, () {});
      final second = AnswerReviewSession(
        checkpoints,
        {'fixture': 'generation-limit'},
        resume: true,
        observe: (_) => {},
        onReuse: (_, value) async {
          metadata = value;
        },
      );
      await second.step('correction-1', 'same input', () async {
        calls++;
        return 'unexpected';
      }, () {});
      expect(calls, 1);
      expect(metadata!['finishReason'], 'length');
    },
  );
  test('a superseded attempt cannot overwrite results or task state', () async {
    final first = await start();
    await step(first, StageId.answer, 'first');
    final next = await start(resume: first.id);
    await expectLater(
      step(first, StageId.answer, 'late result'),
      throwsStateError,
    );
    await next.finish('complete');
    await first.finish('failed');
    expect((await store.task(first.id))!['state'], 'complete');
    expect(
      (await store.artifact(first.id, StageId.answer))!['output'],
      '"first"',
    );
  });
  test('canonical inputs do not depend on map insertion order', () {
    expect(
      executionHash({
        'a': 1,
        'b': {'x': 2, 'y': 3},
      }),
      executionHash({
        'b': {'y': 3, 'x': 2},
        'a': 1,
      }),
    );
    expect(executionHash(['a', 'b']), isNot(executionHash(['b', 'a'])));
  });
  test(
    'plans select stages by question mode and expose dependencies/roles',
    () {
      expect(ExecutionPlan.forMode('free').nodes.map((n) => n.stage), [
        StageId.answer,
        StageId.result,
      ]);
      expect(ExecutionPlan.forMode('semantic').nodes.map((n) => n.stage), [
        StageId.search,
        StageId.result,
      ]);
      final plan = ExecutionPlan.forMode('analysis');
      expect(plan.nodes.map((n) => n.stage), StageId.values);
      expect(
        plan.affectedBy(StageId.synthesis),
        containsAll([
          StageId.synthesis,
          StageId.answer,
          StageId.review,
          StageId.correct,
          StageId.verify,
          StageId.result,
        ]),
      );
      expect(
        plan.affectedBy(StageId.synthesis),
        isNot(contains(StageId.search)),
      );
    },
  );
  test(
    'success persists, resumes without executing, remains unapproved until verification',
    () async {
      var calls = 0;
      final first = await start();
      expect(
        await step(first, StageId.answer, 'raw draft', called: () => calls++),
        'raw draft',
      );
      await first.finish('cancelled');
      final resumed = await start(resume: first.id);
      expect(
        await step(
          resumed,
          StageId.answer,
          'must not generate',
          called: () => calls++,
        ),
        'raw draft',
      );
      expect(calls, 1);
      expect(resumed.attempt, 2);
      expect(
        resumed.progress.events
            .where((e) => e.type == 'checkpoint_reused')
            .single
            .data['actualModel'],
        isNull,
      );
      await resumed.finish('undocumented');
      final report = await store.export(first.id, includeArtifacts: true);
      expect((report['task'] as Map)['state'], 'undocumented');
      expect(
        (report['events'] as List).map((e) => (e as Map)['attempt']).toSet(),
        {1, 2},
      );
      expect(report['semanticFidelityCertified'], false);
    },
  );
  test(
    'changed inputs/revision/role/runtime or plan reject resume without erasing data',
    () async {
      final first = await start(
        input: {
          'question': 'q',
          'revision': 1,
          'role': 'one',
          'runtime': 'hash1',
        },
      );
      await step(first, StageId.answer, 'preserved');
      await first.finish('cancelled');
      for (final input in [
        {'question': 'other', 'revision': 1, 'role': 'one', 'runtime': 'hash1'},
        {'question': 'q', 'revision': 2, 'role': 'one', 'runtime': 'hash1'},
        {'question': 'q', 'revision': 1, 'role': 'two', 'runtime': 'hash1'},
        {'question': 'q', 'revision': 1, 'role': 'one', 'runtime': 'hash2'},
      ]) {
        await expectLater(
          start(resume: first.id, input: input),
          throwsA(isA<ExecutionInputChanged>()),
        );
      }
      await expectLater(
        start(
          resume: first.id,
          input: {
            'question': 'q',
            'revision': 1,
            'role': 'one',
            'runtime': 'hash1',
          },
          mode: 'analysis',
        ),
        throwsA(isA<ExecutionInputChanged>()),
      );
      expect(
        (await store.artifact(first.id, StageId.answer))!['output'],
        '"preserved"',
      );
    },
  );
  test(
    'stage dependencies prevent execution before prerequisites complete',
    () async {
      final c = await start(mode: 'analysis');
      await expectLater(step(c, StageId.read, 'bad'), throwsStateError);
      expect(await store.artifact(c.id, StageId.read), isNull);
      await c.finish('failed');
    },
  );
  test(
    'failure identifies responsible stage and is not a reusable result',
    () async {
      final c = await start();
      await expectLater(
        c.run<String>(
          StageId.answer,
          input: 1,
          action: () async => throw StateError('HTTP 500'),
          encode: (v) => v,
          decode: (v) => v as String,
        ),
        throwsStateError,
      );
      expect(c.progress.stateOf(StageId.answer), StageState.failed);
      await c.finish('failed');
      final restored = await start(resume: c.id);
      expect(await step(restored, StageId.answer, 'retry', input: 1), 'retry');
      await restored.finish('complete');
      final events = (await store.export(c.id))['events'] as List;
      expect(
        events.any(
          (e) => e['type'] == 'validation_failed' && e['stage'] == 'answer',
        ),
        true,
      );
    },
  );
  test(
    'cancellation preserves finished stages and retries unfinished output',
    () async {
      var cancel = false;
      final c = await start(
        check: () {
          if (cancel) throw AiCancelled();
        },
      );
      cancel = true;
      await expectLater(
        step(c, StageId.answer, 'not saved'),
        throwsA(isA<AiCancelled>()),
      );
      expect(await store.artifact(c.id, StageId.answer), isNull);
      await c.finish('cancelled');
      final restored = await start(resume: c.id);
      expect(await step(restored, StageId.answer, 'valid'), 'valid');
      await restored.finish('complete');
    },
  );
  test(
    'directed return invalidates target/dependents, preserves earlier products and events',
    () async {
      final c = await start(mode: 'analysis');
      for (final stage in StageId.values.take(7)) {
        await step(c, stage, stage.name);
      }
      await c.returnTo(
        const ExecutionReturn(
          StageId.synthesis,
          'missing_axis',
          segment: 2,
          reference: 4,
          detail: 'راجع حكم القيد',
          sourceIdentity: {'segmentId': 45,'bodySha256':'fixture'},
        ),
      );
      expect(await store.artifact(c.id, StageId.search), isNotNull);
      expect(await store.artifact(c.id, StageId.synthesis), isNull);
      expect(await store.artifact(c.id, StageId.answer), isNull);
      final e = c.progress.events.lastWhere((e) => e.type == 'directed_return');
      expect(e.data['reference'], 4);
      await c.finish('partial');
      expect(await store.lastReturnTarget(c.id), StageId.synthesis);
      final resumed=await start(resume:c.id,mode:'analysis');
      expect(resumed.returnTarget,StageId.synthesis);
      expect(resumed.previousReturn!.detail,'راجع حكم القيد');
      expect(resumed.previousReturn!.sourceIdentity!['segmentId'],45);
      expect(resumed.requestedReturn,isNull);
      expect(resumed.previousReturn!.mayRetryAutomatically,isTrue);
      expect(const ExecutionReturn(StageId.search,'corpusChanged').mayRetryAutomatically,isFalse);
      expect(await store.artifact(c.id,StageId.read),isNotNull);
      expect(await store.artifact(c.id,StageId.answer),isNull);
      await resumed.finish('partial');
    },
  );
  test(
    'tampered checkpoint fails closed rather than regenerating an approval',
    () async {
      final c = await start();
      await step(c, StageId.answer, 'draft');
      await c.finish('cancelled');
      await db.update(
        'ai_execution_artifacts',
        {'output': '"tampered"'},
        where: 'task_id=?',
        whereArgs: [c.id],
      );
      final resumed = await start(resume: c.id);
      await expectLater(step(resumed, StageId.answer, 'new'), throwsStateError);
      await resumed.finish('failed');
    },
  );
  test(
    'time includes review/correction and event snapshots keep null actual observations',
    () async {
      final p = PipelineProgress();
      p.attachTask('timed', 1);
      p.start('analysis');
      p.requested(StageId.answer, {'modelId': 'planned-only'});
      p.begin(StageId.answer);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      p.end(StageId.answer, StageState.done);
      p.begin(StageId.review);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      p.end(StageId.review, StageState.partial);
      p.begin(StageId.correct);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      p.end(StageId.correct, StageState.done);
      p.begin(StageId.verify);
      p.failure(
        StageId.verify,
        'quoteMismatch',
        'not source',
        segment: 1,
        reference: 2,
        target: StageId.answer,
      );
      p.end(StageId.verify, StageState.failed);
      p.finishRun(sources: 2, state: AnswerState.undocumented);
      expect(p.elapsedMilliseconds, greaterThanOrEqualTo(15));
      expect(
        p.events
            .singleWhere((e) => e.type == 'role_assigned')
            .data['actualModel'],
        null,
      );
      final error = p.events.singleWhere((e) => e.type == 'validation_failed');
      expect(error.data['segmentIndex'], 1);
      expect(error.data['reference'], 2);
      expect(p.stage(StageId.review)!.elapsedMs, greaterThanOrEqualTo(5));
      final round = ExecutionEvent.fromJson(
        jsonDecode(error.encode()) as Map<String, dynamic>,
      );
      expect(round.data, error.data);
      p.detachTask();
    },
  );
}
