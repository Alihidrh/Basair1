import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_runtime_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_options.dart';

void main() {
  late Directory root;
  late File exe, dll;
  setUp(() async {
    root = await Directory('.test-data').absolute.createTemp('runtime_');
    exe = await File('${root.path}/محرك.exe').writeAsString('exe content');
    dll = await File('${root.path}/ggml.DLL').writeAsString('dll content');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  Future<AiRuntimeBundle> fingerprint() =>
      fingerprintAiRuntime(exe.path, control: WeightHashControl());
  test(
    'content identity includes EXE and case-insensitive DLL names, not paths or timestamps',
    () async {
      final first = await fingerprint();
      final other = await Directory('${root.path}/moved').create();
      final renamed = await exe.copy('${other.path}/renamed.exe');
      await dll.copy('${other.path}/GGML.dll');
      final second = await fingerprintAiRuntime(
        renamed.path,
        control: WeightHashControl(),
      );
      expect(first.id, second.id);
      expect(first.files.map((f) => f['name']), ['@executable', 'ggml.dll']);
      expect(() => first.files.add({}), throwsUnsupportedError);
    },
  );
  test(
    'changing DLL or EXE bytes changes identity and invalidates cheap guard',
    () async {
      final first = await fingerprint();
      await dll.writeAsString('changed DLL');
      await expectLater(first.assertUnchanged(), throwsStateError);
      final second = await fingerprint();
      expect(first.id, isNot(second.id));
      await exe.writeAsString('changed EXE');
      expect((await fingerprint()).id, isNot(second.id));
    },
  );
  test(
    'adding removing or renaming DLL is visible while unrelated files are ignored',
    () async {
      final first = await fingerprint();
      await File(
        '${root.path}/notes.txt',
      ).writeAsString('not a runtime dependency');
      await first.assertUnchanged();
      expect((await fingerprint()).id, first.id);
      final added = await File(
        '${root.path}/backend.dll',
      ).writeAsString('backend');
      await expectLater(first.assertUnchanged(), throwsStateError);
      final second = await fingerprint();
      expect(first.id, isNot(second.id));
      await added.delete();
      expect((await fingerprint()).id, first.id);
      await dll.rename('${root.path}/renamed.dll');
      expect((await fingerprint()).id, isNot(first.id));
    },
  );
  test(
    'case collisions, symlink DLLs and empty files never get a partial identity',
    () async {
      if (!Platform.isWindows) {
        final duplicate = await File(
          '${root.path}/GGML.dll',
        ).writeAsString('other');
        await expectLater(fingerprint(), throwsFormatException);
        await duplicate.delete();
        final link = await Link('${root.path}/link.dll').create(dll.path);
        await expectLater(fingerprint(), throwsA(isA<FileSystemException>()));
        await link.delete();
      }
      await dll.writeAsString('');
      await expectLater(fingerprint(), throwsA(isA<FileSystemException>()));
    },
  );
  test(
    'bounds reject oversized sparse DLL and too many files before hashing',
    () async {
      final handle = await dll.open(mode: FileMode.write);
      await handle.truncate(512 * 1024 * 1024 + 1);
      await handle.close();
      await expectLater(fingerprint(), throwsA(isA<FileSystemException>()));
      await dll.writeAsString('small');
      for (var i = 0; i < 127; i++) {
        await File('${root.path}/file$i.dll').writeAsString('x');
      }
      await expectLater(fingerprint(), throwsFormatException);
    },
  );
  test(
    'cancellation and overall deadline produce no partial manifest',
    () async {
      await expectLater(
        fingerprintAiRuntime(exe.path, control: WeightHashControl()..cancel()),
        throwsA(isA<WeightCancelled>()),
      );
      await expectLater(
        fingerprintAiRuntime(
          exe.path,
          control: WeightHashControl(),
          timeout: Duration.zero,
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect((await fingerprint()).files.length, 2);
    },
  );
  test(
    'research identity includes role mapping and configuration, never absolute paths',
    () async {
      final b = await fingerprint();
      final a = researchRuntimeId(
        {'chat:cpu': b},
        {'threads': 2, 'mode': 'cpu'},
      );
      expect(
        researchRuntimeId({'chat:cpu': b}, {'mode': 'cpu', 'threads': 2}),
        a,
      );
      expect(
        researchRuntimeId({'chat:cpu': b}, {'threads': 3, 'mode': 'cpu'}),
        isNot(a),
      );
      expect(
        researchRuntimeId({'embedding:cpu': b}, {'threads': 2, 'mode': 'cpu'}),
        isNot(a),
      );
      expect(
        researchRuntimeId(
          {'chat:cpu': b, 'chat:vulkan': null},
          {'threads': 2, 'mode': 'cpu'},
        ),
        isNot(a),
      );
    },
  );
  Future<void> engineFixture() async {
    final dir = await Directory(
      '${root.path}/ai/engine/cpu',
    ).create(recursive: true);
    await exe.copy(
      '${dir.path}/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
    );
    await dll.copy('${dir.path}/ggml.dll');
  }

  LocalAiEngine engine({
    String acceleration = 'cpu',
    AiOptions options = const AiOptions(),
  }) => LocalAiEngine(
    applicationRoot: root.path,
    acceleration: acceleration,
    options: options,
    launchProcess: (_, _, _, _) async =>
        throw StateError('fingerprinting must not launch an executable'),
  );
  test(
    'local research guard does not load models, changes with settings, and rejects changed DLL',
    () async {
      await engineFixture();
      final first = engine();
      final id = await first.prepareResearchRuntime(includeRetrieval: false);
      expect(id, startsWith('basair-research-runtime-v1:'));
      await first.validateResearchRuntime();
      await expectLater(
        first.prepareResearchRuntime(includeRetrieval: false),
        throwsStateError,
      );
      await first
          .validateResearchRuntime(); // Rejected second owner did not release it.
      first.releaseResearchRuntime();
      expect(await first.prepareResearchRuntime(includeRetrieval: false), id);
      first.releaseResearchRuntime();
      final other = engine(options: const AiOptions(temperature: .5));
      expect(
        await other.prepareResearchRuntime(includeRetrieval: false),
        isNot(id),
      );
      other.releaseResearchRuntime();
      await first.prepareResearchRuntime(includeRetrieval: false);
      await File(
        '${root.path}/ai/engine/cpu/ggml.dll',
      ).writeAsString('different');
      await expectLater(first.validateResearchRuntime(), throwsStateError);
      first.releaseResearchRuntime();
      await first.stop();
      await other.stop();
    },
  );
  test(
    'chat and research share an exclusive lease but have distinct stable IDs',
    () async {
      await engineFixture();
      final local = engine();
      final chat = await local.prepareChatRuntime(includeRetrieval: false);
      expect(parseChatRuntimeIdentity(chat), chat);
      await expectLater(
        local.prepareResearchRuntime(includeRetrieval: false),
        throwsStateError,
      );
      await local.validateChatRuntime();
      local.releaseChatRuntime();
      final research = await local.prepareResearchRuntime(
        includeRetrieval: false,
      );
      expect(chatRuntimeId(research), chat);
      local.releaseResearchRuntime();
      expect(await local.prepareChatRuntime(includeRetrieval: false), chat);
      local.releaseChatRuntime();
      final configured = engine(options: const AiOptions(temperature: .5));
      expect(
        await configured.prepareChatRuntime(includeRetrieval: false),
        isNot(chat),
      );
      configured.releaseChatRuntime();
      await configured.stop();
      await local.stop();
    },
  );
  test(
    'missing fallback appearing and cancellation invalidate active guard',
    () async {
      await engineFixture();
      final local = engine(acceleration: 'auto');
      await local.prepareResearchRuntime(includeRetrieval: false);
      final vulkan = await Directory('${root.path}/ai/engine/vulkan').create();
      await exe.copy(
        '${vulkan.path}/${Platform.isWindows ? 'llama-server.exe' : 'llama-server'}',
      );
      await expectLater(local.validateResearchRuntime(), throwsStateError);
      local.releaseResearchRuntime();
      await local.prepareResearchRuntime(includeRetrieval: false);
      local.cancel();
      await expectLater(
        local.validateResearchRuntime(),
        throwsA(isA<AiCancelled>()),
      );
      local.releaseResearchRuntime();
      await local.stop();
    },
  );
}
