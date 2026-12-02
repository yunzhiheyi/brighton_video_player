#!/usr/bin/env python3
"""Validate local iOS resource-loader/preroll evidence without display claims."""
import argparse
import json
import math
from pathlib import Path
from summarize_native_cache_report import stats as base_stats
from summarize_playback_report import validate_frame


def stats(value):
    base_stats(value)
    if value.get('cacheScope') not in ('process_memory_only', 'memory_and_disk'):
        raise ValueError('invalid_cache_scope')
    for key in ('providedBytes', 'playbackSharedBytes', 'loadingRequests', 'cancelledRequests', 'droppedRangeRecords'):
        if type(value.get(key)) is not int or not 0 <= value[key] <= 9e15:
            raise ValueError('invalid_range_counter')
    for key in ('playbackHttpRequests', 'prefetchHttpRequests', 'rangeMimeOverrides', 'diskReadBytes', 'diskCachedBytes', 'memoryCachedBytes', 'diskResidentBytes', 'transportQueueWaitMs', 'transportHeaderWaitMs', 'transportFirstByteWaitMs', 'lastHTTPStatus', 'lastTransportError', 'backgroundYields', 'publishedCacheWakeups', 'startupWindowUses', 'startupWindowMaxBytes', 'peakTransportBufferedBytes'):
        if key in value and (type(value[key]) is not int or not 0 <= value[key] <= 9e15):
            raise ValueError('invalid_range_diagnostic')
    records = value.get('rangeRecords')
    if not isinstance(records, list) or len(records) > 64:
        raise ValueError('invalid_range_records')
    for record in records:
        start, end, count = (record[k] for k in ('startOffset', 'endOffset', 'respondedBytes'))
        if (any(type(n) is not int for n in (start, end, count))
                or not 0 <= start <= end <= value['totalBytes'] or not 0 <= count <= end - start
                or record['status'] not in ('completed', 'cancelled', 'failed')
                or (record['status'] == 'completed' and count != end - start)):
            raise ValueError('premature_loading_completion')
    return value


def frame(value, digest, target=None):
    validate_frame(value)
    if value['evidence'] != 'texture_buffer_provided' or value['resourceDigest'] != digest:
        raise ValueError('invalid_ios_frame')
    if target is not None and (value.get('targetMs') != target or abs(value['ptsMs'] - target) > 200):
        raise ValueError('invalid_target_frame')


def preparation(value, digest, target):
    if (value['outcome'] != 'ready' or value['evidence'] != 'preroll_prepared_not_output'
            or value['resourceDigest'] != digest or value['targetMs'] != target or 'ptsMs' in value
            or type(value['rate']) not in (int, float) or value['rate'] != 0
            or type(value['positionMs']) not in (int, float) or not math.isfinite(value['positionMs'])
            or abs(value['positionMs'] - target) > 200
            or any(type(value[k]) is not int or value[k] <= 0 for k in ('ticket', 'revision', 'playerId'))):
        raise ValueError('invalid_preparation_receipt')


def summarize(doc):
    if (doc['schema'] != 1 or doc['route'] != 'ios_resource_loader_preroll'
            or doc['visibleFrameAcceptance'] != 'not_evaluated' or doc['physicalDeviceAcceptance'] is not False):
        raise ValueError('invalid_scope')
    cold = stats(doc['coldStreaming']['stats'])
    if 'gatewayMime' in doc:
        gateway = doc['gatewayMime']
        accepted = stats(gateway['accepted'])
        if (any(gateway.get(key) is not True for key in
                ('unverifiedRejected', 'crossScopeRejected', 'corruptPrefixRejectedWithoutCache'))
                or accepted['cachedBytes'] != 131072 or accepted['prefetchUpstreamBytes'] != 131072
                or accepted.get('rangeMimeOverrides') != 1):
            raise ValueError('unverified_gateway_mime')
    first = doc['coldStreaming']['firstOutputFrame']
    frame(first, cold['resourceDigest'])
    if (not 0 < cold['playbackUpstreamBytes'] < cold['totalBytes'] or cold['providedBytes'] <= 0
            or cold['cachedBytes'] == cold['totalBytes'] or cold['prefetchUpstreamBytes'] != 0
            or doc['coldStreaming']['firstTexturePtsMs'] != first['ptsMs']):
        raise ValueError('invalid_incremental_supply')
    rows = doc['prewarmAndRenewedUrl']
    if not isinstance(rows, list) or not 1 <= len(rows) <= 40:
        raise ValueError('invalid_samples')
    digests = set()
    for index, row in enumerate(rows):
        before, after = stats(row['prefetch']), stats(row['playback'])
        if (row['sampleIndex'] != index or before['resourceDigest'] in digests
                or before['resourceDigest'] != after['resourceDigest'] or before['totalBytes'] != after['totalBytes']
                or before['cachedBytes'] != before['totalBytes'] or before['prefetchUpstreamBytes'] != before['totalBytes']
                or after['cachedBytes'] != after['totalBytes'] or after['playbackUpstreamBytes'] != 0
                or after['playbackCachedBytes'] <= 0 or after['providedBytes'] <= 0
                or row['completedFromCache'] is not True
                or row['wrongFrameBindingRejected'] is not True
                or type(row['originRequestsAfterPrefetch']) is not int or row['originRequestsAfterPrefetch'] <= 0
                or type(row['originRequestsAfterPlayback']) is not int
                or row['originRequestsAfterPlayback'] != row['originRequestsAfterPrefetch']):
            raise ValueError('invalid_cache_consumption')
        digests.add(before['resourceDigest'])
        if (row['ptsObservations'] != 2 or len(row['seekFrames']) != 2 or len(row['nativeSeekPositionsMs']) != 2
                or len(row['preparations']) != 2):
            raise ValueError('invalid_seek_plan')
        for i, target in enumerate((2000, 6000)):
            position = row['nativeSeekPositionsMs'][i]
            if type(position) is not int or abs(position - target) > 200:
                raise ValueError('invalid_native_position')
            frame(row['seekFrames'][i], after['resourceDigest'], target)
            preparation(row['preparations'][i], after['resourceDigest'], target)
        a, b = row['preparations']
        if a['playerId'] != b['playerId'] or a['ticket'] >= b['ticket'] or a['revision'] >= b['revision']:
            raise ValueError('invalid_preparation_order')
        phases = row['retainedByEvidence']
        if (phases.get('texture_buffer_provided', 0) < 2
                or any(k != 'texture_buffer_provided' and v != 0 for k, v in phases.items())):
            raise ValueError('upgraded_frame_evidence')
    cancel = doc['cancelIsolation']
    if (cancel['cancelledTaskRejected'] is not True or cancel['siblingCompleted'] is not True
            or cancel['originMediaRequests'] != 1 or stats(cancel['siblingStats'])['cachedBytes'] < 65536):
        raise ValueError('invalid_shared_cancellation')
    faults = doc['invalidResponses']
    if len(faults) != 2 or {f['fault'] for f in faults} != {'wrong_etag', 'wrong_range'}:
        raise ValueError('invalid_fault_plan')
    for fault in faults:
        counters = stats(fault['stats'])
        if fault['rejected'] is not True or counters['cachedBytes'] != 0 or counters['prefetchUpstreamBytes'] != 0:
            raise ValueError('invalid_fault_rejection')
    isolation = doc['scopeVersionAndExpiry']
    if any(isolation[k] is not True for k in ('otherScopeCold', 'otherVersionCold', 'wrongVersionRejected', 'nativeExpiredLeaseRejected')):
        raise ValueError('incomplete_isolation')
    other, version = stats(isolation['otherScopeStats']), stats(isolation['otherVersionStats'])
    if (other['resourceDigest'] in digests or other['cachedBytes'] != 0 or version['cachedBytes'] != 0
            or version['resourceDigest'] != rows[0]['prefetch']['resourceDigest']):
        raise ValueError('invalid_scope_version')
    invalidation = doc['prerollInvalidation']
    if (invalidation['oldOutcome'] not in ('ready', 'cancelled', 'interrupted', 'unavailable')
            or any(invalidation[k] is not True for k in ('seekInvalidated', 'oldCancelPreservedNew', 'cancelInvalidated', 'playInvalidated', 'disposeInvalidated'))):
        raise ValueError('invalid_preroll_invalidation')
    seek = doc['coldRapidSeek']
    counters = stats(seek['stats'])
    frame(seek['targetFrame'], counters['resourceDigest'], 2000)
    if (seek['finalTargetOnly'] is not True or type(seek['positionMs']) is not int or abs(seek['positionMs'] - 2000) > 200
            or not any(r['startOffset'] > 0 for r in counters['rangeRecords'])):
        raise ValueError('invalid_cold_seek')
    demo = doc['portraitDemo']
    if (any(demo[k] is not True for k in ('portrait', 'releaseBeforeReturn', 'doubleBackHandled'))
            or type(demo['nativeSeekPositionMs']) is not int or abs(demo['nativeSeekPositionMs'] - 6000) > 200):
        raise ValueError('invalid_portrait_demo')
    return dict(allChecksPassed=True, prewarmedSamples=len(rows), textureTargetObservations=2 * len(rows),
                prerollReadyReceipts=2 * len(rows), completedFromCacheSamples=len(rows), warmPlaybackUpstreamBytes=0,
                noAdditionalOriginMediaRequests=True, sharedCancellationMediaRequests=1,
                coldIncrementalSupply=True, coldRapidSeek=True, prerollInvalidation=True, portraitDemo=True,
                gatewayMimeChecks='gatewayMime' in doc,
                cacheScope=rows[0]['prefetch']['cacheScope'], visibleFrameAcceptance='not_evaluated', physicalDeviceAcceptance=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('report', type=Path)
    args = parser.parse_args()
    try:
        result = summarize(json.loads(args.report.read_text()))
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        print(json.dumps({'error': 'invalid_or_unreadable_ios_range_report'}))
        return 2
    print(json.dumps(result, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
