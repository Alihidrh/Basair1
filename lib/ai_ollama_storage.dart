import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'ai_environment.dart';
import 'ai_model_identity.dart';
import 'ai_model_storage.dart';

const ollamaModelLayer = 'application/vnd.ollama.image.model';
const _manifestType = 'application/vnd.docker.distribution.manifest.v2+json';
const ollamaManifestListType = 'application/vnd.ollama.manifest.list.v2+json';

String _key(String path) =>
    Platform.isWindows ? p.normalize(path).toLowerCase() : p.normalize(path);

class OllamaLayerReference {
  const OllamaLayerReference(
    this.manifest,
    this.index,
    this.mediaType, {
    this.origin = '',
  });
  final String manifest, mediaType;
  // Named parent + child index, independent of the referenced file path.
  final String origin;
  // -1 means config, never a weight match.
  final int index;
}

class OllamaManifestChild {
  const OllamaManifestChild(
    this.parent,
    this.index,
    this.path,
    this.digest,
    this.runner,
    this.format,
  );
  final String parent, path, runner, format;
  final int index;
  // null for inline children: no invented Go-canonical digest for inline JSON.
  final String? digest;
}

class OllamaPartMatch {
  const OllamaPartMatch(
    this.sourceId,
    this.weightId,
    this.path,
    this.part,
    this.parts,
  );
  final String sourceId, weightId, path;
  final int part, parts;
}

class VerifiedOllamaBlob {
  const VerifiedOllamaBlob(
    this.path,
    this.weight,
    this.references,
    this.matches,
  );
  final String path;
  final WeightPart weight;
  final List<OllamaLayerReference> references;
  // Byte equality with local parts, NOT equivalent prompts, config or inference.
  final List<OllamaPartMatch> matches;
}

class OllamaStorageAudit {
  const OllamaStorageAudit(
    this.root,
    this.checkedAt,
    this.manifests,
    this.blobs,
    this.local, {
    this.children = const [],
    this.namedManifests = 0,
  });
  final List<OllamaManifestChild> children;
  final int namedManifests;
  final String root;
  final DateTime checkedAt;
  // Actual manifest byte hashes, distinct from weight hashes.
  final Map<String, String> manifests;
  final List<VerifiedOllamaBlob> blobs;
  final StorageAudit local;
  int get uniqueBlobBytes => blobs.fold(0, (n, b) => n + b.weight.bytes);
  int get matchedBlobs => blobs.where((b) => b.matches.isNotEmpty).length;
}

class _Blob {
  _Blob(this.digest, this.bytes);
  final String digest;
  final int bytes;
  final references = <OllamaLayerReference>[];
}

// JSON parsing has its own bounded worker; never capture a database or socket.
Future<dynamic> _json(List<int> bytes) =>
    Isolate.run(() => jsonDecode(utf8.decode(bytes)));

/// Read-only audit of one explicitly configured disk store, not of an endpoint.
/// Flat schema2 or one Ollama list level, with inline or digest-verified flat
/// children. No runner selection, nested lists or silent skipping of consumers.
class OllamaStorageService {
  OllamaStorageService(this.local);
  final ModelStorageService local;
  bool _busy = false;

  Future<OllamaStorageAudit> audit(
    ModelRegistrySnapshot expected,
    EnvironmentRecord environment, {
    required WeightHashControl control,
    void Function(int done, int total)? onProgress,
    Duration timeout = const Duration(hours: 1),
  }) async {
    if (_busy) throw StateError('فحص مخزن Ollama قيد التنفيذ');
    _busy = true;
    var expired = false;
    final timer = Timer(timeout, () {
      expired = true;
      control.cancel();
    });
    void check() {
      if (control.cancelled) throw WeightCancelled();
    }

    final before = <String, (String, FileStat)>{};
    // Check every lexical ancestor, including root ancestors, without following
    // symlinks. This is not a hostile-filesystem sandbox or full NTFS certification.
    Future<void> guard(String path, FileSystemEntityType wanted) async {
      check();
      if (!p.isAbsolute(path) ||
          p.split(path).contains('..') ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)) {
        throw const FormatException(
          'مسار مطلق بلا اجتياز أبوي أو محارف تحكم مطلوب',
        );
      }
      final target = p.normalize(path);
      var current = target;
      var type = wanted;
      while (true) {
        check();
        if (await FileSystemEntity.type(current, followLinks: false) != type) {
          throw FileSystemException(
            'ملف/مجلد عادي مطلوب؛ الرابط أو المفقود مرفوض',
            current,
          );
        }
        final stat = await FileStat.stat(current), old = before[_key(current)];
        if (old != null &&
            (old.$2.size != stat.size ||
                old.$2.modified != stat.modified ||
                old.$2.changed != stat.changed)) {
          throw const FormatException(
            'تغير ملف أو مجلد أثناء الجولة؛ لا تقرير جزئي',
          );
        }
        before.putIfAbsent(_key(current), () => (current, stat));
        final parent = p.dirname(current);
        if (parent == current) break;
        current = parent;
        type = FileSystemEntityType.directory;
      }
    }

    Future<void> snapshots() async {
      check();
      final s = await local.snapshot();
      final e = await AiEnvironmentStore(local.db).load();
      if (s.catalogRaw != expected.catalogRaw ||
          s.ollamaRaw != expected.ollamaRaw ||
          e.raw != environment.raw ||
          e.settings.ollamaStorage != environment.settings.ollamaStorage) {
        throw StateError('تغير السجل أو مسار البيئة؛ أعد فتح الشاشة والفحص');
      }
    }

    Future<List<int>> manifestBytes(String path) async {
      await guard(path, FileSystemEntityType.file);
      final size = before[_key(path)]!.$2.size;
      if (size <= 0 || size > 262144) {
        throw const FormatException('حد manifest هو256KiB وغير فارغ');
      }
      // Bounded read even if a concurrent writer grows the file after stat.
      final reader = await File(path).open();
      try {
        final bytes = await reader.read(262145);
        if (bytes.length != size) {
          throw const FormatException('تغير حجم manifest أثناء القراءة');
        }
        return bytes;
      } finally {
        await reader.close();
      }
    }

    try {
      check();
      await snapshots();
      final root = environment.settings.ollamaStorage;
      if (root.trim().isEmpty || root.length > 4096 || !p.isAbsolute(root)) {
        throw const FormatException(
          'حدد مجلد مخزن Ollama المحلي المطلق في مركز البيئة أولًا',
        );
      }
      await guard(root, FileSystemEntityType.directory);
      final manifestsRoot = p.join(root, 'manifests'),
          blobsRoot = p.join(root, 'blobs');
      await guard(manifestsRoot, FileSystemEntityType.directory);
      await guard(blobsRoot, FileSystemEntityType.directory);
      final files = <String>[];
      var nodes = 0;
      Future<void> walk(String directory, int depth) async {
        if (depth > 8) {
          throw const FormatException('تجاوز عمق manifests المحدود8');
        }
        await guard(directory, FileSystemEntityType.directory);
        await for (final entity in Directory(
          directory,
        ).list(followLinks: false)) {
          check();
          if (++nodes > 4096) {
            throw const FormatException('تجاوز عدد عناصر manifests الحد4096');
          }
          final type = await FileSystemEntity.type(
            entity.path,
            followLinks: false,
          );
          if (type == FileSystemEntityType.directory) {
            await walk(entity.path, depth + 1);
          } else if (type == FileSystemEntityType.file) {
            files.add(entity.path);
            if (files.length > 512) {
              throw const FormatException('حد manifests هو512؛ لا تقرير جزئي');
            }
          } else {
            throw const FormatException('رابط أو عنصر خاص في manifests مرفوض');
          }
        }
      }

      await walk(manifestsRoot, 0);
      files.sort();
      final manifests = <String, String>{}, blobs = <String, _Blob>{};
      final children = <OllamaManifestChild>[];
      var metadataBytes = 0, references = 0;
      void layer(Object? raw, String path, int index, String origin) {
        if (raw is! Map<String, dynamic> ||
            raw['digest'] is! String ||
            raw['size'] is! int ||
            raw['mediaType'] is! String) {
          throw const FormatException('واصف طبقة manifest غير صالح');
        }
        final digest = raw['digest'] as String,
            size = raw['size'] as int,
            media = raw['mediaType'] as String;
        if (!RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest) ||
            size <= 0 ||
            media.isEmpty ||
            media.length > 256 ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(media) ||
            ++references > 8192) {
          throw const FormatException(
            'بصمة/حجم/نوع طبقة غير صالح أو أكثر من8192مرجعًا',
          );
        }
        final blob = blobs.putIfAbsent(digest, () => _Blob(digest, size));
        if (blob.bytes != size) {
          throw const FormatException('حجم متعارض لنفس بصمة blob');
        }
        blob.references.add(
          OllamaLayerReference(path, index, media, origin: origin),
        );
      }

      final parsed = <String, Map<String, dynamic>>{};
      Future<Map<String, dynamic>> readManifest(
        String path, {
        String? digest,
        int? size,
      }) async {
        final key = _key(path);
        if (!parsed.containsKey(key)) {
          if (parsed.length >= 1536) {
            throw const FormatException('حد ملفات manifests وأبنائها1536');
          }
          final bytes = await manifestBytes(path);
          metadataBytes += bytes.length;
          if (metadataBytes > 8388608) {
            throw const FormatException('مجموع manifests وأبنائها يتجاوز8MiB');
          }
          final j = await _json(bytes);
          check();
          if (j is! Map<String, dynamic>) {
            throw const FormatException('manifest ليس كائن JSON');
          }
          // Use the same canonical spelling as the guarded snapshot, including
          // Windows separators, so a verified child is not rejected by an alias.
          manifests[before[key]!.$1] = sha256.convert(bytes).toString();
          parsed[key] = j;
        }
        // Validate every reference, even when its child file is already cached.
        final canonicalPath = before[key]!.$1;
        if ((digest != null &&
                manifests[canonicalPath] != digest.substring(7)) ||
            (size != null && before[key]!.$2.size != size)) {
          throw const FormatException(
            'بصمة/حجم محتوى manifest الابن لا يطابق مرجعه',
          );
        }
        return parsed[key]!;
      }

      void flat(Map<String, dynamic> j, String path, String origin) {
        if (j['schemaVersion'] != 2 ||
            j['mediaType'] != _manifestType ||
            j.containsKey('manifests') ||
            j.containsKey('digest') ||
            j['layers'] is! List ||
            (j['layers'] as List).length > 128) {
          throw const FormatException(
            'manifest مسطح schema2 مطلوب؛ لا قوائم متداخلة أو سلاسل مراجع أو تقرير جزئي',
          );
        }
        layer(j['config'], path, -1, origin);
        final layers = j['layers'] as List;
        for (var i = 0; i < layers.length; i++) {
          layer(layers[i], path, i, origin);
        }
      }

      String label(Map<String, dynamic> j, String key) {
        final v = j[key];
        if (v == null) return '';
        if (v is! String ||
            v.length > 128 ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(v)) {
          throw const FormatException('بيانات runner/format معلنة غير صالحة');
        }
        return v;
      }

      for (final file in files) {
        final j = await readManifest(file);
        if (j['mediaType'] != ollamaManifestListType) {
          flat(j, file, '');
          continue;
        }
        if (j['schemaVersion'] != 2 ||
            j.containsKey('config') ||
            j.containsKey('layers') ||
            j.containsKey('digest') ||
            j['manifests'] is! List ||
            (j['manifests'] as List).isEmpty ||
            (j['manifests'] as List).length > 32) {
          throw const FormatException(
            'قائمة Ollama schema2 غير صالحة؛ من1إلى32ابنًا بلا طبقات مختلطة',
          );
        }
        final entries = j['manifests'] as List;
        for (var i = 0; i < entries.length; i++) {
          check();
          if (children.length >= 1024 || ++references > 8192) {
            throw const FormatException('تجاوز حد1024ابن أو8192مرجعًا');
          }
          final child = entries[i];
          if (child is! Map<String, dynamic> ||
              child['mediaType'] == ollamaManifestListType) {
            throw const FormatException(
              'ابن manifest غير صالح؛ القوائم المتداخلة مرفوضة',
            );
          }
          final runner = label(child, 'runner'),
              format = label(child, 'format');
          final origin = '$file [child ${i + 1}]';
          var path = file;
          String? digest;
          Map<String, dynamic> resolved = child;
          if (child.containsKey('digest')) {
            final value = child['digest'], size = child['size'];
            if (value is! String ||
                !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(value) ||
                child.containsKey('config') ||
                child.containsKey('layers') ||
                child.containsKey('manifests') ||
                (child['schemaVersion'] != null &&
                    child['schemaVersion'] != 2) ||
                (child['mediaType'] != null &&
                    child['mediaType'] != '' &&
                    child['mediaType'] != _manifestType) ||
                (size != null &&
                    (size is! int || size <= 0 || size > 262144))) {
              throw const FormatException(
                'مرجع manifest ابن غير صالح؛ SHA256 فقط بلا اجتياز أو وصف مختلط',
              );
            }
            digest = value;
            path = p.join(blobsRoot, digest.replaceFirst(':', '-'));
            resolved = await readManifest(
              path,
              digest: digest,
              size: size as int?,
            );
          }
          // All branches are audited; runner/format never select or execute one.
          flat(resolved, path, origin);
          children.add(
            OllamaManifestChild(file, i, path, digest, runner, format),
          );
        }
      }
      // Round-wide baseline covers local files before any blob is hashed.
      for (final model in expected.catalog.models) {
        for (final path in model.paths) {
          await guard(path, FileSystemEntityType.file);
        }
      }
      for (final blob in blobs.values) {
        final path = p.join(blobsRoot, blob.digest.replaceFirst(':', '-'));
        await guard(path, FileSystemEntityType.file);
        if (before[_key(path)]!.$2.size != blob.bytes) {
          throw const FormatException('حجم blob لا يطابق manifest');
        }
      }
      var done = 0;
      final blobBytes = blobs.values.fold<int>(0, (n, b) => n + b.bytes);
      final total =
          blobBytes +
          expected.catalog.models.fold<int>(0, (n, m) => n + m.bytes);
      final verified = <String, WeightPart>{};
      for (final blob in blobs.values) {
        check();
        final path = p.join(blobsRoot, blob.digest.replaceFirst(':', '-'));
        final identity = await hashModelWeights(
          [path],
          control: control,
          onProgress: (d, t) {
            check();
            onProgress?.call(done + d, total);
          },
        );
        final part = identity.parts.single;
        if ('sha256:${part.sha256}' != blob.digest ||
            part.bytes != blob.bytes) {
          throw const FormatException(
            'بصمة محتوى blob لا تطابق manifest؛ لا ثقة باسم الملف',
          );
        }
        verified[blob.digest] = part;
        done += part.bytes;
      }
      final fresh = await local.audit(
        expected,
        control: control,
        timeout: timeout,
        onProgress: (d, t) {
          check();
          onProgress?.call(blobBytes + d, total);
        },
      );
      // No callbacks after the final guards. Manifest hashes catch same-length
      // edits too; directory stats detect entries added/removed during this round.
      for (final entry in manifests.entries) {
        if (sha256.convert(await manifestBytes(entry.key)).toString() !=
            entry.value) {
          throw const FormatException('تغير محتوى manifest أثناء الفحص');
        }
      }
      for (final entry in before.values.toList()) {
        await guard(entry.$1, entry.$2.type);
      }
      await snapshots();
      check();
      final results = <VerifiedOllamaBlob>[];
      for (final blob in blobs.values) {
        final matches = <OllamaPartMatch>[];
        // Config, adapters, projectors and templates are never independent model
        // weights even when their content happens to equal a registered GGUF.
        if (blob.references.any(
          (r) => r.index >= 0 && r.mediaType == ollamaModelLayer,
        )) {
          for (final entry in fresh.registry.local) {
            for (final source in entry.sources) {
              final parts = source.identity!.parts;
              for (var i = 0; i < parts.length; i++) {
                if (parts[i].sha256 == verified[blob.digest]!.sha256 &&
                    parts[i].bytes == blob.bytes) {
                  matches.add(
                    OllamaPartMatch(
                      source.id,
                      entry.id,
                      source.paths[i],
                      i,
                      parts.length,
                    ),
                  );
                }
              }
            }
          }
        }
        results.add(
          VerifiedOllamaBlob(
            p.join(blobsRoot, blob.digest.replaceFirst(':', '-')),
            verified[blob.digest]!,
            List.unmodifiable(blob.references),
            List.unmodifiable(matches),
          ),
        );
      }
      return OllamaStorageAudit(
        root,
        DateTime.now().toUtc(),
        Map.unmodifiable(manifests),
        List.unmodifiable(results),
        fresh,
        children: List.unmodifiable(children),
        namedManifests: files.length,
      );
    } catch (_) {
      if (expired) {
        throw TimeoutException('انتهت مهلة فحص مخزن Ollama؛ لا تقرير جزئي');
      }
      rethrow;
    } finally {
      timer.cancel();
      _busy = false;
    }
  }
}
