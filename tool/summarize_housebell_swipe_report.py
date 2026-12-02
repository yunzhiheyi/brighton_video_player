#!/usr/bin/env python3
"""Check real-source swipe/clock/output evidence without claiming visible frames."""
import argparse
import json

from summarize_android_feed_report import receipt as android_receipt
from summarize_ios_feed_report import number, receipt as ios_receipt, require


def summarize(report, samples):
    require(report.get('platform') in ('android', 'ios'), 'unknown platform')
    require(report.get('sourcePage') == samples.get('sourcePage') ==
            'https://www.housebell.com/property/video', 'wrong source page')
    require(report.get('visibleFrameAcceptance') == 'not_evaluated' and
            report.get('physicalDeviceAcceptance') is False and
            report.get('performanceAcceptance') is False, 'unsupported acceptance claim')
    budget = report.get('slotBudget', 2)
    require(type(budget) is int and budget in (2, 3), 'invalid slot budget')
    planned = report.get('planned')
    rows = report.get('rows')
    require(type(planned) is int and planned >= 12 and isinstance(rows, list) and
            len(rows) == planned, 'incomplete sample denominator')
    require(planned == samples.get('verified') == len(samples.get('rows', [])),
            'sample verification denominator changed')
    require(report.get('passed') == planned and report.get('failed') == 0 and
            report.get('notRun') == 0, 'failed/unexecuted sources')
    for key in ('swipedUpAndDown', 'textureMovesWithPage', 'portrait', 'releasedBeforeReturn'):
        require(report.get(key) is True, 'missing gesture/release evidence')
    verified = {row['resourceDigest']: row for row in samples['rows']}
    identities, seen, retained, max_players = {}, set(), 0, 0
    observations = []
    for index, row in enumerate(rows):
        digest = row.get('resourceDigest')
        require(row.get('index') == index and digest in verified and digest not in seen,
                'duplicate/unverified source')
        seen.add(digest)
        source = verified[digest]
        require(source.get('httpStatus') == 206 and source.get('rangeSupported') is True and
                source.get('mp4BrandConfirmed') is True and source.get('contentLength', 0) > 0,
                'source was not Range/MP4 verified')
        require(row.get('passed') is True and row.get('looping') is True,
                'playback or loop configuration failed')
        start, end, duration = (row.get(key) for key in ('nativeStartMs', 'nativeEndMs', 'durationMs'))
        require(all(type(value) is int and value >= 0 for value in (start, end, duration)) and
                duration > 0, 'invalid native position')
        advance = end - start + (duration if end < start else 0)
        require(advance == row.get('nativeAdvanceMs') and advance >= 500 and
                number(row.get('progressObservationMs')) and
                0 < row['progressObservationMs'] <= 5000, 'no sustained native progress')
        observations.append(row['progressObservationMs'])
        native = row.get('native', {})
        players = native.get('players', [])
        require(1 <= len(players) <= budget, 'wrong player budget')
        max_players = max(max_players, len(players))
        active = [p for p in players if p.get('playerId') == native.get('activePlayerId')]
        require(len(active) == 1 and active[0].get('resourceDigest') == digest,
                'wrong playing resource')
        owners = []
        for player in players:
            pid = player.get('playerId')
            identity = (player.get('textureId'), player.get('resourceDigest'))
            require(pid not in identities or identities[pid] == identity, 'player identity changed')
            identities[pid] = identity
            if report['platform'] == 'android':
                audible = player.get('playWhenReady') and player.get('volume', 0) > 0
                if pid != native['activePlayerId']:
                    require(player.get('playWhenReady') is False and player.get('volume') == 0,
                            'standby acquired sound/progress')
            else:
                # AVPlayer's rate can drop to zero while buffering. The
                # coordinator retains its control grant until pause/revocation;
                # this is not evidence of acoustic output.
                audible = player.get('muted') is False
                if pid != native['activePlayerId']:
                    require(player.get('rate') == 0 and player.get('muted') is True,
                            'standby acquired sound/progress')
            if audible:
                owners.append(pid)
        require(len(owners) <= 1 and native.get('audioOwnerPlayerId') ==
                (owners[0] if owners else None), 'double or mismatched audio owner')
        if owners:
            require(native.get('playingIntent') is True and native.get('foreground') is True,
                    'audio grant survived revoked intent')
        if report['platform'] == 'android' and owners:
            require(native.get('focusHeld') is True, 'missing focus grant')
        commit = [e for e in native.get('events', []) if e.get('type') == 'committed' and
                  e.get('playerId') == native['activePlayerId'] and e.get('resourceDigest') == digest]
        require(bool(commit), 'missing native commit')
        commit = commit[-1]
        (android_receipt if report['platform'] == 'android' else ios_receipt)(commit)
        activation = row.get('activation', {})
        require(activation.get('resourceDigest') == digest and
                activation.get('playerId') == commit['playerId'] and
                activation.get('outcome') == 'committed', 'missing application receipt')
        if activation.get('path') == 'l3_reuse':
            require(commit['level'].startswith('l3_'), 'cold output relabeled L3')
            prepared = [e for e in native['events'] if e.get('type') == 'prepared' and
                        e.get('playerId') == commit['playerId'] and e.get('level') == commit['level']]
            require(bool(prepared) and prepared[-1].get('textureId') == commit['textureId'] and
                    prepared[-1]['nativeUptimeMs'] <= commit['nativeUptimeMs'], 'missing retained preparation')
            if report['platform'] == 'android':
                require(all(prepared[-1].get(key) == commit.get(key) for key in
                            ('surfaceGeneration', 'outputEpoch', 'resourceDigest', 'targetMs')),
                        'retained output identity changed')
            retained += 1
        request, frame = row.get('frameRequest', {}), row.get('postTakeFrame', {})
        require(isinstance(frame, dict) and frame.get('evidence') ==
                ('video_frame_about_to_render' if report['platform'] == 'android' else 'texture_buffer_provided'),
                'missing later native output')
        require(frame.get('resourceDigest') == digest and
                all(frame.get(key) == request.get(key) for key in
                    ('ticket', 'resourceDigest', 'sessionId', 'generation', 'operationId', 'surfaceGeneration', 'targetMs')),
                'stale/mismatched output request')
        require(number(frame.get('ptsMs')) and number(request.get('targetMs')) and
                abs(frame['ptsMs'] - request['targetMs']) <= 200 and
                number(frame.get('nativeUptimeMs')) and
                frame['nativeUptimeMs'] >= commit['nativeUptimeMs'] and
                frame.get('visibleFrameEvidence') == 'unavailable', 'invalid later target frame')
    require(retained > 0, 'no retained L3 take observed')
    def redact_check(value):
        if isinstance(value, dict):
            for key, child in value.items():
                require(key.lower() not in {'url', 'headers', 'feedtoken', 'token', 'authorization',
                        'cookie', 'playbackuri'}, 'sensitive field exported')
                redact_check(child)
        elif isinstance(value, list):
            for child in value:
                redact_check(child)
    redact_check(report)
    frames = report.get('flutterFrames', {})
    return {'checksPassed': True, 'platform': report['platform'], 'planned': planned,
            'passed': planned, 'failed': 0, 'notRun': 0, 'laterTargetOutputs': len(rows),
            'observedRetainedL3Takes': retained, 'maxObservedNativePlayers': max_players, 'slotBudget': budget,
            'nativeProgressObservationMs': observations,
            'portrait': True, 'swipedUpAndDown': True, 'textureMovesWithPage': True,
            'releasedBeforeReturn': True,
            'flutterFrameTimings': {key: value for key, value in frames.items() if not isinstance(value, list)},
            'timingScope': report.get('frameTimingScope'),
            'visibleFrameAcceptance': 'not_evaluated', 'physicalDeviceAcceptance': False,
            'performanceAcceptance': False}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('report')
    cli.add_argument('--samples', required=True)
    args = cli.parse_args()
    try:
        with open(args.report) as stream:
            report = json.load(stream)
        with open(args.samples) as stream:
            samples = json.load(stream)
        print(json.dumps(summarize(report, samples), indent=2))
    except (ValueError, TypeError, KeyError, OSError) as error:
        cli.exit(1, f'Invalid Housebell swipe evidence: {error}\n')


if __name__ == '__main__':
    main()
