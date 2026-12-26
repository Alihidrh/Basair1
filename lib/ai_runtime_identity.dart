import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'ai_model_identity.dart';

/// Adjacent files only: this is NOT a transitive DLL/system/driver identity.
class AiRuntimeBundle {
  AiRuntimeBundle._(this.executable, this.files, this._inventory);
  final String executable;
  final List<Map<String, Object>> files;
  final List<_RuntimeFile> _inventory;
  String get id =>
      'basair-runtime-files-v1:${sha256.convert(utf8.encode(jsonEncode(files)))}';

  /// Cheap checks between model calls; full hashes are recomputed on resume.
  /// Not protection against an adversary restoring size/timestamps deliberately.
  Future<void> assertUnchanged() async {
    final now = await _inventoryFor(executable);
    if (!_sameInventory(_inventory, now)) {
      throw StateError(
        'تغيرت ملفات المحرك أو DLL المجاورة أثناء البحث؛ لم تعتمد نتيجة جديدة. أعد بيئة البحث السابقة أو ابدأ بحثًا جديدًا.',
      );
    }
  }
}

class _RuntimeFile {
  const _RuntimeFile(this.name, this.path, this.stat);
  final String name, path;
  final FileStat stat;
}

bool _sameInventory(List<_RuntimeFile> a, List<_RuntimeFile> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].name != b[i].name ||
        a[i].stat.size != b[i].stat.size ||
        a[i].stat.modified != b[i].stat.modified ||
        a[i].stat.changed != b[i].stat.changed) {
      return false;
    }
  }
  return true;
}

Future<List<_RuntimeFile>> _inventoryFor(String executable) async {
  if (!p.isAbsolute(executable)) {
    throw const FormatException('يلزم مسار محرك مطلق للفحص');
  }
  final files = <_RuntimeFile>[];
  var entries = 0, total = 0;
  Future<void> add(String name, String path) async {
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('يلزم ملف محرك/DLL عادي بلا رابط رمزي', path);
    }
    final stat = await File(path).stat();
    if (stat.size <= 0 || stat.size > 512 * 1024 * 1024) {
      throw FileSystemException('ملف محرك/DLL فارغ أو يتجاوز 512MiB', path);
    }
    total += stat.size;
    if (files.length >= 128 || total > 2 * 1024 * 1024 * 1024) {
      throw const FormatException(
        'تجاوز فحص ملفات التشغيل 128 ملفًا أو 2GiB؛ لم تعتمد هوية جزئية',
      );
    }
    files.add(_RuntimeFile(name, path, stat));
  }

  await add('@executable', executable);
  await for (final entry in Directory(
    p.dirname(executable),
  ).list(followLinks: false)) {
    if (++entries > 2048) {
      throw const FormatException(
        'تجاوز مجلد المحرك حد 2048 عنصرًا؛ لا هوية جزئية',
      );
    }
    if (p.extension(entry.path).toLowerCase() == '.dll') {
      await add(p.basename(entry.path).toLowerCase(), entry.path);
    }
  }
  files.sort((a, b) => a.name.compareTo(b.name));
  if (files.map((f) => f.name).toSet().length != files.length) {
    throw const FormatException('أسماء DLL متعارضة بعد تجاهل حالة الحروف');
  }
  return files;
}

Future<AiRuntimeBundle> fingerprintAiRuntime(
  String executable, {
  required WeightHashControl control,
  Duration timeout = const Duration(seconds: 90),
}) async {
  Future<AiRuntimeBundle> work() async {
    if (control.cancelled) throw WeightCancelled();
    final before = await _inventoryFor(executable);
    if (control.cancelled) throw WeightCancelled();
    final hashed = await hashModelWeights([
      for (final f in before) f.path,
    ], control: control);
    final after = await _inventoryFor(executable);
    if (control.cancelled) throw WeightCancelled();
    if (!_sameInventory(before, after)) {
      throw const FormatException(
        'تغيرت ملفات التشغيل أثناء فحص البصمة؛ أعد المحاولة',
      );
    }
    final manifest = List<Map<String, Object>>.unmodifiable([
      for (var i = 0; i < before.length; i++)
        Map<String, Object>.unmodifiable({
          'name': before[i].name,
          'bytes': hashed.parts[i].bytes,
          'sha256': hashed.parts[i].sha256,
        }),
    ]);
    return AiRuntimeBundle._(executable, manifest, after);
  }

  return work().timeout(
    timeout,
    onTimeout: () {
      control.cancel();
      throw TimeoutException(
        'انتهت مهلة بصمة ملفات التشغيل؛ لم تُعتمد هوية جزئية',
      );
    },
  );
}

const chatRuntimeContextKey = 'chatRuntimeIdentity';

String? parseChatRuntimeIdentity(Object? value) {
  if (value == null) return null;
  if (value is! String ||
      !RegExp(r'^basair-chat-(?:algomary-)?runtime-v1:[0-9a-f]{64}$').hasMatch(value)) {
    throw const FormatException('بصمة بيئة المحادثة غير صالحة؛ لم تُحذف');
  }
  return value;
}

/// Separate purpose/version domain; does not change existing P5 research IDs.
String chatRuntimeId(String researchIdentity) {
  if (!RegExp(r'^basair-research-runtime-v1:[0-9a-f]{64}$')
      .hasMatch(researchIdentity)) {
    throw const FormatException('بصمة ملفات التشغيل غير صالحة');
  }
  return 'basair-chat-runtime-v1:${sha256.convert(utf8.encode(jsonEncode({
    'purpose': 'chat-session-v1',
    'runtime': researchIdentity,
  })))}';
}

String researchRuntimeId(
  Map<String, AiRuntimeBundle?> bundles,
  Map<String, Object?> config,
) {
  final roles = bundles.keys.toList()..sort();
  final keys = config.keys.toList()..sort();
  return 'basair-research-runtime-v1:${sha256.convert(utf8.encode(jsonEncode({
    'bundles': {for (final k in roles) k: bundles[k]?.id},
    'configuration': {for (final k in keys) k: config[k]},
  })))}';
}
