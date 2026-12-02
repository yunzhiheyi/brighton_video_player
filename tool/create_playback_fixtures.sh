#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture_dir=${1:-example/build/fixtures}
mkdir -p "$fixture_dir"
ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=320x180:rate=24 \
  -f lavfi -i sine=frequency=440:sample_rate=48000 -t 8 \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p -g 24 -c:a aac \
  -movflags +faststart -y "$fixture_dir/faststart.mp4"
ffmpeg -hide_banner -loglevel error -i "$fixture_dir/faststart.mp4" \
  -c copy -y "$fixture_dir/tail-moov.mp4"
mkdir -p "$fixture_dir/shifted" "$fixture_dir/large-tail"
ffmpeg -hide_banner -loglevel error -itsoffset 0.1 -i "$fixture_dir/faststart.mp4" \
  -i "$fixture_dir/faststart.mp4" -map 0:v:0 -map 1:a:0 -c copy \
  -movflags +faststart -y "$fixture_dir/shifted/shifted-start.mp4"
# Move the existing moov past a free box; sample offsets in mdat stay intact.
python3 - "$fixture_dir" <<'PY'
from pathlib import Path
import struct
import sys
root = Path(sys.argv[1])
data = (root / 'tail-moov.mp4').read_bytes()
offset = 0
while offset + 8 <= len(data):
    size = int.from_bytes(data[offset:offset + 4], 'big')
    if size < 8 or offset + size > len(data):
        raise ValueError('invalid fixture MP4 box')
    if data[offset + 4:offset + 8] == b'moov':
        padding = struct.pack('>I4s', 4 * 1024 * 1024, b'free') + bytes(4 * 1024 * 1024 - 8)
        (root / 'large-tail/large-tail.mp4').write_bytes(data[:offset] + padding + data[offset:])
        break
    offset += size
else:
    raise ValueError('missing fixture moov')
PY
