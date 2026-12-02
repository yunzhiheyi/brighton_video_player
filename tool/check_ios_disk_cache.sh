#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ios_disk_probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/brighton-ios-disk-probe.XXXXXX")
trap 'rm -rf "$ios_disk_probe_dir"' EXIT
ios_disk_source=packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation
swiftc "$ios_disk_source/BrightonRangePolicy.swift" "$ios_disk_source/BrightonRangeDiskCache.swift" \
  "$ios_disk_source/BrightonFeedBufferPolicy.swift" tool/check_ios_disk_cache.swift -o "$ios_disk_probe_dir/check"
"$ios_disk_probe_dir/check" "$ios_disk_probe_dir/cache" seed
"$ios_disk_probe_dir/check" "$ios_disk_probe_dir/cache" restore
"$ios_disk_probe_dir/check" "$ios_disk_probe_dir/cache" checks
