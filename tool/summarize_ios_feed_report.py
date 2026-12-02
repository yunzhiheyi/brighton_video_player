#!/usr/bin/env python3
"""Validate native Feed prototype evidence without upgrading texture to visible."""
import argparse
import json
import math
import re


def require(condition, message):
    if not condition:
        raise ValueError(message)


def number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def receipt(row):
    require(row.get('outcome') == 'committed', 'handoff did not commit')
    require(row.get('evidence') in ('prepared_texture_buffer_provided', 'cold_texture_buffer_provided'), 'unsupported output evidence')
    require(re.fullmatch('[0-9a-f]{64}', row.get('resourceDigest', '')) is not None, 'resource identity missing')
    for key in ('playerId', 'textureId', 'generation', 'targetMs'):
        require(type(row.get(key)) is int and row[key] >= (1 if key in ('playerId', 'generation') else 0), f'invalid {key}')
    require(row.get('oldStopped') is True, 'old output not stopped')
    require(number(row.get('ptsMs')) and abs(row['ptsMs'] - row['targetMs']) <= 200, 'wrong target buffer')
    require(number(row.get('capturedUptimeMs')) and number(row.get('providedUptimeMs')) and
            0 <= row['capturedUptimeMs'] <= row['providedUptimeMs'], 'invalid capture/consumption order')
    require(type(row.get('playingIntent')) is bool, 'missing final play intent')
    require(row.get('audioOwnerPlayerId') == (row['playerId'] if row['playingIntent'] else None), 'wrong audio grant')
    if row.get('path') == 'l3_reuse' or row.get('level') == 'l3_decoded_texture':
        require(row.get('level') == 'l3_decoded_texture' and row['evidence'] == 'prepared_texture_buffer_provided', 'cold/preroll mislabeled L3')
    else:
        require(row.get('level') == 'cold' and row['evidence'] == 'cold_texture_buffer_provided', 'cold output level mismatch')


def state(value):
    players = value.get('players')
    require(isinstance(players, list) and len(players) <= 2, 'native session budget exceeded')
    require(value.get('droppedEvents') == 0, 'incomplete native event denominator')
    audible = []
    identities = {}
    for p in players:
        pid = p.get('playerId')
        require(type(pid) is int and pid > 0 and pid not in identities, 'invalid player identity')
        require(type(p.get('textureId')) is int and p['textureId'] >= 0, 'missing texture identity')
        require(re.fullmatch('[0-9a-f]{64}', p.get('resourceDigest', '')) is not None, 'missing resource identity')
        require(number(p.get('rate')) and p['rate'] >= 0 and type(p.get('muted')) is bool, 'invalid native output state')
        require(type(p.get('positionMs')) is int and p['positionMs'] >= 0, 'invalid native position')
        require(p.get('disposed') is False, 'disposed player retained in slot')
        identities[pid] = (p['resourceDigest'], p['textureId'])
        if not p['muted']:
            audible.append(pid)
        if pid != value.get('activePlayerId'):
            require(p['muted'] and p['rate'] == 0, 'standby advanced or acquired audio')
    require(len(audible) <= 1, 'overlapping audio grants')
    require(value.get('audioOwnerPlayerId') == (audible[0] if audible else None), 'audio lease does not match native mute state')
    if not value.get('playingIntent') or not value.get('foreground'):
        require(not audible and all(p['rate'] == 0 for p in players), 'pause/background lost final intent')
    live = set()
    latest_time = -1
    latest_generation = 0
    current = None
    stopped = {}
    prepared = {}
    for event in value.get('events', []):
        when, generation = event.get('nativeUptimeMs'), event.get('generation')
        require(number(when) and when >= latest_time, 'native clock order changed')
        require(type(generation) is int and generation >= latest_generation, 'stale generation published')
        latest_time, latest_generation = when, generation
        kind, pid = event.get('type'), event.get('playerId')
        if kind == 'enrolled':
            require(pid not in live, 'duplicate enrollment')
            live.add(pid)
            require(len(live) <= 2, 'third native session in event history')
        elif kind == 'retired':
            require(pid in live, 'retired unknown session')
            live.remove(pid)
            if current == pid:
                current = None
        elif kind == 'prepared':
            require(pid in live and event.get('level') == 'l3_decoded_texture', 'invalid standby preparation')
            require(number(event.get('ptsMs')) and abs(event['ptsMs'] - event['targetMs']) <= 200, 'invalid standby target')
            prepared[pid] = event
        elif kind == 'old_stopped':
            require(current == pid, 'stopped wrong previous owner')
            stopped[generation] = when
        elif kind == 'committed':
            require(pid in live, 'committed unknown session')
            receipt(event)
            require(when >= event['providedUptimeMs'], 'audio committed before buffer consumption')
            if current is not None and current != pid:
                require(generation in stopped and event['providedUptimeMs'] >= stopped[generation], 'new output preceded old stop')
            if event['level'] == 'l3_decoded_texture':
                old = prepared.get(pid, {})
                require(old.get('textureId') == event['textureId'] and old.get('targetMs') == event['targetMs'], 'L3 did not reuse prepared output')
                require(event['capturedUptimeMs'] <= old.get('nativeUptimeMs', -1) <= event['providedUptimeMs'], 'invalid preparation capture clock')
            current = pid
    require(live == set(identities), 'native event/session accounting incomplete')
    return len(players)


def summarize(report):
    require(report.get('schema') == 1 and report.get('route') == 'ios_native_feed', 'wrong report schema')
    require(report.get('visibleFrameAcceptance') == 'not_evaluated' and report.get('physicalDeviceAcceptance') is False, 'unsupported acceptance claim')
    states = []
    cache_scopes = set()
    def walk(value):
        if isinstance(value, dict):
            if 'cacheScope' in value:
                require(value['cacheScope'] in ('process_memory_only', 'memory_and_disk'), 'invalid cache scope')
                cache_scopes.add(value['cacheScope'])
            require(not ({'url', 'headers', 'feedToken', 'playbackUri'} & value.keys()), 'credential/capability exported')
            if 'players' in value and 'events' in value:
                states.append(state(value))
            for child in value.values():
                walk(child)
        elif isinstance(value, list):
            for child in value:
                walk(child)
    walk(report)
    reuse = report['reuse']
    receipt(reuse['result'])
    require(reuse['result'].get('path') == 'l3_reuse', 'no retained-player reuse')
    before, waiting = reuse['before'], reuse['waiting']
    standby = next(p for p in before['players'] if p['playerId'] != before['activePlayerId'])
    held = next(p for p in waiting['players'] if p['playerId'] == standby['playerId'])
    require(held['positionMs'] == standby['positionMs'] and held['muted'] and held['rate'] == 0, 'standby progress changed')
    require((standby['playerId'], standby['textureId'], standby['resourceDigest']) ==
            (reuse['result']['playerId'], reuse['result']['textureId'], reuse['result']['resourceDigest']), 'new player/texture passed off as reuse')
    require(reuse['continuingPositionMs'] > reuse['result']['targetMs'] + 400, 'playback did not continue')
    frame = reuse['progressingFrame']
    require(frame.get('evidence') == 'texture_buffer_provided' and frame.get('resourceDigest') == reuse['result']['resourceDigest'] and
            number(frame.get('ptsMs')) and frame['ptsMs'] > reuse['result']['targetMs'] + 400, 'no subsequent new decoded frame')
    rollback = report['rollback']['result']
    require(rollback.get('outcome') == 'rolled_back' and rollback.get('reason') == 'output_not_consumed', 'missing real output rollback')
    pause = report['pause']
    require(pause['result'].get('outcome') == 'rolled_back' and pause['state']['playingIntent'] is False, 'pending transaction pause not exercised')
    require(report['rapid']['skipped'] is None, 'superseded selection was activated')
    receipt(report['rapid']['result'])
    fallback = report['fallback']
    receipt(fallback['result'])
    require(fallback['result'].get('path') == 'data_only_reprepare' and fallback['after']['allowL3'] is False and
            len(fallback['before']['players']) == 1 and len(fallback['after']['players']) == 1, 'invalid L2 policy fallback')
    budget = report['budgetReduction']
    receipt(budget['result'])
    require(budget['result'].get('path') == 'data_only_reprepare' and budget['state']['allowL3'] is False and
            budget['state']['playingIntent'] is False and budget['state']['audioOwnerPlayerId'] is None, 'budget fallback lost pause')
    invalid = report['invalidatedStandby']
    receipt(invalid['result'])
    require(invalid['invalidState']['preparedReady'] is False and invalid['result']['path'] == 'cold' and
            invalid['previousPlayerId'] != invalid['result']['playerId'], 'invalidated standby relabeled as L3')
    guards = report['nativeGuards']
    require(guards == {'wrongDigest': 'unavailable', 'wrongTarget': 'unavailable', 'stale': 'stale', 'thirdRejected': True, 'playerCount': 2}, 'native identity/generation/budget guards missing')
    failure = report['failureAndBackground']
    require(any(e['type'] == 'warm_unavailable' for e in failure['history']), 'failed warm omitted')
    require(failure['state']['playingIntent'] is False and failure['resumedState']['playingIntent'] is False, 'background auto-resumed')
    page = report['portraitPage']
    required_page = {'passed', 'portrait', 'releasedBeforeReturn'}
    gestures = {'swipedUpAndDown', 'textureMovesWithPage'}
    require(isinstance(page, dict) and required_page <= page.keys() and
            page.keys() <= required_page | gestures and
            all(page[key] is True for key in required_page), 'portrait/return checks missing')
    if gestures & page.keys():
        require(gestures <= page.keys() and all(page[key] is True for key in gestures),
                'incomplete real gesture checks')
    buffering = {'bufferRecovery', 'bufferPause'}
    if buffering & report.keys():
        require(buffering <= report.keys(), 'incomplete buffer recovery denominator')
        for key in buffering:
            row = report[key]
            paused = key == 'bufferPause'
            require(row.get('stalled') is True and row.get('resolved') is True and
                    row.get('pausedIntentPreserved') is paused,
                    'buffer gap or outcome missing')
            trace = row.get('states', [])
            require(len(trace) >= 2, 'no buffer trace')
            active = [next(p for p in s['players'] if p['playerId'] == s['activePlayerId']) for s in trace]
            require(any(p.get('bufferEmpty') is True and p['positionMs'] > 1000 for p in active),
                    'no actual buffer exhaustion')
            last, player = trace[-1], active[-1]
            if paused:
                position = row.get('pausePositionMs')
                require(type(position) is int and position >= 0 and
                        last['playingIntent'] is False and last['audioOwnerPlayerId'] is None and
                        player['rate'] == 0 and player['muted'] is True and
                        type(row.get('lateDataCachedBytes')) is int and
                        row['lateDataCachedBytes'] > 256 * 1024 and
                        abs(player['positionMs'] - position) < 80, 'late buffer resumed paused playback')
            else:
                require(last['playingIntent'] is True and player['rate'] > 0 and
                        player.get('bufferEmpty') is False and player['positionMs'] > 3500 and
                        player.get('bufferedAheadMs', 0) > 1000,
                        'buffer recovery did not sustain playback')
    return {
        'schema': 1, 'route': 'ios_native_feed', 'checksPassed': True,
        'nativeStateSnapshots': len(states), 'maximumObservedPlayers': max(states),
        'retainedPlayerTextureTakeovers': 1, 'outputRollbackChecks': 1,
        'pendingPauseChecks': 1, 'l2PolicyFallbackChecks': 2, 'invalidatedStandbyRebuildChecks': 1,
        'bufferRecoveryChecks': 2 if buffering <= report.keys() else 0,
        'continuedPlaybackNewFrame': True, 'portraitPage': True,
        'visibleFrameAcceptance': 'not_evaluated', 'physicalDeviceAcceptance': False,
        'audioEvidence': 'native_rate_mute_grant_order_only',
        'cacheScope': next(iter(cache_scopes)) if len(cache_scopes) == 1 else 'not_evaluated',
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('report')
    parser.add_argument('--output')
    args = parser.parse_args()
    with open(args.report) as source:
        result = summarize(json.load(source))
    output = json.dumps(result, indent=2, ensure_ascii=False) + '\n'
    if args.output:
        with open(args.output, 'w') as target:
            target.write(output)
    else:
        print(output, end='')


if __name__ == '__main__':
    main()
