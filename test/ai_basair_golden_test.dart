import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_basair_golden.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';

List<double> axis(int a, {double secondary = 0}) {
  final v = List<double>.filled(1024, 0);
  v[a] = 1;
  v[3] = secondary;
  return v;
}

class _ScriptedLocalEngine extends LocalAiEngine {
  final calls = <String>[];
  @override
  Future<String> prepareResearchRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  }) async {
    expect(includeRetrieval, isTrue);
    expect(includeReranker, isFalse);
    calls.add('runtime');
    return 'synthetic runtime';
  }

  @override
  Future<String> prepareExecutionIdentity({
    required bool retrieval, required bool reranker,
  }) async {
    expect(retrieval, isTrue);
    expect(reranker, isFalse);
    calls.add('verified-weights');
    return 'synthetic identity';
  }

  @override
  Future<List<double>> embed(String text) async {
    calls.add(text);
    return axis(text == basairGoldenFixtureTexts[2] ? 1 : 0, secondary: .01);
  }

  @override
  Future<void> validateExecutionIdentity() async { calls.add('validate-weights'); }

  @override
  Future<void> validateResearchRuntime() async { calls.add('validate-runtime'); }

  @override
  void releaseResearchRuntime() { calls.add('release'); }
}

void main() {
  test('independent golden uses synthetic fixture only after local identity checks', () async {
    final local = _ScriptedLocalEngine();
    final wire = await createIndependentBasairGolden(local);
    expect(local.calls, [
      'runtime', 'verified-weights',
      ...basairGoldenFixtureTexts, basairGoldenFixtureTexts[1],
      'validate-weights','validate-runtime','release',
    ]);
    expect(wire.keys.toSet(), {
      'fixture_id','embedding_sha256','pooling','preprocessing','vectors',
    });
    expect(wire['fixture_id'], 'basair-role-synthetic-v1');
    expect(wire['embedding_sha256'], '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439');
    expect(wire['pooling'], 'last');
    expect(wire['preprocessing'], 'exact-fixture-texts-unit-float32');
    expect((wire['vectors'] as List).map((r)=>(r as List).length), [1024,1024,1024]);
    expect(utf8.encode(jsonEncode(wire)).length, lessThan(128 * 1024));
  });

  test('refuses invalid dimensions, non-finite values, unrelated/repeat failure', () {
    final good = axis(0), different = axis(1);
    final bad = axis(0)..[1] = double.nan;
    for (final rows in [
      [good, good.take(3).toList(), different],
      [good, bad, different],
      [good, different, good],
    ]) {
      expect(()=>basairGoldenPayload(rows, good), throwsFormatException);
    }
    expect(()=>basairGoldenPayload([good,good,different],different),throwsFormatException);
  });
}
