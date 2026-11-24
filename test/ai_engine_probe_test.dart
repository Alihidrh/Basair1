import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_engine_probe.dart';
import 'package:albaynat_true_rebuild/ai_engine_probe_page.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'ai_memory_recovery_test.dart' show FakeProcess;

class VersionProcess extends FakeProcess {
  VersionProcess() : super(['--version']);
  int kills = 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills++;
    return super.kill(signal);
  }

  void emit({
    String text = 'version: 1.0.0-dev (build 12646, commit f4f6f2e7d)\r\n',
    int code = 0,
    bool toError = false,
  }) {
    final bytes = utf8.encode(text), stream = toError ? err : out;
    stream.add(bytes.sublist(0, bytes.length ~/ 2));
    stream.add(bytes.sublist(bytes.length ~/ 2));
    finish(code);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File exe;
  late Database db;
  late AiEngineProbeStore store;
  setUp(() async {
    root = await Directory('.test-data').absolute.createTemp('engine_probe_');
    exe = await File(
      '${root.path}/محرك مع مسافات.exe',
    ).writeAsString('synthetic executable content');
    sqfliteFfiInit();
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)',
    );
    await db.insert('local_meta', {'key': 'unrelated', 'value': 'preserved'});
    store = AiEngineProbeStore(db);
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });
  AiProcessLauncher launcher(
    VersionProcess process, {
    String? text,
    int code = 0,
    bool stderr = false,
  }) => (path, args, cwd, env) async {
    expect(path, exe.path);
    expect(args, ['--version']);
    expect(cwd, root.path);
    expect(env, {'LLAMA_API_KEY': ''});
    Timer(
      const Duration(milliseconds: 2),
      () => process.emit(
        text: text ?? 'version: 6901 (abcdef12)\n',
        code: code,
        toError: stderr,
      ),
    );
    return process;
  };
  test('parse declared version only; no guessing or conflicting output', () {
    expect(
      parseAiEngineVersion('noise\nversion: 6901 (ab12)\r\n'),
      '6901 (ab12)',
    );
    expect(
      parseAiEngineVersion(
        'version: 1.0.0-dev (build 12646, commit f4f6f2e7d)\n',
      ),
      contains('12646'),
    );
    for (final bad in [
      'llama-server-12646.exe',
      'version: unknown\n',
      'version: 12\nversion: 13\n',
      'version: 12\u001b[31m\n',
      'version: ${'1' * 301}\n',
    ]) {
      expect(() => parseAiEngineVersion(bad), throwsFormatException);
    }
  });
  test(
    'hashes executable before and after exact version-only process, including stderr',
    () async {
      final result = await probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
        launch: launcher(VersionProcess(), stderr: true),
      );
      expect(result.version, '6901 (abcdef12)');
      expect(result.bytes, await exe.length());
      expect(result.sha256, matches(r'^[0-9a-f]{64}$'));
      expect(AiEngineIdentity.fromJson(result.toJson()).id, result.id);
      final copy = AiEngineIdentity(
        '/another/path.exe',
        result.bytes,
        result.sha256,
        result.version,
        DateTime(2000),
      );
      expect(copy.id, result.id);
    },
  );
  test('cancellation before start launches nothing', () async {
    final token = AiEngineProbeControl()..cancel();
    await expectLater(
      probeAiEngine(
        exe.path,
        control: token,
        launch: (_, _, _, _) async => throw StateError('must not start'),
      ),
      throwsA(isA<AiCancelled>()),
    );
  });
  test('cancellation during pending spawn kills only the late child', () async {
    final token = AiEngineProbeControl(),
        spawned = Completer<Process>(),
        child = VersionProcess();
    var launched = false;
    final future = probeAiEngine(
      exe.path,
      control: token,
      launch: (_, _, _, _) {
        launched = true;
        return spawned.future;
      },
    );
    final assertion = expectLater(future, throwsA(isA<AiCancelled>()));
    while (!launched) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    token.cancel();
    await assertion;
    spawned.complete(child);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(child.kills, greaterThan(0));
  });
  test(
    'hung process times out and is killed; retry uses a fresh controller',
    () async {
      final child = VersionProcess();
      await expectLater(
        probeAiEngine(
          exe.path,
          control: AiEngineProbeControl(),
          executionTimeout: const Duration(milliseconds: 15),
          launch: (_, _, _, _) async => child,
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(child.kills, greaterThan(0));
      expect(
        (await probeAiEngine(
          exe.path,
          control: AiEngineProbeControl(),
          launch: launcher(VersionProcess()),
        )).version,
        contains('6901'),
      );
    },
  );
  test('combined stdout and stderr limit rejects oversized output', () async {
    await expectLater(
      probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
        launch: launcher(VersionProcess(), text: 'version: 12\n${'X' * 33000}'),
      ),
      throwsFormatException,
    );
  });
  test('nonzero exit and missing version are not valid identities', () async {
    await expectLater(
      probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
        launch: launcher(VersionProcess(), code: 9),
      ),
      throwsFormatException,
    );
    await expectLater(
      probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
        launch: launcher(VersionProcess(), text: 'help output only\n'),
      ),
      throwsFormatException,
    );
  });
  test(
    'modified executable is rejected after successful version output',
    () async {
      await expectLater(
        probeAiEngine(
          exe.path,
          control: AiEngineProbeControl(),
          launch: (_, _, _, _) async {
            await exe.writeAsString('different content');
            final child = VersionProcess();
            Timer(const Duration(milliseconds: 2), child.emit);
            return child;
          },
        ),
        throwsFormatException,
      );
    },
  );
  test('missing, relative and symlink executables do not launch', () async {
    Future<Process> forbidden(
      String _,
      List<String> _,
      String _,
      Map<String, String> _,
    ) async => throw StateError('must not start');
    await expectLater(
      probeAiEngine(
        'relative.exe',
        control: AiEngineProbeControl(),
        launch: forbidden,
      ),
      throwsFormatException,
    );
    await expectLater(
      probeAiEngine(
        '${root.path}/missing.exe',
        control: AiEngineProbeControl(),
        launch: forbidden,
      ),
      throwsFormatException,
    );
    if (!Platform.isWindows) {
      final link = await Link('${root.path}/link.exe').create(exe.path);
      await expectLater(
        probeAiEngine(
          link.path,
          control: AiEngineProbeControl(),
          launch: forbidden,
        ),
        throwsFormatException,
      );
    }
  });
  test('launch errors surface and controller cannot be reused', () async {
    final control = AiEngineProbeControl();
    await expectLater(
      probeAiEngine(
        exe.path,
        control: control,
        launch: (_, _, _, _) async =>
            throw const ProcessException('exe', ['--version'], 'synthetic'),
      ),
      throwsA(isA<ProcessException>()),
    );
    await expectLater(
      probeAiEngine(exe.path, control: control),
      throwsStateError,
    );
  });
  test(
    'SQLite persists per slot atomically without modifying runtime settings',
    () async {
      final result = await probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
        launch: launcher(VersionProcess()),
      );
      await store.save('cpu', result);
      await store.save('modernCpu', result);
      final saved = await store.load();
      expect(saved.keys, unorderedEquals(['cpu', 'modernCpu']));
      expect(saved['cpu']!.id, result.id);
      expect(
        (await db.query('local_meta')).map((r) => r['key']),
        unorderedEquals(['unrelated', engineProbeMetaKey]),
      );
      await db.execute(
        "CREATE TEMP TRIGGER reject_probe BEFORE INSERT ON local_meta WHEN NEW.key='$engineProbeMetaKey' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END",
      );
      await expectLater(
        store.save('vulkan', result),
        throwsA(isA<DatabaseException>()),
      );
      expect((await store.load()).keys, unorderedEquals(['cpu', 'modernCpu']));
    },
  );
  test('malformed saved results are not silently overwritten', () async {
    await db.insert('local_meta', {
      'key': engineProbeMetaKey,
      'value': '{corrupt',
    });
    await expectLater(store.load(), throwsFormatException);
    final result = AiEngineIdentity(
      exe.path,
      1,
      'a' * 64,
      '12 (abc)',
      DateTime(2026),
    );
    await expectLater(store.save('cpu', result), throwsFormatException);
    expect(
      (await db.query(
        'local_meta',
        where: 'key=?',
        whereArgs: [engineProbeMetaKey],
      )).single['value'],
      '{corrupt',
    );
    for (final patch in [
      {'bytes': 0},
      {'sha256': 'a'},
      {'reportedVersion': '12\nSECRET'},
      {'version': 2},
    ]) {
      expect(
        () => AiEngineIdentity.fromJson({...result.toJson(), ...patch}),
        throwsFormatException,
      );
    }
  });
  test(
    'real direct process receives only --version from a spaced Unicode path',
    () async {
      if (Platform.isWindows) {
        return; // POSIX fixture, not Windows certification.
      }
      await exe.writeAsString(
        '#!/bin/sh\n[ "\$#" -eq 1 ] && [ "\$1" = "--version" ] || exit 7\nprintf "version: 9000 (fixture)\\n"\n',
      );
      expect((await Process.run('chmod', ['+x', exe.path])).exitCode, 0);
      final result = await probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
      );
      expect(result.version, '9000 (fixture)');
    },
  );
  test('pipe error rejects result and kills the owned process', () async {
    final child = VersionProcess();
    await expectLater(
      probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
        launch: (_, _, _, _) async {
          Timer(
            const Duration(milliseconds: 2),
            () => child.err.addError(
              const FormatException('synthetic pipe failure'),
            ),
          );
          return child;
        },
      ),
      throwsFormatException,
    );
    expect(child.kills, greaterThan(0));
  });
  test('whole-probe timeout also covers a stalled process launch', () async {
    final launchResult = Completer<Process>();
    final child = VersionProcess();
    await expectLater(
      probeAiEngine(
        exe.path,
        control: AiEngineProbeControl(),
        timeout: const Duration(milliseconds: 100),
        launch: (_, _, _, _) => launchResult.future,
      ),
      throwsA(isA<TimeoutException>()),
    );
    launchResult.complete(child);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(child.kills, greaterThan(0));
  });
  testWidgets(
    'UI requires consent, saves result and shows historical result on reopen',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var launches = 0;
      Widget page() => MaterialApp(
        home: Directionality(
          textDirection: TextDirection.rtl,
          child: AiEngineProbePage(
            paths: {for (final slot in engineProbeSlots) slot: exe.path},
            store: store,
            launch: (p, a, c, e) {
              launches++;
              return launcher(VersionProcess())(p, a, c, e);
            },
          ),
        ),
      );
      Future<void> tick() async {
        await tester.runAsync(() async {
          for (var i = 0; i < 150; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump(const Duration(milliseconds: 10));
            if (find.byType(LinearProgressIndicator).evaluate().isEmpty) break;
          }
        });
        // Do not fast-forward an I/O operation's real deadline with pumpAndSettle.
        expect(find.byType(LinearProgressIndicator), findsNothing);
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(page());
      await tick();
      expect(launches, 0);
      await tester.tap(find.byKey(const Key('engine-probe-start')));
      await tester.pumpAndSettle();
      expect(launches, 0);
      await tester.tap(find.widgetWithText(TextButton, 'إلغاء'));
      await tester.pumpAndSettle();
      expect(launches, 0);
      await tester.tap(find.byKey(const Key('engine-probe-start')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('engine-probe-consent')));
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tick();
      expect(launches, 1);
      expect(
        find.byKey(const Key('engine-probe-result')),
        findsOneWidget,
        reason: tester
            .widget<SelectableText>(
              find.byKey(const Key('engine-probe-status')),
            )
            .data,
      );
      expect(find.textContaining('حُفظت هوية الملف'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(page());
      await tick();
      expect(launches, 1);
      expect(find.byKey(const Key('engine-probe-result')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}
