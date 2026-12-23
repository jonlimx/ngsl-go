#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../app"
python3 ../tooling/test_word_material.py
python3 ../tooling/prepare_kokoro.py
flutter pub get
flutter analyze
test_log="$(mktemp "${TMPDIR:-/tmp}/ngsl-tests.XXXXXX")"
printf '完整测试日志：%s\n' "$test_log"
flutter test --reporter expanded 2>&1 | tee "$test_log"
dart run tooling/check_core.dart
flutter build apk --release --split-per-abi --target-platform android-arm64
