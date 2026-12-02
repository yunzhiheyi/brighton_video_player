import copy
import json
from pathlib import Path
import unittest

from summarize_housebell_swipe_report import summarize


class HousebellSwipeReportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        docs = Path(__file__).resolve().parents[1] / 'docs'
        cls.original = json.loads((docs / 'playback-engine-batch11-housebell-android-profile.json').read_text())
        cls.samples = json.loads((docs / 'playback-engine-batch11-housebell-samples-verification.json').read_text())

    def setUp(self):
        self.report = copy.deepcopy(self.original)

    def rejected(self):
        with self.assertRaises(ValueError):
            summarize(self.report, self.samples)

    def test_actual_profile_report(self):
        summary = summarize(self.report, self.samples)
        self.assertEqual(summary['passed'], 15)
        self.assertEqual(summary['laterTargetOutputs'], 15)
        self.assertGreater(summary['observedRetainedL3Takes'], 0)
        self.assertFalse(summary['performanceAcceptance'])

    def ios_buffering_report(self):
        path = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch12-housebell-ios-recorded.json'
        return json.loads(path.read_text())

    def test_ios_buffering_keeps_control_owner_without_claiming_audio_output(self):
        self.report = self.ios_buffering_report()
        active = [p for r in self.report['rows'] for p in r['native']['players']
                  if p['playerId'] == r['native']['activePlayerId']]
        self.assertTrue(any(p['rate'] == 0 and p['muted'] is False for p in active))
        self.assertEqual(summarize(self.report, self.samples)['passed'], 15)

    def test_ios_audio_grant_requires_current_intent_even_during_buffering(self):
        self.report = self.ios_buffering_report()
        row = next(r for r in self.report['rows'] if any(p['rate'] == 0 and not p['muted'] for p in r['native']['players']))
        row['native']['playingIntent'] = False
        self.rejected()

    def test_all_sources_stay_in_the_denominator(self):
        self.report['rows'].pop()
        self.rejected()

    def test_duplicate_source_cannot_count_twice(self):
        self.report['rows'][1]['resourceDigest'] = self.report['rows'][0]['resourceDigest']
        self.rejected()

    def test_small_position_change_is_not_sustained_playback(self):
        row = self.report['rows'][0]
        row['nativeEndMs'] = row['nativeStartMs'] + 37
        row['nativeAdvanceMs'] = 37
        self.rejected()

    def test_wrong_later_pts_or_resource_is_rejected(self):
        self.report['rows'][0]['postTakeFrame']['ptsMs'] += 500
        self.rejected()

    def test_cold_receipt_cannot_be_called_l3(self):
        row = next(row for row in self.report['rows'] if row['activation']['level'] == 'cold')
        row['activation']['path'] = 'l3_reuse'
        self.rejected()

    def test_standby_cannot_acquire_sound(self):
        row = self.report['rows'][0]
        native = row['native']
        active = next(p for p in native['players'] if p['playerId'] == native['activePlayerId'])
        standby = copy.deepcopy(active)
        standby['playerId'] += 10000
        standby['textureId'] += 10000
        native['players'] = [active, standby]
        self.rejected()

    def test_sensitive_data_and_visibility_claims_are_rejected(self):
        self.report['feedToken'] = 'private'
        self.rejected()
        self.report = copy.deepcopy(self.original)
        self.report['visibleFrameAcceptance'] = 'passed'
        self.rejected()


if __name__ == '__main__':
    unittest.main()
