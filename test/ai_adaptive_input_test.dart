import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_adaptive_input.dart';
import 'package:albaynat_true_rebuild/ai_question_plan.dart';

void main() {
  test('contiguous slices preserve whitespace, Arabic and supplementary Unicode', () {
    final original = '  بداية 😀\n والوسط 𐐀\t خاتمة  ';
    final parts = splitAdaptiveInput(original, maxRunes: 5);
    expect(parts.join(), original);
    expect(parts.every((p) => p.runes.length <= 5), isTrue);
  });

  test('a long input has every original slice processed within the measured context', () async {
    final original = 'بداية ${'نص عربي 😀 ' * 7000} نهاية فريدة';
    final firstPass = <String>[];
    final brief = await reduceAdaptiveInput(original, question: false,
      contextTokens: 512, targetRunes: 256, targetTokens: 256,
      outputTokens: 32, measured: true,
      measureText: (text) async => text.runes.length,
      measurePrompt: (messages) async => messages.fold<int>(0,
        (n, m) => n + m['content']!.runes.length),
      checkCancelled: () {},
      generate: (messages, level, part) async {
        expect(messages.fold<int>(0, (n, m) => n + m['content']!.runes.length) + 96,
          lessThanOrEqualTo(512));
        if (level == 0) firstPass.add(messages.last['content']!);
        return 'موجز';
      });
    expect(firstPass.join(), original);
    expect(brief.runes.length, lessThanOrEqualTo(256));
  });

  test('non shrinking model output cannot pass as a reduced input', () async {
    await expectLater(reduceAdaptiveInput('س' * 1000, question: true,
      contextTokens: 512, targetRunes: 64, targetTokens: 64,
      outputTokens: 32, measured: true,
      measureText: (text) async => text.runes.length,
      measurePrompt: (messages) async => messages.fold<int>(0,
        (n, m) => n + m['content']!.runes.length),
      checkCancelled: () {},
      generate: (messages, level, part) async => messages.last['content']!),
      throwsStateError);
  });

  test('original fragments are not limited by the model plan query cap and survive checkpoint', () {
    final parts = [for (var i = 0; i < 27; i++) 'مطلب مستقل رقم $i'];
    final plan = ruleBasedPlan('المطلب العام').withInputParts(parts);
    final restored = QuestionPlan.fromCheckpoint(plan.toJson());
    expect(plan.searchQueries, containsAll(parts));
    expect(restored.searchQueries, plan.searchQueries);
    expect(restored.inputParts, parts);
  });
}
