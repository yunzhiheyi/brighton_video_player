import copy
import json
from pathlib import Path
import unittest

from summarize_fast_swipe_report import summarize


class FastSwipeReportTests(unittest.TestCase):
    def setUp(self):
        docs = Path(__file__).resolve().parents[1] / 'docs'
        self.samples = json.loads((docs / 'playback-engine-batch11-housebell-samples-verification.json').read_text())
        self.failed = json.loads((docs / 'playback-engine-batch13-ios-fast-network-failures.json').read_text())
        self.report = json.loads((docs / 'playback-engine-batch13-ios-fast-swipes.json').read_text())

    def reject(self, mutate):
        invalid = copy.deepcopy(self.report)
        mutate(invalid)
        with self.assertRaises((ValueError, KeyError, TypeError)):
            summarize(invalid, self.samples)

    def test_three_slot_budget_is_explicit_and_cannot_be_inflated(self):
        path = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch14-ios-fast-swipes.json'
        report = json.loads(path.read_text())
        self.assertEqual(summarize(report, self.samples)['slotBudget'], 3)
        report['slotBudget'] = 2
        with self.assertRaises(ValueError):
            summarize(report, self.samples)
        report['slotBudget'] = 4
        with self.assertRaises(ValueError):
            summarize(report, self.samples)

    def test_build_mode_is_explicit_and_cannot_change_acceptance(self):
        report = copy.deepcopy(self.report)
        report['buildMode'] = 'profile'
        result = summarize(report, self.samples)
        self.assertEqual(result['buildMode'], 'profile')
        self.assertFalse(result['performanceAcceptance'])
        self.reject(lambda r: r.__setitem__('buildMode', 'release'))

    def test_real_failed_bursts_cannot_be_counted_as_complete(self):
        with self.assertRaises(ValueError):
            summarize(self.failed, self.samples)
        self.assertEqual(summarize(self.report, self.samples)['passed'], 3)
        self.reject(lambda r: r['rows'].pop())

    def test_android_actual_report_requires_focus_and_active_volume(self):
        path = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch13-android-fast-swipes.json'
        report = json.loads(path.read_text())
        self.assertEqual(summarize(report, self.samples)['passed'], 3)
        report['rows'][0]['nativeSnapshots'][-1]['native']['focusHeld'] = False
        with self.assertRaises(ValueError):
            summarize(report, self.samples)

    def test_waiting_or_wrong_page_cannot_pass(self):
        self.reject(lambda r: r.__setitem__('preloadReadyWaitMs', 4000))
        self.reject(lambda r: r['rows'][0].__setitem__('actualGestureGapsMs', [4000] * 5))
        self.reject(lambda r: r['rows'][1].__setitem__('finalIndex', 1))

    def test_late_response_and_pending_budget_are_checked(self):
        self.reject(lambda r: r['rows'][0]['nativeSnapshots'][-1]['native'].__setitem__('activePlayerId', -1))
        self.reject(lambda r: r['rows'][1]['nativeSnapshots'][-1].__setitem__('pendingWorkCount', 2))
        self.reject(lambda r: r['rows'][2].__setitem__('releasedBeforeReturn', False))

    def test_stale_output_and_unsupported_claims_are_rejected(self):
        self.reject(lambda r: r['rows'][0]['postStopFrame'].__setitem__('ticket', -1))
        self.reject(lambda r: r['rows'][1]['postStopFrame'].__setitem__('ptsMs', -10000))
        self.reject(lambda r: r.__setitem__('performanceAcceptance', True))


if __name__ == '__main__':
    unittest.main()
