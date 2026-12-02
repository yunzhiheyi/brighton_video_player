#!/usr/bin/env python3
"""Summarize exported Feed checks without claiming frame or device acceptance."""
import argparse
import json
import math
from collections import Counter
from pathlib import Path

CASES = {'open', 'replay', 'seek25', 'seek75', 'reopen'}
OUTCOMES = {'passed', 'failed', 'timedOut', 'cancelled', 'skipped'}
ROUTES = {'direct': 'direct', 'legacyProxy': 'proxy', 'rangeProxy': 'proxy'}


FRAME_PHASES = {'texture_buffer_provided', 'video_frame_about_to_render', 'rendered_first_frame'}


def validate_frame(frame):
    if not isinstance(frame, dict) or frame.get('evidence') not in FRAME_PHASES:
        raise ValueError('invalid_frame')
    digest = frame.get('resourceDigest')
    if (not isinstance(digest, str) or len(digest) != 64
            or any(c not in '0123456789abcdef' for c in digest)):
        raise ValueError('invalid_frame_resource')
    for key in ['ticket', 'sessionId', 'generation', 'operationId', 'surfaceGeneration']:
        if type(frame.get(key)) is not int or frame[key] < 0:
            raise ValueError('invalid_frame_identity')
    keys = ['nativeUptimeMs']
    if frame['evidence'] == 'rendered_first_frame':
        if 'ptsMs' in frame:
            raise ValueError('renderer_callback_has_no_pts')
    else:
        keys.append('ptsMs')
    if 'targetMs' in frame:
        keys.append('targetMs')
    for key in keys:
        value = frame.get(key)
        if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= 9e12:
            raise ValueError('invalid_frame_time')
    if frame.get('visibleFrameEvidence') != 'unavailable':
        raise ValueError('unsupported_visible_claim')


def summarize_frames(checks):
    phases = Counter()
    unavailable = 0
    for record in checks['records']:
        status = record.get('frameObservation')
        if status is None:
            continue
        if status == 'unavailable':
            unavailable += 1
            continue
        # A no-PTS first-render signal cannot satisfy a target observation.
        if status not in {'texture_buffer_provided', 'video_frame_about_to_render'}:
            raise ValueError('invalid_frame_status')
        frame = record.get('outputFrame')
        validate_frame(frame)
        if frame['evidence'] != status:
            raise ValueError('frame_phase_mismatch')
        if frame['resourceDigest'] != record['resourceDigest']:
            raise ValueError('frame_resource_mismatch')
        expected = (0 if record['case'] == 'replay' else record.get('requestedPositionMs'))
        if record['case'] in {'seek25', 'seek75'} and expected is None:
            raise ValueError('missing_seek_target')
        if expected is not None:
            if type(expected) not in (float, int) or not math.isfinite(expected) or not 0 <= expected <= 9e12:
                raise ValueError('invalid_seek_target')
            if frame.get('targetMs') != expected or abs(frame['ptsMs'] - expected) > 200:
                raise ValueError('frame_target_mismatch')
        phases[status] += 1
    return dict(textureOutputsObserved=phases['texture_buffer_provided'],
                aboutToRenderObserved=phases['video_frame_about_to_render'],
                unavailable=unavailable, scope='per_record_pts_observations_not_os_visibility')


def summarize_native_signals(current, digests):
    ledger = current['nativeFrames']
    frames = ledger['retained']
    if (not isinstance(frames, list) or len(frames) > 128
            or type(ledger.get('dropped')) is not int or ledger['dropped'] < 0):
        raise ValueError('invalid_native_frame_ledger')
    if ledger.get('visibleFrameEvidence') != 'unavailable':
        raise ValueError('unsupported_visible_claim')
    counts = Counter()
    seen = set()
    for frame in frames:
        validate_frame(frame)
        if frame['resourceDigest'] not in digests:
            raise ValueError('unknown_native_frame_resource')
        key = (frame['ticket'], frame['evidence'])
        if key in seen:
            raise ValueError('duplicate_native_frame_phase')
        seen.add(key)
        counts[frame['evidence']] += 1
    return dict(retainedByEvidence=dict(counts), dropped=ledger['dropped'],
                scope='retained_native_callbacks_not_target_or_visible_frame_acceptance')


def summarize(document):
    current = document['current']
    checks = current['deviceChecks']
    if current['schema'] != 1 or checks['schema'] != 1:
        raise ValueError('unsupported_schema')
    selected = current['requestedRoute']
    expected = ROUTES[selected]
    samples = checks['sampleCount']
    if type(samples) is not int or not 1 <= samples <= 40:
        raise ValueError('invalid_sample_count')
    planned = samples * len(CASES)
    if checks['planned'] != planned:
        raise ValueError('invalid_plan')
    records = checks['records']
    if not isinstance(records, list) or len(records) > planned:
        raise ValueError('invalid_records')
    seen = set()
    counts = Counter()
    routes = Counter()
    digests = {}
    for record in records:
        index = record['sampleIndex']
        case = record['case']
        outcome = record['outcome']
        if type(index) is not int or not 0 <= index < samples or case not in CASES:
            raise ValueError('invalid_case')
        if (index, case) in seen or outcome not in OUTCOMES:
            raise ValueError('duplicate_case_or_invalid_outcome')
        seen.add((index, case))
        digest = record['resourceDigest']
        if (not isinstance(digest, str) or len(digest) != 64
                or any(c not in '0123456789abcdef' for c in digest)):
            raise ValueError('invalid_resource_digest')
        if index in digests and digests[index] != digest:
            raise ValueError('resource_changed_within_sample')
        digests[index] = digest
        counts[outcome] += 1
        route = record['routeAtResult']
        if route not in {'direct', 'proxy', 'unknown'}:
            raise ValueError('invalid_actual_route')
        routes[route] += 1
    if len(set(digests.values())) != len(digests):
        raise ValueError('duplicate_resources')
    for outcome in OUTCOMES:
        if type(checks[outcome]) is not int or checks[outcome] != counts[outcome]:
            raise ValueError('inconsistent_counts')
    not_run = planned - len(records)
    if checks['notRun'] != not_run:
        raise ValueError('inconsistent_not_run')
    complete = (checks['state'] == 'finished' and counts['passed'] == planned
                and checks['runOutcome'] == 'passed'
                and checks['allChecksPassed'] is True
                and checks['releaseStatus'] == 'released')
    route_verified = all(r['routeAtResult'] == expected for r in records) and bool(records)
    native = (current['backend'] == 'video_player'
              and checks['positionEvidence'] == 'native_position_query')
    return {
        'requestedRoute': selected,
        'planned': planned,
        **{state: counts[state] for state in sorted(OUTCOMES)},
        'notRun': not_run,
        'actualRoutes': dict(routes),
        'routeMismatchCount': sum(r['routeAtResult'] != expected for r in records),
        'checksComplete': complete,
        'nativePositionEvidence': native,
        'selectedRouteChecksPassed': complete and route_verified and native,
        **({'frameObservations': summarize_frames(checks)}
           if checks.get('outputFrameObservationEnabled') else {}),
        **({'nativeFrameSignals': summarize_native_signals(current, set(digests.values()))}
           if current.get('nativeFrames', {}).get('enabled') else {}),
        'visibleFrameAcceptance': 'not_evaluated',
        'devicePerformanceAcceptance': 'not_evaluated',
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reports', nargs='+', type=Path)
    args = parser.parse_args()
    results = []
    invalid = False
    for path in args.reports:
        try:
            results.append(summarize(json.loads(path.read_text())))
        except (OSError, ValueError, KeyError, TypeError):
            # Never echo URLs, credentials or arbitrary input/error strings.
            results.append({'error': 'invalid_or_unreadable_report'})
            invalid = True
    print(json.dumps({'reports': results}, indent=2, ensure_ascii=False))
    return 2 if invalid else (0 if all(r['selectedRouteChecksPassed'] for r in results) else 1)


if __name__ == '__main__':
    raise SystemExit(main())
