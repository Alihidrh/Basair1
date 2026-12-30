import 'dart:convert';
import 'dart:math' as math;
import 'local_ai_engine.dart';
import 'local_ai_store.dart' show unitVector, encodeVector, decodeVector;

/// This is the exact public synthetic protocol used by the Algomary server's
/// independent golden-reference validator. No library text is selected or read.
const basairGoldenFixtureId = 'basair-role-synthetic-v1';
const basairGoldenEmbeddingSha256 =
    '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439';
const basairGoldenFixtureTexts = [
  'Instruct: Given a question, retrieve relevant passages that answer it\nQuery: ما عاصمة اليمن؟',
  'صنعاء هي عاصمة اليمن وتعد من أكبر مدنه.',
  'المثلث شكل هندسي له ثلاثة أضلاع وزوايا.',
];

double _cosine(List<double> a, List<double> b) {
  var dot = 0.0, aa = 0.0, bb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    aa += a[i] * a[i];
    bb += b[i] * b[i];
  }
  return dot / math.sqrt(aa * bb);
}

List<double> _basairVector(List<double> vector) {
  if (vector.length != 1024 || vector.any((value) => !value.isFinite)) {
    throw const FormatException('أبعاد التضمين الاصطناعي أو قيمه غير صالحة');
  }
  // The same L2 and float32 path used by Basair's existing semantic index.
  final encoded = decodeVector(encodeVector(unitVector(vector)));
  final norm = math.sqrt(encoded.fold<double>(0, (sum, x) => sum + x * x));
  if (!norm.isFinite || norm < .98 || norm > 1.02) {
    throw const FormatException('تطبيع التضمين الاصطناعي غير صالح');
  }
  return encoded;
}

/// Pure validation of an independently executed fixture. Tests use synthetic
/// vectors here; they are not a golden reference for a real server.
Map<String, Object?> basairGoldenPayload(
    List<List<double>> raw, List<double> repeatedPositive) {
  if (raw.length != 3) {
    throw const FormatException('يلزم ثلاثة متجهات اصطناعية بالترتيب المحدد');
  }
  final rows = raw.map(_basairVector).toList();
  final repeat = _basairVector(repeatedPositive);
  if (_cosine(rows[0], rows[1]) <= _cosine(rows[0], rows[2]) + .02 ||
      _cosine(rows[1], repeat) <= .999) {
    throw const FormatException('لم ينجح اختبار الصلة والتكرار الاصطناعي المحلي');
  }
  final result = <String, Object?>{
    'fixture_id': basairGoldenFixtureId,
    'embedding_sha256': basairGoldenEmbeddingSha256,
    'pooling': 'last',
    'preprocessing': 'exact-fixture-texts-unit-float32',
    'vectors': rows,
  };
  if (utf8.encode(jsonEncode(result)).length > 128 * 1024) {
    throw const FormatException('مرجع التضمين يتجاوز الحد المسموح');
  }
  return result;
}

/// Call only with the original LOCAL native engine, never an Algomary remote
/// adapter or a synthetic fallback. Bind only embedding. This invokes the
/// established native runtime fingerprint, exact pinned weights verification
/// (Qwen3 0.6B), loopback HTTP execution and unchanged-identity checks.
Future<Map<String, Object?>> createIndependentBasairGolden(
    LocalAiEngine engine) async {
  engine.configureExecutionBindings(preparationRoles: ['embedding']);
  try {
    await engine.prepareResearchRuntime(includeRetrieval: true);
    await engine.prepareExecutionIdentity(retrieval: true, reranker: false);
    final raw = <List<double>>[];
    for (final text in basairGoldenFixtureTexts) {
      raw.add(await engine.embed(text));
    }
    final repeated = await engine.embed(basairGoldenFixtureTexts[1]);
    await engine.validateExecutionIdentity();
    await engine.validateResearchRuntime();
    return basairGoldenPayload(raw, repeated);
  } finally {
    engine.releaseResearchRuntime();
  }
}
