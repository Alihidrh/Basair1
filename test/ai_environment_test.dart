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
}
