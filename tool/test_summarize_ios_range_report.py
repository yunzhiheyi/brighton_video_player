import copy
import json
from pathlib import Path
import unittest

from summarize_ios_range_report import summarize
from test_summarize_native_cache_report import report as cache_report, counters


def report():
    doc = cache_report()
    doc['route'] = 'ios_resource_loader_preroll'
    cold = doc['coldStreaming']
    cold['firstTexturePtsMs'] = cold.pop('firstMetadataPtsMs')
    def prepare(target, ticket):
        return dict(outcome='ready', ticket=ticket, revision=ticket, playerId=1,
                    resourceDigest='a' * 64, targetMs=target, positionMs=target, rate=0,
                    evidence='preroll_prepared_not_output')
    for row in doc['prewarmAndRenewedUrl']:
        row['preparations'] = [prepare(2000, 1), prepare(6000, 2)]
        row['wrongFrameBindingRejected'] = True
        row['retainedByEvidence'] = {'texture_buffer_provided': 3}
    def extend(value):
        if isinstance(value, dict):
            if 'resourceDigest' in value and 'cachedBytes' in value:
                value.update(providedBytes=1000, playbackSharedBytes=0, loadingRequests=1,
                             cancelledRequests=0, droppedRangeRecords=0, cacheScope='process_memory_only',
                             rangeRecords=[dict(startOffset=100, endOffset=200, respondedBytes=100, status='completed')])
            if value.get('evidence') == 'video_frame_about_to_render':
                value['evidence'] = 'texture_buffer_provided'
            for child in list(value.values()):
                extend(child)
        elif isinstance(value, list):
            for child in value:
                extend(child)
    doc['cancelIsolation']['originMediaRequests'] = 1
    doc['prerollInvalidation'] = dict(oldOutcome='cancelled', seekInvalidated=True,
        oldCancelPreservedNew=True, cancelInvalidated=True, playInvalidated=True, disposeInvalidated=True)
    doc['coldRapidSeek'] = dict(positionMs=2000, finalTargetOnly=True, stats=counters(),
        targetFrame=copy.deepcopy(doc['prewarmAndRenewedUrl'][0]['seekFrames'][0]))
    extend(doc)
    return doc


class IOSRangeReportTests(unittest.TestCase):
    def test_disk_scope_is_reported_and_bad_disk_counters_rejected(self):
        value = report()
        def update(node):
            if isinstance(node, dict):
                if 'cacheScope' in node:
                    node.update(cacheScope='memory_and_disk', diskReadBytes=65536)
                for child in node.values():
                    update(child)
            elif isinstance(node, list):
                for child in node:
                    update(child)
        update(value)
        self.assertEqual(summarize(value)['cacheScope'], 'memory_and_disk')
        value['prewarmAndRenewedUrl'][0]['prefetch']['diskReadBytes'] = -1
        with self.assertRaises(ValueError):
            summarize(value)

    def gateway_report(self):
        path = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch12-ios-range-regression.json'
        return json.loads(path.read_text())

    def test_gateway_mime_requires_verified_prefix_and_scope_isolation(self):
        value = self.gateway_report()
        self.assertTrue(summarize(value)['gatewayMimeChecks'])
        for key in ('unverifiedRejected', 'crossScopeRejected', 'corruptPrefixRejectedWithoutCache'):
            invalid = copy.deepcopy(value)
            invalid['gatewayMime'][key] = False
            with self.assertRaises(ValueError):
                summarize(invalid)

    def test_gateway_override_and_request_counters_cannot_be_fabricated(self):
        value = self.gateway_report()
        for key, count in [('rangeMimeOverrides', 0), ('playbackHttpRequests', -1), ('prefetchHttpRequests', '2')]:
            invalid = copy.deepcopy(value)
            invalid['gatewayMime']['accepted'][key] = count
            with self.assertRaises(ValueError):
                summarize(invalid)

    def test_valid_preparation_never_claims_output_or_physical_acceptance(self):
        value = summarize(report())
        self.assertEqual(value['prerollReadyReceipts'], 2)
        self.assertEqual(value['visibleFrameAcceptance'], 'not_evaluated')
        self.assertFalse(value['physicalDeviceAcceptance'])

    def test_premature_loading_completion_is_rejected(self):
        doc = report()
        doc['coldRapidSeek']['stats']['rangeRecords'][0]['respondedBytes'] = 99
        with self.assertRaises(ValueError):
            summarize(doc)

    def test_preparation_cannot_invent_pts_rate_or_identity(self):
        for change in [dict(ptsMs=2000), dict(rate=1), dict(playerId=0), dict(resourceDigest='b' * 64), dict(outcome='cancelled')]:
            doc = report()
            doc['prewarmAndRenewedUrl'][0]['preparations'][0].update(change)
            with self.assertRaises(ValueError):
                summarize(doc)

    def test_new_upstream_requests_and_false_incremental_supply_are_rejected(self):
        for key, value in [('originRequestsAfterPlayback', 3), ('completedFromCache', False)]:
            doc = report()
            doc['prewarmAndRenewedUrl'][0][key] = value
            with self.assertRaises(ValueError):
                summarize(doc)
        doc = report()
        doc['coldStreaming']['stats']['providedBytes'] = 0
        with self.assertRaises(ValueError):
            summarize(doc)

    def test_android_metadata_is_not_ios_texture_output(self):
        doc = report()
        doc['prewarmAndRenewedUrl'][0]['seekFrames'][0]['evidence'] = 'video_frame_about_to_render'
        with self.assertRaises(ValueError):
            summarize(doc)

    def test_cancellation_isolation_and_memory_scope_are_verified(self):
        doc = report()
        doc['cancelIsolation']['originMediaRequests'] = 2
        with self.assertRaises(ValueError):
            summarize(doc)
        doc = report()
        doc['coldRapidSeek']['stats']['cacheScope'] = 'persistent_disk'
        with self.assertRaises(ValueError):
            summarize(doc)

    def test_receipt_invalidation_and_portrait_are_required(self):
        for section, key in [('prerollInvalidation', 'oldCancelPreservedNew'), ('portraitDemo', 'portrait')]:
            doc = report()
            doc[section][key] = False
            with self.assertRaises(ValueError):
                summarize(doc)
