import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_model_identity.dart';

/// Persistent key for the single generic chat binding (one role at a time).
const genericChatMetaKey = 'ai_generic_chat_v1';

/// Shard ceiling: llama.cpp splits are small in practice; a runaway list is a
/// registration error, not a model.
const _maxGenericParts = 16;

String _genericPathKey(String path) => Platform.isWindows
    ? p.normalize(path).toLowerCase()
    : p.normalize(path);

String _normalizeGenericPath(Object? value) {
  if (value is! String) {
    throw const FormatException('مسار أوزان النموذج العام غير صالح');
  }
  final path = value.trim();
  if (path.isEmpty ||
      path.length > 4096 ||
      path != value ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)) {
    throw const FormatException('مسار أوزان النموذج العام غير صالح');
  }
  final normalized = p.normalize(path);
  if (!p.isAbsolute(normalized) ||
      p.extension(normalized).toLowerCase() != '.gguf') {
    throw const FormatException('يلزم مسار GGUF مطلق لأوزان النموذج العام');
  }
  return normalized;
}

/// One explicit, verified binding of an ARBITRARY registered GGUF to the
/// llama.cpp chat role.
///
/// This is what lets بصائر run models beyond the pinned shipped bundle without
/// pretending the file is one of them. It records the registry entry, the shard
/// paths and the full SHA-256 identity that was hashed at activation time.
///
/// It is deliberately NOT a capability statement, a chat-template claim, a
/// runtime/weight attestation at generation time, an embedding/reranker
/// activation, or a replacement for the pinned bundle roles. Generic embedding
/// and reranker roles are refused because they would silently change the index
/// identity (T14) or the reranking contract.
class AiGenericChatBinding {
  AiGenericChatBinding._({
    required this.paths,
    required this.identity,
    required this.registryId,
    required this.boundAtUtc,
  });

  /// Trusted connector boundary: pass the registry paths and the identity that
  /// a full SHA-256 verification just produced for those same files.
  factory AiGenericChatBinding.create({
    required List<String> paths,
    required WeightIdentity identity,
    required String registryId,
    DateTime? boundAtUtc,
  }) {
    if (paths.isEmpty || paths.length > _maxGenericParts) {
      throw const FormatException('عدد ملفات النموذج العام غير صالح');
    }
    final normalized = paths.map(_normalizeGenericPath).toList();
    final keys = normalized.map(_genericPathKey).toSet();
    if (keys.length != normalized.length) {
      throw const FormatException('مسار مكرر بين ملفات النموذج العام');
    }
    if (registryId.isEmpty ||
        registryId.length > 200 ||
        registryId.trim() != registryId ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(registryId)) {
      throw const FormatException('معرّف تسجيل النموذج العام غير صالح');
    }
    if (identity.parts.length != normalized.length) {
      throw const FormatException('أجزاء هوية الأوزان لا تطابق ملفات النموذج العام');
    }
    return AiGenericChatBinding._(
      paths: List<String>.unmodifiable(normalized),
      identity: identity,
      registryId: registryId,
      boundAtUtc: (boundAtUtc ?? DateTime.now()).toUtc(),
    );
  }

  factory AiGenericChatBinding.fromJson(Map<String, dynamic> json) {
    if (json['version'] != 1) {
      throw const FormatException('إصدار ربط النموذج العام غير مدعوم');
    }
    final paths = json['paths'];
    final identity = json['identity'];
    final registryId = json['registryId'];
    final boundAt = json['boundAt'];
    if (paths is! List ||
        paths.length > _maxGenericParts ||
        identity is! Map ||
        registryId is! String ||
        boundAt is! String) {
      throw const FormatException('ربط النموذج العام غير صالح');
    }
    final DateTime at;
    try {
      at = DateTime.parse(boundAt).toUtc();
    } on FormatException {
      throw const FormatException('وقت ربط النموذج العام غير صالح');
    }
    final rawPaths = <String>[];
    for (final value in paths) {
      if (value is! String) {
        throw const FormatException('ربط النموذج العام غير صالح');
      }
      rawPaths.add(value);
    }
    final AiGenericChatBinding binding;
    try {
      binding = AiGenericChatBinding.create(
        paths: rawPaths,
        identity: WeightIdentity.fromJson(Map<String, dynamic>.from(identity)),
        registryId: registryId,
        boundAtUtc: at,
      );
    } on FormatException {
      rethrow;
    } catch (_) {
      // Never surface foreign parser/JSON error text for a stored record.
      throw const FormatException('ربط النموذج العام غير صالح');
    }
    if (json['id'] != binding.id) {
      throw const FormatException('معرّف ربط النموذج العام لا يطابق بصماته');
    }
    return binding;
  }

  /// Shard paths in hash order; the first one is what llama.cpp is launched with.
  final List<String> paths;

  /// Point-in-time identity for exactly those files, in that order.
  final WeightIdentity identity;

  /// Registry entry only, never a weight or embedding identity.
  final String registryId;

  final DateTime boundAtUtc;

  String get firstPath => paths.first;
  int get totalBytes => identity.parts.fold(0, (sum, part) => sum + part.bytes);

  /// Independent of paths and timestamps: two locations of the same verified
  /// weights registered alike share this identifier.
  String get id =>
      'basair-generic-chat-v1:${sha256.convert(utf8.encode('$registryId|${identity.id}'))}';

  Map<String, Object> toJson() => {
    'version': 1,
    'id': id,
    'registryId': registryId,
    'paths': paths,
    'identity': identity.toJson(),
    'boundAt': boundAtUtc.toIso8601String(),
  };

  /// True only for the exact shard list (order and case rules included).
  bool matchesPaths(List<String> candidate) {
    if (candidate.length != paths.length) return false;
    for (var i = 0; i < paths.length; i++) {
      if (_genericPathKey(candidate[i]) != _genericPathKey(paths[i])) {
        return false;
      }
    }
    return true;
  }

  bool matchesIdentity(WeightIdentity candidate) => candidate.id == identity.id;

  /// llama.cpp is launched with the first shard only and discovers the rest by
  /// the standard split name; the whole list is still hashed as one identity.
  bool matchesFirstPath(String candidate) =>
      _genericPathKey(candidate) == _genericPathKey(paths.first);
}

/// Re-read and re-hash the bound files. Refuses a missing file, a size change,
/// a different content digest, or any file that changed while it was hashed.
///
/// This is a point-in-time proof of the bytes on this disk. It does not prove
/// that llama.cpp loaded them, that the server executed them, or that they were
/// not swapped after the check.
Future<void> verifyGenericChatBinding(
  AiGenericChatBinding binding, {
  WeightHashControl? control,
  void Function(int done, int total)? onProgress,
}) async {
  final before = <FileStat>[];
  for (var i = 0; i < binding.paths.length; i++) {
    final path = binding.paths[i];
    final FileSystemEntityType type;
    try {
      type = await FileSystemEntity.type(path, followLinks: false);
    } on FileSystemException {
      throw const FormatException(
        'تعذر الوصول إلى ملف أوزان النموذج العام؛ لم يُعتمد',
      );
    }
    if (type != FileSystemEntityType.file) {
      throw const FormatException(
        'ملف أوزان النموذج العام غير متاح أو ليس ملفًا عاديًا؛ لم يُعتمد',
      );
    }
    final stat = await File(path).stat();
    if (stat.size != binding.identity.parts[i].bytes) {
      throw const FormatException(
        'تغيّر حجم أحد ملفات النموذج العام؛ لم تُعتمد الأوزان',
      );
    }
    before.add(stat);
  }
  final WeightIdentity observed;
  try {
    observed = await hashModelWeights(
      binding.paths,
      control: control ?? WeightHashControl(),
      onProgress: onProgress,
    );
  } on WeightCancelled {
    rethrow;
  } catch (_) {
    throw const FormatException('تعذرت قراءة أوزان النموذج العام؛ لم يُعتمد');
  }
  if (!binding.matchesIdentity(observed)) {
    throw const FormatException(
      'بصمة أوزان النموذج العام لا تطابق الربط المحفوظ؛ لم يُعتمد',
    );
  }
  for (var i = 0; i < binding.paths.length; i++) {
    final after = await File(binding.paths[i]).stat();
    if (after.size != before[i].size || after.modified != before[i].modified) {
      throw const FormatException(
        'تغيّر ملف أوزان النموذج العام أثناء الفحص؛ لم يُعتمد',
      );
    }
  }
}

/// One stored generic chat binding; corruption is refused, never repaired by
/// guessing or by silently falling back to another model.
class AiGenericChatActivationStore {
  AiGenericChatActivationStore(this.db);
  final Database db;

  Future<AiGenericChatBinding?> load() => _loadIn(db);

  Future<AiGenericChatBinding?> _loadIn(DatabaseExecutor executor) async {
    final rows = await executor.query(
      'local_meta',
      where: 'key=?',
      whereArgs: [genericChatMetaKey],
    );
    if (rows.isEmpty) return null;
    final raw = rows.single['value'];
    if (raw is! String || raw.length > 65536) {
      throw const FormatException('ربط النموذج العام المحفوظ غير صالح');
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      throw const FormatException('ربط النموذج العام المحفوظ غير صالح');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('ربط النموذج العام المحفوظ غير صالح');
    }
    return AiGenericChatBinding.fromJson(decoded);
  }

  Future<void> save(AiGenericChatBinding binding) async {
    // Round-trip first: a value this class cannot decode is never persisted.
    final checked = AiGenericChatBinding.fromJson(binding.toJson());
    await db.transaction((txn) async {
      await _loadIn(txn);
      await txn.insert('local_meta', {
        'key': genericChatMetaKey,
        'value': jsonEncode(checked.toJson()),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> clear() =>
      db.delete('local_meta', where: 'key=?', whereArgs: [genericChatMetaKey]);
}
