#!/usr/bin/env python3
"""Check bounded native initialization preemption, without visible-frame claims."""
import argparse
import json
import math
from pathlib import Path


def require(value, message):
    if not value:
        raise ValueError(message)


def duration(value, limit):
    return type(value) in (int, float) and math.isfinite(value) and 0 <= value < limit


def summarize(report):
    route = report.get('route')
    require(route in ('ios_native_feed', 'android_native_feed'), 'unknown route')
    require(report.get('visibleFrameAcceptance') == 'not_evaluated' and
            report.get('physicalDeviceAcceptance') is False, 'unsupported acceptance')
    results = []
    for scenario in ('prediction', 'selection', 'pause'):
        row = report.get('preemption_' + scenario, {})
        require(row.get('originHeaderDelayMs') == 3000 and row.get('oldOriginPending') is True,
                'old initialization was not blocked at the origin')
        require(row.get('noPreloadReadyWait') is True and row.get('pendingWorkCount') == 0 and
                row.get('lateOriginDidNotCommit') is True, 'missing latest-only outcome')
        require(duration(row.get('latestSettledMs'), 2000), 'latest work waited for old headers')
        cancelled = row.get('cancellation', {})
        require(cancelled.get('type') == 'initialization_cancelled' and
                duration(cancelled.get('cancelToReleaseMs'), 1500), 'no bounded release acknowledgement')
        states = row.get('states', [])
        require(len(states) == 3, 'missing before/after/late states')
        before, after, late = states
        old = [p for p in before.get('players', []) if p.get('resourceDigest') == cancelled.get('resourceDigest')]
        require(len(old) == 1 and old[0]['playerId'] != before['activePlayerId'], 'wrong cancelled slot')
        old_id = old[0]['playerId']
        for state in states:
            players = state.get('players', [])
            require(len(players) <= 2 and state.get('droppedEvents') == 0, 'player budget or incomplete events')
            for player in players:
                if player['playerId'] != state.get('activePlayerId') or scenario == 'pause' and state is not before:
                    require((player.get('muted') is True and player.get('rate') == 0) if route.startswith('ios')
                            else (player.get('volume') == 0 and player.get('playWhenReady') is False),
                            'obsolete output acquired sound/progress')
        require(all(p['playerId'] != old_id for state in (after, late) for p in state['players']),
                'cancelled slot survived release')
        events = late.get('events', [])
        require(not any(e.get('type') == 'committed' and e.get('playerId') == old_id for e in events),
                'late obsolete initialization committed')
        enrolled = [e for e in events if e.get('type') == 'enrolled']
        require(len(enrolled) == (2 if scenario == 'pause' else 3), 'passed items allocated extra players')
        retired = [e for e in events if e.get('type') == 'retired' and e.get('playerId') == old_id]
        require(len(retired) == 1, 'missing native cancellation acknowledgement')
        if scenario == 'pause':
            require(row.get('receipt') is None and late.get('playingIntent') is False and
                    late.get('audioOwnerPlayerId') is None, 'late response resumed pause')
        else:
            receipt = row.get('receipt', {})
            require(receipt.get('outcome') == 'committed' and late.get('activePlayerId') == receipt.get('playerId') and
                    late.get('audioOwnerPlayerId') == receipt.get('playerId'), 'latest target did not own output')
            require(enrolled[-1].get('playerId') == receipt['playerId'] and
                    enrolled[-1]['nativeUptimeMs'] >= retired[0]['nativeUptimeMs'],
                    'replacement started before old slot retirement')
            require(len(late['players']) == 1 and late['players'][0]['resourceDigest'] == receipt['resourceDigest'],
                    'wrong final playing resource')
        results.append({'scenario': scenario, 'latestSettledMs': row['latestSettledMs'],
                        'cancelToReleaseMs': cancelled['cancelToReleaseMs']})
    return {'checksPassed': True, 'route': route, 'planned': 3, 'passed': 3,
            'observations': results, 'maxNativePlayers': 2, 'maxPendingWork': 1,
            'timingScope': 'controlled_loopback_origin_with_three_second_header_delay',
            'physicalDeviceAcceptance': False, 'visibleFrameAcceptance': 'not_evaluated'}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('report', type=Path)
    args = cli.parse_args()
    try:
        result = summarize(json.loads(args.report.read_text()))
    except (OSError, ValueError, KeyError, TypeError):
        print(json.dumps({'error': 'invalid_or_unreadable_preemption_report'}))
        return 2
    print(json.dumps(result, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
