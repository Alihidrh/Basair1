import 'dart:convert';
import 'dart:io';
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
      expect(e.embeddingPath, endsWith('models/embedding.gguf'));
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
  test(
    'authenticated local rerank request and unload lifecycle use bundled server only',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final dir = await Directory('.test-data').absolute.createTemp('ranks_');
      RankProcess? process;
      final serverFile = File(
        '${dir.path}/engine-modern/cpu/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
      );
      await serverFile.parent.create(recursive: true);
      await serverFile.writeAsString('placeholder');
      await Directory('${dir.path}/models').create();
      await File('${dir.path}/models/reranker.gguf').writeAsString('GGUF');
      final e = LocalAiEngine(
        directory: dir,
        acceleration: 'cpu',
        launchProcess: (exe, args, cwd, env) async {
          expect(exe, serverFile.path);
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
        final jais = LocalAiEngine(
          options: const AiOptions(chatModel: 'jais3'),
        );
        final old = LocalAiEngine();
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
          await expectLater(
            LocalAiResearch(store, old).run(job),
            throwsStateError,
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
