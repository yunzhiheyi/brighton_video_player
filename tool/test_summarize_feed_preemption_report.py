import copy
import json
from pathlib import Path
import unittest

from summarize_feed_preemption_report import summarize


class PreemptionReportTests(unittest.TestCase):
    def setUp(self):
        self.report = json.loads((Path(__file__).resolve().parents[1] /
            'docs/playback-engine-batch13-ios-feed-regression.json').read_text())

    def reject(self, mutate):
        invalid = copy.deepcopy(self.report)
        mutate(invalid)
        with self.assertRaises((ValueError, KeyError, TypeError)):
            summarize(invalid)

    def test_actual_preemption_keeps_all_three_scenarios(self):
        self.assertEqual(summarize(self.report)['passed'], 3)
        self.reject(lambda r: r.pop('preemption_pause'))

    def test_actual_android_preemption_report(self):
        path = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch13-android-feed-regression.json'
        self.assertEqual(summarize(json.loads(path.read_text()))['passed'], 3)

    def test_cannot_claim_cancellation_without_origin_and_native_release(self):
        self.reject(lambda r: r['preemption_prediction'].__setitem__('oldOriginPending', False))
        self.reject(lambda r: r['preemption_selection']['cancellation'].__setitem__('cancelToReleaseMs', 3000))
        self.reject(lambda r: r['preemption_selection']['states'][-1].__setitem__('events', []))

    def test_waiting_out_the_old_origin_is_not_preemption(self):
        self.reject(lambda r: r['preemption_prediction'].__setitem__('latestSettledMs', 3100))
        self.reject(lambda r: r['preemption_prediction'].__setitem__('pendingWorkCount', 2))

    def test_late_response_cannot_resume_paused_output(self):
        self.reject(lambda r: r['preemption_pause']['states'][-1].__setitem__('playingIntent', True))
        self.reject(lambda r: r['preemption_pause'].__setitem__('lateOriginDidNotCommit', False))


if __name__ == '__main__':
    unittest.main()
