#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
flutter pub get
cd example
flutter pub get
cd ..
dart format --output=none --set-exit-if-changed lib test example/lib example/test tool/check_range_http.dart
flutter analyze
flutter test
dart run tool/check_range_http.dart
python3 -m unittest discover -s tool -p 'test_*.py'
cd example
flutter analyze
flutter test
