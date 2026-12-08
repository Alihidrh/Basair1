import 'package:flutter_test/flutter_test.dart';

import '../tools/test_ia29_core.dart' show ia29Cases;

void main() {
  for (final entry in ia29Cases.entries) {
    test(entry.key, entry.value);
  }
}
