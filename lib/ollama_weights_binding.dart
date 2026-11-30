import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'ai_model_identity.dart';
import 'ai_ollama_storage.dart' show ollamaModelLayer;

const _maxManifestBytes = 262144;
const _maxLayers = 64;

/// One local proof that the model digest a server registered names bytes that
/// were actually hashed from the configured Ollama store.
///
/// It binds three facts: the manifest file's own SHA-256 equals the registered
/// digest, the manifest declares exactly one model layer, and that layer's
/// content hashes to its declared digest and size. It is a point-in-time
/// verification of local files only: it does not prove the server executes
/// these weights, does not cover config, template or adapter layers, does not
/// pin an endpoint or DNS, and a later swap of the same files is not detected.
class OllamaWeightsBinding {
  const OllamaWeightsBinding({
    required this.model,
    required this.registrationDigest,
    required this.manifestPath,
    required this.manifestDigest,
    required this.modelLayerPath,
    required this.modelLayerDigest,
    required this.modelLayerBytes,
    required this.boundAtUtc,
  });

  final String model;
  final String registrationDigest;
  final String manifestPath;
  final String manifestDigest;
  final String modelLayerPath;
  final String modelLayerDigest;
  final int modelLayerBytes;
  final DateTime boundAtUtc;

  /// Stable identity over the proven fields, not over paths or timestamps.
  String get id =>
      'basair-ollama-weights-v1:${sha256.convert(utf8.encode('$model|$manifestDigest|$modelLayerDigest|$modelLayerBytes'))}';

  Map<String, Object> toJson() => {
    'version': 1,
    'id': id,
    'model': model,
    'registrationDigest': registrationDigest,
    'manifestDigest': manifestDigest,
    'modelLayerDigest': modelLayerDigest,
    'modelLayerBytes': modelLayerBytes,
    'boundAt': boundAtUtc.toUtc().toIso8601String(),
  };

  factory OllamaWeightsBinding.fromJson(Map<String, dynamic> j) {
    if (j['version'] != 1) {
      throw const FormatException('إصدار ربط أوزان Ollama غير مدعوم');
    }
    String hex(Object? value, String label) {
      if (value is! String || !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(value)) {
        throw FormatException('$label غير صالح في ربط الأوزان');
      }
      return value;
    }

    final model = j['model'], bytes = j['modelLayerBytes'], at = j['boundAt'];
    if (model is! String || model.isEmpty || model.length > 200) {
      throw const FormatException('اسم النموذج غير صالح في ربط الأوزان');
    }
    if (bytes is! int || bytes <= 0) {
      throw const FormatException('حجم طبقة الأوزان غير صالح');
    }
    if (at is! String) {
      throw const FormatException('وقت ربط الأوزان غير صالح');
    }
    final binding = OllamaWeightsBinding(
      model: model,
      registrationDigest: hex(
        j['registrationDigest'],
        'بصمة تسجيل النموذج',
      ),
      manifestPath: '',
      manifestDigest: hex(j['manifestDigest'], 'بصمة manifest'),
      modelLayerPath: '',
      modelLayerDigest: hex(j['modelLayerDigest'], 'بصمة طبقة الأوزان'),
      modelLayerBytes: bytes,
      boundAtUtc: DateTime.parse(at).toUtc(),
    );
    if (j['id'] != binding.id) {
      throw const FormatException('معرف ربط الأوزان لا يطابق بصماته');
    }
    return binding;
  }
}

/// Require a declaration snapshot to name exactly the model bytes that
/// [binding] proved: same model name and same registration digest.
///
/// [declaredCanonical] is the reviewed `OllamaDeclaredProfile.canonical` text.
/// A missing, malformed or different registration is refused; this never
/// upgrades a declaration into execution or weight equivalence.
void requireWeightsBindingMatchesDeclaration(
  OllamaWeightsBinding binding,
  String declaredCanonical,
) {
  final declared = parseDeclaredRegistration(declaredCanonical);
  if (declared.name != binding.model) {
    throw const FormatException('ربط الأوزان لا يخص نموذج الإعلان');
  }
  if (declared.digest != binding.registrationDigest) {
    throw const FormatException('بصمة الأوزان المُثبتة لا تطابق تسجيل الإعلان');
  }
}

/// Extract the registered model name and `sha256:<hex>` digest from a reviewed
/// `OllamaDeclaredProfile.canonical` text. Missing or malformed fields are
/// refused with a safe message; nothing here contacts a server.
({String name, String digest}) parseDeclaredRegistration(
  String declaredCanonical,
) {
  final dynamic decoded;
  try {
    decoded = jsonDecode(declaredCanonical);
  } on FormatException {
    throw const FormatException('إعلان الخادم ليس JSON صالحًا');
  }
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('إعلان الخادم ليس كائن JSON');
  }
  final registration = decoded['registration'];
  if (registration is! Map<String, dynamic>) {
    throw const FormatException('إعلان الخادم بلا تسجيل نموذج');
  }
  final name = registration['name'], digest = registration['digest'];
  if (name is! String || name.isEmpty) {
    throw const FormatException('اسم النموذج في إعلان الخادم غير صالح');
  }
  if (digest is! String) {
    throw const FormatException('بصمة تسجيل النموذج في الإعلان غير صالحة');
  }
  return (name: name, digest: 'sha256:${_hex64(digest)}');
}

String _hex64(String value) {
  final normalized = value.toLowerCase().replaceFirst(RegExp(r'^sha256:'), '');
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(normalized)) {
    throw const FormatException('بصمة تسجيل النموذج غير صالحة');
  }
  return normalized;
}

/// `name[:tag]` or `namespace/name[:tag]` under the default Ollama registry.
String _manifestPath(String root, String model) {
  final parts = model.split(':');
  if (parts.length > 2) {
    throw const FormatException('اسم نموذج Ollama غير صالح');
  }
  final segments = parts.first.split('/');
  if (segments.length > 2) {
    throw const FormatException('اسم نموذج Ollama غير صالح');
  }
  for (final segment in segments) {
    if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$').hasMatch(segment)) {
      throw const FormatException('اسم نموذج Ollama غير صالح');
    }
  }
  final tag = parts.length == 2 ? parts.last : 'latest';
  if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$').hasMatch(tag)) {
    throw const FormatException('وسم نموذج Ollama غير صالح');
  }
  return p.joinAll([
    root,
    'manifests',
    'registry.ollama.ai',
    ...segments,
    tag,
  ]);
}

/// Hash the model layer named by [model]'s manifest and require the manifest
/// file itself to hash to [registrationDigest] (the digest the server listed).
///
/// Throws [FormatException] with a safe message on any mismatch, [WeightCancelled]
/// when the caller cancels and [TimeoutException] when [timeout] expires. It
/// writes nothing and never opens a socket.
Future<OllamaWeightsBinding> bindOllamaWeightsToRegistration({
  required String storeRoot,
  required String model,
  required String registrationDigest,
  required WeightHashControl control,
  Duration timeout = const Duration(minutes: 30),
  void Function(int done, int total)? onProgress,
}) async {
  if (control.cancelled) throw WeightCancelled();
  final root = storeRoot.trim();
  if (root.isEmpty ||
      root.length > 4096 ||
      root.contains('\x00') ||
      !p.isAbsolute(root)) {
    throw const FormatException('مسار مخزن Ollama المحلي غير صالح');
  }
  final expected = _hex64(registrationDigest);
  final manifestPath = _manifestPath(root, model);
  var expired = false;
  final timer = Timer(timeout, () {
    expired = true;
    control.cancel();
  });
  try {
    if (await FileSystemEntity.type(manifestPath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('manifest النموذج غير موجود أو ليس ملفًا عاديًا');
    }
    final int size;
    final List<int> bytes;
    final reader = await File(manifestPath).open();
    try {
      size = await File(manifestPath).length();
      if (size <= 0 || size > _maxManifestBytes) {
        throw const FormatException('حجم manifest النموذج خارج الحد المسموح');
      }
      bytes = await reader.read(_maxManifestBytes + 1);
      if (bytes.length != size || bytes.length > _maxManifestBytes) {
        throw const FormatException('تغير حجم manifest أثناء القراءة');
      }
    } finally {
      await reader.close();
    }
    final manifestDigest = sha256.convert(bytes).toString();
    if (manifestDigest != expected) {
      throw const FormatException('بصمة manifest لا تطابق تسجيل النموذج');
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const FormatException('manifest النموذج ليس JSON صالحًا');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('manifest النموذج ليس كائن JSON');
    }
    final layers = decoded['layers'];
    if (layers is! List || layers.isEmpty || layers.length > _maxLayers) {
      throw const FormatException('طبقات manifest غير صالحة');
    }
    String? weightDigest;
    var weightBytes = 0;
    for (final raw in layers) {
      if (raw is! Map<String, dynamic>) {
        throw const FormatException('واصف طبقة غير صالح');
      }
      final digest = raw['digest'], media = raw['mediaType'];
      final layerBytes = raw['size'];
      if (digest is! String ||
          !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest) ||
          media is! String ||
          layerBytes is! int ||
          layerBytes <= 0) {
        throw const FormatException('واصف طبقة غير صالح');
      }
      // Config, template and adapter layers are never independent weights.
      if (media != ollamaModelLayer) continue;
      if (weightDigest != null) {
        throw const FormatException('manifest يحتوي أكثر من طبقة أوزان');
      }
      weightDigest = digest;
      weightBytes = layerBytes;
    }
    final layerDigest = weightDigest;
    if (layerDigest == null) {
      throw const FormatException('manifest لا يحتوي طبقة أوزان');
    }
    final layerPath = p.join(
      root,
      'blobs',
      layerDigest.replaceFirst(':', '-'),
    );
    if (await FileSystemEntity.type(layerPath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('ملف أوزان النموذج غير موجود أو ليس ملفًا عاديًا');
    }
    if (await File(layerPath).length() != weightBytes) {
      throw const FormatException('حجم ملف الأوزان لا يطابق manifest');
    }
    final identity = await hashModelWeights(
      [layerPath],
      control: control,
      onProgress: onProgress,
    );
    final part = identity.parts.single;
    if ('sha256:${part.sha256}' != layerDigest || part.bytes != weightBytes) {
      throw const FormatException('بصمة محتوى الأوزان لا تطابق manifest');
    }
    return OllamaWeightsBinding(
      model: model,
      registrationDigest: 'sha256:$expected',
      manifestPath: manifestPath,
      manifestDigest: 'sha256:$manifestDigest',
      modelLayerPath: layerPath,
      modelLayerDigest: layerDigest,
      modelLayerBytes: weightBytes,
      boundAtUtc: DateTime.now().toUtc(),
    );
  } catch (_) {
    if (expired) {
      throw TimeoutException('انتهت مهلة ربط الأوزان؛ لا نتيجة جزئية');
    }
    rethrow;
  } finally {
    timer.cancel();
  }
}
