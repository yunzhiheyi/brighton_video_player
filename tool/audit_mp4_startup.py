#!/usr/bin/env python3
"""Audit MP4 packet offsets and verify bounded-prefix video decoding offline.

The decoder check is FFmpeg, not AVPlayer's minimum buffer requirement. A
matching frame hash excludes concealed/partial-frame output from the result.
No network request, media rewrite, or player-policy change is performed.
"""
import argparse
import hashlib
import json
import struct
import subprocess
from pathlib import Path


def boxes(data):
    result = []
    offset = 0
    while offset < len(data):
        if len(data) - offset < 8:
            raise ValueError('truncated box header')
        size, kind = struct.unpack_from('>I4s', data, offset)
        header = 8
        if size == 1:
            if len(data) - offset < 16:
                raise ValueError('truncated extended box header')
            size = struct.unpack_from('>Q', data, offset + 8)[0]
            header = 16
        elif size == 0:
            size = len(data) - offset
        if size < header or offset + size > len(data):
            raise ValueError('invalid box size')
        result.append(dict(type=kind.decode('ascii'), offset=offset,
                           length=size, endExclusive=offset + size))
        offset += size
    return result


def merge_ranges(ranges):
    merged = []
    for start, end in sorted(ranges):
        if start < 0 or end <= start:
            raise ValueError('invalid range')
        if merged and start <= merged[-1][1]:
            merged[-1][1] = max(end, merged[-1][1])
        else:
            merged.append([start, end])
    return merged


def decode_hashes(data, frames=30):
    command = ['ffmpeg', '-v', 'error', '-threads', '2', '-i', 'pipe:0',
               '-map', '0:v:0', '-an', '-frames:v', str(frames),
               '-fps_mode', 'passthrough', '-f', 'framemd5', '-']
    p = subprocess.run(command, input=data, capture_output=True, timeout=30)
    lines = [s.split(',')[-1].strip() for s in p.stdout.decode().splitlines()
             if s and not s.startswith('#')]
    return lines, p.returncode, len(p.stderr.splitlines())


def matched_prefix(actual, reference):
    count = 0
    for a, b in zip(actual, reference):
        if a != b:
            break
        count += 1
    return count


def audit(path):
    data = path.read_bytes()
    probe = json.loads(subprocess.check_output([
        'ffprobe', '-v', 'error', '-show_format', '-show_streams',
        '-show_packets', '-of', 'json', str(path)], timeout=30))
    atoms = boxes(data)
    metadata = [b for b in atoms if b['type'] in ('ftyp', 'moov')]
    video = next(s for s in probe['streams'] if s['codec_type'] == 'video')
    packets = probe['packets']
    vp = [p for p in packets if p['stream_index'] == video['index']]
    first = vp[0]
    sync = [p for p in vp if 'K' in p.get('flags', '')]
    first_pts = float(first['pts_time'])
    target_indices = [i for i, p in enumerate(vp)
                      if float(p['pts_time']) < first_pts + 1]
    decode_window = vp[:max(target_indices) + 1]
    audio_indices = {s['index'] for s in probe['streams']
                     if s['codec_type'] == 'audio'}
    audio = [p for p in packets if p['stream_index'] in audio_indices
             and float(p.get('pts_time', '0')) < first_pts + 1]
    if {b['type'] for b in metadata} != {'ftyp', 'moov'}:
        raise ValueError('expected progressive MP4 ftyp and moov')
    needed = [(b['offset'], b['endExclusive']) for b in metadata]
    first_frame_ranges = merge_ranges(needed + [
        (int(first['pos']), int(first['pos']) + int(first['size']))])
    second_ranges = merge_ranges(needed + [
        (int(p['pos']), int(p['pos']) + int(p['size']))
        for p in decode_window + audio])
    full_hashes, full_code, _ = decode_hashes(data)
    if full_code or len(full_hashes) != 30:
        raise ValueError('full input did not produce 30 reference frames')
    prefixes = []
    for kib in [64, 128, 192, 256, 320, 384, 512, 768, 1024]:
        count = min(kib * 1024, len(data))
        hashes, code, errors = decode_hashes(data[:count])
        matches = matched_prefix(hashes, full_hashes)
        prefixes.append(dict(bytes=count, decodedFrames=len(hashes),
                             matchingReferenceFrames=matches,
                             firstFrameMatches=matches > 0,
                             first30FramesMatch=matches == 30,
                             exitCode=code, decoderErrorLines=errors))
    gaps = [float(b['pts_time']) - float(a['pts_time'])
            for a, b in zip(sync, sync[1:])]
    return dict(
        file=path.name, bytes=len(data), sha256=hashlib.sha256(data).hexdigest(),
        durationSec=float(probe['format']['duration']),
        streams=[{k: s[k] for k in ['index', 'codec_type', 'codec_name',
                 'profile', 'width', 'height', 'pix_fmt', 'r_frame_rate',
                 'avg_frame_rate', 'has_b_frames', 'start_time', 'duration']
                  if k in s} for s in probe['streams']],
        boxes=atoms, metadataBytes=sum(b['length'] for b in metadata),
        firstVideoPacket={k: first[k] for k in
                          ['pos', 'size', 'pts_time', 'dts_time', 'flags']},
        firstVideoPacketIsSync='K' in first.get('flags', ''),
        keyframeIntervalSec=dict(min=min(gaps) if gaps else None,
                                 max=max(gaps) if gaps else None),
        firstSampleRanges=first_frame_ranges,
        firstSamplePrefixEnd=max(e for _, e in first_frame_ranges),
        firstSecondPacketRanges=second_ranges,
        firstSecondPacketPrefixEnd=max(e for _, e in second_ranges),
        prefixDecode=prefixes,
        minimumTestedPrefixForFirstFrame=min(
            p['bytes'] for p in prefixes if p['firstFrameMatches']),
        minimumTestedPrefixFor30Frames=min(
            p['bytes'] for p in prefixes if p['first30FramesMatch']),
        packetCount=len(packets), referenceFrameHashes=full_hashes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--directory', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    rows = [audit(p) for p in sorted(args.directory.glob('*.mp4'))]
    if not rows:
        parser.error('No MP4 files')
    result = dict(schema=1, method='offline_packet_offsets_and_ffmpeg_prefix_hashes',
                  AVPlayerMinimumBufferProven=False,
                  rangeNotation='half-open byte intervals', rows=rows)
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    for r in rows:
        print(json.dumps({k: r[k] for k in ['file', 'metadataBytes',
              'firstVideoPacket', 'firstSecondPacketPrefixEnd',
              'minimumTestedPrefixForFirstFrame',
              'minimumTestedPrefixFor30Frames']}, ensure_ascii=False))


if __name__ == '__main__':
    main()
