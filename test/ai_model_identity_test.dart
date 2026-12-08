import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog_page.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'ai_model_catalog_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await Directory('.test-data').absolute.createTemp('identity_');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  Future<CatalogModel> discovered(String name) async {
    final file = await fixture.model(root, name);
    return (await scanGgufModels([
      file.path,
    ], control: ModelScanControl())).models.single;
  }

  test(
    'full SHA256 and measured progress cover all bytes and ordered parts',
    () async {
      final a = await File(
        '${root.path}/a',
      ).writeAsBytes(utf8.encode('أوزان عربية 😀'));
      final b = await File(
        '${root.path}/b',
      ).writeAsBytes(List.generate(300000, (i) => i % 256));
      final progress = <(int, int)>[];
      final id = await hashModelWeights(
        [a.path, b.path],
        control: WeightHashControl(),
        onProgress: (d, t) => progress.add((d, t)),
      );
      expect(
        id.parts[0].sha256,
        sha256.convert(await a.readAsBytes()).toString(),
      );
      expect(
        id.parts[1].sha256,
        sha256.convert(await b.readAsBytes()).toString(),
      );
      expect(progress.last, (
        (await a.length()) + (await b.length()),
        (await a.length()) + (await b.length()),
      ));
      expect(
        WeightIdentity.fromJson(
          jsonDecode(jsonEncode(id.toJson())) as Map<String, dynamic>,
        ).id,
        id.id,
      );
    },
  );
  test(
    'weight identity is independent of path and verification timestamp',
    () async {
      final a = await File('${root.path}/old').writeAsString('same bytes');
      final before = await hashModelWeights([
        a.path,
      ], control: WeightHashControl());
      final moved = await a.rename('${root.path}/اسم جديد');
      final after = await hashModelWeights([
        moved.path,
      ], control: WeightHashControl());
      expect(after.id, before.id);
      expect(WeightIdentity(before.parts, DateTime.utc(2000)).id, before.id);
    },
  );
  test('changing byte content or part order changes the identity', () async {
    final a = await File('${root.path}/a').writeAsString('AAA');
    final b = await File('${root.path}/b').writeAsString('BBB');
    final one = await hashModelWeights([
      a.path,
      b.path,
    ], control: WeightHashControl());
    final reversed = await hashModelWeights([
      b.path,
      a.path,
    ], control: WeightHashControl());
    expect(reversed.id, isNot(one.id));
    await a.writeAsString('AAC');
    expect(
      (await hashModelWeights([
        a.path,
        b.path,
      ], control: WeightHashControl())).id,
      isNot(one.id),
    );
  });
  test('empty missing and duplicate files cannot yield an identity', () async {
    final f = await File('${root.path}/empty').writeAsBytes([]);
    await expectLater(
      hashModelWeights([f.path], control: WeightHashControl()),
      throwsFormatException,
    );
    await expectLater(
      hashModelWeights(['${root.path}/missing'], control: WeightHashControl()),
      throwsFormatException,
    );
    await expectLater(
      hashModelWeights([f.path, f.path], control: WeightHashControl()),
      throwsFormatException,
    );
  });
  test(
    'cancel before spawn and during progress prevents partial result and permits retry',
    () async {
      final f = await File(
        '${root.path}/large',
      ).writeAsBytes(List.filled(1024 * 1024, 3));
      await expectLater(
        hashModelWeights([f.path], control: WeightHashControl()..cancel()),
        throwsA(isA<WeightCancelled>()),
      );
      final token = WeightHashControl();
      await expectLater(
        hashModelWeights(
          [f.path],
          control: token,
          onProgress: (_, _) => token.cancel(),
        ),
        throwsA(isA<WeightCancelled>()),
      );
      expect(
        (await hashModelWeights([
          f.path,
        ], control: WeightHashControl())).parts.single.bytes,
        1024 * 1024,
      );
    },
  );
  test('cancel during spawn does not leak an unhandled future error', () async {
    final f = await File('${root.path}/bytes').writeAsString('data');
    final token = WeightHashControl();
    final result = hashModelWeights([f.path], control: token);
    token.cancel();
    await expectLater(result, throwsA(isA<WeightCancelled>()));
    // Awaited cancellation must release the file immediately on Windows too.
    await f.rename(p.join(root.path, 'cancelled-and-released'));
  });
  test('a failing progress subscriber aborts safely', () async {
    final f = await File('${root.path}/a').writeAsString('bytes');
    await expectLater(
      hashModelWeights(
        [f.path],
        control: WeightHashControl(),
        onProgress: (_, _) => throw StateError('observer failed'),
      ),
      throwsStateError,
    );
    await f.rename(p.join(root.path, 'observer-failure-and-released'));
  });
  test(
    'tampered serialized identities and invalid part hashes are rejected',
    () {
      final id = WeightIdentity([WeightPart(10, 'a' * 64)], DateTime.utc(2026));
      expect(
        () => WeightIdentity.fromJson({...id.toJson(), 'id': 'forged'}),
        throwsFormatException,
      );
      expect(
        () => WeightIdentity.fromJson({...id.toJson(), 'version': 2}),
        throwsFormatException,
      );
      expect(
        () => WeightPart.fromJson({'bytes': 0, 'sha256': 'a' * 64}),
        throwsFormatException,
      );
      expect(
        () => WeightPart.fromJson({'bytes': 10, 'sha256': 'not a hash'}),
        throwsFormatException,
      );
    },
  );
  test('known role matcher follows pinned manifests not model names', () async {
    final manifest =
        jsonDecode(await File('tools/ai_bundle_manifest.json').readAsString())
            as Map<String, dynamic>;
    final files = (manifest['files'] as List).cast<Map<String, dynamic>>();
    WeightPart part(String path) {
      final f = files.singleWhere((e) => e['path'] == path);
      return WeightPart(f['size'] as int, f['sha256'] as String);
    }

    expect(
      knownWeightRole(
        WeightIdentity([part('models/embedding.gguf')], DateTime.now()),
      ),
      'embedding',
    );
    expect(
      knownWeightRole(
        WeightIdentity([
          part('models/chat-00001-of-00002.gguf'),
          part('models/chat-00002-of-00002.gguf'),
        ], DateTime.now()),
      ),
      'legacy',
    );
    expect(
      knownWeightRole(
        WeightIdentity([WeightPart(100, 'a' * 64)], DateTime.now()),
      ),
      isNull,
    );
  });
  test(
    'relink preserves registry ID and full identity without copying files',
    () async {
      final old = await discovered('original.gguf');
      final checked = await verifyCatalogWeights(
        old,
        control: WeightHashControl(),
      );
      final moved = await File(
        old.paths.single,
      ).rename('${root.path}/نموذج منقول.gguf');
      final relinked = await relinkCatalogWeights(
        checked,
        moved.path,
        control: WeightHashControl(),
      );
      expect(relinked.id, old.id);
      expect(relinked.identity!.id, checked.identity!.id);
      expect(relinked.paths, [p.normalize(moved.path)]);
      expect(await File(old.paths.single).exists(), isFalse);
    },
  );
  test(
    'relink rejects different weights even with the same GGUF metadata',
    () async {
      final old = await discovered('original.gguf');
      final checked = await verifyCatalogWeights(
        old,
        control: WeightHashControl(),
      );
      final other = await fixture.model(root, 'different.gguf');
      await other.writeAsBytes([7], mode: FileMode.append);
      await expectLater(
        relinkCatalogWeights(checked, other.path, control: WeightHashControl()),
        throwsFormatException,
      );
      expect(checked.paths, old.paths);
      await expectLater(
        relinkCatalogWeights(old, other.path, control: WeightHashControl()),
        throwsFormatException,
      );
    },
  );
  test(
    'split weights can be relocated and missing shards cannot be verified',
    () async {
      await fixture.model(
        root,
        'chat-00001-of-00002.gguf',
        extra: {'split.no': 0, 'split.count': 2},
      );
      final incomplete = (await scanGgufModels([
        root.path,
      ], control: ModelScanControl())).models.single;
      await expectLater(
        verifyCatalogWeights(incomplete, control: WeightHashControl()),
        throwsFormatException,
      );
      await fixture.model(
        root,
        'chat-00002-of-00002.gguf',
        extra: {'split.no': 1, 'split.count': 2},
      );
      final full = (await scanGgufModels([
        root.path,
      ], control: ModelScanControl())).models.single;
      final checked = await verifyCatalogWeights(
        full,
        control: WeightHashControl(),
      );
      final dest = await Directory('${root.path}/moved').create();
      for (final path in full.paths) {
        await File(
          path,
        ).rename('${dest.path}/${path.split(Platform.pathSeparator).last}');
      }
      final linked = await relinkCatalogWeights(
        checked,
        '${dest.path}/chat-00001-of-00002.gguf',
        control: WeightHashControl(),
      );
      expect(linked.identity!.id, checked.identity!.id);
      expect(linked.paths.length, 2);
    },
  );
  test(
    'rediscovery drops historical fingerprint and duplicate relink targets are rejected',
    () async {
      final old = await discovered('a.gguf');
      final checked = await verifyCatalogWeights(
        old,
        control: WeightHashControl(),
      );
      final catalog = ModelCatalog(models: [checked]);
      expect(catalog.merge([old]).models.single.identity, isNull);
      final other = await discovered('b.gguf');
      final linked = await relinkCatalogWeights(
        checked,
        other.paths.single,
        control: WeightHashControl(),
      );
      expect(
        () => ModelCatalog(models: [checked, other]).replace(linked),
        throwsFormatException,
      );
      final json = checked.toJson();
      expect(CatalogModel.fromJson(json).identity!.id, checked.identity!.id);
      expect(
        () => CatalogModel.fromJson({...json, 'bytes': 1}),
        throwsFormatException,
      );
    },
  );
  test(
    'explicit runtime role paths resolve independently and wrong embedding cannot launch',
    () async {
      var launches = 0;
      final file = await fixture.model(root, 'embedding.gguf');
      final engine = LocalAiEngine(
        applicationRoot: root.path,
        paths: const AiLocalPaths(
          embedding: 'embedding.gguf',
          reranker: 'rank.gguf',
          legacyChat: 'else/chat-00001-of-00002.gguf',
        ),
        launchProcess: (a, b, c, d) async {
          launches++;
          throw StateError('not allowed');
        },
      );
      expect(engine.embeddingPath, file.path);
      expect(engine.rerankerPath, p.join(root.path, 'rank.gguf'));
      expect(
        engine.legacySecondPath,
        p.join(root.path, 'else', 'chat-00002-of-00002.gguf'),
      );
      await expectLater(engine.embed('سؤال'), throwsFormatException);
      expect(launches, 0);
      await engine.stop();
    },
  );
  testWidgets(
    'full fingerprint is saved from UI without enabling unknown model',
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
      final item = (await tester.runAsync(() => discovered('ui.gguf')))!;
      await tester.runAsync(() => store.save(ModelCatalog(models: [item])));
      tester.view.physicalSize = const Size(1200, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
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
            onActivate: (m, n) async {
              fail('Unknown model must not activate');
            },
          ),
        ),
      );
      await tick();
      await tester.tap(find.text(item.name));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(ValueKey('weight-verify-${item.id}')),
      );
      await tester.tap(find.byKey(ValueKey('weight-verify-${item.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'بدء الفحص'));
      await tick();
      final saved = (await tester.runAsync(() => store.load()))!.models.single;
      expect(saved.identity, isNotNull);
      expect(find.byKey(ValueKey('weight-activate-${item.id}')), findsNothing);
      expect((await tester.runAsync(() => db.query('local_meta')))!.length, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() => db.close());
      expect(tester.takeException(), isNull);
    },
  );
}
