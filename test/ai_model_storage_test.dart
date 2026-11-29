import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_environment.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_storage.dart';
import 'package:albaynat_true_rebuild/ai_model_storage_page.dart';
import 'package:albaynat_true_rebuild/original_theme.dart';
import 'ai_model_catalog_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Database db;
  late ModelStorageService service;
  setUp(() async {
    root = await Directory('.test-data').absolute.createTemp('storage_');
    sqfliteFfiInit();
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)',
    );
    await db.insert('local_meta', {
      'key': 'ai_performance',
      'value': 'preserved',
    });
    service = ModelStorageService(db);
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });
  Future<ModelRegistrySnapshot> discover(List<String> files) async {
    final found = await scanGgufModels(files, control: ModelScanControl());
    await ModelCatalogStore(
      db,
    ).save(ModelCatalog(roots: [root.path], models: found.models));
    return service.snapshot();
  }

  Future<List<File>> copies() async => [
    await fixture.model(root, 'a/model.gguf'),
    await fixture.model(root, 'b/copy.gguf'),
  ];
  test(
    'empty registry is read-only and optional Ollama is not required',
    () async {
      final s = await service.snapshot();
      final audit = await service.audit(s, control: WeightHashControl());
      expect(audit.registry.local, isEmpty);
      expect(audit.uniquePathBytes, 0);
      expect(audit.logicalDuplicateUpperBound, 0);
      expect((await db.query('local_meta')).length, 1);
    },
  );
  test(
    'fresh full hashes group identical weights once with two sources without file or DB writes',
    () async {
      final files = await copies(),
          bytes = await (await copies()).first.length();
      final s = await discover(files.map((f) => f.path).toList());
      final before = await db.query('local_meta', orderBy: 'key');
      final data = [for (final f in files) await f.readAsBytes()];
      final progress = <(int, int)>[];
      final report = await service.audit(
        s,
        control: WeightHashControl(),
        onProgress: (d, t) => progress.add((d, t)),
      );
      expect(report.registry.local.length, 1);
      expect(report.duplicates.single.locations.length, 2);
      expect(report.uniquePathBytes, bytes * 2);
      expect(report.distinctWeightBytes, bytes);
      expect(report.logicalDuplicateUpperBound, bytes);
      expect(progress.last, (bytes * 2, bytes * 2));
      expect(await db.query('local_meta', orderBy: 'key'), before);
      for (var i = 0; i < files.length; i++) {
        expect(await files[i].readAsBytes(), data[i]);
      }
      expect(
        (await ModelCatalogStore(
          db,
        ).load()).models.every((m) => m.identity == null),
        isTrue,
      );
    },
  );
  test(
    'same display name architecture and quantization never replace full content identity',
    () async {
      final files = await copies();
      await files.last.writeAsBytes([1], mode: FileMode.append);
      final s = await discover(files.map((f) => f.path).toList());
      expect(s.registry.local.length, 2);
      final r = await service.audit(s, control: WeightHashControl());
      expect(r.registry.local.length, 2);
      expect(r.duplicates, isEmpty);
      expect(r.logicalDuplicateUpperBound, 0);
    },
  );
  test(
    'historical identities are shown but replaced by fresh hashes in memory only',
    () async {
      final files = await copies();
      final s = await discover(files.map((f) => f.path).toList());
      final verified = [
        for (final m in s.catalog.models)
          await verifyCatalogWeights(m, control: WeightHashControl()),
      ];
      await ModelCatalogStore(db).save(ModelCatalog(models: verified));
      final changed = File(verified.last.paths.single);
      final original = await changed.readAsBytes();
      // Change a payload byte outside metadata, same total length.
      await changed.writeAsBytes([...original, 1]);
      // Re-discover with payload, then give the second model a stale but size-valid identity.
      final newer = await discover(files.map((f) => f.path).toList());
      final oldId = await hashModelWeights([
        changed.path,
      ], control: WeightHashControl());
      final payload = await changed.readAsBytes();
      payload[payload.length - 1] = 2;
      await changed.writeAsBytes(payload);
      final stale = newer.catalog.models
          .map(
            (m) => m.paths.single == changed.path ? m.withIdentity(oldId) : m,
          )
          .toList();
      await ModelCatalogStore(db).save(ModelCatalog(models: stale));
      final round = await service.snapshot();
      final r = await service.audit(round, control: WeightHashControl());
      expect(r.changedSources, [
        stale.singleWhere((m) => m.paths.single == changed.path).id,
      ]);
      expect((await service.snapshot()).catalogRaw, round.catalogRaw);
    },
  );
  test(
    'duplicate registry aliases for the same normalized path are not extra disk copies',
    () async {
      final f = await fixture.model(root, 'same.gguf');
      final s = await discover([f.path]);
      final m = s.catalog.models.single;
      final alias = CatalogModel(
        id: 'alias',
        paths: [f.path],
        bytes: m.bytes,
        expectedParts: 1,
        metadata: m.metadata,
        warnings: [],
      );
      await ModelCatalogStore(db).save(ModelCatalog(models: [m, alias]));
      final r = await service.audit(
        await service.snapshot(),
        control: WeightHashControl(),
      );
      expect(r.registry.local.single.sources.length, 2);
      expect(r.duplicates, isEmpty);
      expect(r.logicalDuplicateUpperBound, 0);
      expect(r.uniquePathBytes, m.bytes);
    },
  );
  test(
    'Ollama manifest even equal to a file SHA does not merge with local weights',
    () async {
      final f = await fixture.model(root, 'local.gguf');
      final s = await discover([f.path]);
      final checked = await verifyCatalogWeights(
        s.catalog.models.single,
        control: WeightHashControl(),
      );
      final ollama = OllamaInventory(
        'http://127.0.0.1:11434',
        '1',
        DateTime.now().toUtc().toIso8601String(),
        [
          OllamaModelInfo(
            checked.name,
            checked.identity!.parts.single.sha256,
            checked.bytes,
            {'family': 'qwen3'},
          ),
        ],
      );
      final r = UnifiedModelRegistry.build(
        ModelCatalog(models: [checked]),
        ollama,
      );
      expect(r.local.length, 1);
      expect(r.ollama!.models.length, 1);
      expect(
        r.ollamaReferenceId(ollama.models.single),
        startsWith('ollama-reference:'),
      );
      expect(
        r.ollamaReferenceId(ollama.models.single),
        isNot(r.local.single.id),
      );
    },
  );
  test(
    'stale catalog snapshot is rejected before reading or hashing',
    () async {
      final s = await service.snapshot();
      await ModelCatalogStore(db).save(ModelCatalog());
      await expectLater(
        service.audit(s, control: WeightHashControl()),
        throwsStateError,
      );
    },
  );
  test('corrupt local or Ollama source is never silently erased', () async {
    await db.insert('local_meta', {'key': catalogMetaKey, 'value': 'bad'});
    await expectLater(service.snapshot(), throwsA(anything));
    expect(
      (await db.query(
        'local_meta',
        where: 'key=?',
        whereArgs: [catalogMetaKey],
      )).single['value'],
      'bad',
    );
    await db.delete('local_meta', where: 'key=?', whereArgs: [catalogMetaKey]);
    await db.insert('local_meta', {'key': ollamaInventoryKey, 'value': 'bad'});
    await expectLater(service.snapshot(), throwsA(anything));
  });
  test(
    'missing incomplete symbolic link and repeated parts fail without partial report',
    () async {
      final f = await fixture.model(root, 'missing.gguf');
      final s = await discover([f.path]);
      await f.delete();
      await expectLater(
        service.audit(s, control: WeightHashControl()),
        throwsA(anything),
      );
      final missing = CatalogModel(
        id: 'missing',
        paths: [f.path],
        bytes: 1,
        expectedParts: 2,
        metadata: {},
        warnings: [],
      );
      await ModelCatalogStore(db).save(ModelCatalog(models: [missing]));
      await expectLater(
        service.audit(await service.snapshot(), control: WeightHashControl()),
        throwsFormatException,
      );
      await f.writeAsBytes(fixture.gguf());
      if (!Platform.isWindows) {
        await Link('${root.path}/link.gguf').create(f.path);
        final link = CatalogModel(
          id: 'link',
          paths: ['${root.path}/link.gguf'],
          bytes: await f.length(),
          expectedParts: 1,
          metadata: {},
          warnings: [],
        );
        await ModelCatalogStore(db).save(ModelCatalog(models: [link]));
        await expectLater(
          service.audit(await service.snapshot(), control: WeightHashControl()),
          throwsA(anything),
        );
      }
    },
  );
  test(
    'metadata changes require rediscovery instead of trusting a prior name or quantization',
    () async {
      final f = await fixture.model(root, 'change.gguf');
      final s = await discover([f.path]);
      await f.writeAsBytes(fixture.gguf(extra: {'general.file_type': 7}));
      await expectLater(
        service.audit(s, control: WeightHashControl()),
        throwsFormatException,
      );
    },
  );
  test('split GGUF parts are ordered and all parts are required', () async {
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
    final s = await discover([b.path, a.path]);
    final r = await service.audit(s, control: WeightHashControl());
    expect(r.registry.local.single.sources.single.identity!.parts.length, 2);
    await b.delete();
    await expectLater(
      service.audit(s, control: WeightHashControl()),
      throwsA(anything),
    );
  });
  test(
    'cancel before and during full reading never changes any source',
    () async {
      final files = await copies();
      final s = await discover(files.map((f) => f.path).toList());
      await expectLater(
        service.audit(s, control: WeightHashControl()..cancel()),
        throwsA(isA<WeightCancelled>()),
      );
      final c = WeightHashControl();
      await expectLater(
        service.audit(s, control: c, onProgress: (d, t) => c.cancel()),
        throwsA(isA<WeightCancelled>()),
      );
      expect((await service.snapshot()).catalogRaw, s.catalogRaw);
      expect(
        (await service.audit(
          s,
          control: WeightHashControl(),
        )).duplicates.length,
        1,
      );
    },
  );
  test(
    'round-wide file mutation and source snapshot changes reject final result',
    () async {
      final files = await copies();
      final s = await discover(files.map((f) => f.path).toList());
      var changed = false;
      await expectLater(
        service.audit(
          s,
          control: WeightHashControl(),
          onProgress: (d, t) {
            if (!changed && d > 0) {
              changed = true;
              files.first.setLastModifiedSync(DateTime.utc(2001));
            }
          },
        ),
        throwsA(anything),
      );
      final fresh = await service.snapshot();
      Future<void>? edit;
      await expectLater(
        service.audit(
          fresh,
          control: WeightHashControl(),
          onProgress: (d, t) {
            edit ??= ModelCatalogStore(db).save(ModelCatalog());
          },
        ),
        throwsStateError,
      );
      await edit;
    },
  );
  test(
    'another audit cannot release or reuse the first audit control',
    () async {
      final f = await fixture.model(root, 'active.gguf');
      final s = await discover([f.path]);
      final c = WeightHashControl();
      final first = service.audit(s, control: c);
      final result = expectLater(first, throwsA(isA<WeightCancelled>()));
      await expectLater(
        service.audit(s, control: WeightHashControl()),
        throwsStateError,
      );
      c.cancel();
      await result;
    },
  );
  test('timeout cancels worker and later fresh audit succeeds', () async {
    final f = await fixture.model(root, 'slow.gguf');
    final s = await discover([f.path]);
    await expectLater(
      service.audit(s, control: WeightHashControl(), timeout: Duration.zero),
      throwsA(isA<TimeoutException>()),
    );
    expect(
      (await service.audit(
        s,
        control: WeightHashControl(),
      )).registry.local.length,
      1,
    );
  });
  test(
    'hardlinked paths remain logical duplicates without a claim of reclaimable disk bytes',
    () async {
      if (!Platform.isLinux) return;
      final a = await fixture.model(root, 'hardlink-a.gguf');
      final b = File('${root.path}/hardlink-b.gguf');
      final linked = await Process.run('ln', [a.path, b.path]);
      expect(linked.exitCode, 0);
      final s = await discover([a.path, b.path]);
      final r = await service.audit(s, control: WeightHashControl());
      expect(r.duplicates.single.locations.length, 2);
      expect(r.logicalDuplicateUpperBound, await a.length());
      expect(await a.readAsBytes(), await b.readAsBytes());
    },
  );
  testWidgets(
    'UI requires consent and has no destructive actions in light and dark narrow themes',
    (tester) async {
      await tester.runAsync(() async {
        final files = await copies();
        await discover(files.map((f) => f.path).toList());
      });
      Future<void> tick() async {
        await tester.runAsync(() async {
          for (var i = 0; i < 60; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await tester.pump();
          }
        });
        await tester.pump();
      }

      Widget page(bool night) => MaterialApp(
        theme: originalTheme(night: night),
        home: AiModelStoragePage(service: service, openCatalog: () async {}),
      );
      await tester.binding.setSurfaceSize(const Size(1050, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(page(false));
      await tick();
      expect(find.byKey(const Key('storage-report')), findsNothing);
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
        originalTheme().colorScheme.surface,
      );
      await tester.tap(find.byKey(const Key('storage-audit')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('storage-audit-consent')), findsOneWidget);
      await tester.tap(find.byKey(const Key('storage-audit-consent')));
      await tick();
      expect(
        find.byKey(const Key('storage-report')),
        findsOneWidget,
        reason: tester
            .widget<SelectableText>(find.byKey(const Key('storage-status')))
            .data,
      );
      expect(
        find.textContaining('مجموعات نسخ أوزان متطابقة: 1'),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.delete), findsNothing);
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
