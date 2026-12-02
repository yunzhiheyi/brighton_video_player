#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ios_range_probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/brighton-ios-range-probe.XXXXXX")
trap 'rm -f "$ios_range_probe_dir/check"; rmdir "$ios_range_probe_dir"' EXIT
swiftc packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation/BrightonRangePolicy.swift \
  tool/check_ios_range_policy.swift -o "$ios_range_probe_dir/check"
"$ios_range_probe_dir/check"
