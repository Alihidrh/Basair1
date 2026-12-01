import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart'
    show
        AiInferenceCoordinator,
        AiInferenceEngine,
        AiInferenceLease,
        OllamaInferenceRequest,
        OllamaRequestTarget,
        OllamaTextSubmission,
        OllamaTextPermit;
import 'package:albaynat_true_rebuild/ai_environment_page.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_journal.dart';
import 'package:albaynat_true_rebuild/ollama_dispatch_recovery_gate.dart';
import 'package:albaynat_true_rebuild/ollama_weights_binding.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart'
    show WeightCancelled, WeightHashControl;
import 'package:albaynat_true_rebuild/original_theme.dart';

Map<String, dynamic> model([String name = 'basair-qwen']) => {
  'name': name,
  'size': 5000000000,
  'digest': 'a' * 64,
  'details': {
    'format': 'gguf',
    'family': 'qwen2',
    'parameter_size': '8B',
    'quantization_level': 'Q4_K_M',
  },
};
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late AiEnvironmentStore store;
  HttpServer? server;
  setUp(() async {
    HttpOverrides.global = null; // Real loopback HTTP, not Flutter's 400 stub.
    sqfliteFfiInit();
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)',
    );
    await db.insert('local_meta', {
      'key': 'ai_performance',
      'value': 'unchanged',
    });
    store = AiEnvironmentStore(db);
  });
  tearDown(() async {
    await server?.close(force: true);
    server = null;
    await db.close();
  });
  Future<String> serve(FutureOr<void> Function(HttpRequest) handler) async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server!.listen((r) async {
      await handler(r);
    });
    return 'http://127.0.0.1:${server!.port}';
  }

  void json(HttpRequest r, Object value) {
    r.response.headers.contentType = ContentType.json;
    r.response.write(jsonEncode(value));
    unawaited(r.response.close());
  }

  group('one-request text permission dialog', () {
    ({
      AiInferenceLease lease,
      OllamaInferenceRequest request,
      OllamaTextSubmission body,
    })
    fresh({String prompt = 'PRIVATE QUESTION'}) {
      final target = OllamaRequestTarget.capture(
        AiEnvironment(endpoint: 'http://example.invalid:1234').encode(),
      );
      final lease = AiInferenceCoordinator().acquire(AiInferenceEngine.ollama);
      final request = lease.prepareOllamaRequest('ui-model', target: target);
      return (
        lease: lease,
        request: request,
        body: request.prepareTextSubmission(
          prompt: prompt,
          system: 'PRIVATE SYSTEM',
        ),
      );
    }

    Future<void> open(
      WidgetTester tester,
      OllamaTextSubmission body,
      void Function(Future<OllamaTextPermit?>) receive,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: originalTheme(night: true),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                key: const Key('open-review'),
                onPressed: () =>
                    receive(reviewOllamaTextSubmission(context, body)),
                child: const Text('review'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('open-review')));
      await tester.pumpAndSettle();
    }

    testWidgets(
      'shows exact destination and disabled approval; declining never dispatches or writes settings',
      (tester) async {
        final before = await tester.runAsync(() => db.query('local_meta'));
        final f = fresh();
        Future<OllamaTextPermit?>? task;
        await open(tester, f.body, (value) => task = value);
        expect(
          find.textContaining('http://example.invalid:1234/api/generate'),
          findsOneWidget,
        );
        expect(find.textContaining('PRIVATE QUESTION'), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('ollama-text-approve')),
              )
              .onPressed,
          isNull,
        );
        await tester.tap(find.byKey(const Key('ollama-text-decline')));
        await tester.pumpAndSettle();
        expect(await task, isNull);
        expect(f.lease.ollamaMayBeResident, isFalse);
        expect(() => f.body.confirmForDispatch(), throwsStateError);
        expect(await tester.runAsync(() => db.query('local_meta')), before);
        expect(tester.takeException(), isNull);
      },
    );
    testWidgets(
      'explicit acknowledgement returns one request-owned permission but sends nothing',
      (tester) async {
        final f = fresh();
        Future<OllamaTextPermit?>? task;
        await open(tester, f.body, (value) => task = value);
        final ack = find.byKey(const Key('ollama-text-acknowledge'));
        await tester.ensureVisible(ack);
        await tester.tap(ack);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('ollama-text-approve')));
        await tester.pumpAndSettle();
        final permit = await task;
        expect(permit, isNotNull);
        expect(permit!.usable, isTrue);
        expect(f.lease.ollamaMayBeResident, isFalse);
        expect(f.lease.hasPendingOllamaRequest, isTrue);
        f.request.abandonBeforeDispatch();
        expect(permit.usable, isFalse);
        f.lease.release();
        expect(tester.takeException(), isNull);
      },
    );
    testWidgets('dismissing the dialog is denial, not durable consent', (
      tester,
    ) async {
      final f = fresh();
      Future<OllamaTextPermit?>? task;
      await open(tester, f.body, (value) => task = value);
      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();
      expect(await task, isNull);
      expect(() => f.body.confirmForDispatch(), throwsStateError);
      expect(f.lease.ollamaMayBeResident, isFalse);
    });
    testWidgets('removed review owner cannot receive a late approval', (
      tester,
    ) async {
      final f = fresh();
      final visible = ValueNotifier<bool>(true);
      addTearDown(visible.dispose);
      Future<OllamaTextPermit?>? task;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: visible,
              builder: (_, shown, child) => shown
                  ? Builder(
                      builder: (context) => TextButton(
                        key: const Key('open-detachable-review'),
                        onPressed: () =>
                            task = reviewOllamaTextSubmission(context, f.body),
                        child: const Text('review'),
                      ),
                    )
                  : const Text('owner removed'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('open-detachable-review')));
      await tester.pumpAndSettle();
      visible.value = false;
      await tester.pumpAndSettle();
      final ack = find.byKey(const Key('ollama-text-acknowledge'));
      await tester.ensureVisible(ack);
      await tester.tap(ack);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ollama-text-approve')));
      await tester.pumpAndSettle();
      expect(await task, isNull);
      expect(() => f.body.confirmForDispatch(), throwsStateError);
      expect(f.lease.ollamaMayBeResident, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'paged narrow dark preview preserves surrogate boundaries and permits navigation',
      (tester) async {
        tester.view.physicalSize = const Size(440, 740);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        const prefix = '{"model":"ui-model","prompt":"';
        final f = fresh(
          prompt: "${'a' * (2047 - prefix.length)}𐐀${'ب' * 3000}",
        );
        Future<OllamaTextPermit?>? task;
        await open(tester, f.body, (value) => task = value);
        String preview() => tester
            .widget<SelectableText>(
              find.byKey(const Key('ollama-text-preview')),
            )
            .data!;
        expect(preview().length, 2047);
        expect(utf8.decode(utf8.encode(preview())), preview());
        final next = find.byKey(const Key('ollama-text-next'));
        await tester.ensureVisible(next);
        await tester.tap(next);
        await tester.pumpAndSettle();
        expect(preview().startsWith('𐐀'), isTrue);
        expect(utf8.decode(utf8.encode(preview())), preview());
        final previous = find.byKey(const Key('ollama-text-previous'));
        await tester.ensureVisible(previous);
        await tester.tap(previous);
        await tester.pumpAndSettle();
        expect(preview().length, 2047);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(const Key('ollama-text-decline')));
        await tester.pumpAndSettle();
        expect(await task, isNull);
      },
    );
  });

  group('dispatch recovery decision dialog', () {
    final weightsId = 'basair-ollama-weights-v1:${'e' * 64}';
    Future<List<OllamaDispatchJournalEntry>> seed(
      WidgetTester tester,
      int count, {
      bool withWeights = false,
    }) async {
      final entries = await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp(
          'basair-recovery-ui-',
        );
        addTearDown(() => root.delete(recursive: true));
        final journal = FileOllamaDispatchJournal(
          File('${root.path}/dispatch.jsonl'),
        );
        final out = <OllamaDispatchJournalEntry>[];
        for (var i = 0; i < count; i++) {
          out.add(
            await journal.begin(
              sessionId: 7 + i,
              chatRuntimeIdentity: 'basair-chat-runtime-v1:${'c' * 64}',
              serverIdentityId:
                  'basair-ollama-declared-profile-v1:${'a' * 64}',
              endpoint: 'http://127.0.0.1:11434',
              model: 'fixture-$i',
              wireBytes: utf8.encode('{"model":"fixture-$i"}'),
              targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
              weightsBindingId: withWeights ? weightsId : null,
            ),
          );
        }
        return out;
      });
      return entries!;
    }

    Future<void> open(
      WidgetTester tester,
      List<OllamaDispatchJournalEntry> entries,
      Future<void> Function(
        OllamaDispatchJournalEntry,
        OllamaDispatchRecoveryDecision,
      )
      onDecide,
      void Function(Future<bool?>) result, {
      String? currentWeights,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: originalTheme(night: true),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                key: const Key('open-recovery'),
                onPressed: () => result(
                  showDialog<bool>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => OllamaDispatchRecoveryDialog(
                      pending: entries,
                      currentWeightsBindingId: currentWeights,
                      onDecide: onDecide,
                    ),
                  ),
                ),
                child: const Text('recovery'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('open-recovery')));
      await tester.pumpAndSettle();
    }

    testWidgets('a clear gate opens no dialog and resolves true', (
      tester,
    ) async {
      final gate = await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('basair-gate-clear-');
        addTearDown(() => root.delete(recursive: true));
        return loadOllamaDispatchRecoveryGate(File('${root.path}/none.jsonl'));
      });
      bool? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              key: const Key('resolve-clear'),
              onPressed: () async =>
                  result = await resolveOllamaDispatchRecovery(context, gate!),
              child: const Text('resolve'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('resolve-clear')));
      await tester.pumpAndSettle();
      expect(result, isTrue);
      expect(find.byKey(const Key('ollama-recovery-dialog')), findsNothing);
    });

    testWidgets('pending details are text-free and confirm stays disabled', (
      tester,
    ) async {
      final entries = await seed(tester, 1);
      Future<void>? ignored;
      await open(
        tester,
        entries,
        (entry, decision) async => ignored = null,
        (value) => ignored,
      );
      final details = tester
          .widget<SelectableText>(
            find.byKey(const Key('ollama-recovery-details')),
          )
          .data!;
      expect(details, contains(entries.single.id));
      expect(details, contains('fixture-0'));
      expect(details, contains(entries.single.bodySha256));
      expect(details, contains('${entries.single.bodyBytes} بايت'));
      expect(details, isNot(contains('PRIVATE')));
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('ollama-recovery-confirm')),
            )
            .onPressed,
        isNull,
      );
      expect(find.byKey(const Key('ollama-recovery-error')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('details show the recorded weights binding id, never paths', (
      tester,
    ) async {
      final entries = await seed(tester, 1, withWeights: true);
      await open(tester, entries, (entry, decision) async {}, (value) {});
      final details = tester
          .widget<SelectableText>(
            find.byKey(const Key('ollama-recovery-details')),
          )
          .data!;
      expect(details, contains('ربط الأوزان: $weightsId'));
      expect(details, isNot(contains('غير مسجل')));
      expect(details, isNot(contains('blobs')));
      expect(details, isNot(contains('manifest')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('same current weights id shows a match note only', (
      tester,
    ) async {
      final entries = await seed(tester, 1, withWeights: true);
      await open(
        tester,
        entries,
        (entry, decision) async {},
        (value) {},
        currentWeights: weightsId,
      );
      expect(
        find.byKey(const Key('ollama-recovery-weights-match')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('ollama-recovery-weights-changed')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('a different current weights id warns without blocking', (
      tester,
    ) async {
      final entries = await seed(tester, 1, withWeights: true);
      final other = 'basair-ollama-weights-v1:${'f' * 64}';
      final decided = <OllamaDispatchRecoveryDecision>[];
      Future<bool?>? task;
      await open(
        tester,
        entries,
        (entry, decision) async => decided.add(decision),
        (value) => task = value,
        currentWeights: other,
      );
      final warning = tester.widget<Text>(
        find.byKey(const Key('ollama-recovery-weights-changed')),
      );
      expect(warning.data, contains('تغيّر الأوزان'));
      expect(warning.data, contains(other));
      expect(
        find.byKey(const Key('ollama-recovery-weights-match')),
        findsNothing,
      );
      // The warning is advisory: the decision flow still works unchanged.
      await tester.ensureVisible(
        find.byKey(const Key('ollama-recovery-not-sent')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('ollama-recovery-not-sent')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('ollama-recovery-confirm')));
      await tester.pumpAndSettle();
      expect(decided, [OllamaDispatchRecoveryDecision.treatAsNotSent]);
      expect(await task, isTrue);
    });

    testWidgets('without a re-check the card says nothing was compared', (
      tester,
    ) async {
      final entries = await seed(tester, 1, withWeights: true);
      await open(tester, entries, (entry, decision) async {}, (value) {});
      expect(
        find.byKey(const Key('ollama-recovery-weights-unchecked')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('ollama-recovery-weights-changed')),
        findsNothing,
      );
    });

    testWidgets('a legacy entry shows no comparison note even with a current id', (
      tester,
    ) async {
      final entries = await seed(tester, 1);
      await open(
        tester,
        entries,
        (entry, decision) async {},
        (value) {},
        currentWeights: weightsId,
      );
      for (final k in const [
        'ollama-recovery-weights-match',
        'ollama-recovery-weights-changed',
        'ollama-recovery-weights-unchecked',
      ]) {
        expect(find.byKey(Key(k)), findsNothing);
      }
    });

    testWidgets('a legacy entry without it says so explicitly', (
      tester,
    ) async {
      final entries = await seed(tester, 1);
      await open(tester, entries, (entry, decision) async {}, (value) {});
      final details = tester
          .widget<SelectableText>(
            find.byKey(const Key('ollama-recovery-details')),
          )
          .data!;
      expect(details, contains('ربط الأوزان: غير مسجل (سجل قديم)'));
      expect(details, isNot(contains('basair-ollama-weights-v1')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('not-sent decision clears the entry and advances the queue', (
      tester,
    ) async {
      final entries = await seed(tester, 2);
      final decisions = <OllamaDispatchRecoveryDecision>[];
      final decided = <String>[];
      Future<bool?>? task;
      await open(
        tester,
        entries,
        (entry, decision) async {
          decided.add(entry.id);
          decisions.add(decision);
        },
        (value) => task = value,
      );
      await tester.tap(find.byKey(const Key('ollama-recovery-not-sent')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ollama-recovery-confirm')));
      await tester.pumpAndSettle();
      expect(decided, [entries.first.id]);
      expect(decisions, [OllamaDispatchRecoveryDecision.treatAsNotSent]);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('ollama-recovery-remaining')))
            .data,
        'المتبقي: 1',
      );
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('ollama-recovery-confirm')),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.byKey(const Key('ollama-recovery-sent')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ollama-recovery-confirm')));
      await tester.pumpAndSettle();
      expect(decided, [entries.first.id, entries.last.id]);
      expect(decisions.last, OllamaDispatchRecoveryDecision.treatAsSent);
      expect(await task, isTrue);
      expect(find.byKey(const Key('ollama-recovery-dialog')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('closing without a decision records nothing and resolves false', (
      tester,
    ) async {
      final entries = await seed(tester, 1);
      var calls = 0;
      Future<bool?>? task;
      await open(
        tester,
        entries,
        (entry, decision) async => calls++,
        (value) => task = value,
      );
      await tester.tap(find.byKey(const Key('ollama-recovery-sent')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ollama-recovery-close')));
      await tester.pumpAndSettle();
      expect(await task, isFalse);
      expect(calls, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failed decision write shows a safe error and keeps the gate '
        'closed', (tester) async {
      final entries = await seed(tester, 1);
      Future<bool?>? task;
      await open(
        tester,
        entries,
        (entry, decision) async =>
            throw const FormatException('PRIVATE write path'),
        (value) => task = value,
      );
      await tester.tap(find.byKey(const Key('ollama-recovery-sent')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ollama-recovery-confirm')));
      await tester.pumpAndSettle();
      final error = tester
          .widget<Text>(find.byKey(const Key('ollama-recovery-error')))
          .data!;
      expect(error, contains('سجل التعافي'));
      expect(error, isNot(contains('PRIVATE')));
      expect(find.byKey(const Key('ollama-recovery-dialog')), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('ollama-recovery-confirm')),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.byKey(const Key('ollama-recovery-close')));
      await tester.pumpAndSettle();
      expect(await task, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a stale snapshot refusal keeps the entry and reports safely', (
      tester,
    ) async {
      final entries = await seed(tester, 1);
      Future<bool?>? task;
      await open(
        tester,
        entries,
        (entry, decision) async =>
            throw StateError('الإرسال المعلق المطلوب غير موجود'),
        (value) => task = value,
      );
      await tester.tap(find.byKey(const Key('ollama-recovery-not-sent')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ollama-recovery-confirm')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('ollama-recovery-error')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('ollama-recovery-dialog')), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('ollama-recovery-remaining')))
            .data,
        'المتبقي: 1',
      );
      await tester.tap(find.byKey(const Key('ollama-recovery-close')));
      await tester.pumpAndSettle();
      expect(await task, isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  group('residency', () {
    Map<String, dynamic> resident([String name = 'synthetic']) => {
      ...model(name),
      'model': name,
      'size': 8000000000,
      'size_vram': 3000000000,
      'context_length': 4096,
      'expires_at': '2026-11-27T18:00:00.123456789+03:00',
      'runner': 'declared-not-tested',
    };

    test(
      'one bodyless GET reports declarations without DB writes or lease release',
      () async {
        final before = await db.query('local_meta');
        final calls = <String>[];
        final url = await serve((r) async {
          calls.add('${r.method} ${r.uri}');
          expect(await utf8.decoder.bind(r).join(), isEmpty);
          json(r, {
            'models': [resident(), resident('alias')],
          });
        });
        final lease = AiInferenceCoordinator.shared.acquire(
          AiInferenceEngine.llamaCpp,
        );
        try {
          final observation = await inspectOllamaResidency(
            url,
            control: OllamaProbeControl(),
          );
          expect(calls, ['GET /api/ps']);
          expect(observation.endpoint, url);
          expect(observation.checkedAt.isUtc, isTrue);
          expect(observation.models.length, 2); // Equal digest is not merged.
          final row = observation.models.first;
          expect(row['declared_size_bytes'], 8000000000);
          expect(row['declared_vram_bytes'], 3000000000);
          expect(row['declared_context_length'], 4096);
          expect(row['expires_at'], resident()['expires_at']);
          expect(row['runner'], 'declared-not-tested');
          expect(
            AiInferenceCoordinator.shared.activeEngine,
            AiInferenceEngine.llamaCpp,
          );
          expect(await db.query('local_meta'), before);
          expect(() => observation.models.clear(), throwsUnsupportedError);
          expect(() => row['name'] = 'mutated', throwsUnsupportedError);
          expect(() => (row['details'] as Map).clear(), throwsUnsupportedError);
        } finally {
          lease.release();
        }
      },
    );

    test(
      'empty list stays a momentary observation and unknown values are not exposed',
      () async {
        final url = await serve(
          (r) => json(r, {'models': [], 'future': 'SYNTHETIC_PRIVATE_UNKNOWN'}),
        );
        final lease = AiInferenceCoordinator.shared.acquire(
          AiInferenceEngine.ollama,
        );
        try {
          final snapshot = await inspectOllamaResidency(
            url,
            control: OllamaProbeControl(),
          );
          expect(snapshot.models, isEmpty);
          expect(snapshot.unhandledFields, ['future']);
          expect(
            jsonEncode(snapshot.toJson()),
            isNot(contains('SYNTHETIC_PRIVATE_UNKNOWN')),
          );
          expect(
            AiInferenceCoordinator.shared.activeEngine,
            AiInferenceEngine.ollama,
          );
        } finally {
          lease.release();
        }
      },
    );

    test(
      'optional absence is not zero and invalid numeric measurements reject whole result',
      () async {
        Map<String, dynamic> row = model();
        final url = await serve(
          (r) => json(r, {
            'models': [row],
          }),
        );
        final absent = (await inspectOllamaResidency(
          url,
          control: OllamaProbeControl(),
        )).models.single;
        for (final key in [
          'declared_vram_bytes',
          'declared_context_length',
          'expires_at',
          'runner',
          'model',
        ]) {
          expect(absent.containsKey(key), isFalse);
        }
        row = {...model(), 'size_vram': 0, 'context_length': 0};
        final zero = (await inspectOllamaResidency(
          url,
          control: OllamaProbeControl(),
        )).models.single;
        expect(zero['declared_vram_bytes'], 0);
        expect(zero['declared_context_length'], 0);
        for (final field in ['size', 'size_vram', 'context_length']) {
          for (final value in [null, -1, 1.5, '123', true, 1e30]) {
            row = {...resident(), field: value};
            await expectLater(
              inspectOllamaResidency(url, control: OllamaProbeControl()),
              throwsFormatException,
            );
          }
        }
      },
    );

    test(
      'malformed missing duplicate or oversized models never become an empty list',
      () async {
        Object body = <String, dynamic>{};
        final url = await serve((r) => json(r, body));
        for (final value in [
          <String, dynamic>{},
          {'models': null},
          {'models': {}},
          {
            'models': [resident(), 4],
          },
          {
            'models': [resident(), resident()],
          },
          {
            'models': [
              {...resident(), 'digest': 'not-gguf-proof'},
            ],
          },
          {
            'models': [
              {...resident(), 'name': 'bad\nname'},
            ],
          },
          {
            'models': [
              {...resident(), 'details': null},
            ],
          },
          {
            'models': [
              {...resident(), 'runner': 5},
            ],
          },
          {
            'models': [
              {...resident(), 'model': null},
            ],
          },
          {'models': List.generate(513, (i) => resident('m$i'))},
        ]) {
          body = value;
          await expectLater(
            inspectOllamaResidency(url, control: OllamaProbeControl()),
            throwsFormatException,
          );
        }
      },
    );

    test(
      'expiry preserves zoned precision and rejects rollover or unzoned dates',
      () async {
        Object? expiry;
        final url = await serve(
          (r) => json(r, {
            'models': [
              {...resident(), 'expires_at': expiry},
            ],
          }),
        );
        for (final value in [
          '0001-01-01T00:00:00Z',
          '2024-02-29T23:59:59.123456789-03:30',
        ]) {
          expiry = value;
          expect(
            (await inspectOllamaResidency(
              url,
              control: OllamaProbeControl(),
            )).models.single['expires_at'],
            value,
          );
        }
        for (final value in [
          null,
          '',
          '2026-02-29T00:00:00Z',
          '2026-04-31T00:00:00Z',
          '2026-00-01T00:00:00Z',
          '2026-11-27T24:00:00Z',
          '2026-11-27T00:00:60Z',
          '2026-11-27T00:00:00',
          '2026-11-27T00:00:00+24:00',
          '2026-11-27T00:00:00.1234567890Z',
          ' 2026-11-27T00:00:00Z',
        ]) {
          expiry = value;
          await expectLater(
            inspectOllamaResidency(url, control: OllamaProbeControl()),
            throwsFormatException,
          );
        }
      },
    );

    test(
      'unknown field names are bounded and details omissions are disclosed',
      () async {
        var body = <String, dynamic>{
          'models': [
            {
              ...resident(),
              'future_row': 'secret',
              'details': {
                ...(model()['details'] as Map),
                'families': ['synthetic'],
                'parent_model': '',
              },
            },
          ],
          'future_root': false,
        };
        final url = await serve((r) => json(r, body));
        final report = await inspectOllamaResidency(
          url,
          control: OllamaProbeControl(),
        );
        expect(report.unhandledFields, ['future_root']);
        expect(report.models.single['unhandled_fields'], ['future_row']);
        expect(report.models.single['unhandled_details'], [
          'families',
          'parent_model',
        ]);
        expect(jsonEncode(report.toJson()), isNot(contains('secret')));
        for (final value in [
          {'models': [], ' bad': true},
          {
            'models': [
              {...resident(), 'x\u0000': true},
            ],
          },
          {'models': [], 'x' * 257: true},
          {'models': [], for (var i = 0; i < 128; i++) 'f$i': true},
          {
            'models': [
              {...resident(), for (var i = 0; i < 128; i++) 'f$i': true},
            ],
          },
        ]) {
          body = value;
          await expectLater(
            inspectOllamaResidency(url, control: OllamaProbeControl()),
            throwsFormatException,
          );
        }
      },
    );

    test(
      'HTTP redirects failures invalid JSON and root types fail closed',
      () async {
        var mode = 0, calls = 0;
        final url = await serve((r) {
          calls++;
          expect(r.uri.path, '/api/ps');
          if (mode < 2) {
            r.response.statusCode = mode == 0 ? 302 : 500;
            r.response.headers.set('location', '/api/generate');
            unawaited(r.response.close());
          } else if (mode == 2) {
            r.response.write('{bad');
            unawaited(r.response.close());
          } else {
            json(r, []);
          }
        });
        for (mode = 0; mode < 4; mode++) {
          await expectLater(
            inspectOllamaResidency(url, control: OllamaProbeControl()),
            throwsA(mode < 2 ? isA<HttpException>() : isA<FormatException>()),
          );
          expect(calls, mode + 1);
        }
      },
    );

    test(
      'oversized response is refused before presenting any partial rows',
      () async {
        final url = await serve((r) {
          r.response.write(
            jsonEncode({
              'models': [resident()],
              'padding': 'x' * (2 * 1024 * 1024),
            }),
          );
          unawaited(r.response.close().catchError((Object _) {}));
        });
        await expectLater(
          inspectOllamaResidency(url, control: OllamaProbeControl()),
          throwsFormatException,
        );
      },
    );

    test(
      'cancel ownership protects stalled request and subsequent explicit retry',
      () async {
        var calls = 0, stall = true;
        final entered = Completer<void>();
        final url = await serve((r) {
          calls++;
          if (stall) {
            if (!entered.isCompleted) entered.complete();
          } else {
            json(r, {'models': []});
          }
        });
        final pre = OllamaProbeControl()..cancel();
        await expectLater(
          inspectOllamaResidency(url, control: pre),
          throwsA(isA<OllamaProbeCancelled>()),
        );
        expect(calls, 0);
        final control = OllamaProbeControl();
        final pending = expectLater(
          inspectOllamaResidency(url, control: control),
          throwsA(isA<OllamaProbeCancelled>()),
        );
        await entered.future;
        await expectLater(
          inspectOllamaResidency(url, control: control),
          throwsStateError,
        );
        expect(calls, 1);
        control.cancel();
        await pending;
        stall = false;
        expect(
          (await inspectOllamaResidency(
            url,
            control: OllamaProbeControl(),
          )).models,
          isEmpty,
        );
        expect(calls, 2);
      },
    );

    test(
      'timeout rejects stalled metadata and releases control for explicit retry',
      () async {
        var stall = true;
        final url = await serve((r) {
          if (!stall) json(r, {'models': []});
        });
        final control = OllamaProbeControl();
        await expectLater(
          inspectOllamaResidency(
            url,
            control: control,
            timeout: const Duration(milliseconds: 40),
          ),
          throwsA(isA<TimeoutException>()),
        );
        stall = false;
        expect(
          (await inspectOllamaResidency(url, control: control)).models,
          isEmpty,
        );
      },
    );

    Future<void> tick(WidgetTester tester) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }
      });
      await tester.pump();
    }

    Widget page({bool night = false}) => MaterialApp(
      theme: originalTheme(night: night),
      home: AiEnvironmentPage(
        store: store,
        openGguf: () async {},
        openPaths: () async {},
      ),
    );
    Future<void> openConsent(WidgetTester tester) async {
      final button = find.byKey(const Key('environment-residency'));
      // At narrow widths ListView has not built the lower button yet. Scroll
      // like a user instead of ensureVisible(), which requires an element.
      await tester.scrollUntilVisible(
        button,
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      // Lazy construction can stop at the viewport boundary. Require an actual
      // hittable action, scrolling a bounded amount rather than ignoring misses.
      for (var i = 0; i < 5 && button.hitTestable().evaluate().isEmpty; i++) {
        await tester.drag(find.byType(Scrollable).first, const Offset(0, -160));
        await tester.pumpAndSettle();
      }
      expect(button.hitTestable(), findsOneWidget);
      await tester.runAsync(() => tester.tap(button.hitTestable()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> accept(WidgetTester tester) async {
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('environment-consent'))),
      );
      await tick(tester);
    }

    testWidgets(
      'UI residency separate consent temporary report and no automatic polling',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1000, 1400));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        var calls = 0;
        final url = (await tester.runAsync(
          () => serve((r) {
            calls++;
            expect(r.uri.path, '/api/ps');
            json(r, {
              'models': [resident()],
            });
          }),
        ))!;
        await tester.runAsync(
          () => store.save(AiEnvironment(endpoint: url), null),
        );
        final before = await tester.runAsync(() => db.query('local_meta'));
        await tester.pumpWidget(page());
        await tick(tester);
        expect(calls, 0);
        await openConsent(tester);
        expect(find.textContaining('GET /api/ps واحد'), findsOneWidget);
        expect(calls, 0);
        await tester.runAsync(() => tester.tap(find.text('إلغاء').last));
        await tick(tester);
        expect(calls, 0);
        await openConsent(tester);
        await accept(tester);
        expect(calls, 1);
        final text = tester
            .widget<SelectableText>(
              find.byKey(const Key('environment-residency-report')),
            )
            .data!;
        expect(text, contains('declared_vram_bytes'));
        expect(text, contains('القائمة الفارغة لا تثبت'));
        expect(text, contains('لا تُحرر حجز الاستدلال'));
        expect(await tester.runAsync(() => db.query('local_meta')), before);
        await tester.runAsync(() => tester.tap(find.text('إغلاق').last));
        await tick(tester);
        await tester.pumpWidget(const SizedBox());
        await tester.binding.setSurfaceSize(const Size(440, 850));
        await tester.pumpWidget(page(night: true));
        await tick(tester);
        expect(
          find.byKey(const Key('environment-residency-report')),
          findsNothing,
        );
        expect(calls, 1);
        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          originalTheme(night: true).colorScheme.surface,
        );
        await openConsent(tester);
        await accept(tester);
        expect(calls, 2);
        expect(tester.takeException(), isNull);
        await tester.runAsync(() => tester.tap(find.text('إغلاق').last));
        await tick(tester);
      },
    );

    testWidgets(
      'UI residency refuses unsaved changed environment and cancelled requests',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1000, 1400));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        var calls = 0, mode = 0;
        final url = (await tester.runAsync(
          () => serve((r) async {
            calls++;
            if (mode == 0) {
              await store.save(
                AiEnvironment(endpoint: 'http://127.0.0.1:1'),
                (await store.load()).raw,
              );
              json(r, {'models': []});
            }
          }),
        ))!;
        await tester.runAsync(
          () => store.save(AiEnvironment(endpoint: url), null),
        );
        await tester.pumpWidget(page());
        await tick(tester);
        await tester.enterText(
          find.byKey(const Key('environment-endpoint')),
          'http://127.0.0.1:2',
        );
        await openConsent(tester);
        await tick(tester);
        expect(find.byKey(const Key('environment-consent')), findsNothing);
        expect(calls, 0);
        await tester.enterText(
          find.byKey(const Key('environment-endpoint')),
          url,
        );
        await openConsent(tester);
        await accept(tester);
        expect(calls, 1);
        expect(
          find.byKey(const Key('environment-residency-report')),
          findsNothing,
        );
        expect(
          tester
              .widget<SelectableText>(
                find.byKey(const Key('environment-status')),
              )
              .data,
          contains('تغيرت إعدادات البيئة'),
        );
        mode = 1;
        await tester.runAsync(() async {
          await store.save(
            AiEnvironment(endpoint: url),
            (await store.load()).raw,
          );
        });
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(page());
        await tick(tester);
        await openConsent(tester);
        await accept(tester);
        expect(calls, 2);
        final cancel = find.byKey(const Key('environment-cancel'));
        await tester.ensureVisible(cancel);
        await tester.runAsync(() => tester.tap(cancel));
        await tick(tester);
        expect(
          find.byKey(const Key('environment-residency-report')),
          findsNothing,
        );
        expect(
          tester
              .widget<SelectableText>(
                find.byKey(const Key('environment-status')),
              )
              .data,
          contains('أُلغي الاتصال'),
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  test(
    'endpoint validation never accepts secrets paths queries or foreign schemes',
    () {
      for (final s in [
        'file:///tmp/x',
        'http://a/b',
        'http://u:p@a',
        'http://a?token=x',
        'http://a#x',
        'http://a:0',
        'http://a:99999',
        'http://a\n',
      ]) {
        expect(() => ollamaEndpoint(s), throwsFormatException);
      }
      expect(
        ollamaEndpoint('https://[::1]:11434/').toString(),
        'https://[::1]:11434',
      );
    },
  );
  test(
    'optional defaults and settings roundtrip preserve future fields and unrelated configuration',
    () async {
      final r = await store.load();
      expect(r.raw, isNull);
      final next = AiEnvironment(
        hfRoots: [r'E:\نماذج', r'F:\HF'],
        python: r'F:\Portable Python\python.exe',
        ollamaStorage: r'E:\Ollama\Models',
        downloads: r'F:\download',
        temporary: r'F:\temp',
        extra: {
          'future': {'x': true},
        },
      );
      await store.save(next, r.raw);
      final loaded = (await store.load()).settings;
      expect(loaded.hfRoots, next.hfRoots);
      expect(loaded.python, next.python);
      expect(loaded.extra['future'], {'x': true});
      expect(
        (await db.query(
          'local_meta',
          where: 'key=?',
          whereArgs: ['ai_performance'],
        )).single['value'],
        'unchanged',
      );
      expect(Platform.environment['OLLAMA_MODELS'], isNot(r'E:\Ollama\Models'));
    },
  );
  test('invalid or newer configuration is not silently overwritten', () async {
    await db.insert('local_meta', {'key': aiEnvironmentKey, 'value': '{bad'});
    await expectLater(store.load(), throwsFormatException);
    await expectLater(store.save(AiEnvironment(), null), throwsStateError);
    expect(
      (await db.query(
        'local_meta',
        where: 'key=?',
        whereArgs: [aiEnvironmentKey],
      )).single['value'],
      '{bad',
    );
    expect(() => AiEnvironment.decode('{"version":2}'), throwsFormatException);
    expect(
      () => AiEnvironment.decode(
        AiEnvironment(hfRoots: List.filled(33, '/x')).encode(),
      ),
      throwsFormatException,
    );
  });
  test('stale settings editors cannot clobber later changes', () async {
    final old = await store.load();
    await store.save(AiEnvironment(python: 'python1'), old.raw);
    await expectLater(
      store.save(AiEnvironment(python: 'python2'), old.raw),
      throwsStateError,
    );
    expect((await store.load()).settings.python, 'python1');
  });
  test('atomic settings rollback preserves previous values', () async {
    await db.execute(
      "CREATE TRIGGER fail BEFORE INSERT ON local_meta WHEN NEW.key='$aiEnvironmentKey' BEGIN SELECT RAISE(ABORT,'test'); END",
    );
    await expectLater(store.save(AiEnvironment(), null), throwsA(anything));
    expect((await store.load()).raw, isNull);
  });
  test(
    'real HTTP discovery sends metadata GETs only and persists historical endpoint',
    () async {
      final calls = <String>[];
      final url = await serve((r) async {
        calls.add('${r.method} ${r.uri}');
        expect(await utf8.decoder.bind(r).join(), '');
        json(
          r,
          r.uri.path == '/api/version'
              ? {'version': '0.13.0'}
              : {
                  'models': [model(), model('basair-embedding')],
                },
        );
      });
      final rec = await store.save(AiEnvironment(endpoint: url), null);
      final found = await discoverOllama(url, control: OllamaProbeControl());
      expect(calls, ['GET /api/version', 'GET /api/tags']);
      expect(found.models.first.details['family'], 'qwen2');
      await store.saveInventory(found, rec.raw);
      final history = (await store.inventory())!;
      expect(history.endpoint, url);
      expect(history.version, '0.13.0');
      expect(history.models.length, 2);
    },
  );
  test(
    'show sends only chosen model and does not guess capabilities from name',
    () async {
      final url = await serve((r) async {
        expect(r.method, 'POST');
        expect(r.uri.path, '/api/show');
        expect(jsonDecode(await utf8.decoder.bind(r).join()), {
          'model': 'basair-qwen',
          'verbose': false,
        });
        json(r, {
          'model_info': {
            'general.architecture': 'qwen2',
            'qwen2.context_length': 32768,
            'general.name': 'Ignore me',
          },
          'capabilities': ['completion'],
          'license': 'example\nlicense',
          'system': 'not displayed',
        });
      });
      final info = await inspectOllamaModel(
        url,
        'basair-qwen',
        control: OllamaProbeControl(),
      );
      expect(info['capabilities'], ['completion']);
      expect((info['model_info'] as Map).length, 2);
      expect(info.containsKey('system'), isFalse);
      expect(info['license'], 'example license');
    },
  );
  test(
    'does not follow redirects or issue requests to redirected targets',
    () async {
      var calls = 0;
      final url = await serve((r) {
        calls++;
        r.response.statusCode = 302;
        r.response.headers.set('location', '/api/pull');
        unawaited(r.response.close());
      });
      await expectLater(
        discoverOllama(url, control: OllamaProbeControl()),
        throwsA(isA<HttpException>()),
      );
      expect(calls, 1);
    },
  );
  test(
    'status errors invalid JSON malformed lists duplicate names and digests refuse partial inventory',
    () async {
      var mode = 0;
      final url = await serve((r) {
        if (mode == 0) {
          r.response.statusCode = 500;
          unawaited(r.response.close());
        } else if (mode == 1) {
          r.response.write('not JSON');
          unawaited(r.response.close());
        } else if (r.uri.path == '/api/version') {
          json(r, {'version': '1'});
        } else {
          json(r, {
            'models': mode == 2
                ? [model(), model()]
                : [model()..['digest'] = 'bad'],
          });
        }
      });
      for (mode = 0; mode < 4; mode++) {
        await expectLater(
          discoverOllama(url, control: OllamaProbeControl()),
          throwsA(anything),
        );
      }
      expect(await store.inventory(), isNull);
    },
  );
  test('oversized chunked response rejected before JSON allocation', () async {
    final url = await serve((r) {
      r.response.write('x' * (2 * 1024 * 1024 + 1));
      unawaited(r.response.close());
    });
    await expectLater(
      discoverOllama(url, control: OllamaProbeControl()),
      throwsFormatException,
    );
  });
  test('list bound does not silently truncate large or empty inventories', () {
    final j = {
      'version': 1,
      'endpoint': 'http://localhost:11434',
      'serverVersion': '1',
      'checkedAt': DateTime.now().toUtc().toIso8601String(),
      'models': List.generate(513, (i) => model('m$i')),
    };
    expect(() => OllamaInventory.decode(jsonEncode(j)), throwsFormatException);
    j['models'] = [];
    expect(OllamaInventory.decode(jsonEncode(j)).models, isEmpty);
  });
  test('total timeout closes stalled metadata connection', () async {
    final url = await serve((r) {});
    await expectLater(
      discoverOllama(
        url,
        control: OllamaProbeControl(),
        timeout: const Duration(milliseconds: 50),
      ),
      throwsA(isA<TimeoutException>()),
    );
  });
  test(
    'cancel before connection and while waiting never accepts result',
    () async {
      final entered = Completer<void>();
      final url = await serve((r) {
        if (!entered.isCompleted) entered.complete();
      });
      await expectLater(
        discoverOllama(url, control: OllamaProbeControl()..cancel()),
        throwsA(isA<OllamaProbeCancelled>()),
      );
      final c = OllamaProbeControl();
      final future = discoverOllama(url, control: c);
      final result = expectLater(future, throwsA(isA<OllamaProbeCancelled>()));
      await entered.future;
      c.cancel();
      await result;
    },
  );
  test(
    'stale endpoint discovery does not replace stored historical snapshot',
    () async {
      final rec = await store.save(AiEnvironment(), null);
      final good = OllamaInventory(
        rec.settings.endpoint,
        '1',
        DateTime.now().toUtc().toIso8601String(),
        [],
      );
      await store.saveInventory(good, rec.raw);
      await store.save(
        AiEnvironment(endpoint: 'http://localhost:12345'),
        rec.raw,
      );
      await expectLater(store.saveInventory(good, rec.raw), throwsStateError);
      expect((await store.inventory())!.endpoint, rec.settings.endpoint);
    },
  );
  test(
    'cancelled inventory transaction rolls back and corrupt history is preserved',
    () async {
      final value = OllamaInventory(
        AiEnvironment().endpoint,
        '1',
        DateTime.now().toUtc().toIso8601String(),
        [],
      );
      var checks = 0;
      await expectLater(
        store.saveInventory(
          value,
          null,
          checkCancelled: () {
            if (++checks == 2) throw OllamaProbeCancelled();
          },
        ),
        throwsA(isA<OllamaProbeCancelled>()),
      );
      expect(await store.inventory(), isNull);
      await db.insert('local_meta', {
        'key': ollamaInventoryKey,
        'value': 'corrupt',
      });
      await expectLater(store.inventory(), throwsFormatException);
      expect(
        (await db.query(
          'local_meta',
          where: 'key=?',
          whereArgs: [ollamaInventoryKey],
        )).single['value'],
        'corrupt',
      );
    },
  );
  test(
    'one control cannot be shared by concurrent metadata requests',
    () async {
      final entered = Completer<void>();
      final url = await serve((r) {
        if (!entered.isCompleted) entered.complete();
      });
      final control = OllamaProbeControl();
      final first = discoverOllama(url, control: control);
      final expectation = expectLater(
        first,
        throwsA(isA<OllamaProbeCancelled>()),
      );
      await entered.future;
      await expectLater(
        discoverOllama(url, control: control),
        throwsStateError,
      );
      control.cancel();
      await expectation;
    },
  );
  group('declared profile', () {
    var shows = 0, tags = 0, versions = 0;
    var current = model();
    Map<String, dynamic> config = {};
    Map<String, dynamic> Function(int)? showAt;
    Map<String, dynamic> Function(int)? tagAt;
    String Function(int)? versionAt;
    final calls = <String>[];
    Future<String> endpoint() => serve((r) async {
      calls.add('${r.method} ${r.uri.path}');
      if (r.uri.path == '/api/version') {
        json(r, {'version': versionAt?.call(++versions) ?? 'sample-1'});
      } else if (r.uri.path == '/api/tags') {
        json(r, {
          'models': [tagAt?.call(++tags) ?? current],
        });
      } else {
        expect(r.uri.path, '/api/show');
        expect(jsonDecode(await utf8.decoder.bind(r).join()), {
          'model': current['name'],
          'verbose': false,
        });
        json(r, showAt?.call(++shows) ?? config);
      }
    });
    Future<OllamaDeclaredProfile> capture(String url) =>
        captureOllamaDeclaredProfile(
          url,
          OllamaModelInfo.fromJson(current),
          control: OllamaProbeControl(),
        );
    setUp(() {
      shows = tags = versions = 0;
      calls.clear();
      current = model();
      config = {
        'template': '{{ .System }}\n{{ .Prompt }}',
        'system': 'نص تجريبي',
        'parameters': 'temperature 0.2\nnum_ctx 4096',
        'capabilities': ['completion'],
        'messages': [
          {'role': 'user', 'content': 'مثال مضمن'},
        ],
        'thinking': {'low': 'low', 'high': 'high'},
        'manifests': [
          {'digest': 'b' * 64, 'runner': 'llamacpp', 'selected': true},
        ],
      };
      showAt = null;
      tagAt = null;
      versionAt = null;
    });
    test(
      'six read-only requests preserve exact declared strings and never write DB',
      () async {
        final before = await db.query('local_meta');
        final url = await endpoint();
        final value = await capture(url);
        expect(calls, [
          'GET /api/version',
          'GET /api/tags',
          'POST /api/show',
          'POST /api/show',
          'GET /api/tags',
          'GET /api/version',
        ]);
        expect(value.id, startsWith('basair-ollama-declared-profile-v1:'));
        expect(value.model, current['name']);
        final body = jsonDecode(value.canonical);
        expect(body['configuration']['declared'], config);
        expect(body['registration']['digest'], 'a' * 64);
        expect(await db.query('local_meta'), before);
        expect(value.checkedAt.isUtc, isTrue);
      },
    );
    test(
      'only object key ordering is normalized not template whitespace or array order',
      () async {
        final url = await endpoint();
        final first = await capture(url);
        config = Map.fromEntries(config.entries.toList().reversed);
        expect((await capture(url)).id, first.id);
        config['template'] = '${config['template']} ';
        final whitespace = await capture(url);
        expect(whitespace.id, isNot(first.id));
        config['capabilities'] = ['completion', 'embedding'];
        final ordered = await capture(url);
        config['capabilities'] = ['embedding', 'completion'];
        expect((await capture(url)).id, isNot(ordered.id));
      },
    );
    test(
      'domain binds endpoint registration version and declared configuration not timestamp',
      () async {
        final url = await endpoint();
        final first = await capture(url);
        expect((await capture(url)).id, first.id);
        current['digest'] = 'c' * 64;
        expect((await capture(url)).id, isNot(first.id));
        current['digest'] = 'a' * 64;
        current['size'] = 5;
        expect((await capture(url)).id, isNot(first.id));
        current = model();
        versionAt = (_) => 'different';
        expect((await capture(url)).id, isNot(first.id));
        versionAt = null;
        current['name'] = 'another-name';
        expect((await capture(url)).id, isNot(first.id));
        current = model();
        final localhost = url.replaceFirst('127.0.0.1', 'localhost');
        expect((await capture(localhost)).id, isNot(first.id));
      },
    );
    test(
      'stale digest size or absent selected registration rejects before show',
      () async {
        final url = await endpoint();
        for (final bad in [
          model()..['digest'] = 'b' * 64,
          model()..['size'] = 1,
          model('missing'),
        ]) {
          tagAt = (_) => bad;
          await expectLater(capture(url), throwsStateError);
        }
        expect(calls.where((v) => v.contains('/api/show')), isEmpty);
      },
    );
    test(
      'registration details digest and server version drift reject final result',
      () async {
        final url = await endpoint();
        for (var mode = 0; mode < 4; mode++) {
          tags = versions = 0;
          tagAt = (i) => i == 2 && mode < 3
              ? (model()
                  ..[mode == 0
                      ? 'digest'
                      : mode == 1
                      ? 'size'
                      : 'details'] = mode == 0
                      ? 'b' * 64
                      : mode == 1
                      ? 1
                      : {'family': 'changed'})
              : current;
          versionAt = (i) => i == 2 && mode == 3 ? 'changed' : 'same';
          await expectLater(capture(url), throwsStateError);
        }
      },
    );
    test(
      'changed second show rejects entire sample and clean retry succeeds',
      () async {
        final url = await endpoint();
        showAt = (i) => {...config, 'system': i == 2 ? 'changed' : 'first'};
        await expectLater(capture(url), throwsStateError);
        showAt = null;
        expect((await capture(url)).model, current['name']);
      },
    );
    test(
      'absence empty fields embedded messages thinking and branch selection stay distinct',
      () async {
        final url = await endpoint();
        config = {};
        var prior = await capture(url);
        for (final entry in <String, dynamic>{
          'system': '',
          'parameters': '',
          'messages': [
            {'role': 'system', 'content': 'example'},
          ],
          'thinking': true,
          'manifests': [
            {'runner': 'mlx', 'selected': true},
          ],
          'remote_host': 'https://example.invalid',
          'renderer': 'template',
        }.entries) {
          config[entry.key] = entry.value;
          final next = await capture(url);
          expect(next.id, isNot(prior.id));
          prior = next;
        }
      },
    );
    test(
      'HTTP status redirects oversized and malformed show never produce a profile',
      () async {
        var mode = 0, calls = 0;
        final url = await serve((r) {
          calls++;
          if (r.uri.path == '/api/version') {
            json(r, {'version': 'test'});
            return;
          }
          if (r.uri.path == '/api/tags') {
            json(r, {
              'models': [model()],
            });
            return;
          }
          if (mode == 0) {
            r.response.statusCode = 302;
            r.response.headers.set('location', '/api/pull');
          }
          if (mode == 1) r.response.statusCode = 500;
          if (mode == 2) r.response.write('not JSON');
          if (mode == 3) r.response.write('x' * (2 * 1024 * 1024 + 1));
          unawaited(r.response.close());
        });
        for (mode = 0; mode < 4; mode++) {
          calls = 0;
          await expectLater(capture(url), throwsA(anything));
          expect(calls, 3);
        }
      },
    );
    test(
      'bounded canonicalization rejects deep huge node or string and ambiguous keys',
      () async {
        final url = await endpoint();
        dynamic deep = 'leaf';
        for (var i = 0; i < 17; i++) {
          deep = [deep];
        }
        for (final invalid in [
          deep,
          List.filled(32769, 0),
          'x' * 262145,
          {' key': 1, 'key': 2},
          '\u0000',
        ]) {
          config = {'model_info': invalid};
          await expectLater(capture(url), throwsFormatException);
        }
        config = {'template': 'سطر\r\n\t{{ .Prompt }}'};
        expect((await capture(url)).canonical, contains('template'));
      },
    );
    test(
      'cancel before request and on second show plus concurrent ownership remain safe',
      () async {
        final entered = Completer<void>();
        final url = await serve((r) {
          if (r.uri.path == '/api/version') {
            json(r, {'version': 'test'});
          } else if (r.uri.path == '/api/tags') {
            json(r, {
              'models': [model()],
            });
          } else if (++shows == 1) {
            json(r, config);
          } else if (!entered.isCompleted) {
            entered.complete();
          }
        });
        await expectLater(
          captureOllamaDeclaredProfile(
            url,
            OllamaModelInfo.fromJson(model()),
            control: OllamaProbeControl()..cancel(),
          ),
          throwsA(isA<OllamaProbeCancelled>()),
        );
        final control = OllamaProbeControl();
        final pending = captureOllamaDeclaredProfile(
          url,
          OllamaModelInfo.fromJson(model()),
          control: control,
        );
        final check = expectLater(
          pending,
          throwsA(isA<OllamaProbeCancelled>()),
        );
        await entered.future;
        await expectLater(
          captureOllamaDeclaredProfile(
            url,
            OllamaModelInfo.fromJson(model()),
            control: control,
          ),
          throwsStateError,
        );
        control.cancel();
        await check;
      },
    );
    test(
      'total timeout covers final validation and releases control for retry',
      () async {
        var stall = true;
        final url = await serve((r) {
          if (r.uri.path == '/api/version') {
            if (++versions == 2 && stall) return;
            json(r, {'version': 'test'});
          } else if (r.uri.path == '/api/tags') {
            json(r, {
              'models': [model()],
            });
          } else {
            json(r, config);
          }
        });
        final control = OllamaProbeControl();
        await expectLater(
          captureOllamaDeclaredProfile(
            url,
            OllamaModelInfo.fromJson(model()),
            control: control,
            timeout: const Duration(milliseconds: 200),
          ),
          throwsA(isA<TimeoutException>()),
        );
        stall = false;
        expect(
          (await captureOllamaDeclaredProfile(
            url,
            OllamaModelInfo.fromJson(model()),
            control: control,
          )).model,
          'basair-qwen',
        );
      },
    );
    test(
      'unknown fields are disclosed and excluded fields do not imply runtime equivalence',
      () async {
        final url = await endpoint();
        final first = await capture(url);
        config['modified_at'] = 'now';
        config['license'] = 'example';
        config['modelfile'] = 'not in scope';
        config['tensors'] = [];
        expect((await capture(url)).id, first.id);
        config['future_option'] = true;
        final next = await capture(url);
        expect(next.id, isNot(first.id));
        final payload = jsonDecode(next.canonical);
        expect(payload['configuration']['unhandled_fields'], ['future_option']);
        expect(
          payload['configuration']['declared'].containsKey('future_option'),
          isFalse,
        );
      },
    );
  });
  testWidgets(
    'UI approved metadata discovery is real and stays historical at narrow width',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final calls = <String>[];
      final url = (await tester.runAsync(
        () => serve((r) {
          calls.add(r.uri.path);
          json(
            r,
            r.uri.path == '/api/version'
                ? {'version': 'test-protocol-only'}
                : {
                    'models': [model()],
                  },
          );
        }),
      ))!;
      await tester.runAsync(
        () => store.save(AiEnvironment(endpoint: url), null),
      );
      Future<void> tick() async {
        await tester.runAsync(() async {
          for (var i = 0; i < 15; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await tester.pump();
          }
        });
        await tester.pump();
      }

      Widget page({bool night = false}) => MaterialApp(
        theme: originalTheme(night: night),
        home: AiEnvironmentPage(
          store: store,
          openGguf: () async {},
          openPaths: () async {},
        ),
      );
      await tester.pumpWidget(page());
      await tick();
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
        originalTheme().colorScheme.surface,
      );
      expect(calls, isEmpty);
      await tester.ensureVisible(find.byKey(const Key('environment-discover')));
      await tester.tap(find.byKey(const Key('environment-discover')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('environment-consent')));
      await tick();
      expect(calls, ['/api/version', '/api/tags']);
      expect(
        (await tester.runAsync(() => store.inventory()))!.models.single.name,
        'basair-qwen',
      );
      await tester.ensureVisible(find.byKey(const Key('environment-history')));
      await tester.pump();
      expect(find.textContaining('آخر اكتشاف محفوظ'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await tester.binding.setSurfaceSize(const Size(440, 850));
      await tester.pumpWidget(page(night: true));
      await tick();
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
        originalTheme(night: true).colorScheme.surface,
      );
      expect(calls.length, 2);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'UI profile needs separate consent displays scoped evidence and never persists templates',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var calls = 0;
      final url = (await tester.runAsync(
        () => serve((r) {
          calls++;
          json(
            r,
            r.uri.path == '/api/version'
                ? {'version': 'protocol-test'}
                : r.uri.path == '/api/tags'
                ? {
                    'models': [model()],
                  }
                : {
                    'template': '{{ .Prompt }}',
                    'system': 'synthetic-private-marker',
                  },
          );
        }),
      ))!;
      final saved = (await tester.runAsync(
        () => store.save(AiEnvironment(endpoint: url), null),
      ))!;
      await tester.runAsync(
        () => store.saveInventory(
          OllamaInventory(
            url,
            'test',
            DateTime.now().toUtc().toIso8601String(),
            [OllamaModelInfo.fromJson(model())],
          ),
          saved.raw,
        ),
      );
      final before = await tester.runAsync(() => db.query('local_meta'));
      Future<void> tick() async {
        await tester.runAsync(() async {
          for (var i = 0; i < 20; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await tester.pump();
          }
        });
        await tester.pump();
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: originalTheme(),
          home: AiEnvironmentPage(
            store: store,
            openGguf: () async {},
            openPaths: () async {},
          ),
        ),
      );
      await tick();
      expect(calls, 0);
      final button = find.byKey(const Key('environment-profile-basair-qwen'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('ستة طلبات'), findsOneWidget);
      expect(calls, 0);
      await tester.tap(find.text('إلغاء').last);
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.runAsync(() => tester.tap(button));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('environment-consent'))),
      );
      await tick();
      expect(calls, 6);
      final report = tester
          .widget<SelectableText>(
            find.byKey(const Key('environment-profile-report')),
          )
          .data!;
      expect(report, contains('basair-ollama-declared-profile-v1:'));
      expect(report, contains('synthetic-private-marker'));
      expect(find.text('لقطة إعداد معلنة — ليست هوية تشغيل'), findsOneWidget);
      expect(await tester.runAsync(() => db.query('local_meta')), before);
      await tester.runAsync(() => tester.tap(find.text('إغلاق').last));
      await tick();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('environment-profile-report')), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.binding.setSurfaceSize(const Size(440, 850));
      await tester.pumpWidget(
        MaterialApp(
          theme: originalTheme(night: true),
          home: AiEnvironmentPage(
            store: store,
            openGguf: () async {},
            openPaths: () async {},
          ),
        ),
      );
      await tick();
      expect(calls, 6);
      expect(find.byKey(const Key('environment-profile-report')), findsNothing);
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
        originalTheme(night: true).colorScheme.surface,
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'UI profile refuses changed environment and cancellation without partial result',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var mode = 0, shows = 0;
      final url = (await tester.runAsync(
        () => serve((r) async {
          if (r.uri.path == '/api/version') {
            json(r, {'version': 'test'});
            return;
          }
          if (r.uri.path == '/api/tags') {
            json(r, {
              'models': [model()],
            });
            return;
          }
          shows++;
          if (mode == 0) {
            await db.insert('local_meta', {
              'key': aiEnvironmentKey,
              'value': AiEnvironment(endpoint: 'http://127.0.0.1:1').encode(),
            }, conflictAlgorithm: ConflictAlgorithm.replace);
            json(r, {'system': 'synthetic'});
          }
        }),
      ))!;
      final saved = (await tester.runAsync(
        () => store.save(AiEnvironment(endpoint: url), null),
      ))!;
      await tester.runAsync(
        () => store.saveInventory(
          OllamaInventory(
            url,
            'test',
            DateTime.now().toUtc().toIso8601String(),
            [OllamaModelInfo.fromJson(model())],
          ),
          saved.raw,
        ),
      );
      Future<void> tick() async {
        await tester.runAsync(() async {
          for (var i = 0; i < 20; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await tester.pump();
          }
        });
        await tester.pump();
      }

      Future<void> open() async {
        await tester.pumpWidget(
          MaterialApp(
            home: AiEnvironmentPage(
              store: store,
              openGguf: () async {},
              openPaths: () async {},
            ),
          ),
        );
        await tick();
        final button = find.byKey(const Key('environment-profile-basair-qwen'));
        await tester.ensureVisible(button);
        await tester.runAsync(() => tester.tap(button));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(
          () => tester.tap(find.byKey(const Key('environment-consent'))),
        );
        await tick();
      }

      await open();
      expect(shows, 2);
      expect(find.byKey(const Key('environment-profile-report')), findsNothing);
      expect(
        tester
            .widget<SelectableText>(find.byKey(const Key('environment-status')))
            .data,
        contains('تغيرت إعدادات البيئة'),
      );
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(
        () => db.update(
          'local_meta',
          {'value': saved.raw},
          where: 'key=?',
          whereArgs: [aiEnvironmentKey],
        ),
      );
      mode = 1;
      await open();
      await tester.ensureVisible(find.byKey(const Key('environment-cancel')));
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('environment-cancel'))),
      );
      await tick();
      expect(find.byKey(const Key('environment-profile-report')), findsNothing);
      expect(
        tester
            .widget<SelectableText>(find.byKey(const Key('environment-status')))
            .data,
        contains('أُلغي الاتصال'),
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'UI does not connect on open; consent cancellation preserves local settings',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var calls = 0;
      final url = (await tester.runAsync(
        () => serve((r) {
          calls++;
          json(r, {});
        }),
      ))!;
      await tester.runAsync(
        () => store.save(AiEnvironment(endpoint: url), null),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: AiEnvironmentPage(
            store: store,
            openGguf: () async {},
            openPaths: () async {},
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.ensureVisible(find.byKey(const Key('environment-discover')));
      await tester.tap(find.byKey(const Key('environment-discover')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('environment-consent')), findsOneWidget);
      expect(calls, 0);
      await tester.tap(find.text('إلغاء').last);
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.enterText(
        find.byKey(const Key('environment-python')),
        r'F:\Python\python.exe',
      );
      await tester.ensureVisible(find.byKey(const Key('environment-save')));
      await tester.tap(find.byKey(const Key('environment-save')));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(
        (await tester.runAsync(() => store.load()))!.settings.python,
        r'F:\Python\python.exe',
      );
      expect(calls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  group('page wires the local weights re-check into the recovery card', () {
    OllamaWeightsBinding bindingFor(String model, String layer) =>
        OllamaWeightsBinding(
          model: model,
          registrationDigest: 'sha256:${'a' * 64}',
          manifestPath: '/unused/manifest',
          manifestDigest: 'sha256:${'b' * 64}',
          modelLayerPath: '/unused/blob',
          modelLayerDigest: 'sha256:${layer * 64}',
          modelLayerBytes: 10,
          boundAtUtc: DateTime.now().toUtc(),
        );

    Future<void> tick(WidgetTester tester, [int n = 20]) async {
      await tester.runAsync(() async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }
      });
      await tester.pump();
    }

    // Seeds settings + inventory + (optionally) a pending journal record and
    // opens the page. Returns what the assertions need.
    Future<({File journal, EnvironmentRecord rec, List<Map<String, Object?>> calls})>
    openPage(
      WidgetTester tester, {
      required Future<OllamaWeightsBinding> Function({
        required String storeRoot,
        required String model,
        required String registrationDigest,
        required WeightHashControl control,
        Duration? timeout,
        void Function(int, int)? onProgress,
      })
      binder,
      String? recordedWeights,
      bool storage = true,
      bool inventoryForEndpoint = true,
      bool pending = true,
      Duration weightsTimeout = const Duration(minutes: 30),
      bool withGate = true,
    }) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final seeded = await tester.runAsync(() async {
        final dir = await Directory.systemTemp.createTemp('basair-p25-');
        addTearDown(() => dir.delete(recursive: true));
        final rec = await store.save(
          AiEnvironment(
            endpoint: 'http://127.0.0.1:11434',
            ollamaStorage: storage ? dir.path : '',
          ),
          null,
        );
        if (inventoryForEndpoint) {
          await store.saveInventory(
            OllamaInventory(
              rec.settings.endpoint,
              '1',
              DateTime.now().toUtc().toIso8601String(),
              [OllamaModelInfo.fromJson(model('m1'))],
            ),
            rec.raw,
          );
        }
        final file = File('${dir.path}/dispatch.jsonl');
        if (pending) {
          await FileOllamaDispatchJournal(file).begin(
            sessionId: 3,
            chatRuntimeIdentity: 'basair-chat-runtime-v1:${'c' * 64}',
            serverIdentityId: 'basair-ollama-declared-profile-v1:${'a' * 64}',
            endpoint: rec.settings.endpoint,
            model: 'm1',
            wireBytes: utf8.encode('{"model":"m1"}'),
            targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
            weightsBindingId: recordedWeights,
          );
        }
        return (file: file, rec: rec);
      });
      final calls = <Map<String, Object?>>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: originalTheme(),
          home: AiEnvironmentPage(
            store: store,
            openGguf: () async {},
            openPaths: () async {},
            loadRecoveryGate: withGate
                ? () => loadOllamaDispatchRecoveryGate(seeded!.file)
                : null,
            weightsTimeout: weightsTimeout,
            bindWeights:
                ({
                  required storeRoot,
                  required model,
                  required registrationDigest,
                  required control,
                  timeout = const Duration(minutes: 30),
                  onProgress,
                }) {
                  calls.add({
                    'root': storeRoot,
                    'model': model,
                    'digest': registrationDigest,
                    'timeout': timeout,
                  });
                  return binder(
                    storeRoot: storeRoot,
                    model: model,
                    registrationDigest: registrationDigest,
                    control: control,
                    timeout: timeout,
                    onProgress: onProgress,
                  );
                },
          ),
        ),
      );
      await tick(tester);
      return (journal: seeded!.file, rec: seeded.rec, calls: calls);
    }

    Future<void> startReview(WidgetTester tester) async {
      final button = find.byKey(const Key('environment-recovery'));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.runAsync(() => tester.tap(button));
      await tick(tester);
    }

    bool dialogOpen() =>
        find.byKey(const Key('ollama-recovery-dialog')).evaluate().isNotEmpty;
    Finder note(String name) => find.byKey(Key('ollama-recovery-weights-$name'));

    testWidgets('no gate loader means no recovery action', (tester) async {
      final opened = await openPage(
        tester,
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
            throw StateError('must not run'),
        withGate: false,
      );
      expect(find.byKey(const Key('environment-recovery')), findsNothing);
      expect(opened.calls, isEmpty);
    });

    testWidgets('a matching local re-check shows the match note only', (
      tester,
    ) async {
      final id = bindingFor('m1', '1').id;
      final opened = await openPage(
        tester,
        recordedWeights: id,
        weightsTimeout: const Duration(seconds: 7),
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
            bindingFor(model, '1'),
      );
      await startReview(tester);
      expect(dialogOpen(), isTrue);
      expect(note('match'), findsOneWidget);
      expect(note('changed'), findsNothing);
      expect(note('check-failed'), findsNothing);
      expect(opened.calls, hasLength(1));
      expect(opened.calls.single['model'], 'm1');
      expect(opened.calls.single['digest'], 'a' * 64);
      expect(opened.calls.single['timeout'], const Duration(seconds: 7));
      expect(opened.calls.single['root'], isNot(isEmpty));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'changed weights warn, decision still records, nothing is resent',
      (tester) async {
        final opened = await openPage(
          tester,
          recordedWeights: bindingFor('m1', '1').id,
          binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
              bindingFor(model, '2'),
        );
        await startReview(tester);
        expect(note('changed'), findsOneWidget);
        expect(note('match'), findsNothing);
        await tester.ensureVisible(
          find.byKey(const Key('ollama-recovery-not-sent')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('ollama-recovery-not-sent')));
        await tester.pump();
        await tester.runAsync(
          () => tester.tap(find.byKey(const Key('ollama-recovery-confirm'))),
        );
        await tick(tester);
        expect(dialogOpen(), isFalse);
        final left = await tester.runAsync(
          () => FileOllamaDispatchJournal(opened.journal).pendingDispatches(),
        );
        expect(left, isEmpty);
        expect(opened.calls, hasLength(1)); // checked once, never retried
        final after = await tester.runAsync(() => store.load());
        expect(after!.raw, opened.rec.raw); // settings untouched
        expect(tester.takeException(), isNull);
      },
    );

    for (final failure in <String, Object>{
      'mismatch': const FormatException('بصمة manifest لا تطابق تسجيل النموذج'),
      'timeout': TimeoutException('x'),
      'cancelled': WeightCancelled(),
      'unexpected': StateError('boom'),
    }.entries) {
      testWidgets('a ${failure.key} failure is never shown as a match', (
        tester,
      ) async {
        final opened = await openPage(
          tester,
          recordedWeights: bindingFor('m1', '1').id,
          binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
              throw failure.value,
        );
        await startReview(tester);
        expect(dialogOpen(), isTrue); // card still opens, gate still closed
        expect(note('check-failed'), findsOneWidget);
        expect(note('match'), findsNothing);
        expect(note('changed'), findsNothing);
        expect(opened.calls, hasLength(1));
        final text = tester
            .widget<Text>(note('check-failed'))
            .data!;
        expect(text, contains('لا تُعد هذه مطابقة'));
        if (failure.key == 'timeout') expect(text, contains('انتهت مهلة'));
        if (failure.key == 'cancelled') expect(text, contains('أُلغي'));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('user cancel during the re-check aborts it, no match shown', (
      tester,
    ) async {
      final started = Completer<void>();
      final opened = await openPage(
        tester,
        recordedWeights: bindingFor('m1', '1').id,
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async {
          started.complete();
          while (!control.cancelled) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          throw WeightCancelled();
        },
      );
      final button = find.byKey(const Key('environment-recovery'));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.runAsync(() => tester.tap(button));
      await tick(tester, 4);
      expect(started.isCompleted, isTrue);
      expect(find.byKey(const Key('environment-cancel')), findsOneWidget);
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('environment-cancel'))),
      );
      await tick(tester);
      expect(opened.calls, hasLength(1));
      expect(note('match'), findsNothing);
      expect(note('changed'), findsNothing);
      expect(note('check-failed'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('legacy record without a weights id is never re-checked', (
      tester,
    ) async {
      final opened = await openPage(
        tester,
        recordedWeights: null,
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
            throw StateError('must not run'),
      );
      await startReview(tester);
      expect(dialogOpen(), isTrue);
      expect(opened.calls, isEmpty);
      for (final n in ['match', 'changed', 'check-failed', 'unchecked']) {
        expect(note(n), findsNothing);
      }
      expect(
        tester
            .widget<SelectableText>(
              find.byKey(const Key('ollama-recovery-details')),
            )
            .data,
        contains('غير مسجل (سجل قديم)'),
      );
    });

    testWidgets('missing storage setting is reported, binder not called', (
      tester,
    ) async {
      final opened = await openPage(
        tester,
        recordedWeights: bindingFor('m1', '1').id,
        storage: false,
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
            throw StateError('must not run'),
      );
      await startReview(tester);
      expect(dialogOpen(), isTrue);
      expect(opened.calls, isEmpty);
      expect(note('check-failed'), findsOneWidget);
      expect(note('match'), findsNothing);
    });

    testWidgets('no saved discovery for the endpoint is reported', (
      tester,
    ) async {
      final opened = await openPage(
        tester,
        recordedWeights: bindingFor('m1', '1').id,
        inventoryForEndpoint: false,
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
            throw StateError('must not run'),
      );
      await startReview(tester);
      expect(dialogOpen(), isTrue);
      expect(opened.calls, isEmpty);
      expect(note('check-failed'), findsOneWidget);
      expect(note('match'), findsNothing);
    });

    testWidgets('an empty journal opens no card and calls nothing', (
      tester,
    ) async {
      final opened = await openPage(
        tester,
        pending: false,
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async =>
            throw StateError('must not run'),
      );
      await startReview(tester);
      expect(dialogOpen(), isFalse);
      expect(opened.calls, isEmpty);
      expect(
        tester
            .widget<SelectableText>(find.byKey(const Key('environment-status')))
            .data,
        contains('لا توجد إرسالات معلقة'),
      );
    });

    testWidgets('settings changed during the re-check demote it to failed', (
      tester,
    ) async {
      final id = bindingFor('m1', '1').id;
      final opened = await openPage(
        tester,
        recordedWeights: id,
        binder: ({required storeRoot, required model, required registrationDigest, required control, timeout, onProgress}) async {
          await db.update(
            'local_meta',
            {'value': AiEnvironment(endpoint: 'http://localhost:12345').encode()},
            where: 'key=?',
            whereArgs: [aiEnvironmentKey],
          );
          return bindingFor(model, '1');
        },
      );
      await startReview(tester);
      expect(dialogOpen(), isTrue);
      expect(note('check-failed'), findsOneWidget);
      expect(note('match'), findsNothing);
      expect(opened.calls, hasLength(1));
    });
  });
  group('page shows read-only send readiness gaps per discovered model', () {
    Future<void> tick(WidgetTester tester) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }
      });
      await tester.pump();
    }

    Future<File> openReadiness(
      WidgetTester tester, {
      bool storage = true,
      bool withGate = true,
      int pending = 0,
      String? journalText,
      bool inventory = true,
    }) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final file = (await tester.runAsync(() async {
        final dir = await Directory.systemTemp.createTemp('basair-p29-');
        addTearDown(() => dir.delete(recursive: true));
        final rec = await store.save(
          AiEnvironment(
            endpoint: 'http://127.0.0.1:11434',
            ollamaStorage: storage ? dir.path : '',
          ),
          null,
        );
        if (inventory) {
          await store.saveInventory(
            OllamaInventory(
              rec.settings.endpoint,
              '1',
              DateTime.now().toUtc().toIso8601String(),
              [OllamaModelInfo.fromJson(model('m1'))],
            ),
            rec.raw,
          );
        }
        final f = File('${dir.path}/dispatch.jsonl');
        for (var i = 0; i < pending; i++) {
          await FileOllamaDispatchJournal(f).begin(
            sessionId: 3 + i,
            chatRuntimeIdentity: 'basair-chat-runtime-v1:${'c' * 64}',
            serverIdentityId: 'basair-ollama-declared-profile-v1:${'a' * 64}',
            endpoint: rec.settings.endpoint,
            model: 'm1',
            wireBytes: utf8.encode('{"model":"m1"}'),
            targetUri: Uri.parse('http://127.0.0.1:11434/api/generate'),
          );
        }
        if (journalText != null) await f.writeAsString(journalText);
        return f;
      }))!;
      await tester.pumpWidget(
        MaterialApp(
          theme: originalTheme(),
          home: AiEnvironmentPage(
            store: store,
            openGguf: () async {},
            openPaths: () async {},
            loadRecoveryGate: withGate
                ? () => loadOllamaDispatchRecoveryGate(file)
                : null,
          ),
        ),
      );
      await tick(tester);
      return file;
    }

    String readiness(WidgetTester tester) => tester
        .widget<SelectableText>(
          find.byKey(const Key('environment-readiness-m1')),
        )
        .data!;

    testWidgets('no known gap is stated as no gap, never as readiness', (
      tester,
    ) async {
      final file = await openReadiness(tester);
      final text = readiness(tester);
      expect(text, contains('لا نواقص معروفة'));
      expect(text, contains('لا يعني جاهزية'));
      expect(text, contains('المرسل مجمّد وغير موصول'));
      expect(await tester.runAsync(file.exists), isFalse);
    });

    testWidgets('missing store, missing journal wiring and pending records are listed', (
      tester,
    ) async {
      await openReadiness(tester, storage: false, withGate: false);
      final text = readiness(tester);
      expect(text, contains('ينقص'));
      expect(text, contains('مخزن Ollama المحلي غير محدد'));
      expect(text, contains('سجل التعافي لم يُفحص في هذه الصفحة'));
    });

    testWidgets('pending journal records are counted without being touched', (
      tester,
    ) async {
      final file = await openReadiness(tester, pending: 2);
      final before = (await tester.runAsync(file.readAsBytes))!;
      expect(readiness(tester), contains('توجد إرسالات معلقة'));
      expect(await tester.runAsync(file.readAsBytes), before);
      expect(
        (await tester.runAsync(
          () => FileOllamaDispatchJournal(file).pendingDispatches(),
        ))!.length,
        2,
      );
    });

    testWidgets('an unreadable journal is shown as unreadable, not as clear', (
      tester,
    ) async {
      final file = await openReadiness(tester, journalText: '{not json}\n');
      final text = readiness(tester);
      expect(text, contains('تعذرت قراءة سجل التعافي'));
      expect(text, isNot(contains('لا نواقص معروفة')));
      expect(await tester.runAsync(file.readAsString), '{not json}\n');
    });

    testWidgets('the lines refresh after the review card closes', (tester) async {
      final file = await openReadiness(tester, pending: 1);
      expect(readiness(tester), contains('توجد إرسالات معلقة'));
      await tester.runAsync(() async {
        final j = FileOllamaDispatchJournal(file);
        final entry = (await j.pendingDispatches()).single;
        await j.resolve(entry, OllamaDispatchRecoveryDecision.treatAsNotSent);
      });
      final button = find.byKey(const Key('environment-recovery'));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.runAsync(() => tester.tap(button));
      await tick(tester);
      expect(readiness(tester), contains('لا نواقص معروفة'));
    });

    testWidgets('without a saved discovery there is no per-model line', (
      tester,
    ) async {
      await openReadiness(tester, inventory: false);
      expect(find.byKey(const Key('environment-readiness-m1')), findsNothing);
    });

    testWidgets('showing readiness opens no connection and changes no setting', (
      tester,
    ) async {
      final before = await tester.runAsync(() => db.query('local_meta'));
      await openReadiness(tester, pending: 1);
      expect(readiness(tester), isNotEmpty);
      final after = await tester.runAsync(() => db.query('local_meta'));
      expect(after!.where((r) => r['key'] != 'ai_environment_v1' && r['key'] != 'ai_ollama_inventory_v1'),
          before!.where((r) => r['key'] != 'ai_environment_v1' && r['key'] != 'ai_ollama_inventory_v1'));
    });
  });
}
