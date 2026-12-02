#!/usr/bin/env python3
"""Validate three-slot reuse, finite supply recovery and cancellation evidence."""
import argparse
import json
from pathlib import Path
from summarize_ios_feed_report import require, receipt as ios_receipt
from summarize_android_feed_report import receipt as android_receipt

CASES = {'pool', 'fragment_retention', 'selected_recovery', 'recovery_superseded',
         'truncate_once', 'status_once', 'wrong_etag', 'cancel_retry'}


def summarize(report):
    platform = report.get('platform')
    require(platform in ('ios', 'android'), 'unknown platform')
    planned = 9 if platform == 'android' else 8
    expected = CASES | ({'cold_hold'} if platform == 'android' else set())
    require(report.get('scenario') == 'three_slots_and_supply_recovery' and
            report.get('planned') == planned and len(report.get('rows', [])) == planned, 'missing denominator')
    require(report.get('visibleFrameAcceptance') == 'not_evaluated' and
            report.get('physicalDeviceAcceptance') is False, 'unsupported acceptance')
    rows = {r.get('case'): r for r in report['rows']}
    require(set(rows) == expected and all(r.get('passed') is True for r in rows.values()),
            'failed or duplicate scenarios')

    def state(s):
        players = s.get('players', [])
        require(s.get('maxPlayers') == 3 and len(players) <= 3 and s.get('droppedEvents') == 0,
                'native budget or incomplete event evidence')
        ids = {p['playerId'] for p in players}
        require(len(ids) == len(players), 'duplicate player identity')
        for player in players:
            if player['playerId'] != s.get('activePlayerId') or s.get('playingIntent') is False:
                require((player.get('muted') is True and player.get('rate') == 0) if platform == 'ios'
                        else (player.get('volume') == 0 and player.get('playWhenReady') is False),
                        'idle output acquired audio/progress')
        if s.get('playingIntent') is False:
            require(s.get('audioOwnerPlayerId') is None, 'pause retained audio grant')
        elif s.get('activePlayerId') is not None:
            require(s.get('activePlayerId') in ids and s.get('audioOwnerPlayerId') == s['activePlayerId'],
                    'wrong audio owner')
            if platform == 'android': require(s.get('focusHeld') is True, 'no focus grant')
        live, peak = set(), 0
        for event in s.get('events', []):
            if event.get('type') == 'enrolled': live.add(event['playerId'])
            if event.get('type') == 'retired': live.discard(event['playerId'])
            peak = max(peak, len(live))
        require(peak <= 3, 'fourth player existed between snapshots')

    pool = rows['pool']
    states = pool.get('states', [])
    require(len(states) == 5 and len(states[0]['players']) == 3 and len(states[2]['players']) == 3,
            'three-slot pool was not exercised')
    for s in states: state(s)
    for s in states[:2]:
        require(len([p for p in s.get('preparedSlots', []) if p.get('ready') is True]) == 2,
                'both neighbours did not keep independent preparation')
    receipts = pool.get('receipts', [])
    require(len(receipts) == 4 and receipts[0]['playerId'] == receipts[3]['playerId'] and
            all(r.get('path') == 'l3_reuse' for r in receipts[1:]), 'reversal rebuilt the previous player')
    for r in receipts: (ios_receipt if platform == 'ios' else android_receipt)(r)
    require(len([e for e in states[2]['events'] if e.get('type') == 'enrolled']) == 3,
            'reuse allocated extra players')
    require(len(states[-1]['players']) == 1 and states[-1].get('allowL3') is False,
            'resource reduction retained standby players')
    fragment = rows['fragment_retention']
    require(type(fragment.get('requestsBefore')) is int and fragment['requestsBefore'] > 0 and
            fragment['requestsBefore'] == fragment.get('requestsAfter') and
            fragment.get('stats', {}).get('cachedBytes', 0) >= 65536 and
            (fragment['stats'].get('prefetchCachedBytes', 0) >= 65536 if platform == 'ios' else fragment['stats'].get('prefetchUpstreamBytes') == 0),
            'cancelled supply lost complete fragments or downloaded them again')
    for case in ('truncate_once', 'status_once'):
        r = rows[case]
        require(type(r.get('requests')) is int and 2 <= r['requests'] <= 3 and
                r.get('nativeAdvanceMs', 0) >= 500, 'transient supply did not recover within budget')
        state(r['state'])
        (ios_receipt if platform == 'ios' else android_receipt)(r['receipt'])
    require(rows['wrong_etag'].get('requests') == 1 and
            rows['wrong_etag']['state'].get('activePlayerId') is None, 'identity rejection retried or played')
    state(rows['wrong_etag']['state'])
    for case, target, requests, attempts in [('selected_recovery', 0, 4, 1), ('recovery_superseded', 1, 3, 0)]:
        r = rows[case]
        diag = r.get('diagnostics', {})
        require(r.get('finalIndex') == target and r.get('requests') == requests and
                diag.get('selectedRecoveryAttempts') == attempts and diag.get('maxPlayers') == 3 and
                diag.get('pendingWorkCount', 2) <= 1, 'selected recovery was not bounded or yielded late')
        state(diag['native'])
    cancel = rows['cancel_retry']
    require(type(cancel.get('requestsAfterCancellation')) is int and
            1 <= cancel['requestsAfterCancellation'] <= 3 and
            cancel['state'].get('playingIntent') is False, 'cancelled transport retried or resumed')
    state(cancel['state'])
    if platform == 'android':
        hold = rows['cold_hold']
        require(hold.get('holdMs', 0) >= 600 and hold['before'].get('audioOwnerPlayerId') is None and
                hold['before'].get('pendingPlayerId') is not None and
                len(hold['before']['players']) == 1 and
                hold['before']['players'][0]['positionMs'] <= 200 and
                hold['receipt'].get('level') == 'cold', 'cold candidate did not hold its target')
        state(hold['before']); android_receipt(hold['receipt'])
    return {'checksPassed': True, 'platform': platform, 'planned': planned, 'passed': planned,
            'maxNativePlayers': 3, 'independentPreparedNeighbours': 2,
            'samePlayerReverseReuse': True, 'completeFragmentsSurviveCancellation': True,
            'transportRetriesPerOpen': 2, 'selectedReopens': 1,
            'identityFailuresRetried': 0, 'visibleFrameAcceptance': 'not_evaluated',
            'physicalDeviceAcceptance': False, 'performanceAcceptance': False}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('report', type=Path)
    args = cli.parse_args()
    try: result = summarize(json.loads(args.report.read_text()))
    except (ValueError, TypeError, KeyError, OSError): cli.exit(1, 'Invalid three-slot recovery evidence\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
