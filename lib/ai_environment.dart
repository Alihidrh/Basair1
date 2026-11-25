import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const aiEnvironmentKey = 'ai_environment_v1';
const ollamaInventoryKey = 'ai_ollama_inventory_v1';

String _text(Object? v, {int limit = 4096, bool empty = true}) {
  if (v is! String ||
      v.length > limit ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(v) ||
      (!empty && v.trim().isEmpty)) {
    throw const FormatException('نص إعداد/بيانات غير صالح');
  }
  return v.trim();
}

Uri ollamaEndpoint(String value) {
  final u = Uri.parse(_text(value, limit: 2048, empty: false));
  if (!['http', 'https'].contains(u.scheme) ||
      u.host.isEmpty ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      (u.path.isNotEmpty && u.path != '/') ||
      u.port < 1 ||
      u.port > 65535) {
    throw const FormatException(
      'عنوان HTTP/HTTPS ومضيف ومنفذ فقط؛ بلا أسرار أو مسار أو استعلام',
    );
  }
  return u.replace(path: '');
}

/// Optional configuration only. Never changes OLLAMA_MODELS or launches Python.
class AiEnvironment {
  AiEnvironment({
    this.endpoint = 'http://127.0.0.1:11434',
    this.hfRoots = const [],
    this.ollamaStorage = '',
    this.python = '',
    this.downloads = '',
    this.temporary = '',
    this.extra = const {},
  });
  final String endpoint, ollamaStorage, python, downloads, temporary;
  final List<String> hfRoots;
  final Map<String, dynamic> extra;
  factory AiEnvironment.decode(String raw) {
    final j = jsonDecode(raw);
    if (j is! Map<String, dynamic> || j['version'] != 1) {
      throw const FormatException('نسخة إعداد البيئة غير صالحة؛ لم تُستبدل');
    }
    final roots = j['hfRoots'];
    if (roots is! List || roots.length > 32) {
      throw const FormatException('الحد 32 مجلد Hugging Face');
    }
    return AiEnvironment(
      endpoint: ollamaEndpoint(_text(j['endpoint'])).toString(),
      hfRoots: List.unmodifiable(
        roots.map((v) => _text(v, empty: false)).toSet(),
      ),
      ollamaStorage: _text(j['ollamaStorage']),
      python: _text(j['python']),
      downloads: _text(j['downloads']),
      temporary: _text(j['temporary']),
      extra: Map.unmodifiable(j),
    );
  }
  String encode() => jsonEncode({
    ...extra,
    'version': 1,
    'endpoint': endpoint,
    'hfRoots': hfRoots,
    'ollamaStorage': ollamaStorage,
    'python': python,
    'downloads': downloads,
    'temporary': temporary,
  });
}

class EnvironmentRecord {
  const EnvironmentRecord(this.settings, this.raw);
  final AiEnvironment settings;
  final String? raw;
}

class AiEnvironmentStore {
  AiEnvironmentStore(this.db);
  final Database db;
  Future<String?> _raw(DatabaseExecutor tx, String key) async {
    final rows = await tx.query('local_meta', where: 'key=?', whereArgs: [key]);
    return rows.isEmpty ? null : rows.single['value'] as String;
  }

  Future<EnvironmentRecord> load() async {
    final raw = await _raw(db, aiEnvironmentKey);
    return EnvironmentRecord(
      raw == null ? AiEnvironment() : AiEnvironment.decode(raw),
      raw,
    );
  }

  Future<EnvironmentRecord> save(AiEnvironment next, String? expected) async {
    // Validate/normalize before touching anything; stale editors cannot overwrite.
    final checked = AiEnvironment.decode(next.encode());
    final raw = checked.encode();
    await db.transaction((tx) async {
      if (await _raw(tx, aiEnvironmentKey) != expected) {
        throw StateError('تغيرت إعدادات البيئة؛ أعد فتح المركز قبل الحفظ');
      }
      await tx.insert('local_meta', {
        'key': aiEnvironmentKey,
        'value': raw,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    return EnvironmentRecord(checked, raw);
  }

  Future<OllamaInventory?> inventory() async {
    final raw = await _raw(db, ollamaInventoryKey);
    return raw == null ? null : OllamaInventory.decode(raw);
  }

  Future<void> saveInventory(
    OllamaInventory value,
    String? expected, {
    void Function()? checkCancelled,
  }) async {
    final raw = value.encode();
    OllamaInventory.decode(raw);
    await db.transaction((tx) async {
      checkCancelled?.call();
      final current = await _raw(tx, aiEnvironmentKey);
      if (current != expected ||
          (current == null
                  ? AiEnvironment().endpoint
                  : AiEnvironment.decode(current).endpoint) !=
              value.endpoint) {
        throw StateError('تغيرت بيئة الاتصال؛ لم يُحفظ اكتشاف قديم');
      }
      await tx.insert('local_meta', {
        'key': ollamaInventoryKey,
        'value': raw,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      checkCancelled?.call();
    });
  }
}

class OllamaModelInfo {
  OllamaModelInfo(this.name, this.digest, this.bytes, this.details);
  final String name, digest;
  final int bytes;
  final Map<String, String> details;
  factory OllamaModelInfo.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('بيانات نموذج غير صالحة');
    }
    final name = _text(value['name'], limit: 512, empty: false);
    final digest = _text(value['digest'], limit: 80, empty: false);
    if (!RegExp(r'^(sha256:)?[a-fA-F0-9]{64}$').hasMatch(digest) ||
        value['size'] is! int ||
        (value['size'] as int) < 0) {
      throw const FormatException('بصمة/حجم نموذج Ollama غير صالح');
    }
    final d = value['details'];
    if (d != null && d is! Map<String, dynamic>) {
      throw const FormatException('تفاصيل غير صالحة');
    }
    return OllamaModelInfo(name, digest, value['size'] as int, {
      for (final k in [
        'format',
        'family',
        'parameter_size',
        'quantization_level',
      ])
        if (d is Map && d[k] != null) k: _text(d[k], limit: 256),
    });
  }
  Map<String, dynamic> toJson() => {
    'name': name,
    'digest': digest,
    'size': bytes,
    'details': details,
  };
}

class OllamaInventory {
  OllamaInventory(this.endpoint, this.version, this.checkedAt, this.models);
  final String endpoint, version, checkedAt;
  final List<OllamaModelInfo> models;
  factory OllamaInventory.decode(String raw) {
    final j = jsonDecode(raw);
    if (j is! Map<String, dynamic> ||
        j['version'] != 1 ||
        DateTime.tryParse(_text(j['checkedAt'])) == null) {
      throw const FormatException('سجل اكتشاف غير صالح؛ لم يُحذف');
    }
    return OllamaInventory(
      ollamaEndpoint(_text(j['endpoint'])).toString(),
      _text(j['serverVersion'], limit: 128, empty: false),
      j['checkedAt'] as String,
      _models(j['models']),
    );
  }
  String encode() => jsonEncode({
    'version': 1,
    'endpoint': endpoint,
    'serverVersion': version,
    'checkedAt': checkedAt,
    'models': models.map((m) => m.toJson()).toList(),
  });
}

List<OllamaModelInfo> _models(Object? raw) {
  if (raw is! List || raw.length > 512) {
    throw const FormatException(
      'قائمة Ollama تتجاوز 512 نموذجًا أو غير صالحة؛ لا حفظ جزئي',
    );
  }
  final models = raw.map(OllamaModelInfo.fromJson).toList();
  if (models.map((m) => m.name).toSet().length != models.length) {
    throw const FormatException('أسماء نماذج مكررة؛ لا دمج بالاسم');
  }
  return List.unmodifiable(models);
}

class OllamaProbeCancelled implements Exception {
  @override
  String toString() => 'أُلغي الاتصال؛ لم تعتمد نتيجة جزئية';
}

class OllamaProbeControl {
  bool cancelled = false;
  void Function()? _abort;
  void cancel() {
    cancelled = true;
    _abort?.call();
  }

  void check() {
    if (cancelled) throw OllamaProbeCancelled();
  }
}

// Keep the worker closure outside the HTTP scope: never capture live sockets.
Future<dynamic> _decodeMetadata(List<int> bytes) =>
    Isolate.run(() => jsonDecode(utf8.decode(bytes)));

/// Read-only metadata protocol: no pull/generate/chat/embed endpoints, redirects,
/// shell, credentials, library text, or automatic connection on startup.
Future<T> _probe<T>(
  String endpoint,
  OllamaProbeControl control,
  Future<T> Function(
    Future<Map<String, dynamic>> Function(String, [Map<String, dynamic>?]),
  )
  work,
  Duration timeout,
) async {
  final base = ollamaEndpoint(endpoint);
  control.check();
  if (control._abort != null) throw StateError('الطلب قيد التنفيذ');
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..findProxy = (_) => 'DIRECT';
  var expired = false;
  void abort() => client.close(force: true);
  control._abort = abort;
  final timer = Timer(timeout, () {
    expired = true;
    abort();
  });
  try {
    Future<Map<String, dynamic>> read(
      String path, [
      Map<String, dynamic>? body,
    ]) async {
      control.check();
      final req = await client.openUrl(
        body == null ? 'GET' : 'POST',
        base.replace(path: path),
      );
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final response = await req.close();
      if (response.statusCode != 200) {
        throw HttpException(
          'Ollama HTTP ${response.statusCode}؛ لا تحويل تلقائي',
        );
      }
      const limit = 2 * 1024 * 1024;
      if (response.contentLength > limit) {
        throw const FormatException('تجاوز الرد 2MiB');
      }
      final data = <int>[];
      await for (final chunk in response) {
        control.check();
        if (data.length + chunk.length > limit) {
          throw const FormatException('تجاوز الرد 2MiB');
        }
        data.addAll(chunk);
      }
      final decoded = await _decodeMetadata(data);
      control.check();
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('رد JSON غير صالح');
      }
      return decoded;
    }

    final result = await work(read);
    control.check();
    if (expired) throw TimeoutException('انتهت مهلة الاتصال');
    return result;
  } catch (_) {
    control.check();
    if (expired) throw TimeoutException('انتهت مهلة الاتصال');
    rethrow;
  } finally {
    timer.cancel();
    control._abort = null;
    client.close(force: true);
  }
}

Future<OllamaInventory> discoverOllama(
  String endpoint, {
  required OllamaProbeControl control,
  Duration timeout = const Duration(seconds: 20),
}) => _probe(endpoint, control, (read) async {
  final version = _text(
    (await read('/api/version'))['version'],
    limit: 128,
    empty: false,
  );
  final models = _models((await read('/api/tags'))['models']);
  return OllamaInventory(
    ollamaEndpoint(endpoint).toString(),
    version,
    DateTime.now().toUtc().toIso8601String(),
    models,
  );
}, timeout);

Future<Map<String, dynamic>> inspectOllamaModel(
  String endpoint,
  String model, {
  required OllamaProbeControl control,
  Duration timeout = const Duration(seconds: 20),
}) => _probe(endpoint, control, (read) async {
  final result = await read('/api/show', {
    'model': _text(model, limit: 512, empty: false),
    'verbose': false,
  });
  // Display only declared metadata. Do not show model system/template as advice.
  final info = result['model_info'];
  final caps = result['capabilities'];
  if (info != null && info is! Map<String, dynamic> ||
      caps != null && caps is! List) {
    throw const FormatException('بيانات القدرات غير صالحة');
  }
  return {
    'model': model,
    'capabilities': caps == null
        ? <String>[]
        : [for (final c in caps as List) _text(c, limit: 128)],
    'model_info': {
      if (info is Map)
        for (final e in info.entries)
          if (e.key == 'general.architecture' ||
              e.key == 'general.parameter_count' ||
              e.key.toString().endsWith('.context_length') ||
              e.key.toString().endsWith('.embedding_length'))
            e.key.toString(): e.value,
    },
    'license': result['license'] == null
        ? 'غير معلن'
        : _text(
            (result['license'] as String).replaceAll(RegExp(r'[\r\n\t]'), ' '),
            limit: 100000,
          ),
  };
}, timeout);
