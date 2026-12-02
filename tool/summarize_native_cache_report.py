#!/usr/bin/env python3
"""Validate the local Android native-cache experiment, without visible/device claims."""
import argparse
import json
import re
from pathlib import Path
from summarize_playback_report import validate_frame

COUNTERS = ('totalBytes', 'cachedBytes', 'playbackUpstreamBytes', 'prefetchUpstreamBytes',
            'playbackCachedBytes', 'prefetchCachedBytes')


def stats(value):
    if not isinstance(value, dict) or not re.fullmatch('[a-f0-9]{64}', value.get('resourceDigest', '')):
        raise ValueError('invalid_identity')
    if any(type(value.get(k)) is not int or not 0 <= value[k] <= 9e15 for k in COUNTERS):
        raise ValueError('invalid_counter')
    if not 0 < value['totalBytes'] <= 512 * 1024 * 1024 or value['cachedBytes'] > value['totalBytes']:
        raise ValueError('invalid_coverage')
    return value


def summarize(doc):
    if (doc['schema'] != 1 or doc['route'] != 'android_native_shared_cache'
            or doc['visibleFrameAcceptance'] != 'not_evaluated'
            or doc['physicalDeviceAcceptance'] is not False):
        raise ValueError('invalid_scope')
    cold = stats(doc['coldStreaming']['stats'])
    pts = doc['coldStreaming']['firstMetadataPtsMs']
    first_frame = doc['coldStreaming']['firstOutputFrame']
    validate_frame(first_frame)
    if (not 0 < cold['playbackUpstreamBytes'] < cold['totalBytes']
            or cold['cachedBytes'] == cold['totalBytes'] or cold['prefetchUpstreamBytes'] != 0
            or type(pts) not in (float, int) or not 0 <= pts <= 9e12
            or first_frame['evidence'] != 'video_frame_about_to_render'
            or first_frame['ptsMs'] != pts or first_frame['resourceDigest'] != cold['resourceDigest']):
        raise ValueError('invalid_incremental_evidence')
    rows = doc['prewarmAndRenewedUrl']
    if not isinstance(rows, list) or not 1 <= len(rows) <= 40:
        raise ValueError('invalid_samples')
    digests = set()
    for index, row in enumerate(rows):
        before, after = stats(row['prefetch']), stats(row['playback'])
        if (type(row['sampleIndex']) is not int or row['sampleIndex'] != index
                or before['resourceDigest'] in digests
                or before['resourceDigest'] != after['resourceDigest']
                or before['totalBytes'] != after['totalBytes']
                or before['cachedBytes'] != before['totalBytes']
                or before['prefetchUpstreamBytes'] != before['totalBytes']
                or after['cachedBytes'] != after['totalBytes']
                or after['playbackUpstreamBytes'] != 0 or after['playbackCachedBytes'] <= 0
                or row['completedFromCache'] is not True
                or type(row['originRequestsAfterPrefetch']) is not int
                or row['originRequestsAfterPrefetch'] <= 0
                or type(row['originRequestsAfterPlayback']) is not int
                or row['originRequestsAfterPlayback'] != row['originRequestsAfterPrefetch']):
            raise ValueError('invalid_reuse_evidence')
        digests.add(before['resourceDigest'])
        positions = row['nativeSeekPositionsMs']
        if (not isinstance(positions, list) or len(positions) != 2 or row['ptsObservations'] != 2
                or any(type(p) is not int or abs(p - target) > 200
                       for p, target in zip(positions, (2000, 6000)))):
            raise ValueError('invalid_seek_evidence')
        frames = row['seekFrames']
        if not isinstance(frames, list) or len(frames) != 2:
            raise ValueError('invalid_seek_frames')
        for frame, target in zip(frames, (2000, 6000)):
            validate_frame(frame)
            if (frame['evidence'] != 'video_frame_about_to_render'
                    or frame['resourceDigest'] != after['resourceDigest']
                    or frame.get('targetMs') != target or abs(frame['ptsMs'] - target) > 200):
                raise ValueError('invalid_seek_frame_target')
        phases = row['retainedByEvidence']
        if (any(type(v) is not int or v < 0 for v in phases.values())
                or not set(phases).issubset({'texture_buffer_provided', 'video_frame_about_to_render', 'rendered_first_frame'})
                or phases.get('texture_buffer_provided', 0) != 0
                or phases.get('video_frame_about_to_render', 0) < 2):
            raise ValueError('invalid_frame_phase')
    cancel = doc['cancelIsolation']
    if (cancel['cancelledTaskRejected'] is not True or cancel['siblingCompleted'] is not True
            or stats(cancel['siblingStats'])['cachedBytes'] < 65536):
        raise ValueError('invalid_cancel_evidence')
    faults = doc['invalidResponses']
    if not isinstance(faults, list) or len(faults) != 2 or {r['fault'] for r in faults} != {'wrong_etag', 'wrong_range'}:
        raise ValueError('invalid_fault_plan')
    for row in faults:
        counters = stats(row['stats'])
        if row['rejected'] is not True or counters['cachedBytes'] != 0 or counters['prefetchUpstreamBytes'] != 0:
            raise ValueError('invalid_fault_rejection')
    isolation = doc['scopeVersionAndExpiry']
    for key in ('otherScopeCold', 'otherVersionCold', 'wrongVersionRejected', 'nativeExpiredLeaseRejected'):
        if isolation[key] is not True:
            raise ValueError('incomplete_isolation')
    other_scope, other_version = stats(isolation['otherScopeStats']), stats(isolation['otherVersionStats'])
    if (other_scope['cachedBytes'] != 0 or other_version['cachedBytes'] != 0
            or other_scope['resourceDigest'] in digests
            or other_version['resourceDigest'] != rows[0]['prefetch']['resourceDigest']):
        raise ValueError('invalid_isolation_evidence')
    demo = doc['portraitDemo']
    if (any(demo[k] is not True for k in ('portrait', 'releaseBeforeReturn', 'doubleBackHandled'))
            or type(demo['nativeSeekPositionMs']) is not int
            or abs(demo['nativeSeekPositionMs'] - 6000) > 200):
        raise ValueError('invalid_demo_evidence')
    return dict(allChecksPassed=True, prewarmedSamples=len(rows), nativeSeekPtsObservations=2 * len(rows),
                completedFromCacheSamples=len(rows),
                warmPlaybackUpstreamBytes=0, noAdditionalOriginRequests=True,
                incrementalPlaybackEvidence=True, isolatedCancellation=True, invalidResponsesRejected=2,
                scopeVersionAndExpiryVerified=True, portraitDemoVerified=True,
                visibleFrameAcceptance='not_evaluated', physicalDeviceAcceptance=False,
                scope='controlled_mp4_local_android_emulator_native_cache')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('report', type=Path)
    args = parser.parse_args()
    try:
        result = summarize(json.loads(args.report.read_text()))
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        print(json.dumps({'error': 'invalid_or_unreadable_native_cache_report'}))
        return 2
    print(json.dumps(result, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
