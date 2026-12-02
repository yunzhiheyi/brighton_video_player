#!/usr/bin/env python3
"""Validate real Housebell bursts without claiming visible-frame or device performance."""
import argparse
import json
from pathlib import Path

from summarize_ios_feed_report import number, receipt as ios_receipt, require
from summarize_android_feed_report import receipt as android_receipt


def summarize(report, samples):
    platform = report.get('platform')
    require(platform in ('ios', 'android'), 'unknown platform')
    require(report.get('scenario') == 'housebell_fast_swipes' and
            report.get('planned') == 3 and len(report.get('rows', [])) == 3,
            'missing burst denominator')
    require(report.get('preloadReadyWaitMs') == 0, 'burst waited for preload readiness')
    require(report.get('visibleFrameAcceptance') == 'not_evaluated' and
            report.get('physicalDeviceAcceptance') is False and
            report.get('performanceAcceptance') is False, 'unsupported acceptance claim')
    require(samples.get('verified', 0) >= 12, 'missing verified real sources')
    mode = report.get('buildMode', 'debug')
    require(mode in ('debug', 'profile'), 'unknown build mode')
    budget = report.get('slotBudget', 2)
    require(type(budget) is int and budget in (2, 3), 'invalid slot budget')
    observed = 0
    verified = {i: r['resourceDigest'] for i, r in enumerate(samples['rows'])}
    observations = []
    for gap, row in zip((100, 200, 300), report['rows']):
        require(row.get('gestureGapMs') == gap and row.get('passed') is True and
                row.get('plannedGestures') == row.get('completedGestures') == 6,
                'incomplete burst')
        require(row.get('directions') == [1, 1, 1, 1, -1, -1], 'missing up/down gestures')
        targets = row.get('gestureTargets', [])
        intervals = row.get('actualGestureGapsMs', [])
        require(len(targets) == 6 and len(set(targets)) >= 3 and len(intervals) == 5 and
                all(number(v) and gap <= v < gap + 150 for v in intervals),
                'gestures were not a rapid burst')
        target = row.get('finalIndex')
        digest = row.get('resourceDigest')
        require(type(target) is int and target > 0 and targets[-1] == target and
                verified.get(target) == digest, 'wrong final source')
        for key in ('textureMovesWithPage', 'portrait', 'releasedBeforeReturn'):
            require(row.get(key) is True, 'missing gesture/release evidence')
        start, end = row.get('nativeStartMs'), row.get('nativeEndMs')
        require(number(start) and number(end) and end - start == row.get('nativeAdvanceMs') and
                end - start >= 500, 'no native playback progress')
        require(number(row.get('stopToReadyObservationMs')) and row['stopToReadyObservationMs'] >= 0,
                'missing stop-to-ready observation')
        snapshots = row.get('nativeSnapshots', [])
        require(len(snapshots) == 2, 'missing late-response snapshot')
        last_commit = None
        for snap in snapshots:
            require(snap.get('route') == platform + '_native_feed' and
                    type(snap.get('pendingWorkCount')) is int and 0 <= snap['pendingWorkCount'] <= 1 and
                    snap.get('droppedEvents') == 0, 'unbounded pending work or incomplete events')
            native = snap.get('native', {})
            players = native.get('players', [])
            require(1 <= len(players) <= budget and native.get('droppedEvents') == 0,
                    'wrong native player budget')
            observed = max(observed, len(players))
            if budget == 3: require(native.get('maxPlayers') == budget, 'native slot budget mismatch')
            active = [p for p in players if p.get('playerId') == native.get('activePlayerId')]
            require(len(active) == 1 and active[0].get('resourceDigest') == digest and
                    native.get('audioOwnerPlayerId') == active[0]['playerId'] and
                    native.get('playingIntent') is True and native.get('foreground') is True,
                    'obsolete response changed output ownership')
            require((active[0].get('muted') is False) if platform == 'ios' else
                    (number(active[0].get('volume')) and active[0]['volume'] > 0 and
                     native.get('focusHeld') is True), 'missing active audio control grant')
            for player in players:
                if player['playerId'] == active[0]['playerId']:
                    continue
                require((player.get('muted') is True and player.get('rate') == 0) if platform == 'ios'
                        else (player.get('volume') == 0 and player.get('playWhenReady') is False),
                        'standby acquired sound/progress')
            commits = [e for e in native.get('events', []) if e.get('type') == 'committed']
            require(bool(commits) and commits[-1].get('playerId') == active[0]['playerId'] and
                    commits[-1].get('resourceDigest') == digest, 'late obsolete commit')
            last_commit = commits[-1]
            (ios_receipt if platform == 'ios' else android_receipt)(last_commit)
        request, frame = row.get('frameRequest', {}), row.get('postStopFrame', {})
        require(frame.get('evidence') == ('texture_buffer_provided' if platform == 'ios'
                                        else 'video_frame_about_to_render') and
                frame.get('resourceDigest') == digest and
                all(frame.get(k) == request.get(k) for k in ('ticket', 'resourceDigest', 'sessionId',
                    'generation', 'operationId', 'surfaceGeneration', 'targetMs')),
                'stale or missing post-stop output')
        require(number(frame.get('ptsMs')) and number(request.get('targetMs')) and
                abs(frame['ptsMs'] - request['targetMs']) <= 200 and
                number(frame.get('nativeUptimeMs')) and
                frame['nativeUptimeMs'] >= last_commit['nativeUptimeMs'] and
                frame.get('visibleFrameEvidence') == 'unavailable', 'wrong post-stop target output')
        observations.append({'gestureGapMs': gap, 'actualGestureGapsMs': intervals,
                             'finalIndex': target, 'stopToReadyObservationMs': row['stopToReadyObservationMs'],
                             'nativeAdvanceMs': end - start})
    return {'checksPassed': True, 'platform': platform, 'planned': 3, 'passed': 3,
            'failed': 0, 'notRun': 0, 'gestures': 18, 'postStopTargetOutputs': 3,
            'maxObservedNativePlayers': observed, 'slotBudget': budget, 'maxPendingWork': 1, 'observations': observations,
            'portrait': True, 'preloadReadyWaitMs': 0,
            'buildMode': mode,
            'timingScope': f'{mode}_simulator_public_network_and_test_observation',
            'visibleFrameAcceptance': 'not_evaluated', 'physicalDeviceAcceptance': False,
            'performanceAcceptance': False}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('report', type=Path)
    cli.add_argument('--samples', type=Path, required=True)
    args = cli.parse_args()
    try:
        result = summarize(json.loads(args.report.read_text()), json.loads(args.samples.read_text()))
    except (ValueError, KeyError, TypeError, OSError):
        cli.exit(1, 'Invalid real fast-swipe evidence\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
