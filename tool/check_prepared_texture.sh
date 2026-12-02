#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
prepared_texture_check_dir=$(mktemp -d "${TMPDIR:-/tmp}/brighton-prepared-texture.XXXXXX")
trap 'rm -f "$prepared_texture_check_dir/check"; rmdir "$prepared_texture_check_dir"' EXIT
swiftc packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation/BrightonPreparedTexture.swift \
  packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation/AVAssetTrackUtils.swift \
  tool/check_prepared_texture.swift -o "$prepared_texture_check_dir/check"
"$prepared_texture_check_dir/check"
