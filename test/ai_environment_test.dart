import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/ai_environment_page.dart';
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
}
