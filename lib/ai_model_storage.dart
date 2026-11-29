import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_environment.dart';
import 'ai_model_catalog.dart';
import 'ai_model_identity.dart';

String _path(String value) =>
    Platform.isWindows ? p.normalize(value).toLowerCase() : p.normalize(value);
String _metadata(Map<String, Object> values) => jsonEncode({
  for (final key in (values.keys.toList()..sort())) key: values[key],
});

/// One canonical weight definition, multiple registry references, no file copy.
/// A stored hash is historical; only StorageAudit freshly reads the files.
class UnifiedWeightEntry {
  UnifiedWeightEntry(this.id, this.sources);
  final String id;
  final List<CatalogModel> sources;
  bool get hasWeightIdentity =>
      sources.every((s) => s.identity != null && s.complete);
  bool get metadataConflict =>
      sources.map((s) => _metadata(s.metadata)).toSet().length > 1;
  List<List<String>> get locations {
    final unique = <String, List<String>>{};
    for (final source in sources) {
      unique[jsonEncode(source.paths.map(_path).toList())] = source.paths;
    }
    return List.unmodifiable(unique.values);
  }

  int get bytes => sources.first.bytes;
}

class UnifiedModelRegistry {
  UnifiedModelRegistry(this.local, this.ollama);
  final List<UnifiedWeightEntry> local;
  final OllamaInventory? ollama;
  factory UnifiedModelRegistry.build(
    ModelCatalog catalog,
    OllamaInventory? ollama,
  ) {
    final groups = <String, List<CatalogModel>>{};
    for (final source in catalog.models) {
      final identity = source.complete ? source.identity?.id : null;
      (groups[identity ?? 'local-record:${source.id}'] ??= []).add(source);
    }
    // Ollama's manifest digest is deliberately never used as a weight identity.
    return UnifiedModelRegistry(
      List.unmodifiable([
        for (final e in groups.entries)
          UnifiedWeightEntry(e.key, List.unmodifiable(e.value)),
      ]),
      ollama,
    );
  }
  String ollamaReferenceId(OllamaModelInfo model) =>
      'ollama-reference:${sha256.convert(utf8.encode(jsonEncode([ollama!.endpoint, model.name, model.digest])))}';
}

class ModelRegistrySnapshot {
  ModelRegistrySnapshot(
    this.catalogRaw,
    this.ollamaRaw,
    this.catalog,
    this.ollama,
  );
  final String? catalogRaw, ollamaRaw;
  final ModelCatalog catalog;
  final OllamaInventory? ollama;
  UnifiedModelRegistry get registry =>
      UnifiedModelRegistry.build(catalog, ollama);
}

class StorageAudit {
  StorageAudit(
    this.registry,
    this.checkedAt,
    this.uniquePathBytes,
    this.distinctWeightBytes,
    this.logicalDuplicateUpperBound,
    this.changedSources,
  );
  final UnifiedModelRegistry registry;
  final DateTime checkedAt;

  /// Logical file lengths, NOT allocated disk space or guaranteed savings.
  final int uniquePathBytes, distinctWeightBytes, logicalDuplicateUpperBound;
  final List<String> changedSources;
  List<UnifiedWeightEntry> get duplicates => registry.local
      .where((entry) => entry.hasWeightIdentity && entry.locations.length > 1)
      .toList();
}

/// Read-only service. No delete/rename/import/download/process or catalog write.
class ModelStorageService {
  ModelStorageService(this.db);
  final Database db;
  bool _busy = false;
  Future<String?> _raw(DatabaseExecutor tx, String key) async {
    final rows = await tx.query('local_meta', where: 'key=?', whereArgs: [key]);
    return rows.isEmpty ? null : rows.single['value'] as String;
  }

  Future<ModelRegistrySnapshot> snapshot() => db.transaction((tx) async {
    final catalog = await _raw(tx, catalogMetaKey);
    final ollama = await _raw(tx, ollamaInventoryKey);
    return ModelRegistrySnapshot(
      catalog,
      ollama,
      catalog == null ? ModelCatalog() : ModelCatalog.decode(catalog),
      ollama == null ? null : OllamaInventory.decode(ollama),
    );
  });
  Future<void> _assertSnapshot(ModelRegistrySnapshot expected) =>
      db.transaction((tx) async {
        if (await _raw(tx, catalogMetaKey) != expected.catalogRaw ||
            await _raw(tx, ollamaInventoryKey) != expected.ollamaRaw) {
          throw StateError('تغير سجل المصادر أثناء الفحص؛ أعد تحميله وفحصه');
        }
      });
  Future<StorageAudit> audit(
    ModelRegistrySnapshot expected, {
    required WeightHashControl control,
    void Function(int done, int total)? onProgress,
    Duration timeout = const Duration(hours: 1),
  }) async {
    if (_busy) throw StateError('فحص التخزين قيد التنفيذ');
    _busy = true;
    var expired = false;
    final timer = Timer(timeout, () {
      expired = true;
      control.cancel();
    });
    void check() {
      if (control.cancelled) throw WeightCancelled();
    }

    try {
      check();
      await _assertSnapshot(expected);
      final models = expected.catalog.models;
      final before = <String, (String, FileStat)>{};
      // Establish one round-wide baseline, not only per-file hashing checks.
      for (final model in models) {
        if (!model.complete) {
          throw const FormatException(
            'هناك نموذج ناقص/متعارض؛ حدّث الاكتشاف وأكمل أجزاؤه قبل التدقيق الكامل',
          );
        }
        if (model.paths.map(_path).toSet().length != model.paths.length) {
          throw const FormatException('مسارات أجزاء مكررة بعد التطبيع');
        }
        for (final path in model.paths) {
          check();
          if (!p.isAbsolute(path) ||
              await FileSystemEntity.type(path, followLinks: false) !=
                  FileSystemEntityType.file) {
            throw FileSystemException(
              'مسار أوزان مطلق وعادي مطلوب؛ لا اعتماد للتالف/المفقود/الرابط',
              path,
            );
          }
          if (!before.containsKey(_path(path))) {
            before[_path(path)] = (path, await File(path).stat());
          }
        }
      }
      var done = 0;
      final total = models.fold<int>(0, (n, m) => n + m.bytes);
      final checked = <CatalogModel>[], changed = <String>[];
      for (final model in models) {
        check();
        for (var i = 0; i < model.paths.length; i++) {
          final header = await inspectGguf(File(model.paths[i]));
          check();
          final values = Map<String, Object>.from(header.values)
            ..remove('split.no');
          final original = Map<String, Object>.from(model.metadata)
            ..remove('split.no');
          if (header.partial ||
              _metadata(values) != _metadata(original) ||
              (model.expectedParts > 1 &&
                  (header.values['split.no'] != i ||
                      header.values['split.count'] != model.expectedParts))) {
            throw const FormatException(
              'تغيرت بيانات/أجزاء GGUF؛ حدّث الاكتشاف قبل اعتماد التقرير',
            );
          }
        }
        final verified = await verifyCatalogWeights(
          model,
          control: control,
          onProgress: (d, t) {
            check();
            onProgress?.call(done + d, total);
          },
        );
        check();
        if (model.identity != null &&
            model.identity!.id != verified.identity!.id) {
          changed.add(model.id);
        }
        checked.add(verified);
        done += model.bytes;
      }
      for (final entry in before.values) {
        check();
        if (await FileSystemEntity.type(entry.$1, followLinks: false) !=
            FileSystemEntityType.file) {
          throw const FormatException('تغير نوع ملف قبل اكتمال الجولة');
        }
        final stat = await File(entry.$1).stat(), old = entry.$2;
        if (stat.size != old.size ||
            stat.modified != old.modified ||
            stat.changed != old.changed) {
          throw const FormatException(
            'تغير ملف أثناء الجولة؛ لم يُعتمد تقرير جزئي',
          );
        }
      }
      await _assertSnapshot(expected);
      check();
      final registry = UnifiedModelRegistry.build(
        ModelCatalog(roots: expected.catalog.roots, models: checked),
        expected.ollama,
      );
      final uniqueBytes = before.values.fold<int>(
        0,
        (n, entry) => n + entry.$2.size,
      );
      final distinct = registry.local.fold<int>(
        0,
        (n, entry) => n + entry.bytes,
      );
      // Shared paths across different bundles must not be counted twice.
      var upper = 0;
      for (final entry in registry.local) {
        final keys = entry.locations
            .expand((paths) => paths)
            .map(_path)
            .toSet();
        final groupBytes = keys.fold<int>(
          0,
          (n, key) => n + before[key]!.$2.size,
        );
        if (groupBytes > entry.bytes) upper += groupBytes - entry.bytes;
      }
      check();
      return StorageAudit(
        registry,
        DateTime.now().toUtc(),
        uniqueBytes,
        distinct,
        upper,
        List.unmodifiable(changed),
      );
    } catch (_) {
      if (expired) {
        throw TimeoutException('انتهت مهلة تدقيق التخزين؛ لم يعتمد تقرير جزئي');
      }
      rethrow;
    } finally {
      timer.cancel();
      _busy = false;
    }
  }
}
