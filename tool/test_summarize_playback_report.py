import copy
import unittest

from summarize_playback_report import CASES, summarize


def report(route='rangeProxy'):
    records = [dict(sampleIndex=0, case=case, outcome='passed',
                    resourceDigest='a' * 64, routeAtResult='proxy') for case in sorted(CASES)]
    return {'current': {'schema': 1, 'requestedRoute': route, 'backend': 'video_player',
                       'deviceChecks': dict(schema=1, state='finished', sampleCount=1,
                                            planned=5, passed=5, failed=0, timedOut=0,
                                            cancelled=0, skipped=0, notRun=0,
                                            records=records, runOutcome='passed',
                                            allChecksPassed=True, releaseStatus='released',
                                            positionEvidence='native_position_query')}}


class ReportTests(unittest.TestCase):
    def test_complete_native_route(self):
        result = summarize(report())
        self.assertTrue(result['selectedRouteChecksPassed'])
        self.assertEqual(result['visibleFrameAcceptance'], 'not_evaluated')

    def test_fallback_does_not_pass_selected_route(self):
        doc = report()
        doc['current']['deviceChecks']['records'][0]['routeAtResult'] = 'direct'
        self.assertFalse(summarize(doc)['selectedRouteChecksPassed'])

    def test_partial_timeout_keeps_full_denominator(self):
        doc = report()
        checks = doc['current']['deviceChecks']
        checks.update(records=[dict(checks['records'][0], outcome='timedOut')],
                      passed=0, timedOut=1, notRun=4, runOutcome='timedOut', allChecksPassed=False)
        result = summarize(doc)
        self.assertEqual(result['planned'], 5)
        self.assertEqual(result['notRun'], 4)
        self.assertFalse(result['selectedRouteChecksPassed'])

    def test_release_and_injected_backend_cannot_pass(self):
        for changes in [('releaseStatus', 'failed'), ('positionEvidence', 'injected_position_reader')]:
            doc = report()
            doc['current']['deviceChecks'][changes[0]] = changes[1]
            self.assertFalse(summarize(doc)['selectedRouteChecksPassed'])
        doc = report()
        doc['current']['backend'] = 'injected_controller_factory'
        self.assertFalse(summarize(doc)['selectedRouteChecksPassed'])

    def test_rejects_duplicate_and_inconsistent_cases(self):
        base = report()
        for field, value in [('planned', 10), ('passed', 4), ('notRun', 1)]:
            doc = copy.deepcopy(base)
            doc['current']['deviceChecks'][field] = value
            with self.assertRaises(ValueError):
                summarize(doc)
        doc = report()
        doc['current']['deviceChecks']['records'][1] = doc['current']['deviceChecks']['records'][0]
        with self.assertRaises(ValueError):
            summarize(doc)


class FrameReportTests(unittest.TestCase):
    def document(self):
        doc = report()
        checks = doc['current']['deviceChecks']
        checks['outputFrameObservationEnabled'] = True
        for record in checks['records']:
            target = 0 if record['case'] == 'replay' else (2000 if record['case'] == 'seek25' else 6000 if record['case'] == 'seek75' else None)
            if record['case'].startswith('seek'):
                record['requestedPositionMs'] = target
            record['frameObservation'] = 'texture_buffer_provided'
            record['outputFrame'] = dict(ticket=1, sessionId=1, generation=1, operationId=1,
                surfaceGeneration=1, resourceDigest=record['resourceDigest'], ptsMs=target or 0,
                nativeUptimeMs=1234, evidence='texture_buffer_provided', visibleFrameEvidence='unavailable')
            if target is not None:
                record['outputFrame']['targetMs'] = target
        return doc

    def test_texture_evidence_does_not_claim_visible_acceptance(self):
        result = summarize(self.document())
        self.assertEqual(result['frameObservations']['textureOutputsObserved'], 5)
        self.assertEqual(result['visibleFrameAcceptance'], 'not_evaluated')

    def test_rejects_mismatched_identity_target_and_invalid_time(self):
        for key, value in [('resourceDigest', 'b'*64), ('targetMs', 1000), ('ptsMs', 1000), ('nativeUptimeMs', float('inf'))]:
            doc = self.document()
            record = next(r for r in doc['current']['deviceChecks']['records'] if r['case']=='seek25')
            record['outputFrame'][key] = value
            with self.assertRaises(ValueError):
                summarize(doc)

    def test_missing_frame_is_separate_from_position_success(self):
        doc = self.document()
        record = doc['current']['deviceChecks']['records'][0]
        record['frameObservation'] = 'unavailable'
        record.pop('outputFrame')
        result = summarize(doc)
        self.assertTrue(result['selectedRouteChecksPassed'])
        self.assertEqual(result['frameObservations']['unavailable'], 1)
        self.assertEqual(result['frameObservations']['textureOutputsObserved'], 4)

    def test_metadata_phase_stays_separate_from_texture_and_visibility(self):
        doc = self.document()
        for record in doc['current']['deviceChecks']['records']:
            record['frameObservation'] = 'video_frame_about_to_render'
            record['outputFrame']['evidence'] = 'video_frame_about_to_render'
        result = summarize(doc)
        self.assertEqual(result['frameObservations']['aboutToRenderObserved'], 5)
        self.assertEqual(result['frameObservations']['textureOutputsObserved'], 0)
        self.assertEqual(result['visibleFrameAcceptance'], 'not_evaluated')

    def renderer_document(self):
        doc = self.document()
        frame = dict(doc['current']['deviceChecks']['records'][0]['outputFrame'])
        frame.pop('ptsMs')
        frame['evidence'] = 'rendered_first_frame'
        doc['current']['nativeFrames'] = dict(enabled=True, retained=[frame], dropped=0,
                                             visibleFrameEvidence='unavailable')
        return doc

    def test_no_pts_renderer_signal_counts_without_target_claim(self):
        result = summarize(self.renderer_document())
        self.assertEqual(result['nativeFrameSignals']['retainedByEvidence'],
                         {'rendered_first_frame': 1})
        self.assertEqual(result['visibleFrameAcceptance'], 'not_evaluated')

    def test_renderer_with_invented_pts_and_visible_claim_is_rejected(self):
        for changes in [dict(ptsMs=100), dict(visibleFrameEvidence='visible')]:
            doc = self.renderer_document()
            doc['current']['nativeFrames']['retained'][0].update(changes)
            with self.assertRaises(ValueError):
                summarize(doc)

    def test_no_pts_renderer_cannot_satisfy_per_record_observation(self):
        doc = self.renderer_document()
        record = doc['current']['deviceChecks']['records'][0]
        record['frameObservation'] = 'rendered_first_frame'
        record['outputFrame'] = doc['current']['nativeFrames']['retained'][0]
        with self.assertRaises(ValueError):
            summarize(doc)

    def test_ledger_rejects_duplicate_events_and_unknown_resources(self):
        for duplicate in [True, False]:
            doc = self.renderer_document()
            frames = doc['current']['nativeFrames']['retained']
            if duplicate:
                frames.append(dict(frames[0]))
            else:
                frames[0]['resourceDigest'] = 'b' * 64
            with self.assertRaises(ValueError):
                summarize(doc)


if __name__ == '__main__':
    unittest.main()
