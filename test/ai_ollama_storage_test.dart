import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_storage.dart';
import 'package:albaynat_true_rebuild/ai_model_storage_page.dart';
import 'package:albaynat_true_rebuild/ai_ollama_storage.dart';
import 'package:albaynat_true_rebuild/original_theme.dart';
import 'ai_model_catalog_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, store;
  late Database db;
  late ModelStorageService local;
  late OllamaStorageService service;
  late EnvironmentRecord environment;
  late ModelRegistrySnapshot snapshot;
  late File model, manifest;
  late String digest;
  late Map<String, dynamic> descriptor;
  setUp(() async {
    root = await Directory('.test-data').absolute.createTemp('ollama_storage_');
    store = await Directory('${root.path}/models').create();
    await Directory('${store.path}/blobs').create();
    await Directory(
      '${store.path}/manifests/registry.ollama.ai/library/demo',
    ).create(recursive: true);
    sqfliteFfiInit();
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'create table local_meta(key text primary key,value text not null)',
    );
    local = ModelStorageService(db);
    service = OllamaStorageService(local);
    environment = await AiEnvironmentStore(
      db,
    ).save(AiEnvironment(ollamaStorage: store.path), null);
    model = await fixture.model(root, 'local.gguf');
    final scan = await scanGgufModels([
      model.path,
    ], control: ModelScanControl());
    await ModelCatalogStore(db).save(ModelCatalog(models: scan.models));
    snapshot = await local.snapshot();
    final bytes = await model.readAsBytes();
    digest = sha256.convert(bytes).toString();
    await File('${store.path}/blobs/sha256-$digest').writeAsBytes(bytes);
    final config = utf8.encode('{"model_format":"gguf"}');
    final cd = sha256.convert(config).toString();
    await File('${store.path}/blobs/sha256-$cd').writeAsBytes(config);
    descriptor = {
      'schemaVersion': 2,
      'mediaType': 'application/vnd.docker.distribution.manifest.v2+json',
      'config': {
        'mediaType': 'application/vnd.docker.container.image.v1+json',
        'digest': 'sha256:$cd',
        'size': config.length,
      },
      'layers': [
        {
          'mediaType': ollamaModelLayer,
          'digest': 'sha256:$digest',
          'size': bytes.length,
        },
      ],
    };
    manifest = File(
      '${store.path}/manifests/registry.ollama.ai/library/demo/latest',
    );
    await manifest.writeAsString(jsonEncode(descriptor));
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });
  Future<OllamaStorageAudit> audit({
    WeightHashControl? control,
    void Function(int, int)? progress,
    Duration timeout = const Duration(minutes: 1),
  }) => service.audit(
    snapshot,
    environment,
    control: control ?? WeightHashControl(),
    onProgress: progress,
    timeout: timeout,
  );
  Future<void> save() => manifest.writeAsString(jsonEncode(descriptor));

  test(
    'fresh blob and GGUF bytes match with actual manifest hash and no DB or file writes',
    () async {
      final before = await db.query('local_meta', orderBy: 'key');
      final bytes = await manifest.readAsBytes(),
          weights = await model.readAsBytes();
      final progress = <(int, int)>[];
      final r = await audit(progress: (d, t) => progress.add((d, t)));
      expect(r.manifests.values.single, sha256.convert(bytes).toString());
      expect(r.manifests.values.single, isNot(digest));
      expect(r.blobs.length, 2);
      expect(r.matchedBlobs, 1);
      final b = r.blobs.singleWhere((b) => b.matches.isNotEmpty);
      expect(b.weight.sha256, digest);
      expect(b.matches.single.parts, 1);
      expect(b.matches.single.part, 0);
      expect(b.matches.single.weightId, r.local.registry.local.single.id);
      expect(progress.last.$1, progress.last.$2);
      expect(progress.last.$1, r.uniqueBlobBytes + weights.length);
      expect(await db.query('local_meta', orderBy: 'key'), before);
      expect(await manifest.readAsBytes(), bytes);
      expect(await model.readAsBytes(), weights);
      expect((await local.snapshot()).catalog.models.single.identity, isNull);
    },
  );
  test(
    'shared blob is hashed once but retains every manifest and layer consumer',
    () async {
      await File(
        '${manifest.parent.path}/second',
      ).writeAsString(jsonEncode(descriptor));
      (descriptor['layers'] as List).add(
        Map<String, Object>.from((descriptor['layers'] as List).first),
      );
      await save();
      final r = await audit();
      expect(r.manifests.length, 2);
      expect(r.blobs.length, 2);
      expect(
        r.blobs.singleWhere((b) => b.matches.isNotEmpty).references.length,
        3,
      );
    },
  );
  test('same names or stale saved hashes cannot create a byte match', () async {
    final bytes = [...(await model.readAsBytes()), 1];
    await model.writeAsBytes(bytes);
    final hash = sha256.convert(bytes).toString();
    await File('${store.path}/blobs/sha256-$hash').writeAsBytes(bytes);
    descriptor['layers'][0] = {
      'mediaType': ollamaModelLayer,
      'digest': 'sha256:$hash',
      'size': bytes.length,
    };
    await save();
    final scan = await scanGgufModels([
      model.path,
    ], control: ModelScanControl());
    final historical = await verifyCatalogWeights(
      scan.models.single,
      control: WeightHashControl(),
    );
    await ModelCatalogStore(db).save(ModelCatalog(models: [historical]));
    snapshot = await local.snapshot();
    bytes[bytes.length - 1] =
        2; // Same length, same metadata, different payload.
    await model.writeAsBytes(bytes);
    final result = await audit();
    expect(result.matchedBlobs, 0);
    expect(result.local.changedSources, [historical.id]);
    expect((await local.snapshot()).catalogRaw, snapshot.catalogRaw);
  });
  test(
    'adapter config template and projector bytes are not standalone weight matches',
    () async {
      for (final type in [
        'application/vnd.ollama.image.adapter',
        'application/vnd.ollama.image.template',
        'application/vnd.ollama.image.projector',
      ]) {
        descriptor['layers'][0]['mediaType'] = type;
        await save();
        expect((await audit()).matchedBlobs, 0);
      }
      descriptor['config'] = descriptor['layers'][0];
      descriptor['layers'] = [];
      await save();
      expect((await audit()).matchedBlobs, 0);
    },
  );
  test(
    'split match reports part index and count not whole model equivalence',
    () async {
      final a = await fixture.model(
        root,
        'split-00001-of-00002.gguf',
        extra: {'split.no': 0, 'split.count': 2},
      );
      final b = await fixture.model(
        root,
        'split-00002-of-00002.gguf',
        extra: {'split.no': 1, 'split.count': 2},
      );
      final scan = await scanGgufModels([
        b.path,
        a.path,
      ], control: ModelScanControl());
      await ModelCatalogStore(db).save(ModelCatalog(models: scan.models));
      snapshot = await local.snapshot();
      final bytes = await b.readAsBytes(),
          hash = sha256.convert(await b.readAsBytes()).toString();
      await File('${store.path}/blobs/sha256-$hash').writeAsBytes(bytes);
      descriptor['layers'][0] = {
        'mediaType': ollamaModelLayer,
        'digest': 'sha256:$hash',
        'size': bytes.length,
      };
      await save();
      final r = await audit(),
          match = r.blobs
              .singleWhere((v) => v.matches.isNotEmpty)
              .matches
              .single;
      expect(match.part, 1);
      expect(match.parts, 2);
    },
  );
  test(
    'local path is advisory and never binds a remote inventory by name or digest',
    () async {
      await db.insert('local_meta', {
        'key': ollamaInventoryKey,
        'value': OllamaInventory(
          'https://example.org',
          '1',
          DateTime.now().toIso8601String(),
          [OllamaModelInfo('demo', digest, 1, {})],
        ).encode(),
      });
      snapshot = await local.snapshot();
      final r = await audit();
      expect(r.matchedBlobs, 1);
      expect(r.root, store.path);
      expect(r.manifests.keys.single, manifest.path);
      expect(r.local.registry.ollama!.endpoint, 'https://example.org');
    },
  );
  test(
    'missing blob or wrong descriptor size rejects the entire round',
    () async {
      final f = File('${store.path}/blobs/sha256-$digest');
      await f.delete();
      await expectLater(audit(), throwsA(anything));
      await f.writeAsBytes(await model.readAsBytes());
      descriptor['layers'][0]['size'] = 1;
      await save();
      await expectLater(audit(), throwsFormatException);
    },
  );
  test(
    'digest-named file with wrong contents is not trusted even at equal size',
    () async {
      final f = File('${store.path}/blobs/sha256-$digest'),
          bytes = await model.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await f.writeAsBytes(bytes);
      await expectLater(audit(), throwsFormatException);
    },
  );
  test(
    'unsafe digests invalid descriptors conflicting sizes and oversized manifests fail closed',
    () async {
      final good = jsonEncode(descriptor);
      for (final value in [
        '../../local.gguf',
        'sha256:${'A' * 64}',
        'sha256:${'0' * 63}',
      ]) {
        descriptor = jsonDecode(good);
        descriptor['layers'][0]['digest'] = value;
        await save();
        await expectLater(audit(), throwsFormatException);
      }
      descriptor = jsonDecode(good);
      descriptor['layers'][0]['size'] = '1';
      await save();
      await expectLater(audit(), throwsFormatException);
      descriptor = jsonDecode(good);
      descriptor['layers'].add({...descriptor['layers'][0], 'size': 1});
      await save();
      await expectLater(audit(), throwsFormatException);
      await manifest.writeAsString(' ' * 262145);
      await expectLater(audit(), throwsFormatException);
    },
  );
  test(
    'manifest lists reference-only and unsupported schemas are explicitly refused',
    () async {
      final good = jsonEncode(descriptor);
      for (final edit in [
        {'schemaVersion': 3},
        {'manifests': []},
        {'digest': 'sha256:$digest'},
        {'mediaType': 'application/vnd.ollama.manifest.list.v2+json'},
      ]) {
        descriptor = {...jsonDecode(good), ...edit};
        await save();
        await expectLater(audit(), throwsFormatException);
      }
      await manifest.writeAsString('{bad');
      await expectLater(audit(), throwsA(anything));
    },
  );
  test('symlink file directory ancestor and blob are never followed', () async {
    if (Platform.isWindows) return;
    final f = File('${store.path}/blobs/sha256-$digest');
    await f.delete();
    await Link(f.path).create(model.path);
    await expectLater(audit(), throwsA(anything));
    await Link(f.path).delete();
    await f.writeAsBytes(await model.readAsBytes());
    await Link('${manifest.parent.path}/linked').create(manifest.path);
    await expectLater(audit(), throwsA(anything));
    await Link('${manifest.parent.path}/linked').delete();
    await Link('${store.path}/manifests/linked').create(manifest.parent.path);
    await expectLater(audit(), throwsA(anything));
    await Link('${store.path}/manifests/linked').delete();
    await Link('${root.path}/alias').create(store.path);
    environment = await AiEnvironmentStore(
      db,
    ).save(AiEnvironment(ollamaStorage: '${root.path}/alias'), environment.raw);
    await expectLater(audit(), throwsA(anything));
  });
  test(
    'relative empty missing root and corrupt environment never start a trusted audit',
    () async {
      for (final path in ['', 'relative', '${root.path}/absent']) {
        environment = await AiEnvironmentStore(
          db,
        ).save(AiEnvironment(ollamaStorage: path), environment.raw);
        await expectLater(audit(), throwsA(anything));
      }
      await db.update(
        'local_meta',
        {'value': 'bad'},
        where: 'key=?',
        whereArgs: [aiEnvironmentKey],
      );
      await expectLater(audit(), throwsA(anything));
    },
  );
  test(
    'stale environment or catalog snapshot rejects without overwriting newer settings',
    () async {
      final old = environment;
      environment = await AiEnvironmentStore(db).save(
        AiEnvironment(ollamaStorage: store.path, python: 'new'),
        environment.raw,
      );
      await expectLater(
        service.audit(snapshot, old, control: WeightHashControl()),
        throwsStateError,
      );
      await ModelCatalogStore(db).save(ModelCatalog());
      await expectLater(audit(), throwsStateError);
      expect((await AiEnvironmentStore(db).load()).raw, environment.raw);
    },
  );
  test(
    'cancel before and during then retry, and ownership is not released by a second call',
    () async {
      await expectLater(
        audit(control: WeightHashControl()..cancel()),
        throwsA(isA<WeightCancelled>()),
      );
      final c = WeightHashControl();
      await expectLater(
        audit(control: c, progress: (d, t) => c.cancel()),
        throwsA(isA<WeightCancelled>()),
      );
      final c2 = WeightHashControl(), first = audit(control: c2);
      final result = expectLater(first, throwsA(isA<WeightCancelled>()));
      await expectLater(audit(), throwsStateError);
      c2.cancel();
      await result;
      expect((await audit()).matchedBlobs, 1);
    },
  );
  test(
    'timeout rejects with no partial result and later audit succeeds',
    () async {
      await expectLater(
        audit(timeout: Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      expect((await audit()).matchedBlobs, 1);
    },
  );
  test(
    'manifest mutation addition and previously read local mutation reject final report',
    () async {
      var mutated = false;
      await expectLater(
        audit(
          progress: (d, t) {
            if (!mutated) {
              mutated = true;
              manifest.writeAsStringSync(
                jsonEncode({...descriptor, 'runner': 'different'}),
              );
            }
          },
        ),
        throwsA(anything),
      );
      await save();
      mutated = false;
      final extra = File('${manifest.parent.path}/added');
      await expectLater(
        audit(
          progress: (d, t) {
            if (!mutated) {
              mutated = true;
              extra.writeAsStringSync(jsonEncode(descriptor));
            }
          },
        ),
        throwsA(anything),
      );
      await extra.delete();
      mutated = false;
      await expectLater(
        audit(
          progress: (d, t) {
            if (!mutated) {
              mutated = true;
              model.setLastModifiedSync(DateTime.utc(2001));
            }
          },
        ),
        throwsA(anything),
      );
    },
  );
  test(
    'environment changed from progress rejects and preserves caller write',
    () async {
      Future<EnvironmentRecord>? edit;
      await expectLater(
        audit(
          progress: (d, t) {
            edit ??= AiEnvironmentStore(db).save(
              AiEnvironment(ollamaStorage: store.path, python: 'changed'),
              environment.raw,
            );
          },
        ),
        throwsStateError,
      );
      expect((await edit!).settings.python, 'changed');
    },
  );
  test(
    'traversal depth and per-manifest layer limits reject without skipping',
    () async {
      await Directory(
        '${store.path}/manifests/a/b/c/d/e/f/g/h/i',
      ).create(recursive: true);
      await expectLater(audit(), throwsFormatException);
      await Directory('${store.path}/manifests/a').delete(recursive: true);
      descriptor['layers'] = List.filled(129, descriptor['layers'][0]);
      await save();
      await expectLater(audit(), throwsFormatException);
    },
  );
  test(
    'empty local registry and empty manifest tree do not label unreferenced blobs safe to remove',
    () async {
      await manifest.delete();
      await ModelCatalogStore(db).save(ModelCatalog());
      snapshot = await local.snapshot();
      final r = await audit();
      expect(r.manifests, isEmpty);
      expect(r.blobs, isEmpty);
      expect(r.matchedBlobs, 0);
      expect(await File('${store.path}/blobs/sha256-$digest').exists(), isTrue);
    },
  );
  test(
    'post-hash blob mutation and corrupt config contents invalidate the whole report',
    () async {
      final f = File('${store.path}/blobs/sha256-$digest');
      final bytes = await f.readAsBytes();
      var changed = false;
      await expectLater(
        audit(
          progress: (d, t) {
            if (!changed && d >= bytes.length) {
              changed = true;
              f.setLastModifiedSync(DateTime.utc(2000));
            }
          },
        ),
        throwsA(anything),
      );
      await f.writeAsBytes(bytes);
      final config = File(
        '${store.path}/blobs/${(descriptor['config']['digest'] as String).replaceFirst(':', '-')}',
      );
      final configBytes = await config.readAsBytes();
      configBytes[0] ^= 1;
      await config.writeAsBytes(configBytes);
      await expectLater(audit(), throwsFormatException);
    },
  );
  test(
    'parent traversal and more than512 manifests are rejected without partial coverage claims',
    () async {
      final old = environment;
      environment = await AiEnvironmentStore(
        db,
      ).save(AiEnvironment(ollamaStorage: '${store.path}/../models'), old.raw);
      await expectLater(audit(), throwsFormatException);
      environment = await AiEnvironmentStore(
        db,
      ).save(old.settings, environment.raw);
      final text = await manifest.readAsString();
      for (var i = 0; i < 512; i++) {
        await File('${manifest.parent.path}/extra$i').writeAsString(text);
      }
      await expectLater(audit(), throwsFormatException);
    },
  );
  testWidgets(
    'UI no auto audit requires consent displays verified part matches and works in both themes',
    (tester) async {
      Future<void> tick() async {
        await tester.runAsync(() async {
          for (var i = 0; i < 80; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await tester.pump();
          }
        });
        await tester.pump();
      }

      Widget page(bool night) => MaterialApp(
        theme: originalTheme(night: night),
        home: AiModelStoragePage(service: local, openCatalog: () async {}),
      );
      await tester.binding.setSurfaceSize(const Size(1100, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(page(false));
      await tick();
      expect(find.byKey(const Key('storage-ollama-report')), findsNothing);
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('storage-ollama-audit'))),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('storage-ollama-consent')), findsOneWidget);
      await tester.tap(find.text('إلغاء').last);
      await tick();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('storage-ollama-report')), findsNothing);
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('storage-ollama-audit'))),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('storage-ollama-consent'))),
      );
      await tick();
      expect(
        find.byKey(const Key('storage-ollama-report')),
        findsOneWidget,
        reason: tester
            .widget<SelectableText>(find.byKey(const Key('storage-status')))
            .data,
      );
      expect(
        find.textContaining('blobs لطبقة model ذات أجزاء محلية متطابقة: 1'),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.delete), findsNothing);
      await tester.runAsync(
        () => File('${store.path}/blobs/sha256-$digest').delete(),
      );
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('storage-ollama-audit'))),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => tester.tap(find.byKey(const Key('storage-ollama-consent'))),
      );
      await tick();
      expect(find.byKey(const Key('storage-ollama-report')), findsNothing);
      expect(find.textContaining('لم يعتمد تقرير جزئي'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await tester.binding.setSurfaceSize(const Size(440, 850));
      await tester.pumpWidget(page(true));
      await tick();
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
        originalTheme(night: true).colorScheme.surface,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
