import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_retrieval.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'package:albaynat_true_rebuild/local_ai_research.dart';
import 'ai_memory_recovery_test.dart' show FakeProcess;
import 'local_ai_test.dart' show FakeAi;

class RankedAi extends FakeAi implements AiRerankBackend, AiAnalysisBackend {
  final batches = <List<String>>[];
  int analysisBudget = 0;
  void Function()? onRank;
  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) async {
    batches.add(documents);
    onRank?.call();
    return [for (var i = 0; i < documents.length; i++) AiRank(i, i.toDouble())];
  }

  @override
  Future<String> completeAnalysis(
    List<Map<String, String>> messages, {
    int maxTokens = 1024,
    void Function(String)? onText,
  }) async {
    analysisBudget = maxTokens;
    prompts.add(messages);
    return 'تحليل موثق [1]';
  }
}

class RealHttp extends HttpOverrides {}

class RankProcess extends FakeProcess {
  RankProcess(super.arguments);
  Map<String, dynamic>? rankedRequest;
  @override
  Future<void> begin() async {
    final port = int.parse(arguments[arguments.indexOf('--port') + 1]);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server!.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      request.response.headers.contentType = ContentType.json;
      if (request.headers.value(HttpHeaders.authorizationHeader) !=
          'Bearer $secret') {
        request.response.statusCode = 401;
      } else if (request.uri.path == '/health') {
        request.response.write('{}');
      } else if (request.uri.path == '/v1/rerank') {
        rankedRequest = jsonDecode(body) as Map<String, dynamic>;
        request.response.write(
          jsonEncode({
            'results': [
              {'index': 1, 'relevance_score': .9},
              {'index': 0, 'relevance_score': .1},
            ],
          }),
        );
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('operational paths round-trip without exposing database settings', () {
    final paths = AiLocalPaths.fromJson({
      'models': ' نماذجي ',
      'cpu': 'runtime/cpu.exe',
      'vulkan': null,
      'modernCpu': 99,
      'modernVulkan': 'حديث/server.exe',
      'database': 'ignored',
    });
    expect(paths.models, 'نماذجي');
    expect(paths.vulkan, isEmpty);
    expect(paths.modernCpu, isEmpty);
    expect(
      AiLocalPaths.fromJson(
        jsonDecode(jsonEncode(paths.toJson())) as Map<String, dynamic>,
      ).toJson(),
      paths.toJson(),
    );
    expect(paths.toJson(), isNot(contains('database')));
  });
  test('relative Arabic paths resolve from executable root, not cwd', () {
    final e = LocalAiEngine(
      applicationRoot: '/portable/Basair',
      directory: Directory('ai'),
      paths: const AiLocalPaths(
        models: '../نماذج عربية',
        cpu: 'محركات قديمة/cpu.exe',
        modernCpu: 'محركات حديثة/cpu.exe',
        modernVulkan: '/disk2/gpu.exe',
      ),
      jaisModelFile: '../نماذج عربية/JAIS.gguf',
      options: const AiOptions(chatModel: 'jais3'),
    );
    expect(e.embeddingPath, p.normalize('/portable/نماذج عربية/embedding.gguf'));
    expect(e.chatPath, p.normalize('/portable/نماذج عربية/JAIS.gguf'));
    expect(
      e.enginePath('embedding', 'cpu'),
      p.normalize('/portable/Basair/محركات قديمة/cpu.exe'),
    );
    expect(
      e.enginePath('chat', 'cpu'),
      p.normalize('/portable/Basair/محركات حديثة/cpu.exe'),
    );
    expect(e.enginePath('reranker', 'vulkan'), p.normalize('/disk2/gpu.exe'));
    expect(e.directory.path, p.normalize('/portable/Basair/ai'));
  });
  test(
    'missing explicit engine does not silently fall back or launch',
    () async {
      final temp = await Directory(
        '.test-data',
      ).absolute.createTemp('path_missing_');
      var launches = 0;
      final model = File('${temp.path}/models/chat-00001-of-00002.gguf');
      await model.parent.create(recursive: true);
      await model.writeAsString('GGUF test');
      final e = LocalAiEngine(
        directory: temp,
        paths: AiLocalPaths(cpu: '${temp.path}/قرص مفصول/server.exe'),
        options: const AiOptions(gpuLayers: 0),
        launchProcess: (exe, args, cwd, env) async {
          launches++;
          throw StateError('must not launch');
        },
      );
      try {
        await expectLater(
          e.complete([
            {'role': 'user', 'content': 'اختبار'},
          ]),
          throwsA(
            isA<AiEngineLoadFailure>().having(
              (e) => e.message,
              'repair action',
              contains('إعادة الربط'),
            ),
          ),
        );
        expect(launches, 0);
        expect(await model.readAsString(), 'GGUF test');
      } finally {
        await e.stop();
        await temp.delete(recursive: true);
      }
    },
  );
  test(
    'relinked embedding cannot reuse an incompatible index identity',
    () async {
      final temp = await Directory(
        '.test-data',
      ).absolute.createTemp('path_identity_');
      final model = File('${temp.path}/embedding.gguf');
      await model.writeAsString('GGUF wrong weights');
      final e = LocalAiEngine(paths: AiLocalPaths(models: temp.path));
      try {
        await expectLater(e.embed('سؤال'), throwsFormatException);
        expect(await model.readAsString(), 'GGUF wrong weights');
      } finally {
        await e.stop();
        await temp.delete(recursive: true);
      }
    },
  );
  test(
    'relink and restart preserve selected absolute paths without copying',
    () async {
      final temp = await Directory(
        '.test-data',
      ).absolute.createTemp('path_relink_');
      final source = Directory('${temp.path}/قرص أول/نماذج');
      await source.create(recursive: true);
      final model = File('${source.path}/embedding.gguf');
      await model.writeAsString('GGUF fixture');
      final moved = await source.rename('${temp.path}/نماذج منقولة');
      final saved = jsonEncode(AiLocalPaths(models: moved.path).toJson());
      final restarted = LocalAiEngine(
        paths: AiLocalPaths.fromJson(jsonDecode(saved) as Map<String, dynamic>),
      );
      expect(restarted.embeddingPath, p.normalize(p.join(moved.path, 'embedding.gguf')));
      expect(
        await File(restarted.embeddingPath).readAsString(),
        'GGUF fixture',
      );
      expect(await source.exists(), isFalse);
      await restarted.stop();
      await temp.delete(recursive: true);
    },
  );
  test('old options stay legacy; new role settings round-trip and clamp', () {
    expect(AiOptions.fromJson({}).usesJais, isFalse);
    expect(AiOptions.fromJson({}).reranking, isFalse);
    final a = AiOptions.fromJson({
      'chatModel': 'jais3',
      'reranking': true,
      'analysisTokens': 99999,
      'rerankCandidates': 1000,
    });
    expect(a.usesJais, isTrue);
    expect(a.analysisTokens, 2048);
    expect(a.rerankCandidates, 64);
    expect(AiOptions.fromJson(a.toJson()).toJson(), a.toJson());
    expect(ResearchOptions.fromJson({'reranking': true}).reranking, isTrue);
  });
  test(
    'Jais uses separate modern engine and template without changing embedding identity',
    () {
      final e = LocalAiEngine(
        directory: Directory('/bundle'),
        options: const AiOptions(chatModel: 'jais3', gpuLayers: 0),
      );
      expect(e.chatPath, endsWith('Jais-3-7B-Q4_K_M.gguf'));
      expect(e.embeddingPath, endsWith(p.join('models', 'embedding.gguf')));
      expect(e.enginePath('chat', 'cpu'), contains('engine-modern'));
      expect(e.enginePath('reranker', 'cpu'), contains('engine-modern'));
      expect(
        e.enginePath('embedding', 'cpu'),
        isNot(contains('engine-modern')),
      );
      final args = e.arguments('chat', 1234, e.chatPath, false);
      expect(args, contains('--jinja'));
      expect(args, contains('--no-repack'));
      expect(args[args.indexOf('--host') + 1], '127.0.0.1');
      expect(args[args.indexOf('--n-gpu-layers') + 1], '0');
      expect(
        e.arguments('reranker', 1235, e.rerankerPath, false),
        containsAll(['--reranking', '--pooling', 'rank']),
      );
    },
  );
  test('rank parser preserves original indices and deterministic ties', () {
    final ranks = parseAiRanks({
      'results': [
        {'index': 1, 'relevance_score': .8},
        {'index': 0, 'relevance_score': .8},
      ],
    }, 2);
    expect(ranks.map((r) => r.index), [0, 1]);
  });
  for (final values in [
    [
      {'index': 0, 'relevance_score': .1},
      {'index': 0, 'relevance_score': .9},
    ],
    [
      {'index': 2, 'relevance_score': .1},
      {'index': 1, 'relevance_score': .9},
    ],
    [
      {'index': 0, 'relevance_score': double.nan},
      {'index': 1, 'relevance_score': .9},
    ],
    [
      {'index': 0, 'relevance_score': .1},
    ],
  ]) {
    test('reject malformed ranking ${values.toString()}', () {
      expect(() => parseAiRanks({'results': values}, 2), throwsFormatException);
    });
  }
  test(
    'reranking batches preserve body IDs and cosine without inventing sources',
    () async {
      final ai = RankedAi();
      final input = [
        for (var i = 0; i < 5; i++)
          AiSource(
            documentId: 'doc$i',
            sequence: '1',
            title: 'عنوان',
            body: 'العلم والعمل $i',
            score: .5,
          ),
      ];
      final output = await rerankEvidence(ai, 'العلم', input, batchSize: 2);
      expect(ai.batches.map((b) => b.length), [2, 2, 1]);
      expect(
        output.map((s) => s.documentId).toSet(),
        input.map((s) => s.documentId).toSet(),
      );
      expect(output.every((s) => input.contains(s) && s.score == .5), isTrue);
    },
  );
  test(
    'cancellation rejects ranked response before returning sources',
    () async {
      var cancelled = false;
      final ai = RankedAi()..onRank = (() => cancelled = true);
      await expectLater(
        rerankEvidence(ai, 'العلم', [
          const AiSource(
            documentId: 'a',
            sequence: '1',
            title: 'ع',
            body: 'العلم',
            score: 0,
          ),
        ], cancelled: () => cancelled),
        throwsA(isA<AiCancelled>()),
      );
    },
  );
  test(
    'streaming hash verification rejects corrupt and truncated files',
    () async {
      final dir = await Directory('.test-data').absolute.createTemp('hash_');
      try {
        final bytes = utf8.encode('GGUF test model');
        final file = await File('${dir.path}/model.gguf').writeAsBytes(bytes);
        await verifyAiModel(
          file,
          bytes: bytes.length,
          hash: sha256.convert(bytes).toString(),
        );
        await expectLater(
          verifyAiModel(file, bytes: bytes.length, hash: 'wrong'),
          throwsFormatException,
        );
        await expectLater(
          verifyAiModel(file, bytes: bytes.length + 1, hash: 'wrong'),
          throwsFormatException,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
  for (final relinked in [false, true]) {
    test(
      'authenticated local rerank launcher and unload lifecycle (relinked=$relinked)',
      () => HttpOverrides.runWithHttpOverrides(() async {
        final dir = await Directory('.test-data').absolute.createTemp('ranks_');
        RankProcess? process;
        final serverFile = File(
          relinked
              ? '${dir.path}/محرك خارجي/server.exe'
              : '${dir.path}/engine-modern/cpu/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
        );
        await serverFile.parent.create(recursive: true);
        await serverFile.writeAsString('placeholder');
        await Directory('${dir.path}/models').create();
        await File('${dir.path}/models/reranker.gguf').writeAsString('GGUF');
        final e = LocalAiEngine(
          directory: dir,
          acceleration: 'cpu',
          paths: relinked
              ? AiLocalPaths(modernCpu: serverFile.path)
              : const AiLocalPaths(),
          launchProcess: (exe, args, cwd, env) async {
            expect(exe, p.normalize(serverFile.path));
            expect(cwd, p.normalize(serverFile.parent.path));
            expect(
              args[args.indexOf('--model') + 1],
              p.join(dir.path, 'models', 'reranker.gguf'),
            );
            process = RankProcess(args)..secret = env['LLAMA_API_KEY'];
            await process!.begin();
            return process!;
          },
        );
        try {
          final result = await e.rerank('السؤال', ['الأول', 'الثاني']);
          expect(result.first.index, 1);
          expect(process!.rankedRequest!['top_n'], 2);
          expect(process!.rankedRequest!['documents'], ['الأول', 'الثاني']);
          expect(e.diagnosticReport(), isNot(contains(process!.secret!)));
          await e.stop();
          expect(process!.done.isCompleted, isTrue);
        } finally {
          await e.stop();
          await dir.delete(recursive: true);
        }
      }, RealHttp()),
    );
  }
  group('scoped corpus integration', () {
    late Directory root;
    late LibraryDatabase db;
    late LocalAiStore store;
    setUpAll(() async {
      root = await Directory('.test-data').absolute.createTemp('bundle_');
      db = await LibraryDatabase.open(supportDirectory: root);
      await db.db.delete('segments');
      for (final code in ['rankA', 'rankB', 'outside']) {
        await db.saveDocument(
          code: code,
          title: code,
          subtitle: '',
          date: '',
          audio: '',
          video: '',
          categoryIds: {},
        );
        await db.saveSegment(
          'arabic:$code',
          sequence: '1',
          body: 'العِلْمُ والعمل والتطبيق $code',
        );
      }
      store = LocalAiStore(db);
      await store.initialize();
    });
    tearDownAll(() async {
      store.closeSearch();
      await db.close();
      await root.delete(recursive: true);
    });
    test(
      'FTS5 normalizes Arabic and enforces explicit document scope',
      () async {
        final rows = await store.lexicalCandidates(
          'العلم',
          documentIds: ['arabic:rankA'],
        );
        expect(store.ftsAvailable, isTrue);
        expect(rows.single['document_id'], 'arabic:rankA');
        expect(
          await store.lexicalCandidates('العلم', documentIds: []),
          isEmpty,
        );
        expect(await store.lexicalCandidates('" OR * NEAR('), isA<List>());
      },
    );
    test(
      'FTS5 stays synchronized across paragraph insert update delete and title edits',
      () async {
        await store.ensureLexicalIndex();
        await db.saveSegment('arabic:rankA', sequence: '2', body: 'مفردةفريدة');
        expect(await store.lexicalCandidates('مفردةفريدة'), hasLength(1));
        await db.db.rawUpdate(
          "UPDATE segments SET body='مفردةبديلة' WHERE document_id=? AND sequence='2'",
          ['arabic:rankA'],
        );
        expect(await store.lexicalCandidates('مفردةفريدة'), isEmpty);
        expect(await store.lexicalCandidates('مفردةبديلة'), hasLength(1));
        await db.db.rawUpdate('UPDATE documents SET title=? WHERE id=?', [
          'عنوانفريد',
          'arabic:rankA',
        ]);
        expect(await store.lexicalCandidates('عنوانفريد'), hasLength(2));
        await db.db.delete(
          'segments',
          where: 'document_id=? AND sequence=?',
          whereArgs: ['arabic:rankA', '2'],
        );
        expect(await store.lexicalCandidates('مفردةبديلة'), isEmpty);
      },
    );
    test(
      'service reranks only allowed sources and analysis bypasses quick chat output cap',
      () async {
        final ai = RankedAi();
        final reply =
            await LocalAiService(
              store,
              ai,
              options: const AiOptions(reranking: true, analysisTokens: 1536),
            ).answer(
              'العلم',
              mode: 'analysis',
              documentIds: ['arabic:rankA', 'arabic:rankB'],
            );
        expect(ai.batches, isNotEmpty);
        expect(
          ai.batches.expand((b) => b).any((s) => s.contains('outside')),
          isFalse,
        );
        expect(
          reply.sources.every((s) => s.documentId != 'arabic:outside'),
          isTrue,
        );
        expect(ai.analysisBudget, 1536);
      },
    );
    test(
      'research saves selected model and refuses mixed-model resume before generation',
      () async {
        // Starting a local research job now fingerprints its engine bundle.
        // These inert files are sufficient: this test must never run inference.
        final executable = await File(
          '${root.path}/research-engine.exe',
        ).writeAsString('synthetic research engine');
        var launches = 0;
        Future<Process> refuseLaunch(
          String executable,
          List<String> arguments,
          String workingDirectory,
          Map<String, String> environment,
        ) async {
          launches++;
          throw StateError('model mismatch must be rejected before generation');
        }

        final jais = LocalAiEngine(
          acceleration: 'cpu',
          paths: AiLocalPaths(modernCpu: executable.path),
          options: const AiOptions(chatModel: 'jais3'),
          launchProcess: refuseLaunch,
        );
        final old = LocalAiEngine(launchProcess: refuseLaunch);
        try {
          final research = LocalAiResearch(store, jais);
          final job = await research.start(
            'العلم',
            const ResearchOptions(
              exhaustive: true,
              documentIds: ['arabic:rankA'],
            ),
          );
          final row = (await research.jobs()).firstWhere((r) => r['id'] == job);
          final saved = ResearchOptions.fromJson(
            jsonDecode(row['options'] as String) as Map<String, dynamic>,
          );
          expect(saved.model, 'jais3');
          expect(saved.runtimeIdentity, startsWith('basair-research-runtime-v1:'));
          await expectLater(
            LocalAiResearch(store, old).run(job),
            throwsA(
              isA<StateError>().having(
                (error) => error.message,
                'model mismatch reason',
                contains('هذا البحث بدأ بنموذج jais3'),
              ),
            ),
          );
          expect(launches, 0);
          expect(
            (await research.jobs()).firstWhere((r) => r['id'] == job),
            row,
          );
        } finally {
          await jais.stop();
          await old.stop();
        }
      },
    );
    test('corpus edits during reranking reject stale evidence', () async {
      // Use an awaited backend mutation to make this regression deterministic.
      final mutator = MutatingAi(store);
      await expectLater(
        LocalAiService(
          store,
          mutator,
          options: const AiOptions(reranking: true),
        ).answer('العلم'),
        throwsStateError,
      );
    });
  });
}

class MutatingAi extends RankedAi {
  MutatingAi(this.store);
  final LocalAiStore store;
  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) async {
    await store.db.rawUpdate(
      'UPDATE ai_corpus_revision SET value=value+1 WHERE id=1',
    );
    return super.rerank(query, documents);
  }
}
