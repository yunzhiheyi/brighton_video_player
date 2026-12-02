#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/brighton-frame-probe.XXXXXX")
trap 'rm -f "$probe_dir/check"; rmdir "$probe_dir"' EXIT
swiftc packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation/BrightonFrameProbe.swift \
  tool/check_frame_probe.swift -o "$probe_dir/check"
"$probe_dir/check"
