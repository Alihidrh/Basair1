import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog_page.dart';
import 'package:albaynat_true_rebuild/original_theme.dart';

Uint8List gguf({Map<String, Object> extra = const {}, int version = 3}) {
  final b = BytesBuilder();
  void number(int n, int size) {
    final d = ByteData(size);
    if (size == 4) {
      d.setUint32(0, n, Endian.little);
    } else {
      d.setUint64(0, n, Endian.little);
    }
    b.add(d.buffer.asUint8List());
  }

  void string(String s) {
    final bytes = utf8.encode(s);
    number(bytes.length, 8);
    b.add(bytes);
  }

  final metadata = <String, Object>{
    'general.architecture': 'qwen3',
    'general.name': 'نموذج اختبار عربي',
    'general.file_type': 15,
    'qwen3.context_length': 32768,
    'general.size_label': '0.6B',
    ...extra,
  };
  b.add(ascii.encode('GGUF'));
  number(version, 4);
  number(1, 8);
  number(metadata.length, 8);
  for (final e in metadata.entries) {
    string(e.key);
    final value = e.value;
    if (value is String) {
      number(8, 4);
      string(value);
    } else if (value is int) {
      number(4, 4);
      number(value, 4);
    } else if (value is List<String>) {
      number(9, 4);
      number(8, 4);
      number(value.length, 8);
      for (final v in value) {
        string(v);
      }
    } else {
      throw StateError('fixture type');
    }
  }
  return b.takeBytes();
}

Future<File> model(
  Directory root,
  String name, {
  Map<String, Object> extra = const {},
}) async {
  final f = File(p.normalize('${root.path}/$name'));
  await f.parent.create(recursive: true);
  return f.writeAsBytes(gguf(extra: extra));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await Directory('.test-data').absolute.createTemp('catalog_');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test('reads v2/v3 declarations without inventing capabilities', () {
    for (final version in [2, 3]) {
      final bytes = gguf(version: version),
          h = parseGgufHeader(gguf(version: version), fileSize: bytes.length);
      expect(h.name, 'نموذج اختبار عربي');
      expect(h.architecture, 'qwen3');
      expect(h.quantization, 'Q4_K_M');
      expect(h.context, 32768);
      expect(h.partial, isFalse);
      expect(h.values.containsKey('thinking'), isFalse);
      expect(h.values.containsKey('vision'), isFalse);
    }
  });
  test(
    'skips tokenizer arrays and untrusted templates rather than storing them',
    () {
      final bytes = gguf(
        extra: {
          'tokenizer.ggml.tokens': <String>['أ', 'ب', '😀'],
          'tokenizer.chat_template': 'RUN arbitrary instructions',
        },
      );
      final h = parseGgufHeader(bytes, fileSize: bytes.length);
      expect(h.values.keys, isNot(contains('tokenizer.chat_template')));
      expect(h.values.keys, isNot(contains('tokenizer.ggml.tokens')));
    },
  );
  test(
    'rejects bad magic, unsupported version, truncation and wrong scalar type',
    () {
      final good = gguf();
      expect(
        () => parseGgufHeader(Uint8List.fromList([0, 0, 0, 0]), fileSize: 4),
        throwsFormatException,
      );
      expect(
        () => parseGgufHeader(gguf(version: 99), fileSize: good.length),
        throwsFormatException,
      );
      expect(
        () => parseGgufHeader(
          good.sublist(0, good.length - 3),
          fileSize: good.length - 3,
        ),
        throwsFormatException,
      );
      final bad = gguf(extra: {'general.architecture': 42});
      expect(
        () => parseGgufHeader(bad, fileSize: bad.length),
        throwsFormatException,
      );
    },
  );
  test('malicious counts and string lengths are bounded', () {
    final bytes = gguf();
    final data = ByteData.sublistView(bytes);
    data.setUint64(16, 100001, Endian.little);
    expect(
      () => parseGgufHeader(bytes, fileSize: bytes.length),
      throwsFormatException,
    );
    final other = gguf();
    ByteData.sublistView(other).setUint64(24, 999999999, Endian.little);
    expect(
      () => parseGgufHeader(other, fileSize: other.length),
      throwsFormatException,
    );
  });
  test(
    'header budget returns partial declarations and never a full validation',
    () {
      final bytes = gguf(extra: {'tokenizer.chat_template': 'x' * 100});
      final h = parseGgufHeader(
        bytes.sublist(0, bytes.length - 50),
        fileSize: ggufHeaderBudget * 2,
      );
      expect(h.partial, isTrue);
      expect(h.name, 'نموذج اختبار عربي');
    },
  );
  test('adaptive header reads large tokenizer metadata beyond 8MiB', () async {
    final path=await model(root,'large.gguf',extra:{
      'tokenizer.chat_template':'x' * (ggufHeaderBudget + 1024),
      'split.no':0,
      'split.count':1,
    });
    final header=await inspectGguf(path);
    expect(header.partial,isFalse);
    expect(header.values['split.count'],1);
    expect(header.values.containsKey('tokenizer.chat_template'),isFalse);
    final found=await scanGgufModels([path.path],control:ModelScanControl());
    expect(found.models.single.complete,isTrue);
    expect(found.models.single.identity,isNull); // scanning never fabricates verification
  });
  test('large header remains explicitly partial above the bounded maximum', () async {
    final prefix=gguf(extra:{'tokenizer.chat_template':'x' * 100});
    final d=ByteData.sublistView(prefix);
    d.setUint64(prefix.length - 100 - 8, ggufMaxHeaderBudget + 4096,Endian.little);
    final f=File(p.join(root.path,'oversized.gguf'));
    final writer=await f.open(mode:FileMode.write);
    try {
      await writer.writeFrom(prefix);
      await writer.truncate(ggufMaxHeaderBudget + 8192);
    } finally {await writer.close();}
    final header=await inspectGguf(f);
    expect(header.partial,isTrue);
    final found=await scanGgufModels([f.path],control:ModelScanControl());
    expect(found.models.single.complete,isFalse);
    expect(found.models.single.warnings.single,contains('64MiB'));
  });
  test(
    'discovers Arabic paths subfolders uppercase extensions and deduplicates roots',
    () async {
      final f = await model(root, 'مجلد عربي مع مسافات/nested/model.GGUF');
      final result = await scanGgufModels([
        root.path,
        f.parent.path,
        f.path,
      ], control: ModelScanControl());
      expect(result.models.length, 1);
      expect(result.models.single.paths, [f.path]);
      expect(result.models.single.complete, isTrue);
    },
  );
  test(
    'combines ordered split shards as one model and detects missing parts',
    () async {
      await model(
        root,
        'chat-00002-of-00002.gguf',
        extra: {'split.no': 1, 'split.count': 2},
      );
      final first = await scanGgufModels([
        root.path,
      ], control: ModelScanControl());
      expect(first.models.single.complete, isFalse);
      expect(first.models.single.warnings.join(), contains('أجزاء ناقصة: 1'));
      final saved = ModelCatalog().merge(first.models);
      final id = saved.models.single.id;
      await model(
        root,
        'chat-00001-of-00002.gguf',
        extra: {'split.no': 0, 'split.count': 2},
      );
      final second = await scanGgufModels([
        root.path,
      ], control: ModelScanControl());
      expect(second.models.single.complete, isTrue);
      expect(second.models.single.paths.first, endsWith('00001-of-00002.gguf'));
      final merged = saved.merge(second.models);
      expect(merged.models.length, 1);
      expect(merged.models.single.id, id);
    },
  );
  test(
    'split metadata conflict and architecture conflict are explicit',
    () async {
      await model(
        root,
        'mix-00001-of-00002.gguf',
        extra: {'split.no': 1, 'split.count': 2},
      );
      await model(
        root,
        'mix-00002-of-00002.gguf',
        extra: {
          'general.architecture': 'llama',
          'split.no': 1,
          'split.count': 2,
        },
      );
      final r = await scanGgufModels([root.path], control: ModelScanControl());
      expect(r.models.single.complete, isFalse);
      expect(r.models.single.warnings.join(), contains('تعارض ترقيم'));
      expect(r.models.single.warnings.join(), contains('معمارية'));
    },
  );
  test('bad files and offline roots do not hide valid siblings', () async {
    await model(root, 'valid.gguf');
    await File('${root.path}/bad.gguf').writeAsString('not GGUF');
    final r = await scanGgufModels([
      root.path,
      '${root.path}/offline',
    ], control: ModelScanControl());
    expect(r.models.length, 1);
    expect(r.issues.length, 2);
  });
  test(
    'symlinks are not followed and scans do not modify files',
    () async {
      final f = await model(root, 'real.gguf');
      final original = await f.readAsBytes();
      await Link('${root.path}/loop').create(root.path);
      await Link('${root.path}/alias.gguf').create(f.path);
      final r = await scanGgufModels([root.path], control: ModelScanControl());
      expect(r.models.length, 1);
      expect(await f.readAsBytes(), original);
    },
    skip: Platform.isWindows
        ? 'Symbolic link privilege is not assumed on Windows'
        : false,
  );
  test(
    'depth and file limits are explicit without preventing shallow files',
    () async {
      final f = await model(root, 'top.gguf');
      await model(root, 'child/deep.gguf');
      final r = await scanGgufModels(
        [root.path],
        control: ModelScanControl(),
        maxDepth: 0,
      );
      expect(r.limited, isTrue);
      expect(r.models.single.paths, [f.path]);
      final limited = await scanGgufModels(
        [root.path],
        control: ModelScanControl(),
        maxFiles: 1,
      );
      expect(limited.models.length, 1);
      expect(limited.limited, isTrue);
    },
  );
  test('entry and elapsed budgets return explicit partial status', () async {
    await model(root, 'a.gguf');
    await model(root, 'b.gguf');
    final r = await scanGgufModels(
      [root.path],
      control: ModelScanControl(),
      maxEntries: 1,
    );
    expect(r.limited, isTrue);
    expect(r.visited, 1);
    final t = await scanGgufModels(
      [root.path],
      control: ModelScanControl(),
      timeBudget: const Duration(microseconds: 1),
    );
    expect(t.limited, isTrue);
  });
  test('cancellation before and during scan is observed', () async {
    await model(root, 'a.gguf');
    await model(root, 'b.gguf');
    final pre = ModelScanControl()..cancel();
    final stopped = await scanGgufModels([root.path], control: pre);
    expect(stopped.cancelled, isTrue);
    expect(stopped.models, isEmpty);
    final mid = ModelScanControl();
    final partial = await scanGgufModels(
      [root.path],
      control: mid,
      onProgress: (visited, files) {
        if (files == 1) mid.cancel();
      },
    );
    expect(partial.cancelled, isTrue);
    expect(partial.models.length, 1);
  });
  test(
    'metadata-only registry roundtrip keeps IDs and missing roots without activating models',
    () async {
      final f = await model(root, 'one.gguf');
      final found = await scanGgufModels([
        root.path,
      ], control: ModelScanControl());
      final saved = ModelCatalog(roots: [root.path]).merge(found.models);
      final next = ModelCatalog.decode(saved.encode()).merge([]);
      expect(next.models.single.id, saved.models.single.id);
      expect(next.roots, [root.path]);
      expect(next.models.single.paths, [f.path]);
      expect(next.encode(), isNot(contains('semanticModelId')));
      expect(next.encode(), isNot(contains('chatModel')));
      expect(
        () => ModelCatalog.decode('{"version":999}'),
        throwsFormatException,
      );
    },
  );
  group('SQLite catalog', () {
    late Database db;
    late ModelCatalogStore store;
    setUp(() async {
      sqfliteFfiInit();
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute(
        'CREATE TABLE local_meta(key TEXT PRIMARY KEY,value TEXT)',
      );
      store = ModelCatalogStore(db);
    });
    tearDown(() async {
      await db.close();
    });
    testWidgets(
      'catalog uses a readable surface in Basair light and dark themes',
      (tester) async {
        for (final night in [false, true]) {
          final theme = originalTheme(night: night);
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              home: AiModelCatalogPage(store: store),
            ),
          );
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          });
          await tester.pumpAndSettle();
          expect(
            tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
            theme.colorScheme.surface,
          );
          final a = theme.colorScheme.surface.computeLuminance(),
              b = theme.colorScheme.onSurface.computeLuminance();
          expect(
            ((a > b ? a : b) + .05) / ((a < b ? a : b) + .05),
            greaterThan(4.5),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull);
      },
    );
    test(
      'persistent catalog touches one meta key and invalid save preserves prior state',
      () async {
        final found = await scanGgufModels([
          (await model(root, 'a.gguf')).path,
        ], control: ModelScanControl());
        final catalog = ModelCatalog(roots: [root.path]).merge(found.models);
        await store.save(catalog);
        await db.insert('local_meta', {
          'key': 'ai_performance',
          'value': 'unchanged',
        });
        expect(
          (await ModelCatalogStore(db).load()).models.single.id,
          catalog.models.single.id,
        );
        await expectLater(
          store.save(ModelCatalog(roots: List.filled(33, 'x'))),
          throwsFormatException,
        );
        expect((await store.load()).models.single.id, catalog.models.single.id);
        expect(
          (await db.query(
            'local_meta',
            where: 'key=?',
            whereArgs: ['ai_performance'],
          )).single['value'],
          'unchanged',
        );
        await store.save(ModelCatalog(roots: catalog.roots));
        expect(await File(catalog.models.single.paths.first).exists(), isTrue);
      },
    );
    testWidgets(
      'UI adds roots scans restores records and deletes registration not weights',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final f = (await tester.runAsync(
          () => model(root, 'مجلد عربي/fixture.gguf'),
        ))!;
        Future<void> tick() async {
          await tester.runAsync(() async {
            for (var i = 0; i < 20; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 30));
              await tester.pump();
            }
          });
          await tester.pumpAndSettle();
        }

        Widget page() => MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: AiModelCatalogPage(store: store),
          ),
        );
        await tester.pumpWidget(page());
        await tick();
        await tester.enterText(
          find.byKey(const Key('catalog-root-input')),
          f.parent.path,
        );
        await tester.tap(find.byKey(const Key('catalog-add-root')));
        await tick();
        await tester.tap(find.byKey(const Key('catalog-scan')));
        await tick();
        expect(find.text('نموذج اختبار عربي'), findsOneWidget);
        final saved = (await tester.runAsync(() => store.load()))!;
        final id = saved.models.single.id;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.pumpWidget(page());
        await tick();
        expect(find.byKey(ValueKey('catalog-model-$id')), findsOneWidget);
        await tester.ensureVisible(find.text('نموذج اختبار عربي'));
        await tester.tap(find.text('نموذج اختبار عربي'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(ValueKey('catalog-remove-$id')));
        await tester.tap(find.byKey(ValueKey('catalog-remove-$id')));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'إزالة التسجيل'));
        await tick();
        expect((await tester.runAsync(() => store.load()))!.models, isEmpty);
        expect(await tester.runAsync(() => f.exists()), isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  });
}
