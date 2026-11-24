import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_model_identity.dart';
import 'local_ai_engine.dart' show AiCancelled, AiProcessLauncher;

const engineProbeMetaKey = 'ai_engine_probes_v1';
const engineProbeSlots = ['cpu', 'vulkan', 'modernCpu', 'modernVulkan'];

/// A result identifies the executable only, not its DLLs, models or capabilities.
class AiEngineIdentity {
  const AiEngineIdentity(
    this.path,
    this.bytes,
    this.sha256,
    this.version,
    this.checkedAt,
  );
  final String path, sha256, version;
  final int bytes;
  final DateTime checkedAt;
  String get id => 'basair-engine-exe-v1:$sha256';
  Map<String, Object> toJson() => {
    'version': 1,
    'path': path,
    'bytes': bytes,
    'sha256': sha256,
    'reportedVersion': version,
    'checkedAt': checkedAt.toUtc().toIso8601String(),
  };
  factory AiEngineIdentity.fromJson(Map<String, dynamic> j) {
    final path = j['path'],
        bytes = j['bytes'],
        hash = j['sha256'],
        version = j['reportedVersion'];
    if (j['version'] != 1 ||
        path is! String ||
        path.isEmpty ||
        path.length > 4096 ||
        bytes is! int ||
        bytes <= 0 ||
        bytes > 256 * 1024 * 1024 ||
        hash is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ||
        version is! String ||
        !_validVersion(version)) {
      throw const FormatException('نتيجة فحص محرك غير صالحة؛ لم تُعتمد');
    }
    return AiEngineIdentity(
      path,
      bytes,
      hash,
      version,
      DateTime.parse(j['checkedAt'] as String),
    );
  }
}

bool _validVersion(String value) =>
    value.length <= 300 &&
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9 ._+(),:/=\-]*$').hasMatch(value) &&
    RegExp(r'\d').hasMatch(value);

String parseAiEngineVersion(String text) {
  final versions = RegExp(
    r'^version:[ \t]*([^\r\n]+)\r?$',
    multiLine: true,
    caseSensitive: false,
  ).allMatches(text).map((m) => m[1]!.trim()).toSet();
  if (versions.length != 1 || !_validVersion(versions.single)) {
    throw const FormatException(
      'لم يعلن المحرك إصدارًا واحدًا واضحًا بصيغة version؛ لا تخمين من اسم الملف',
    );
  }
  return versions.single;
}

class AiEngineProbeControl {
  final _stopped = Completer<void>();
  final _hash = WeightHashControl();
  Process? _process;
  bool _used = false;
  bool get cancelled => _stopped.isCompleted;
  void cancel() {
    if (!cancelled) _stopped.complete();
    _hash.cancel();
    _process?.kill(ProcessSignal.sigkill);
  }

  void check() {
    if (cancelled) throw AiCancelled();
  }
}

Future<Process> _startVersion(
  String executable,
  List<String> arguments,
  String directory,
  Map<String, String> environment,
) => Process.start(
  executable,
  arguments,
  workingDirectory: directory,
  environment: environment,
  runInShell: false,
);

/// No model paths, network arguments or shell. This still executes trusted code:
/// the caller MUST obtain explicit user consent; it is not a process sandbox.
Future<AiEngineIdentity> probeAiEngine(
  String executable, {
  required AiEngineProbeControl control,
  AiProcessLauncher launch = _startVersion,
  Duration timeout = const Duration(seconds: 30),
  Duration executionTimeout = const Duration(seconds: 8),
}) async {
  if (control._used) throw StateError('يلزم متحكم فحص جديد لكل محاولة');
  control._used = true;
  control.check();
  if (!p.isAbsolute(executable)) {
    throw const FormatException('يلزم مسار محرك مطلق');
  }
  var timedOut = false;
  final timer = Timer(timeout, () {
    timedOut = true;
    control.cancel();
  });
  Future<AiEngineIdentity> work() async {
    final file = File(executable), before = await File(executable).stat();
    control.check();
    if (before.type != FileSystemEntityType.file ||
        before.size <= 0 ||
        before.size > 256 * 1024 * 1024) {
      throw const FormatException(
        'ملف محرك غير متاح أو حجمه خارج حد الفحص 256MiB',
      );
    }
    final first = await hashModelWeights([executable], control: control._hash);
    control.check();
    final process = await launch(
      executable,
      ['--version'],
      p.dirname(executable),
      {'LLAMA_API_KEY': ''},
    );
    control._process = process;
    // A late Process.start may resolve AFTER cancellation/timeout returned.
    if (control.cancelled) {
      process.kill(ProcessSignal.sigkill);
      throw AiCancelled();
    }
    final output = BytesBuilder(), errors = BytesBuilder();
    var count = 0;
    final subscriptions = <StreamSubscription<List<int>>>[];
    Future<void> collect(Stream<List<int>> stream, BytesBuilder buffer) {
      final done = Completer<void>();
      subscriptions.add(
        stream.listen(
          (data) {
            if (done.isCompleted) return;
            count += data.length;
            if (count > 32768) {
              done.completeError(
                const FormatException(
                  'تجاوز خرج فحص الإصدار حد 32KiB؛ لم تُحفظ نتيجة',
                ),
              );
              process.kill(ProcessSignal.sigkill);
            } else {
              buffer.add(data);
            }
          },
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
          onError: (Object e, StackTrace s) {
            if (!done.isCompleted) done.completeError(e, s);
          },
        ),
      );
      return done.future;
    }

    final deadline = Timer(executionTimeout, () {
      timedOut = true;
      control.cancel();
    });
    late String version;
    try {
      final result = await Future.any<Object?>([
        Future.wait<Object?>([
          process.exitCode,
          collect(process.stdout, output),
          collect(process.stderr, errors),
        ], eagerError: true),
        control._stopped.future.then<Object?>((_) => throw AiCancelled()),
      ]);
      control.check();
      if ((result as List).first != 0) {
        throw const FormatException(
          'فشل أمر الإصدار؛ لا تعتمد نتيجة من عملية غير ناجحة',
        );
      }
      version = parseAiEngineVersion(
        '${utf8.decode(output.takeBytes(), allowMalformed: true)}\n${utf8.decode(errors.takeBytes(), allowMalformed: true)}',
      );
    } finally {
      deadline.cancel();
      for (final sub in subscriptions) {
        unawaited(sub.cancel());
      }
      process.kill(ProcessSignal.sigkill);
      // Do not retain a process handle after it has exited.
      if (identical(control._process, process)) control._process = null;
    }
    control.check();
    final second = await hashModelWeights([executable], control: control._hash);
    final after = await file.stat();
    control.check();
    if (first.id != second.id ||
        before.size != after.size ||
        before.modified != after.modified) {
      throw const FormatException(
        'تغير ملف المحرك أثناء الفحص؛ لم تُعتمد النتيجة',
      );
    }
    return AiEngineIdentity.fromJson(
      AiEngineIdentity(
        executable,
        second.parts.single.bytes,
        second.parts.single.sha256,
        version,
        DateTime.now().toUtc(),
      ).toJson(),
    );
  }

  try {
    return await Future.any<AiEngineIdentity>([
      work(),
      control._stopped.future.then<AiEngineIdentity>(
        (_) => throw AiCancelled(),
      ),
    ]);
  } catch (e) {
    if (timedOut) {
      throw TimeoutException('انتهت مهلة فحص المحرك؛ لم تُحفظ نتيجة');
    }
    if (control.cancelled || e is WeightCancelled) throw AiCancelled();
    rethrow;
  } finally {
    timer.cancel();
  }
}

class AiEngineProbeStore {
  AiEngineProbeStore(this.db);
  final Database db;
  Future<Map<String, AiEngineIdentity>> load() => _load(db);
  Future<Map<String, AiEngineIdentity>> _load(DatabaseExecutor executor) async {
    final rows = await executor.query(
      'local_meta',
      where: 'key=?',
      whereArgs: [engineProbeMetaKey],
    );
    if (rows.isEmpty) return {};
    final raw = rows.single['value'] as String;
    if (raw.length > 32768) {
      throw const FormatException('سجل فحص المحركات أكبر من الحد');
    }
    final j = jsonDecode(raw) as Map<String, dynamic>;
    if (j['version'] != 1) {
      throw const FormatException('إصدار سجل المحركات غير مدعوم');
    }
    final entries = j['slots'] as Map<String, dynamic>;
    if (entries.keys.any((k) => !engineProbeSlots.contains(k))) {
      throw const FormatException('موضع محرك غير معروف');
    }
    return entries.map(
      (k, v) => MapEntry(
        k,
        AiEngineIdentity.fromJson(Map<String, dynamic>.from(v as Map)),
      ),
    );
  }

  Future<void> save(String slot, AiEngineIdentity identity) async {
    if (!engineProbeSlots.contains(slot)) {
      throw const FormatException('موضع محرك غير معروف');
    }
    final checked = AiEngineIdentity.fromJson(identity.toJson());
    await db.transaction((txn) async {
      final current = await _load(txn);
      current[slot] = checked;
      await txn.insert('local_meta', {
        'key': engineProbeMetaKey,
        'value': jsonEncode({
          'version': 1,
          'slots': current.map((k, v) => MapEntry(k, v.toJson())),
        }),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }
}
