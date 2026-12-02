#!/usr/bin/env bash
# Local regression media only: a short clip whose byte rate exceeds 1 MiB/s.
set -euo pipefail
cd "$(dirname "$0")/.."
fixture_dir="${1:-example/build/fixtures/high-rate}"
mkdir -p "$fixture_dir"
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i testsrc2=size=1280x720:rate=30 \
  -f lavfi -i sine=frequency=440:sample_rate=48000 -t 2.2 \
  -c:v libx264 -preset ultrafast -b:v 32M -minrate 32M -maxrate 32M \
  -bufsize 32M -x264-params nal-hrd=cbr:force-cfr=1:filler=1 \
  -pix_fmt yuv420p -g 30 -c:a aac -movflags +faststart \
  -y "$fixture_dir/high-rate.mp4"
