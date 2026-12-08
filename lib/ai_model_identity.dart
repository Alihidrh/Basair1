import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

class WeightCancelled implements Exception {
  @override
  String toString() => 'أُلغي فحص الأوزان؛ لم تُعتمد نتيجة جزئية.';
}

class WeightHashControl {
  bool cancelled = false;
  void Function()? _abort;
  void cancel() {
    cancelled = true;
    _abort?.call();
  }
}

class WeightPart {
  const WeightPart(this.bytes, this.sha256);
  final int bytes;
  final String sha256;
  Map<String, Object> toJson() => {'bytes': bytes, 'sha256': sha256};
  factory WeightPart.fromJson(Map<String, dynamic> j) {
    final bytes = j['bytes'], hash = j['sha256'];
    if (bytes is! int ||
        bytes <= 0 ||
        hash is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
      throw const FormatException('بصمة جزء أوزان غير صالحة');
    }
    return WeightPart(bytes, hash);
  }
}

class WeightIdentity {
  WeightIdentity(this.parts, this.verifiedAt) {
    if (parts.isEmpty || parts.length > 1024) {
      throw const FormatException('عدد أجزاء هوية الأوزان غير صالح');
    }
    for (final part in parts) {
      WeightPart.fromJson(part.toJson());
    }
  }
  final List<WeightPart> parts;
  final DateTime verifiedAt;
  String get id =>
      'basair-weights-v1:${sha256.convert(utf8.encode(jsonEncode(parts.map((p) => p.toJson()).toList())))}';
  Map<String, Object> toJson() => {
    'version': 1,
    'id': id,
    'parts': parts.map((p) => p.toJson()).toList(),
    'verifiedAt': verifiedAt.toUtc().toIso8601String(),
  };
  factory WeightIdentity.fromJson(Map<String, dynamic> j) {
    if (j['version'] != 1) {
      throw const FormatException('إصدار هوية أوزان غير مدعوم');
    }
    final result = WeightIdentity(
      (j['parts'] as List)
          .map((p) => WeightPart.fromJson(Map<String, dynamic>.from(p as Map)))
          .toList(),
      DateTime.parse(j['verifiedAt'] as String),
    );
    if (result.id != j['id']) {
      throw const FormatException('معرف الأوزان لا يطابق بصمات أجزائه');
    }
    return result;
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? result;
  @override
  void add(Digest data) {
    result = data;
  }

  @override
  void close() {}
}

/// Runs in a separate isolate: neither hashing nor file reads occupy the UI.
Future<void> _hashWorker((SendPort, List<String>) request) async {
  final (send, paths) = request;
  final abort = ReceivePort();
  var cancelled = false;
  abort.listen((_) => cancelled = true);
  send.send(['ready', abort.sendPort]);
  void check() {
    if (cancelled) throw WeightCancelled();
  }

  try {
    final before = <FileStat>[];
    var total = 0, done = 0;
    for (final path in paths) {
      check();
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FileSystemException('ملف أوزان عادي غير متاح', path);
      }
      final stat = await File(path).stat();
      if (stat.size <= 0) throw const FormatException('ملف أوزان فارغ');
      before.add(stat);
      total += stat.size;
    }
    send.send(['progress', 0, total]);
    final parts = <Map<String, Object>>[], clock = Stopwatch()..start();
    var last = 0;
    for (var i = 0; i < paths.length; i++) {
      final file = File(paths[i]),
          digest = _DigestSink(),
          reader = await File(paths[i]).open();
      final sink = sha256.startChunkedConversion(digest);
      var count = 0;
      try {
        check();
        while (count < before[i].size) {
          check();
          final remaining = before[i].size - count;
          final chunk = await reader.read(
            remaining < 262144 ? remaining : 262144,
          );
          check();
          if (chunk.isEmpty) {
            throw const FormatException('تقلص ملف الأوزان أثناء الفحص');
          }
          sink.add(chunk);
          count += chunk.length;
          done += chunk.length;
          if (clock.elapsedMilliseconds - last >= 100) {
            last = clock.elapsedMilliseconds;
            send.send(['progress', done, total]);
          }
        }
        sink.close();
      } finally {
        await reader.close();
      }
      final stat = await file.stat();
      if (stat.size != before[i].size || stat.modified != before[i].modified) {
        throw const FormatException('تغير ملف الأوزان أثناء الفحص');
      }
      parts.add(WeightPart(count, digest.result.toString()).toJson());
    }
    // Earlier shards must not change while later shards are still hashing.
    for (var i = 0; i < paths.length; i++) {
      final stat = await File(paths[i]).stat();
      if (stat.size != before[i].size || stat.modified != before[i].modified) {
        throw const FormatException('تغير أحد الأجزاء قبل انتهاء الفحص');
      }
    }
    check();
    send.send(['progress', done, total]);
    send.send(['result', parts]);
  } catch (e) {
    send.send(['failure', e.toString()]);
  } finally {
    abort.close();
  }
}

Future<WeightIdentity> hashModelWeights(
  List<String> paths, {
  required WeightHashControl control,
  void Function(int done, int total)? onProgress,
}) async {
  if (control.cancelled) throw WeightCancelled();
  if (paths.isEmpty ||
      paths.length > 1024 ||
      paths.toSet().length != paths.length) {
    throw const FormatException('أجزاء أوزان مكررة أو غير صالحة');
  }
  final output = ReceivePort(), errors = ReceivePort(), exits = ReceivePort();
  final result = Completer<WeightIdentity>();
  final spawned = Completer<void>(), exited = Completer<void>();
  Isolate? worker;
  SendPort? abort;
  Timer? exitTimer;

  void fail(Object error) {
    if (!result.isCompleted) result.completeError(error);
    abort?.send(null);
  }

  control._abort = () => fail(WeightCancelled());
  output.listen((dynamic value) {
    try {
      final message = value as List;
      if (message[0] == 'ready') {
        abort = message[1] as SendPort;
        if (result.isCompleted) abort!.send(null);
        return;
      }
      if (result.isCompleted) return;
      if (message[0] == 'progress') {
        onProgress?.call(message[1] as int, message[2] as int);
      } else if (message[0] == 'result') {
        if (control.cancelled) {
          fail(WeightCancelled());
          return;
        }
        result.complete(
          WeightIdentity(
            (message[1] as List)
                .map(
                  (v) =>
                      WeightPart.fromJson(Map<String, dynamic>.from(v as Map)),
                )
                .toList(),
            DateTime.now().toUtc(),
          ),
        );
      } else {
        fail(FormatException(message[1] as String));
      }
    } catch (e) {
      fail(e);
    }
  });
  errors.listen(
    (dynamic value) => fail(StateError('تعطل عامل فحص الأوزان: $value')),
  );
  exits.listen((_) {
    if (!exited.isCompleted) exited.complete();
    // Messages sent over separate ports may arrive in a different order.
    exitTimer = Timer(const Duration(milliseconds: 100), () {
      if (!result.isCompleted) {
        fail(StateError('توقف عامل فحص الأوزان قبل اكتمال النتيجة'));
      }
    });
  });
  // Attach the result listener before spawn can complete or cancellation fires.
  // Completion includes worker shutdown: Windows must release the file handles
  // before a caller moves/deletes weights or starts another verification.
  final guarded = result.future.whenComplete(() async {
    control._abort = null;
    await spawned.future;
    abort?.send(null);
    final fallback = Timer(const Duration(seconds: 5), () {
      worker?.kill(priority: Isolate.immediate);
    });
    try {
      if (worker != null) await exited.future;
    } finally {
      fallback.cancel();
      exitTimer?.cancel();
      output.close();
      errors.close();
      exits.close();
    }
  });
  unawaited(
    Isolate.spawn(
      _hashWorker,
      (output.sendPort, List<String>.from(paths)),
      onError: errors.sendPort,
      onExit: exits.sendPort,
    ).then<void>(
      (isolate) {
        worker = isolate;
        spawned.complete();
      },
      onError: (Object error, StackTrace stack) {
        spawned.complete();
        fail(error);
      },
    ),
  );
  return guarded;
}

/// These pins are the existing shipped models, not a generic capability table.
String? knownWeightRole(WeightIdentity identity) {
  final parts = identity.parts;
  bool single(int bytes, String hash) =>
      parts.length == 1 && parts[0].bytes == bytes && parts[0].sha256 == hash;
  if (single(
    5592226016,
    'a8caa7fecf38d064f216f66d3d59641c1fbefdca9756af0703f4a872ab852eeb',
  )) {
    return 'jais3';
  }
  if (single(
    639153184,
    '22c9979ce4fbcdc5acdc310c6641c32797eff1aa980b8f7a2db8a8ea23429a48',
  )) {
    return 'reranker';
  }
  if (single(
    639150592,
    '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439',
  )) {
    return 'embedding';
  }
  if (parts.length == 2 &&
      parts[0].bytes == 1703690816 &&
      parts[0].sha256 ==
          '0a149e64caa2dc036e43ad36867c8a31e303b58540c3fc45e65f759cc514bb52' &&
      parts[1].bytes == 793590496 &&
      parts[1].sha256 ==
          '280768059eff3bbdb7ae1a42a035d0fe77fcb6c84da97aafa7d7ddf3000e539a') {
    return 'legacy';
  }
  return null;
}
