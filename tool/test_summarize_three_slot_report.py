import copy
import json
from pathlib import Path
import unittest
from summarize_three_slot_report import summarize


class ThreeSlotReportTests(unittest.TestCase):
    def setUp(self):
        docs = Path(__file__).resolve().parents[1] / 'docs'
        self.ios = json.loads((docs / 'playback-engine-batch14-ios-three-slots.json').read_text())
        self.android = json.loads((docs / 'playback-engine-batch14-android-three-slots.json').read_text())

    def reject(self, mutate, android=False):
        report = copy.deepcopy(self.android if android else self.ios)
        mutate({r['case']: r for r in report['rows']})
        with self.assertRaises((ValueError, KeyError, TypeError)):
            summarize(report)

    def test_both_actual_platform_reports(self):
        self.assertEqual(summarize(self.ios)['passed'], 8)
        self.assertEqual(summarize(self.android)['passed'], 9)

    def test_reversal_must_reuse_the_same_player_and_two_preparations(self):
        self.reject(lambda r: r['pool']['receipts'][-1].__setitem__('playerId', -1))
        self.reject(lambda r: r['pool']['states'][0].__setitem__('preparedSlots', []))
        self.reject(lambda r: r['pool']['states'][-1].__setitem__('allowL3', True))

    def test_partial_cache_and_backend_retry_budgets_are_not_assumed(self):
        self.reject(lambda r: r['fragment_retention'].__setitem__('requestsAfter', 2))
        self.reject(lambda r: r['fragment_retention']['stats'].__setitem__('cachedBytes', 0), android=True)
        self.reject(lambda r: r['wrong_etag'].__setitem__('requests', 2), android=True)
        self.reject(lambda r: r['status_once'].__setitem__('requests', 4))

    def test_superseded_or_paused_recovery_cannot_get_sound(self):
        self.reject(lambda r: r['recovery_superseded'].__setitem__('requests', 4))
        self.reject(lambda r: r['cancel_retry']['state'].__setitem__('playingIntent', True))
        self.reject(lambda r: r['cold_hold']['before']['players'][0].__setitem__('positionMs', 600), android=True)


if __name__ == '__main__':
    unittest.main()
