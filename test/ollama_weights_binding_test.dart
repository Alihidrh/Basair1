import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ollama_weights_binding.dart';
import 'package:albaynat_true_rebuild/ai_ollama_storage.dart'
    show ollamaModelLayer;

void main() {
  late Directory root;
  late WeightHashControl control;
  final weightBytes = utf8.encode('GGUF-' * 1000);
  late String weightDigest;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('basair-weights-binding-');
    control = WeightHashControl();
    weightDigest = 'sha256:${sha256.convert(weightBytes)}';
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  Future<String> writeModel({
    String model = 'qwen2:latest',
    List<int>? layer,
    String? layerDigest,
    String? mediaType,
    int layerCount = 1,
    Map<String, Object?>? extraLayer,
  }) async {
    final segments = model.split(':');
    final path = p.joinAll([
      root.path,
      'manifests',
      'registry.ollama.ai',
      ...segments.first.split('/'),
      segments.length == 2 ? segments.last : 'latest',
    ]);
    final bytes = layer ?? weightBytes;
    final digest = layerDigest ?? 'sha256:${sha256.convert(bytes)}';
    await Directory(p.dirname(path)).create(recursive: true);
    await Directory(p.join(root.path, 'blobs')).create(recursive: true);
    await File(p.join(root.path, 'blobs', digest.replaceFirst(':', '-')))
        .writeAsBytes(bytes, flush: true);
    final manifest = <String, Object?>{
      'schemaVersion': 2,
      'mediaType': 'application/vnd.docker.distribution.manifest.v2+json',
      'config': {
        'mediaType': 'application/vnd.docker.container.image.v1+json',
        'digest': 'sha256:${'e' * 64}',
        'size': 12,
      },
      'layers': [
        for (var i = 0; i < layerCount; i++)
          {
            'mediaType': mediaType ?? ollamaModelLayer,
            'digest': digest,
            'size': bytes.length,
          },
        if (extraLayer != null) extraLayer,
      ],
    };
    final encoded = utf8.encode(jsonEncode(manifest));
    await File(path).writeAsBytes(encoded, flush: true);
    return sha256.convert(encoded).toString();
  }

  Future<OllamaWeightsBinding> bind(String model, String registration) =>
      bindOllamaWeightsToRegistration(
        storeRoot: root.path,
        model: model,
        registrationDigest: registration,
        control: control,
      );

  test('binds a registered digest to hashed model layer bytes', () async {
    final digest = await writeModel();
    final progress = <(int, int)>[];
    final binding = await bindOllamaWeightsToRegistration(
      storeRoot: root.path,
      model: 'qwen2:latest',
      registrationDigest: 'sha256:$digest',
      control: control,
      onProgress: (done, total) => progress.add((done, total)),
    );
    expect(binding.registrationDigest, 'sha256:$digest');
    expect(binding.manifestDigest, 'sha256:$digest');
    expect(binding.modelLayerDigest, weightDigest);
    expect(binding.modelLayerBytes, weightBytes.length);
    expect(binding.model, 'qwen2:latest');
    expect(binding.id, startsWith('basair-ollama-weights-v1:'));
    expect(progress, isNotEmpty);
    expect(progress.last.$1, weightBytes.length);
    expect(progress.last.$2, weightBytes.length);
    final json = binding.toJson();
    final restored = OllamaWeightsBinding.fromJson(json);
    expect(restored.id, binding.id);
    expect(restored.manifestDigest, binding.manifestDigest);
  });

  test('accepts an unprefixed digest, a namespace and the implicit latest tag',
      () async {
    final digest = await writeModel(model: 'library/qwen2');
    final a = await bind('library/qwen2', digest);
    final b = await bind('library/qwen2:latest', 'sha256:$digest');
    expect(a.modelLayerDigest, b.modelLayerDigest);
    expect(a.manifestDigest, b.manifestDigest);
  });

  test('a registration digest for another manifest is refused', () async {
    await writeModel();
    await expectLater(
      bind('qwen2:latest', 'sha256:${'b' * 64}'),
      throwsFormatException,
    );
  });

  test('a tampered weight file of the same size is refused', () async {
    final digest = await writeModel();
    final path = p.join(root.path, 'blobs', weightDigest.replaceFirst(':', '-'));
    final changed = List<int>.of(weightBytes);
    changed[changed.length - 1] = changed.last ^ 1;
    await File(path).writeAsBytes(changed, flush: true);
    await expectLater(bind('qwen2:latest', digest), throwsFormatException);
  });

  test('a missing weight file is refused before any hashing', () async {
    final digest = await writeModel();
    await File(
      p.join(root.path, 'blobs', weightDigest.replaceFirst(':', '-')),
    ).delete();
    await expectLater(bind('qwen2:latest', digest), throwsFormatException);
  });

  test('a weight file whose size disagrees with the manifest is refused',
      () async {
    final digest = await writeModel();
    await File(
      p.join(root.path, 'blobs', weightDigest.replaceFirst(':', '-')),
    ).writeAsBytes(utf8.encode('short'), flush: true);
    await expectLater(bind('qwen2:latest', digest), throwsFormatException);
  });

  test('a missing manifest is refused with a safe message', () async {
    final digest = await writeModel();
    await File(
      p.join(
        root.path,
        'manifests',
        'registry.ollama.ai',
        'qwen2',
        'latest',
      ),
    ).delete();
    await expectLater(
      bind('qwen2:latest', digest),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('manifest'),
        ),
      ),
    );
  });

  test('zero or two model layers are refused', () async {
    final none = await writeModel(mediaType: 'application/vnd.ollama.image.template');
    await expectLater(bind('qwen2:latest', none), throwsFormatException);
    final two = await writeModel(layerCount: 2);
    await expectLater(bind('qwen2:latest', two), throwsFormatException);
  });

  test('a layer digest that is not a sha256 digest is refused', () async {
    final digest = await writeModel(layerDigest: 'md5:abc');
    await expectLater(bind('qwen2:latest', digest), throwsFormatException);
  });

  test('a manifest larger than the bound is refused', () async {
    final path = p.join(
      root.path,
      'manifests',
      'registry.ollama.ai',
      'qwen2',
      'latest',
    );
    await Directory(p.dirname(path)).create(recursive: true);
    final encoded = utf8.encode(
      jsonEncode({'layers': []}) + ' ' * 300000,
    );
    await File(path).writeAsBytes(encoded, flush: true);
    await expectLater(
      bind('qwen2:latest', sha256.convert(encoded).toString()),
      throwsFormatException,
    );
  });

  test('a symlinked manifest is refused even when its content matches',
      () async {
    final digest = await writeModel();
    final path = p.join(
      root.path,
      'manifests',
      'registry.ollama.ai',
      'qwen2',
      'latest',
    );
    final copy = File('${root.path}/moved-manifest.json');
    await File(path).rename(copy.path);
    await Link(path).create(copy.path);
    await expectLater(bind('qwen2:latest', digest), throwsFormatException);
  });

  test('unsafe model names and store roots are refused before any read',
      () async {
    for (final model in ['', '../qwen2', 'qwen2:tag:extra', 'a/b/c', 'x y']) {
      await expectLater(bind(model, 'sha256:${'a' * 64}'), throwsFormatException);
    }
    for (final store in ['', 'relative/store', '${root.path}\u0000']) {
      await expectLater(
        bindOllamaWeightsToRegistration(
          storeRoot: store,
          model: 'qwen2:latest',
          registrationDigest: 'sha256:${'a' * 64}',
          control: control,
        ),
        throwsFormatException,
      );
    }
    expect(
      () => bind('qwen2:latest', 'not-a-digest'),
      throwsA(isA<FormatException>()),
    );
  });

  test('an already cancelled control refuses before touching the store',
      () async {
    final digest = await writeModel();
    control.cancel();
    await expectLater(
      bind('qwen2:latest', digest),
      throwsA(isA<WeightCancelled>()),
    );
  });

  test('the timeout cancels hashing without a partial binding', () async {
    final digest = await writeModel();
    final slow = WeightHashControl();
    await expectLater(
      bindOllamaWeightsToRegistration(
        storeRoot: root.path,
        model: 'qwen2:latest',
        registrationDigest: digest,
        control: slow,
        timeout: Duration.zero,
      ),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('a verified binding matches only the declaration it was proved for',
      () async {
    final digest = await writeModel();
    final binding = await bind('qwen2:latest', digest);
    String declaration({
      String name = 'qwen2:latest',
      String? declaredDigest,
      Object? registration,
    }) => jsonEncode({
      'domain': 'basair-ollama-declared-profile-v1',
      'endpoint': 'http://127.0.0.1:11434',
      'registration':
          registration ??
          {'name': name, 'digest': declaredDigest ?? digest},
    });
    expect(
      () => requireWeightsBindingMatchesDeclaration(binding, declaration()),
      returnsNormally,
    );
    expect(
      () => requireWeightsBindingMatchesDeclaration(
        binding,
        declaration(name: 'other:latest'),
      ),
      throwsFormatException,
    );
    expect(
      () => requireWeightsBindingMatchesDeclaration(
        binding,
        declaration(declaredDigest: 'f' * 64),
      ),
      throwsFormatException,
    );
    expect(
      () => requireWeightsBindingMatchesDeclaration(
        binding,
        jsonEncode({'registration': 'not-a-map'}),
      ),
      throwsFormatException,
    );
    expect(
      () => requireWeightsBindingMatchesDeclaration(binding, 'not-json'),
      throwsFormatException,
    );
    expect(
      () => requireWeightsBindingMatchesDeclaration(
        binding,
        jsonEncode({
          'registration': {'name': 'qwen2:latest', 'digest': 'xyz'},
        }),
      ),
      throwsFormatException,
    );
  });

  test('a binding rebuilt from JSON rejects a forged identity', () async {
    final digest = await writeModel();
    final json = (await bind('qwen2:latest', digest)).toJson();
    json['modelLayerDigest'] = 'sha256:${'c' * 64}';
    expect(() => OllamaWeightsBinding.fromJson(json), throwsFormatException);
    final badVersion = Map<String, Object?>.of(json)..['version'] = 2;
    expect(
      () => OllamaWeightsBinding.fromJson(badVersion),
      throwsFormatException,
    );
  });

  group('parseDeclaredRegistration', () {
    String canonical(Object? registration) =>
        jsonEncode({'registration': registration});

    test('returns the name and a sha256-prefixed digest', () {
      final r = parseDeclaredRegistration(
        canonical({'name': 'qwen2:latest', 'digest': 'A' * 64}),
      );
      expect(r.name, 'qwen2:latest');
      expect(r.digest, 'sha256:${'a' * 64}');
      final prefixed = parseDeclaredRegistration(
        canonical({'name': 'm', 'digest': 'sha256:${'b' * 64}'}),
      );
      expect(prefixed.digest, 'sha256:${'b' * 64}');
    });

    test('refuses malformed declarations safely', () {
      for (final bad in [
        'not json',
        '[]',
        jsonEncode({'x': 1}),
        canonical('str'),
        canonical({'name': '', 'digest': 'a' * 64}),
        canonical({'name': 'm'}),
        canonical({'name': 'm', 'digest': 'zz'}),
      ]) {
        expect(
          () => parseDeclaredRegistration(bad),
          throwsFormatException,
          reason: bad,
        );
      }
    });
  });
}
