import 'package:flutter_test/flutter_test.dart';
import '../tooling/check_sync.dart';

void main() {
  for (final entry in syncChecks().entries) {
    test(entry.key, entry.value);
  }
}
