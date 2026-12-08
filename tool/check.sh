#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
(cd packages/brighton_video_player_platform_interface && flutter pub get)
(cd packages/brighton_native_android && flutter pub get)
(cd packages/brighton_native_avfoundation && flutter pub get)
flutter pub get
cd example
flutter pub get
cd ..
dart format --output=none --set-exit-if-changed lib test example/lib example/test example/integration_test example/test_driver tool/check_range_http.dart packages/brighton_video_player_platform_interface/lib packages/brighton_native_avfoundation/lib/frame_source.dart packages/brighton_native_avfoundation/lib/range_cache.dart packages/brighton_native_avfoundation/lib/feed_session.dart packages/brighton_native_avfoundation/lib/feed_playback.dart packages/brighton_native_android/lib/frame_source.dart packages/brighton_native_android/lib/shared_cache.dart packages/brighton_native_android/lib/feed_session.dart packages/brighton_native_android/lib/feed_playback.dart
flutter analyze
(cd packages/brighton_video_player_platform_interface && flutter analyze)
(cd packages/brighton_native_android && flutter analyze)
(cd packages/brighton_native_avfoundation && flutter analyze)
flutter test
dart run tool/check_range_http.dart
python3 -m unittest discover -s tool -p 'test_*.py'
if command -v swiftc >/dev/null 2>&1; then
  bash tool/check_frame_probe.sh
  bash tool/check_ios_range_policy.sh
  bash tool/check_ios_disk_cache.sh
  python3 tool/check_ios_range_priority.py
  bash tool/check_prepared_texture.sh
fi
cd example
flutter analyze
flutter test
if [ "${BRIGHTON_CHECK_ANDROID_KOTLIN:-0}" = "1" ]; then
  (cd android && ./gradlew :brighton_native_android:compileDebugKotlin :brighton_native_android:testDebugUnitTest)
fi
