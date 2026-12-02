#!/usr/bin/env python3
"""Validate Android Feed evidence; never upgrade renderer/attachment to visible."""
import argparse
import json
import re

from summarize_ios_feed_report import number, require


def output_evidence(row):
    require('ptsMs' not in row, 'top-level PTS would conflate renderer with metadata')
    for key in ('surfaceGeneration', 'outputEpoch'):
        require(type(row.get(key)) is int and row[key] > 0, 'invalid output lease')
    require(row.get('surfaceAvailable') is True, 'surface unavailable')
    metadata, renderer = row.get('metadata'), row.get('renderer')
    require(isinstance(metadata, dict) and isinstance(renderer, dict), 'missing separate output observations')
    require(metadata.get('evidence') == 'video_frame_about_to_render' and
            renderer.get('evidence') == 'rendered_first_frame' and 'ptsMs' not in renderer, 'invented renderer PTS or wrong evidence')
    require(number(metadata.get('ptsMs')) and abs(metadata['ptsMs'] - row['targetMs']) <= 200, 'wrong target metadata')
    for event in (metadata, renderer):
        require(number(event.get('nativeUptimeMs')) and event['nativeUptimeMs'] >= 0, 'invalid native clock')
        require(all(event.get(key) == row[key] for key in ('surfaceGeneration', 'outputEpoch')), 'stale output observation')


def receipt(row):
    require(row.get('outcome') == 'committed' and row.get('evidence') == 'renderer_surface_and_flutter_attachment', 'handoff not committed')
    require(row.get('level') in ('cold', 'l3_renderer_surface') and row.get('oldStopped') is True, 'invalid level/old stop')
    require(re.fullmatch('[0-9a-f]{64}', row.get('resourceDigest', '')) is not None, 'missing resource identity')
    for key in ('playerId', 'generation', 'textureId', 'targetMs'):
        require(type(row.get(key)) is int and row[key] >= (1 if key in ('playerId', 'generation') else 0), 'invalid handoff identity')
    output_evidence(row)
    ack = row.get('attachment')
    require(isinstance(ack, dict) and ack.get('evidence') == 'flutter_texture_attachment_ack' and 'ptsMs' not in ack, 'invalid attachment level')
    require(all(ack.get(key) == row[key] for key in ('generation', 'surfaceGeneration', 'textureId')), 'wrong final texture attachment')
    require(number(ack.get('nativeUptimeMs')) and ack['nativeUptimeMs'] >= 0, 'invalid binding clock')
    require(type(row.get('playingIntent')) is bool and row.get('audioOwnerPlayerId') ==
            (row['playerId'] if row['playingIntent'] else None), 'wrong audio grant')
    require(not row['playingIntent'] or row.get('focusHeld') is True, 'audio granted without focus')
    if row.get('path') == 'l3_reuse':
        require(row['level'] == 'l3_renderer_surface', 'cold preparation mislabeled L3')


def native_state(value, identities, attempts, commits):
    players = value.get('players')
    require(isinstance(players, list) and len(players) <= 2, 'third native player')
    require(value.get('droppedEvents') == 0 and type(value.get('controlRevision')) is int, 'incomplete native denominator/control revision')
    owners = []
    for player in players:
        pid = player.get('playerId')
        require(type(pid) is int and pid > 0 and type(player.get('textureId')) is int and player['textureId'] >= 0, 'invalid native identity')
        digest = player.get('resourceDigest')
        require(re.fullmatch('[0-9a-f]{64}', digest or '') is not None, 'invalid resource')
        identity = (digest, player['textureId'])
        require(pid not in identities or identities[pid] == identity, 'player/texture changed identity')
        identities[pid] = identity
        require(type(player.get('playWhenReady')) is bool and type(player.get('isPlaying')) is bool and
                number(player.get('volume')) and 0 <= player['volume'] <= 1, 'invalid native play state')
        require(player.get('disposed') is False and type(player.get('positionMs')) is int and player['positionMs'] >= 0, 'invalid live player')
        if player['playWhenReady'] and player['volume'] > 0:
            owners.append(pid)
        if pid != value.get('activePlayerId'):
            require(not player['playWhenReady'] and player['volume'] == 0, 'standby played or acquired sound')
    require(len(owners) <= 1 and value.get('audioOwnerPlayerId') == (owners[0] if owners else None), 'double/mismatched audio owner')
    require(not owners or value.get('focusHeld') is True, 'audio without focus')
    if not value.get('playingIntent') or not value.get('foreground'):
        require(not owners and not value.get('focusHeld') and all(not p['playWhenReady'] and p['volume'] == 0 for p in players), 'revoked intent/focus resumed')
    live = set()
    clock, generation, revision = -1, 0, 0
    active = None
    stopped, prepared, takes, attached = {}, {}, {}, {}
    for event in value.get('events', []):
        when, gen, rev = event.get('nativeUptimeMs'), event.get('generation'), event.get('controlRevision')
        require(number(when) and when >= clock and type(gen) is int and gen >= generation and
                type(rev) is int and rev >= revision, 'native clock/generation/control order changed')
        clock, generation, revision = when, gen, rev
        kind, pid = event.get('type'), event.get('playerId')
        if kind == 'enrolled':
            require(pid not in live, 'duplicate enrollment'); live.add(pid)
            require(len(live) <= 2, 'third player in event history')
        elif kind == 'retired':
            require(pid in live, 'unknown retired player'); live.remove(pid)
            if active == pid:
                active = None
        elif kind == 'prepared':
            require(pid in live and event.get('playWhenReady') is False and event.get('volume') == 0, 'standby advanced')
            if event.get('level') == 'l3_renderer_surface':
                output_evidence(event)
            prepared[pid] = event
        elif kind == 'old_stopped':
            require(pid == active, 'stopped wrong owner'); stopped[gen] = when
        elif kind == 'take_started':
            require(pid in live and pid in prepared, 'take without preparation')
            takes[(pid, gen)] = when
            attempts[(pid, gen)] = event['level']
        elif kind == 'attached':
            require((pid, gen) in takes and when >= takes[(pid, gen)], 'attachment before take')
            attached[(pid, gen)] = event
        elif kind == 'committed':
            receipt(event)
            key = (pid, gen)
            require(pid in live and key in attached, 'audio before attachment')
            require(when >= max(event['attachment']['nativeUptimeMs'], event['renderer']['nativeUptimeMs']), 'commit predates output/binding')
            if active is not None and active != pid:
                require(gen in stopped and event['attachment']['nativeUptimeMs'] >= stopped[gen], 'new sound before old stop')
            ready = prepared[pid]
            require(all(event[k] == ready[k] for k in ('textureId', 'surfaceGeneration', 'outputEpoch', 'targetMs')), 'take replaced retained output')
            if event['level'] == 'l3_renderer_surface':
                require(ready['level'] == event['level'] and ready['metadata'] == event['metadata'] and
                        ready['renderer'] == event['renderer'], 'L3 did not retain decoded output')
            commits[key] = event['level']; active = pid
    require(live == {p['playerId'] for p in players}, 'incomplete enrollment/release evidence')
    return len(players)


def summarize(report):
    require(report.get('schema') == 1 and report.get('route') == 'android_native_feed', 'wrong report schema')
    require(report.get('visibleFrameAcceptance') == 'not_evaluated' and report.get('physicalDeviceAcceptance') is False, 'unsupported acceptance claim')
    identities, attempts, commits, states = {}, {}, {}, []
    def walk(value):
        if isinstance(value, dict):
            require(not ({'url', 'headers', 'feedToken', 'playbackUri'} & value.keys()), 'credential/capability exported')
            if 'players' in value and 'events' in value:
                states.append(native_state(value, identities, attempts, commits))
            for child in value.values():
                walk(child)
        elif isinstance(value, list):
            for child in value:
                walk(child)
    walk(report)
    reuse = report['reuse']; receipt(reuse['result'])
    require(reuse['result']['path'] == 'l3_reuse', 'no retained output takeover')
    standby = next(p for p in reuse['before']['players'] if p['playerId'] != reuse['before']['activePlayerId'])
    held = next(p for p in reuse['waiting']['players'] if p['playerId'] == standby['playerId'])
    require(held['positionMs'] == standby['positionMs'] and not held['playWhenReady'] and held['volume'] == 0, 'standby progress changed')
    require(all(standby[k] == reuse['result'][k] for k in ('playerId', 'textureId', 'surfaceGeneration', 'outputEpoch', 'resourceDigest')), 'new output counted as reuse')
    require(reuse['continuingPositionMs'] > reuse['result']['targetMs'] + 400, 'playback did not continue')
    frame = reuse['progressingFrame']
    require(frame.get('evidence') == 'video_frame_about_to_render' and frame.get('resourceDigest') == reuse['result']['resourceDigest'] and
            number(frame.get('ptsMs')) and frame['ptsMs'] > reuse['result']['targetMs'] + 400 and
            number(frame.get('nativeUptimeMs')) and frame['nativeUptimeMs'] > reuse['result']['attachment']['nativeUptimeMs'], 'no later new metadata frame')
    rollback = report['rollback']['result']
    require(rollback.get('outcome') == 'rolled_back' and rollback.get('reason') == 'output_not_attached', 'missing attachment rollback')
    require(report['pause']['result'].get('outcome') == 'rolled_back' and report['pause']['state']['playingIntent'] is False, 'pending pause omitted')
    require(report['rapid']['skipped'] is None, 'superseded selection activated'); receipt(report['rapid']['result'])
    for label, key in [('fallback', 'after'), ('budgetReduction', 'state')]:
        entry = report[label]; receipt(entry['result'])
        require(entry['result']['path'] == 'data_only_reprepare' and entry['result']['level'] == 'cold' and entry[key]['allowL3'] is False, 'invalid data-only fallback')
        require(len(entry[key]['players']) == 1, 'fallback retained extra decoder/player')
    require(report['budgetReduction']['state']['playingIntent'] is False, 'paused fallback auto-played')
    invalid = report['invalidatedStandby']; receipt(invalid['result'])
    require(invalid['invalidState']['preparedReady'] is False and invalid['result']['path'] == 'cold' and
            invalid['result']['playerId'] != invalid['previousPlayerId'], 'invalidated output counted as L3')
    guards = report['nativeGuards']
    for key, expected in {'wrongDigest': 'unavailable', 'wrongTarget': 'unavailable', 'stale': 'stale',
                          'thirdRejected': True, 'wrongSurfaceRejected': True, 'staleControlRejected': True, 'playerCount': 2}.items():
        require(guards.get(key) == expected, 'native context/budget guards missing')
    require(any(e['type'] == 'warm_unavailable' for e in report['failureAndBackground']['history']), 'failed warm omitted')
    require(report['failureAndBackground']['state']['playingIntent'] is False and
            report['failureAndBackground']['resumedState']['playingIntent'] is False, 'foreground auto-resumed')
    focus = report['focusLoss']
    require(focus['lost']['controlRevision'] > 0 and focus['lost']['playingIntent'] is False and
            focus['lost']['focusHeld'] is False and focus['stillPaused']['playingIntent'] is False, 'focus revocation not respected')
    require(any(e.get('reason') == 'audio_focus_lost' for e in focus['lost']['events']) and
            focus['explicitResume']['focusHeld'] is True and focus['explicitResume']['audioOwnerPlayerId'] is not None, 'focus not reacquired by explicit intent')
    completion = report['completion']; receipt(completion['result'])
    require(completion['ended']['focusHeld'] is False and completion['ended']['audioOwnerPlayerId'] is None and
            completion['result']['playingIntent'] is True and completion['result']['path'] == 'l3_reuse', 'completion did not release focus/reuse next')
    expiry = report['accessExpiry']
    require(expiry.get('stoppedDecodedPlayback') is True and expiry['state']['playingIntent'] is False and
            any(e.get('reason') == 'access_expired' for e in expiry['state']['events']), 'buffered media outlived authorization')
    page = report['portraitPage']
    required_page = {'passed', 'portrait', 'releasedBeforeReturn'}
    gestures = {'swipedUpAndDown', 'textureMovesWithPage'}
    require(isinstance(page, dict) and required_page <= page.keys() and
            page.keys() <= required_page | gestures and
            all(page[key] is True for key in required_page), 'portrait/return checks missing')
    if gestures & page.keys():
        require(gestures <= page.keys() and all(page[key] is True for key in gestures),
                'incomplete real gesture checks')
    ui = report['portraitDiagnostics']
    require(ui.get('droppedEvents') == 0 and any(e.get('type') == 'activation' and e.get('path') == 'l3_reuse' and
            e.get('outcome') == 'committed' for e in ui['events']), 'page mislabeled cold readiness as next L3')
    return {
        'schema': 1, 'route': 'android_native_feed', 'checksPassed': True,
        'nativeStateSnapshots': len(states), 'maximumObservedPlayers': max(states),
        'observedTakeAttempts': len(attempts), 'observedCommittedTakes': len(commits),
        'observedL3Attempts': sum(v == 'l3_renderer_surface' for v in attempts.values()),
        'observedRetainedL3Takes': sum(v == 'l3_renderer_surface' for v in commits.values()),
        'continuedPlaybackNewMetadata': True, 'attachmentRollback': True, 'pendingPause': True,
        'focusLossAndExplicitResume': True, 'completionFocusRelease': True, 'bufferedAccessExpiryStop': True,
        'staleSurfaceAndControlRejected': True, 'portraitPage': True,
        'visibleFrameAcceptance': 'not_evaluated', 'physicalDeviceAcceptance': False,
        'audioEvidence': 'native_play_volume_focus_grant_order_only',
        'attachmentEvidence': 'flutter_binding_ack_not_gpu_consumption',
        'cacheScope': 'process_shared_disk_cache',
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('report')
    parser.add_argument('--output')
    args = parser.parse_args()
    with open(args.report) as source:
        result = summarize(json.load(source))
    text = json.dumps(result, indent=2, ensure_ascii=False) + '\n'
    if args.output:
        with open(args.output, 'w') as target:
            target.write(text)
    else:
        print(text, end='')


if __name__ == '__main__':
    main()
