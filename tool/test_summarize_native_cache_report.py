import copy
import unittest

from summarize_native_cache_report import summarize


def counters(digest='a' * 64, **kwargs):
    value = dict(resourceDigest=digest, totalBytes=100000, cachedBytes=100000,
                 playbackUpstreamBytes=0, prefetchUpstreamBytes=0, playbackCachedBytes=0, prefetchCachedBytes=0)
    value.update(kwargs)
    return value


def report():
    def frame(pts, target=None):
        value = dict(ticket=1, sessionId=1, generation=1, operationId=1, surfaceGeneration=1,
                     resourceDigest='a' * 64, ptsMs=pts, nativeUptimeMs=1234,
                     evidence='video_frame_about_to_render', visibleFrameEvidence='unavailable')
        if target is not None:
            value['targetMs'] = target
        return value
    return dict(schema=1, route='android_native_shared_cache', visibleFrameAcceptance='not_evaluated',
                physicalDeviceAcceptance=False,
                coldStreaming=dict(stats=counters(playbackUpstreamBytes=1000, cachedBytes=0), firstMetadataPtsMs=0, firstOutputFrame=frame(0)),
                prewarmAndRenewedUrl=[dict(sampleIndex=0, prefetch=counters(prefetchUpstreamBytes=100000),
                    playback=counters(playbackCachedBytes=100000), originRequestsAfterPrefetch=2,
                    originRequestsAfterPlayback=2, nativeSeekPositionsMs=[2000, 6000], ptsObservations=2,
                    seekFrames=[frame(2000, 2000), frame(6000, 6000)],
                    completedFromCache=True,
                    retainedByEvidence={'video_frame_about_to_render': 3, 'rendered_first_frame': 1})],
                cancelIsolation=dict(cancelledTaskRejected=True, siblingCompleted=True, siblingStats=counters()),
                invalidResponses=[dict(fault=mode, rejected=True, stats=counters(cachedBytes=0))
                                  for mode in ('wrong_etag', 'wrong_range')],
                scopeVersionAndExpiry=dict(otherScopeCold=True, otherVersionCold=True,
                    wrongVersionRejected=True, nativeExpiredLeaseRejected=True,
                    otherScopeStats=counters('b' * 64, cachedBytes=0), otherVersionStats=counters(cachedBytes=0)),
                portraitDemo=dict(nativeSeekPositionMs=6000, portrait=True, releaseBeforeReturn=True, doubleBackHandled=True))


class NativeCacheReportTests(unittest.TestCase):
    def test_valid_reuse_is_not_visible_or_device_acceptance(self):
        result = summarize(report())
        self.assertTrue(result['allChecksPassed'])
        self.assertEqual(result['visibleFrameAcceptance'], 'not_evaluated')
        self.assertFalse(result['physicalDeviceAcceptance'])

    def test_rejects_added_origin_reads_and_wrong_resource(self):
        for field, value in [('originRequestsAfterPlayback', 3), ('nativeSeekPositionsMs', [2000, 4000]), ('completedFromCache', False)]:
            doc = report()
            doc['prewarmAndRenewedUrl'][0][field] = value
            with self.assertRaises(ValueError):
                summarize(doc)
        doc = report()
        doc['prewarmAndRenewedUrl'][0]['playback']['resourceDigest'] = 'c' * 64
        with self.assertRaises(ValueError):
            summarize(doc)

    def test_rejects_nonfinite_negative_and_false_full_coverage(self):
        for value in [float('nan'), -1, 100001, True]:
            doc = report()
            doc['prewarmAndRenewedUrl'][0]['prefetch']['cachedBytes'] = value
            with self.assertRaises(ValueError):
                summarize(doc)

    def test_rejects_full_object_gate_disguised_as_incremental(self):
        for key in ('playbackUpstreamBytes', 'cachedBytes'):
            doc = report()
            doc['coldStreaming']['stats'][key] = 100000
            with self.assertRaises(ValueError):
                summarize(doc)

    def test_rejects_missing_or_falsified_failure_and_scope_evidence(self):
        original = report()
        for section, key in [('cancelIsolation', 'siblingCompleted'),
                             ('scopeVersionAndExpiry', 'nativeExpiredLeaseRejected'),
                             ('portraitDemo', 'releaseBeforeReturn')]:
            doc = copy.deepcopy(original)
            doc[section][key] = False
            with self.assertRaises(ValueError):
                summarize(doc)
        doc = report()
        doc['invalidResponses'][0]['stats']['cachedBytes'] = 1
        with self.assertRaises(ValueError):
            summarize(doc)

    def test_rejects_unsupported_visible_acceptance(self):
        doc = report()
        doc['visibleFrameAcceptance'] = 'verified'
        with self.assertRaises(ValueError):
            summarize(doc)
