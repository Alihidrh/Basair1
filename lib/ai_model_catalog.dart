import 'dart:convert';
import 'ai_model_identity.dart';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const catalogMetaKey = 'ai_model_catalog_v1';
const ggufHeaderBudget = 8 * 1024 * 1024;
/// Start small, but permit larger modern tokenizer metadata without loading weights.
const ggufMaxHeaderBudget = 64 * 1024 * 1024;
const _ggufMaxOperations = 4400000;

/// Header declarations are not a compatibility, integrity or capability test.
class GgufHeader {
  const GgufHeader(
    this.version,
    this.tensors,
    this.values, {
    this.partial = false,
  });
  final int version, tensors;
  final Map<String, Object> values;
  final bool partial;
  String get architecture => values['general.architecture'] as String? ?? '';
  String get name => values['general.name'] as String? ?? '';
  int? get context => values['$architecture.context_length'] as int?;
  String get quantization {
    final type = values['general.file_type'];
    return const {
          0: 'F32',
          1: 'F16',
          7: 'Q8_0',
          14: 'Q4_K_S',
          15: 'Q4_K_M',
          16: 'Q5_K_S',
          17: 'Q5_K_M',
          18: 'Q6_K',
          32: 'BF16',
        }[type] ??
        (type == null ? 'غير معلن' : 'GGUF file_type=$type');
  }
}

class _HeaderLimit implements Exception {}

class _GgufReader {
  _GgufReader(this.bytes, this.fileSize) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;
  final int fileSize;
  int offset = 0, operations = 0;
  void advance(int n) {
    if (++operations > _ggufMaxOperations || n < 0) {
      throw const FormatException('تجاوزت بيانات GGUF حدود الفحص الآمن');
    }
    if (n > bytes.length - offset) {
      if (fileSize > bytes.length) throw _HeaderLimit();
      throw const FormatException('ترويسة GGUF مبتورة');
    }
    offset += n;
  }

  int integer(int size, {bool signed = false}) {
    final start = offset;
    advance(size);
    return switch ((size, signed)) {
      (1, false) => data.getUint8(start),
      (1, true) => data.getInt8(start),
      (2, false) => data.getUint16(start, Endian.little),
      (2, true) => data.getInt16(start, Endian.little),
      (4, false) => data.getUint32(start, Endian.little),
      (4, true) => data.getInt32(start, Endian.little),
      (8, false) => data.getUint64(start, Endian.little),
      (8, true) => data.getInt64(start, Endian.little),
      _ => throw const FormatException('نوع عدد GGUF غير صالح'),
    };
  }

  int boundedLength(int limit) {
    final n = integer(8);
    if (n < 0 || n > limit) throw const FormatException('طول GGUF غير آمن');
    return n;
  }

  String string({bool keep = true, int limit = 1024 * 1024}) {
    final count = boundedLength(limit), start = offset;
    advance(count);
    return keep ? utf8.decode(Uint8List.sublistView(bytes, start, offset)) : '';
  }

  Object? value(int type, {bool keep = true, int depth = 0}) {
    if (depth > 2) {
      throw const FormatException('مصفوفة GGUF متداخلة أكثر من اللازم');
    }
    if (type == 8) {
      return string(
        keep: keep,
        limit: keep ? 4096 : max(fileSize, ggufHeaderBudget),
      );
    }
    if (type == 9) {
      final element = integer(4), length = boundedLength(1000000);
      const widths = {
        0: 1,
        1: 1,
        2: 2,
        3: 2,
        4: 4,
        5: 4,
        6: 4,
        7: 1,
        10: 8,
        11: 8,
        12: 8,
      };
      final width = widths[element];
      if (width != null) {
        advance(length * width);
      } else {
        for (var i = 0; i < length; i++) {
          value(element, keep: false, depth: depth + 1);
        }
      }
      return null; // Never retain token arrays or a chat template in the registry.
    }
    if (type == 6 || type == 12) {
      final start = offset;
      advance(type == 6 ? 4 : 8);
      final n = type == 6
          ? data.getFloat32(start, Endian.little)
          : data.getFloat64(start, Endian.little);
      if (!n.isFinite) throw const FormatException('قيمة GGUF غير منتهية');
      return keep ? n : null;
    }
    final (width, signed) = switch (type) {
      0 => (1, false),
      1 => (1, true),
      2 => (2, false),
      3 => (2, true),
      4 => (4, false),
      5 => (4, true),
      7 => (1, false),
      10 => (8, false),
      11 => (8, true),
      _ => throw const FormatException('نوع بيانات GGUF غير مدعوم'),
    };
    final n = integer(width, signed: signed);
    return keep ? n : null;
  }
}

GgufHeader parseGgufHeader(Uint8List bytes, {required int fileSize}) {
  final r = _GgufReader(bytes, fileSize);
  r.advance(4);
  if (ascii.decode(bytes.sublist(0, 4), allowInvalid: true) != 'GGUF') {
    throw const FormatException('ليس ملف GGUF');
  }
  final version = r.integer(4);
  if (version != 2 && version != 3) {
    throw const FormatException('يدعم الفحص GGUF v2/v3 فقط');
  }
  final tensors = r.boundedLength(1000000), entries = r.boundedLength(100000);
  final values = <String, Object>{};
  try {
    for (var i = 0; i < entries; i++) {
      final key = r.string(limit: 4096), type = r.integer(4);
      final keep =
          const {
            'general.architecture',
            'general.name',
            'general.size_label',
            'general.file_type',
            'general.parameter_count',
            'split.no',
            'split.count',
          }.contains(key) ||
          (key.length <= 160 && key.endsWith('.context_length'));
      final v = r.value(type, keep: keep);
      if (keep) {
        final text = const {
          'general.architecture',
          'general.name',
          'general.size_label',
        }.contains(key);
        if ((text && v is! String) || (!text && (v is! int || v < 0))) {
          throw const FormatException('نوع بيانات وصف النموذج غير صالح');
        }
      }
      if (keep && (v is String || v is int || v is double)) {
        if (values.containsKey(key)) {
          throw const FormatException('مفتاح GGUF مكرر');
        }
        if (values.length >= 64) {
          throw const FormatException('عدد بيانات الوصف أكبر من الحد الآمن');
        }
        values[key] = v!;
      }
    }
  } on _HeaderLimit {
    return GgufHeader(version, tensors, values, partial: true);
  }
  return GgufHeader(version, tensors, values);
}

Future<GgufHeader> inspectGguf(File file) async {
  final before = await file.stat();
  final reader = await file.open();
  late GgufHeader header;
  try {
    var budget = min(before.size, ggufHeaderBudget);
    while (true) {
      await reader.setPosition(0);
      final bytes = await reader.read(budget);
      if (bytes.length != budget) {
        throw const FormatException('تعذر قراءة ترويسة GGUF بالحجم المتوقع');
      }
      header = await Isolate.run(
        () => parseGgufHeader(bytes, fileSize: before.size),
      );
      if (!header.partial || budget >= before.size ||
          budget >= ggufMaxHeaderBudget) {
        break;
      }
      budget = min(before.size, min(ggufMaxHeaderBudget, budget * 2));
    }
  } finally {
    await reader.close();
  }
  final after = await file.stat();
  if (before.size != after.size || before.modified != after.modified) {
    throw const FormatException('تغير ملف النموذج أثناء قراءة بياناته');
  }
  return header;
}

String _pathKey(String path) =>
    Platform.isWindows ? p.normalize(path).toLowerCase() : p.normalize(path);
String _newCatalogId() => List.generate(
  16,
  (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

class CatalogModel {
  CatalogModel({
    required this.id,
    required this.paths,
    required this.bytes,
    required this.expectedParts,
    required this.metadata,
    required this.warnings,
    this.identity,
  });
  final String
  id; // Registry identity only, NEVER an embedding or weight identity.
  final List<String> paths, warnings;
  final int bytes, expectedParts;
  final Map<String, Object> metadata;
  final WeightIdentity? identity;
  CatalogModel withIdentity(WeightIdentity value) => CatalogModel(
    id: id,
    paths: paths,
    bytes: bytes,
    expectedParts: expectedParts,
    metadata: metadata,
    warnings: warnings,
    identity: value,
  );
  bool get complete => paths.length == expectedParts && warnings.isEmpty;
  String get locationKey {
    final match = RegExp(
      r'^(.*)-\d{5}-of-(\d{5})\.gguf$',
      caseSensitive: false,
    ).firstMatch(p.basename(paths.first));
    return match == null
        ? _pathKey(paths.first)
        : '${_pathKey(p.join(p.dirname(paths.first), match[1]!))}:${int.parse(match[2]!)}';
  }

  String get name =>
      metadata['general.name'] as String? ?? p.basename(paths.first);
  GgufHeader get header => GgufHeader(0, 0, metadata);
  Map<String, Object> toJson() => {
    'id': id,
    'paths': paths,
    'bytes': bytes,
    'expectedParts': expectedParts,
    'metadata': metadata,
    'warnings': warnings,
    if (identity != null) 'identity': identity!.toJson(),
  };
  factory CatalogModel.fromJson(Map<String, dynamic> j) {
    final paths = List<String>.from(j['paths'] as List);
    if (paths.isEmpty || paths.length > 1024 || paths.any((p) => p.isEmpty)) {
      throw const FormatException('مسارات سجل النموذج غير صالحة');
    }
    final count = j['expectedParts'] as int, bytes = j['bytes'] as int;
    if (count < 1 || count > 1024 || bytes < 0 || (j['id'] as String).isEmpty) {
      throw const FormatException('سجل نموذج غير صالح');
    }
    final identity=j['identity']==null?null:WeightIdentity.fromJson(Map<String,dynamic>.from(j['identity'] as Map));
    if(identity!=null&&(identity.parts.length!=paths.length || identity.parts.fold<int>(0,(n,p)=>n+p.bytes)!=bytes))throw const FormatException('هوية الأوزان لا تطابق أجزاء السجل أو حجمه');
    return CatalogModel(
      id: j['id'] as String,
      paths: paths,
      bytes: bytes,
      expectedParts: count,
      metadata: Map<String, Object>.from(j['metadata'] as Map),
      warnings: List<String>.from(j['warnings'] as List),
      identity: j['identity'] == null
          ? null
          : WeightIdentity.fromJson(
              Map<String, dynamic>.from(j['identity'] as Map),
            ),
    );
  }
}

class ModelCatalog {
  ModelCatalog({this.roots = const [], this.models = const []});
  final List<String> roots;
  final List<CatalogModel> models;
  String encode() => jsonEncode({
    'version': 1,
    'roots': roots,
    'models': models.map((m) => m.toJson()).toList(),
  });
  factory ModelCatalog.decode(String text) {
    if (text.length > 4 * 1024 * 1024) {
      throw const FormatException('سجل النماذج أكبر من الحد الآمن');
    }
    final j = jsonDecode(text) as Map<String, dynamic>;
    if (j['version'] != 1) {
      throw const FormatException('إصدار سجل النماذج غير مدعوم');
    }
    final roots = List<String>.from(j['roots'] as List),
        models = (j['models'] as List)
            .map(
              (v) => CatalogModel.fromJson(Map<String, dynamic>.from(v as Map)),
            )
            .toList();
    if (roots.length > 32 ||
        models.length > 512 ||
        models.map((m) => m.id).toSet().length != models.length) {
      throw const FormatException('حدود أو معرفات سجل النماذج غير صالحة');
    }
    return ModelCatalog(roots: roots, models: models);
  }
  ModelCatalog replace(CatalogModel updated) {
    if (!models.any((m) => m.id == updated.id)) {
      throw const FormatException('تغير سجل النموذج؛ أعد فتح الشاشة');
    }
    if (models.any(
      (m) => m.id != updated.id && m.locationKey == updated.locationKey,
    )) {
      throw const FormatException(
        'الموقع مسجل لنموذج آخر؛ أزل تسجيله المكرر أولًا دون حذف الأوزان',
      );
    }
    return ModelCatalog(
      roots: roots,
      models: [for (final m in models) m.id == updated.id ? updated : m],
    );
  }

  ModelCatalog merge(List<CatalogModel> found) {
    final result = {for (final m in models) m.locationKey: m};
    for (final m in found) {
      final previous = result[m.locationKey];
      result[m.locationKey] = CatalogModel(
        id: previous?.id ?? m.id,
        paths: m.paths,
        bytes: m.bytes,
        expectedParts: m.expectedParts,
        metadata: m.metadata,
        warnings: m.warnings,
      );
    }
    if (result.length > 512) {
      throw const FormatException(
        'بلغ السجل 512 نموذجًا؛ احذف تسجيلات قديمة أو افحص نطاقًا أصغر',
      );
    }
    return ModelCatalog(roots: roots, models: result.values.toList());
  }
}

Future<CatalogModel> verifyCatalogWeights(
  CatalogModel model, {
  required WeightHashControl control,
  void Function(int done, int total)? onProgress,
}) async {
  if (!model.complete) {
    throw const FormatException(
      'أكمل الأجزاء وعالج تعارض بياناتها قبل اعتماد هوية الأوزان',
    );
  }
  final identity = await hashModelWeights(
    model.paths,
    control: control,
    onProgress: onProgress,
  );
  if (identity.parts.fold<int>(0, (n, p) => n + p.bytes) != model.bytes) {
    throw const FormatException('تغير حجم النموذج؛ حدّث الاكتشاف قبل اعتماده');
  }
  return model.withIdentity(identity);
}

Future<CatalogModel> relinkCatalogWeights(
  CatalogModel previous,
  String firstFile, {
  required WeightHashControl control,
  void Function(int done, int total)? onProgress,
}) async {
  final expected = previous.identity;
  if (expected == null) {
    throw const FormatException(
      'يلزم فحص كامل محفوظ للموقع القديم قبل إعادة الربط؛ لا نخمن الهوية من الاسم',
    );
  }
  final paths = <String>[];
  if (previous.expectedParts == 1) {
    paths.add(p.absolute(firstFile));
  } else {
    final match = RegExp(
      r'^(.*)-00001-of-(\d{5})\.gguf$',
      caseSensitive: false,
    ).firstMatch(p.basename(firstFile));
    if (match == null || int.parse(match[2]!) != previous.expectedParts) {
      throw const FormatException(
        'اختر الجزء الأول من المجموعة القياسية ذات العدد نفسه',
      );
    }
    for (var i = 1; i <= previous.expectedParts; i++) {
      paths.add(
        p.join(
          p.dirname(p.absolute(firstFile)),
          '${match[1]}-${i.toString().padLeft(5, '0')}-of-${match[2]}.gguf',
        ),
      );
    }
  }
  final scan = await scanGgufModels(paths, control: ModelScanControl());
  if (control.cancelled) throw WeightCancelled();
  if (scan.limited || scan.models.length != 1 || scan.issues.isNotEmpty) {
    throw const FormatException(
      'تعذر جمع الملفات الجديدة كاملة؛ لم يتغير التسجيل القديم',
    );
  }
  final checked = await verifyCatalogWeights(
    scan.models.single,
    control: control,
    onProgress: onProgress,
  );
  if (checked.identity!.id != expected.id) {
    throw const FormatException(
      'الأوزان الجديدة مختلفة عن البصمة المحفوظة؛ رُفض تغيير المسار',
    );
  }
  return CatalogModel(
    id: previous.id,
    paths: checked.paths,
    bytes: checked.bytes,
    expectedParts: checked.expectedParts,
    metadata: checked.metadata,
    warnings: checked.warnings,
    identity: checked.identity,
  );
}

class ModelCatalogStore {
  ModelCatalogStore(this.db);
  final Database db;
  Future<ModelCatalog> load() async {
    final rows = await db.query(
      'local_meta',
      where: 'key=?',
      whereArgs: [catalogMetaKey],
    );
    return rows.isEmpty
        ? ModelCatalog()
        : ModelCatalog.decode(rows.single['value'] as String);
  }

  Future<void> save(ModelCatalog catalog) async {
    final encoded = catalog.encode();
    ModelCatalog.decode(
      encoded,
    ); // Validate before touching the previous record.
    await db.transaction((txn) async {
      await txn.insert('local_meta', {
        'key': catalogMetaKey,
        'value': encoded,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }
}

class ModelScanControl {
  bool cancelled = false;
  void cancel() {
    cancelled = true;
  }
}

class ModelScanResult {
  const ModelScanResult(
    this.models,
    this.issues,
    this.visited,
    this.cancelled,
    this.limited,
  );
  final List<CatalogModel> models;
  final List<String> issues;
  final int visited;
  final bool cancelled, limited;
}

class _Part {
  _Part(this.path, this.bytes, this.header, this.index, this.count);
  final String path;
  final int bytes, index, count;
  final GgufHeader header;
}

/// Explicit roots only, bounded work, no symlinks, no subprocess or network.
Future<ModelScanResult> scanGgufModels(
  List<String> roots, {
  required ModelScanControl control,
  int maxEntries = 20000,
  int maxFiles = 512,
  int maxDepth = 6,
  Duration timeBudget = const Duration(seconds: 30),
  void Function(int visited, int files)? onProgress,
}) async {
  if (roots.length > 32 ||
      maxEntries < 1 ||
      maxFiles < 1 ||
      maxFiles > 512 ||
      maxDepth < 0 ||
      maxDepth > 16 ||
      timeBudget <= Duration.zero) {
    throw ArgumentError('حدود اكتشاف النماذج غير صالحة');
  }
  final issues = <String>[], parts = <String, List<_Part>>{}, seen = <String>{};
  final queue = <(String, int)>[
    for (final root in roots) (p.normalize(p.absolute(root)), 0),
  ];
  final timer = Stopwatch()..start();
  var visited = 0, files = 0, limited = false, depthLimited = false;
  bool stop() {
    if (timer.elapsed >= timeBudget ||
        visited >= maxEntries ||
        files >= maxFiles) {
      limited = true;
    }
    return control.cancelled || limited;
  }

  final pattern = RegExp(
    r'^(.*)-(\d{5})-of-(\d{5})\.gguf$',
    caseSensitive: false,
  );
  while (queue.isNotEmpty && !stop()) {
    final (path, depth) = queue.removeLast();
    if (!seen.add(_pathKey(path))) continue;
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        await for (final child in Directory(path).list(followLinks: false)) {
          if (stop()) break;
          visited++;
          if (child is Directory) {
            if (depth < maxDepth) {
              queue.add((child.path, depth + 1));
            } else {
              depthLimited = true;
              if (issues.length < 100) {
                issues.add('بلغ البحث حد العمق $maxDepth عند ${child.path}');
              }
            }
          } else if (child is File &&
              p.extension(child.path).toLowerCase() == '.gguf') {
            queue.add((child.path, depth));
          }
          if (visited % 64 == 0) {
            onProgress?.call(visited, files);
            await Future<void>.delayed(Duration.zero);
          }
        }
      } else if (type == FileSystemEntityType.file &&
          p.extension(path).toLowerCase() == '.gguf') {
        files++;
        final h = await inspectGguf(File(path));
        if (control.cancelled) break;
        final stat = await File(path).stat();
        final match = pattern.firstMatch(p.basename(path));
        final index = match == null ? 1 : int.parse(match[2]!);
        final count = match == null ? 1 : int.parse(match[3]!);
        if (count < 1 || count > 1024 || index < 1 || index > count) {
          throw const FormatException('ترقيم أجزاء GGUF غير صالح');
        }
        final key = match == null
            ? _pathKey(path)
            : '${_pathKey(p.join(p.dirname(path), match[1]!))}:$count';
        (parts[key] ??= []).add(_Part(path, stat.size, h, index, count));
        onProgress?.call(visited, files);
      } else if (type == FileSystemEntityType.notFound) {
        if (issues.length < 100) issues.add('المسار غير متاح: $path');
      }
    } catch (e) {
      if (issues.length < 100) issues.add('$path: $e');
    }
  }
  final models = <CatalogModel>[];
  for (final group in parts.values) {
    group.sort((a, b) => a.index.compareTo(b.index));
    final first = group.first, warnings = <String>[];
    final indices = group.map((p) => p.index).toSet();
    if (indices.length != group.length) warnings.add('أرقام أجزاء مكررة');
    if (indices.length != first.count) {
      warnings.add(
        'أجزاء ناقصة: ${[for (var i = 1; i <= first.count; i++)
          if (!indices.contains(i)) i].join(', ')}',
      );
    }
    for (final part in group) {
      if (part.header.partial) {
        warnings.add(
          'قراءة بيانات جزئية عند حد 64MiB: ${p.basename(part.path)}',
        );
      }
      if (part.header.architecture != first.header.architecture) {
        warnings.add('معمارية أجزاء غير متطابقة');
      }
      final declaredCount = part.header.values['split.count'],
          declaredIndex = part.header.values['split.no'];
      if ((declaredCount != null && declaredCount != part.count) ||
          (declaredIndex != null && declaredIndex != part.index - 1)) {
        warnings.add(
          'تعارض ترقيم الاسم مع بيانات split: ${p.basename(part.path)}',
        );
      }
    }
    models.add(
      CatalogModel(
        id: _newCatalogId(),
        paths: group.map((p) => p.path).toList(),
        bytes: group.fold(0, (n, p) => n + p.bytes),
        expectedParts: first.count,
        metadata: first.header.values,
        warnings: warnings.toSet().toList(),
      ),
    );
  }
  models.sort((a, b) => a.name.compareTo(b.name));
  return ModelScanResult(
    models,
    issues,
    visited,
    control.cancelled,
    limited || depthLimited,
  );
}
