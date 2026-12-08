import 'package:flutter_test/flutter_test.dart';

import '../tools/test_ia30_core.dart' show ia30CoreCases;

void main() {
  for (final entry in ia30CoreCases.entries) {
    test(entry.key, entry.value);
  }
}
