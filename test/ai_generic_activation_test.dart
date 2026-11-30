import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:flutter/material.dart';
import 'package:albaynat_true_rebuild/ai_generic_activation.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog_page.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'ai_model_catalog_test.dart' as fixture;

void main() {
  late Directory root;
  late WeightHashControl control;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('basair-generic-activation-');
    control = WeightHashControl();
  });
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<File> shard(String name, String content) async {
    final file = File(p.join(root.path, name));
    await file.writeAsBytes(utf8.encode(content), flush: true);
    return file;
  }

  Future<AiGenericChatBinding> bind(
    List<File> files, {
    String registryId = 'registered-model-1',
  }) async {
    final identity = await hashModelWeights(
      files.map((f) => f.path).toList(),
      control: WeightHashControl(),
    );
    return AiGenericChatBinding.create(
      paths: files.map((f) => f.path).toList(),
      identity: identity,
      registryId: registryId,
    );
  }

  test('a verified binding records paths, identity and a path-free id', () async {
    final a = await shard('m-1.gguf', 'GGUF-part-one');
    final b = await shard('m-2.gguf', 'GGUF-part-two');
    final binding = await bind([a, b]);
    expect(binding.paths, [a.path, b.path]);
    expect(binding.firstPath, a.path);
    expect(binding.identity.parts, hasLength(2));
    expect(binding.totalBytes, binding.identity.parts.fold<int>(0, (n, x) => n + x.bytes));
    expect(binding.id, startsWith('basair-generic-chat-v1:'));
    expect(binding.registryId, 'registered-model-1');
    // Same bytes registered alike from another location keep the same id.
    final moved = Directory(p.join(root.path, 'moved'));
    await moved.create();
    final copies = <File>[];
    for (final file in [a, b]) {
      final copy = File(p.join(moved.path, p.basename(file.path)));
      await copy.writeAsBytes(await file.readAsBytes(), flush: true);
      copies.add(copy);
    }
    final relocated = await bind(copies);
    expect(relocated.id, binding.id);
    expect(relocated.matchesPaths(binding.paths), isFalse);
  });

  test('unsafe or ambiguous model paths are refused', () async {
    final a = await shard('m-1.gguf', 'GGUF');
    final identity = await hashModelWeights([a.path], control: WeightHashControl());
    for (final path in [
      'relative/m.gguf',
      p.join(root.path, 'm.bin'),
      p.join(root.path, 'm.gguf\u0000'),
      '',
      '${p.join(root.path, 'm.gguf')} ',
    ]) {
      expect(
        () => AiGenericChatBinding.create(
          paths: [path],
          identity: identity,
          registryId: 'r1',
        ),
        throwsFormatException,
        reason: path,
      );
    }
    expect(
      () => AiGenericChatBinding.create(
        paths: [a.path, a.path],
        identity: identity,
        registryId: 'r1',
      ),
      throwsFormatException,
    );
    // A shard list larger than the identity (or vice versa) is refused.
    final b = await shard('m-2.gguf', 'GGUF2');
    expect(
      () => AiGenericChatBinding.create(
        paths: [a.path, b.path],
        identity: identity,
        registryId: 'r1',
      ),
      throwsFormatException,
    );
  });

  test('registry ids must be bounded, trimmed and control-free', () async {
    final a = await shard('m-1.gguf', 'GGUF');
    final identity = await hashModelWeights([a.path], control: WeightHashControl());
    for (final id in ['', ' id', 'id ', 'a\u0001b', 'x' * 201]) {
      expect(
        () => AiGenericChatBinding.create(
          paths: [a.path],
          identity: identity,
          registryId: id,
        ),
        throwsFormatException,
        reason: id,
      );
    }
  });

  test('a stored binding round-trips and rejects a forged identity', () async {
    final a = await shard('m-1.gguf', 'GGUF');
    final binding = await bind([a]);
    final json = binding.toJson();
    final restored = AiGenericChatBinding.fromJson(json);
    expect(restored.id, binding.id);
    expect(restored.paths, binding.paths);
    expect(restored.matchesIdentity(binding.identity), isTrue);
    expect(
      () => AiGenericChatBinding.fromJson({...json, 'id': 'basair-generic-chat-v1:${'0' * 64}'}),
      throwsFormatException,
    );
    expect(
      () => AiGenericChatBinding.fromJson({...json, 'version': 2}),
      throwsFormatException,
    );
    final forged = Map<String, dynamic>.from(json);
    forged['identity'] = {
      ...(json['identity'] as Map<String, dynamic>),
      'id': 'basair-weights-v1:${'f' * 64}',
    };
    expect(() => AiGenericChatBinding.fromJson(forged), throwsFormatException);
    expect(
      () => AiGenericChatBinding.fromJson({...json, 'paths': ['x', 7]}),
      throwsFormatException,
    );
    expect(
      () => AiGenericChatBinding.fromJson({...json, 'boundAt': 'not-a-date'}),
      throwsFormatException,
    );
  });

  test('verification accepts the unchanged bound files and reports progress',
      () async {
    final a = await shard('m-1.gguf', 'GGUF-one');
    final b = await shard('m-2.gguf', 'GGUF-two');
    final binding = await bind([a, b]);
    final progress = <(int, int)>[];
    await verifyGenericChatBinding(
      binding,
      control: control,
      onProgress: (done, total) => progress.add((done, total)),
    );
    expect(progress, isNotEmpty);
    expect(progress.last.$1, binding.totalBytes);
    expect(progress.last.$2, binding.totalBytes);
  });

  test('a tampered shard of the same size is refused', () async {
    final a = await shard('m-1.gguf', 'GGUF-one');
    final b = await shard('m-2.gguf', 'GGUF-two');
    final binding = await bind([a, b]);
    final changed = utf8.encode('GGUF-two');
    changed[changed.length - 1] ^= 1;
    await b.writeAsBytes(changed, flush: true);
    await expectLater(
      verifyGenericChatBinding(binding, control: control),
      throwsFormatException,
    );
  });

  test('a resized, missing or non-regular shard is refused before hashing',
      () async {
    final a = await shard('m-1.gguf', 'GGUF-one');
    final binding = await bind([a]);
    await a.writeAsBytes(utf8.encode('GGUF-one-and-more'), flush: true);
    await expectLater(
      verifyGenericChatBinding(binding, control: control),
      throwsFormatException,
    );
    await a.delete();
    await expectLater(
      verifyGenericChatBinding(binding, control: control),
      throwsFormatException,
    );
    final link = Link(p.join(root.path, 'link.gguf'));
    await link.create(a.path);
    final linked = AiGenericChatBinding.create(
      paths: [link.path],
      identity: binding.identity,
      registryId: 'registered-model-1',
    );
    await expectLater(
      verifyGenericChatBinding(linked, control: control),
      throwsFormatException,
    );
  });

  test('cancellation never yields a verified result', () async {
    final a = await shard('m-1.gguf', 'GGUF-one');
    final binding = await bind([a]);
    control.cancel();
    await expectLater(
      verifyGenericChatBinding(binding, control: control),
      throwsA(isA<WeightCancelled>()),
    );
  });

  test('the store persists, reloads and clears one binding', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await db.execute(
      'CREATE TABLE local_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    final store = AiGenericChatActivationStore(db);
    expect(await store.load(), isNull);
    final a = await shard('m-1.gguf', 'GGUF-one');
    final binding = await bind([a]);
    await store.save(binding);
    final loaded = await store.load();
    expect(loaded!.id, binding.id);
    expect(loaded.paths, binding.paths);
    await store.clear();
    expect(await store.load(), isNull);
  });

  test('a corrupted stored binding is refused instead of ignored', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await db.execute(
      'CREATE TABLE local_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    final store = AiGenericChatActivationStore(db);
    for (final value in ['not-json', '{}', jsonEncode({'version': 9})]) {
      await db.insert('local_meta', {
        'key': genericChatMetaKey,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await expectLater(store.load(), throwsFormatException, reason: value);
    }
  });

  test('generic options survive JSON and keep the legacy mapping intact', () {
    expect(const AiOptions(chatModel: 'generic').usesGeneric, isTrue);
    expect(AiOptions.fromJson({'chatModel': 'generic'}).chatModel, 'generic');
    expect(AiOptions.fromJson({'chatModel': 'unknown'}).chatModel, 'legacy');
    expect(AiOptions.fromJson({'chatModel': 'jais3'}).usesJais, isTrue);
    expect(
      AiOptions.fromJson(const AiOptions(chatModel: 'generic').toJson())
          .usesGeneric,
      isTrue,
    );
  });

  test('the engine maps the generic chat role to its bound shard and modern '
      'engine with a template-only flag set', () async {
    final a = await shard('m-1.gguf', 'GGUF-one');
    final b = await shard('m-2.gguf', 'GGUF-two');
    final binding = await bind([a, b]);
    final engine = LocalAiEngine(
      applicationRoot: root.path,
      directory: root,
      acceleration: 'cpu',
      genericChatBinding: binding,
      options: const AiOptions(chatModel: 'generic'),
      launchProcess: (executable, arguments, cwd, env) async =>
          throw StateError('no real launch in tests'),
    );
    expect(engine.chatPath, a.path);
    expect(engine.modernRole('chat'), isTrue);
    final arguments = engine.arguments('chat', 1234, a.path, false);
    expect(arguments, containsAllInOrder(['--model', a.path]));
    expect(arguments, contains('--jinja'));
    expect(arguments, isNot(contains('--reasoning-budget')));
    expect(arguments, isNot(contains('--reasoning-format')));
    await engine.stop();
  });

  test('a generic chat request without a binding is refused before any launch',
      () async {
    final directory = Directory(p.join(root.path, 'ai'));
    await Directory(p.join(directory.path, 'models')).create(recursive: true);
    await File(
      p.join(directory.path, 'models', 'generic-chat.gguf'),
    ).writeAsBytes(utf8.encode('GGUF'), flush: true);
    var launches = 0;
    final engine = LocalAiEngine(
      applicationRoot: root.path,
      directory: directory,
      acceleration: 'cpu',
      options: const AiOptions(chatModel: 'generic'),
      launchProcess: (executable, arguments, cwd, env) async {
        launches++;
        throw StateError('must not launch');
      },
    );
    await expectLater(
      engine.complete([
        {'role': 'user', 'content': 'مرحبًا'},
      ]),
      throwsA(
        isA<AiEngineLoadFailure>().having(
          (e) => e.message,
          'message',
          contains('لم يُربط'),
        ),
      ),
    );
    expect(launches, 0);
    await engine.stop();
  });

  test('a generic chat with a matching binding re-hashes then launches the '
      'first shard only', () async {
    final a = await shard('chat-00001-of-00002.gguf', 'GGUF-one');
    final b = await shard('chat-00002-of-00002.gguf', 'GGUF-two');
    final binding = await bind([a, b]);
    final executable = p.join(
      root.path,
      'engine-modern',
      'cpu',
      Platform.isWindows ? 'llama-server.exe' : 'llama-server',
    );
    await Directory(p.dirname(executable)).create(recursive: true);
    await File(executable).writeAsBytes(utf8.encode('engine'), flush: true);
    List<String>? launched;
    final engine = LocalAiEngine(
      applicationRoot: root.path,
      directory: root,
      acceleration: 'cpu',
      genericChatBinding: binding,
      options: const AiOptions(chatModel: 'generic'),
      launchProcess: (path, arguments, cwd, env) async {
        launched = arguments;
        throw StateError('stop after capture');
      },
    );
    await expectLater(
      engine.complete([
        {'role': 'user', 'content': 'مرحبًا'},
      ]),
      throwsA(anything),
    );
    expect(launched, isNotNull);
    expect(launched, containsAllInOrder(['--model', a.path]));
    expect(launched, isNot(contains(b.path)));
    await engine.stop();
  });

  test('a bound shard that changed after activation refuses to start', () async {
    final a = await shard('chat-00001-of-00002.gguf', 'GGUF-one');
    final binding = await bind([a]);
    final executable = p.join(
      root.path,
      'engine-modern',
      'cpu',
      Platform.isWindows ? 'llama-server.exe' : 'llama-server',
    );
    await Directory(p.dirname(executable)).create(recursive: true);
    await File(executable).writeAsBytes(utf8.encode('engine'), flush: true);
    final changed = utf8.encode('GGUF-one');
    changed[changed.length - 1] ^= 1;
    await a.writeAsBytes(changed, flush: true);
    var launches = 0;
    final engine = LocalAiEngine(
      applicationRoot: root.path,
      directory: root,
      acceleration: 'cpu',
      genericChatBinding: binding,
      options: const AiOptions(chatModel: 'generic'),
      launchProcess: (path, arguments, cwd, env) async {
        launches++;
        throw StateError('must not launch');
      },
    );
    await expectLater(
      engine.complete([
        {'role': 'user', 'content': 'مرحبًا'},
      ]),
      throwsA(anything),
    );
    expect(launches, 0);
    await engine.stop();
  });

  testWidgets('the catalog offers generic activation only after a full hash ',
      (tester) async {
    sqfliteFfiInit();
    final db = await tester.runAsync(
      () => databaseFactoryFfi.openDatabase(inMemoryDatabasePath),
    );
    await tester.runAsync(
      () => db!.execute(
        'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT)',
      ),
    );
    final store = ModelCatalogStore(db!);
    final file = File(p.join(root.path, 'generated.gguf'))
      ..writeAsBytesSync(fixture.gguf());
    final item = (await tester.runAsync(
      () async => (await scanGgufModels([
        file.path,
      ], control: ModelScanControl())).models.single,
    ))!;
    await tester.runAsync(() => store.save(ModelCatalog(models: [item])));
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    CatalogModel? activated;
    Future<void> tick() async {
      await tester.runAsync(() async {
        for (var i = 0; i < 25; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      MaterialApp(
        home: AiModelCatalogPage(
          store: store,
          onActivate: (model, catalog) async => activated = model,
        ),
      ),
    );
    await tick();
    await tester.tap(find.text(item.name));
    await tester.pumpAndSettle();
    expect(
      find.byKey(ValueKey('weight-activate-generic-${item.id}')),
      findsNothing,
      reason: 'unhashed weights must never be offered for activation',
    );
    await tester.ensureVisible(
      find.byKey(ValueKey('weight-verify-${item.id}')),
    );
    await tester.tap(find.byKey(ValueKey('weight-verify-${item.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'بدء الفحص'));
    await tick();
    final generic = find.byKey(
      ValueKey('weight-activate-generic-${item.id}'),
    );
    expect(generic, findsOneWidget);
    await tester.ensureVisible(generic);
    await tester.tap(generic);
    await tester.pumpAndSettle();
    expect(find.text('تفعيل نموذج محادثة عام'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'بدء الفحص'));
    await tick();
    expect(activated, isNotNull);
    expect(activated!.identity, isNotNull);
    expect(activated!.paths, [file.path]);
    final saved = await tester.runAsync(() => store.load());
    expect(saved!.models.single.identity, isNotNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.runAsync(() => db.close());
    expect(tester.takeException(), isNull);
  });
}
