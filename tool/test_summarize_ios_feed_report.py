import copy
import json
from pathlib import Path
import unittest

from summarize_ios_feed_report import summarize


class NativeFeedReportTests(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch10-ios-native-feed.json'
        self.report = json.loads(path.read_text())

    def reject(self, change):
        report = copy.deepcopy(self.report)
        change(report)
        with self.assertRaises((ValueError, KeyError, StopIteration)):
            summarize(report)

    def test_real_gesture_extension_must_be_complete_and_true(self):
        self.report['portraitPage'].update(swipedUpAndDown=True, textureMovesWithPage=True)
        self.assertTrue(summarize(self.report)['checksPassed'])
        self.report['portraitPage']['textureMovesWithPage'] = False
        with self.assertRaises(ValueError):
            summarize(self.report)

    def test_actual_report_keeps_acceptance_limits(self):
        result = summarize(self.report)
        self.assertTrue(result['checksPassed'])
        self.assertEqual(result['maximumObservedPlayers'], 2)
        self.assertEqual(result['visibleFrameAcceptance'], 'not_evaluated')
        self.assertFalse(result['physicalDeviceAcceptance'])

    def buffer_report(self):
        path = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch12-ios-feed-regression.json'
        return json.loads(path.read_text())

    def test_buffer_recovery_needs_actual_exhaustion_and_sustained_progress(self):
        self.report = self.buffer_report()
        self.assertEqual(summarize(self.report)['bufferRecoveryChecks'], 2)
        def no_gap(report):
            for state in report['bufferRecovery']['states']:
                for player in state['players']:
                    player['bufferEmpty'] = False
        self.reject(no_gap)
        def no_recovery(report):
            for player in report['bufferRecovery']['states'][-1]['players']:
                player['bufferedAheadMs'] = 0
        self.reject(no_recovery)

    def test_late_origin_data_must_arrive_without_resuming_pause(self):
        self.report = self.buffer_report()
        self.reject(lambda r: r['bufferPause'].__setitem__('lateDataCachedBytes', 0))
        self.reject(lambda r: r['bufferPause'].__setitem__('pausePositionMs', 0))
        self.reject(lambda r: r['bufferPause'].__setitem__('pausedIntentPreserved', False))

    def test_buffer_extension_cannot_drop_a_failed_scenario(self):
        self.report = self.buffer_report()
        self.reject(lambda r: r.pop('bufferPause'))

    def test_replacing_player_or_texture_cannot_count_as_l3_reuse(self):
        for key in ('playerId', 'textureId', 'resourceDigest'):
            with self.subTest(key=key):
                self.reject(lambda r: r['reuse']['result'].__setitem__(key, 'a' * 64 if key == 'resourceDigest' else 9999))

    def test_double_audio_and_extra_session_are_rejected(self):
        def double_audio(r):
            for p in r['reuse']['before']['players']:
                p['muted'] = False
        self.reject(double_audio)
        self.reject(lambda r: r['reuse']['before']['players'].append(copy.deepcopy(r['reuse']['before']['players'][0])))

    def test_output_must_follow_old_stop_and_precede_audio_commit(self):
        def premature(r):
            event = [e for e in r['reuse']['after']['events'] if e['type'] == 'committed'][-1]
            event['providedUptimeMs'] = event['nativeUptimeMs'] + 1
        self.reject(premature)
        def no_stop(r):
            r['reuse']['after']['events'] = [e for e in r['reuse']['after']['events'] if e['type'] != 'old_stopped']
        self.reject(no_stop)

    def test_incomplete_pending_pause_and_failure_denominators_are_rejected(self):
        self.reject(lambda r: r['pause']['result'].__setitem__('outcome', 'cancelled_before_take'))
        self.reject(lambda r: r['reuse']['after'].__setitem__('droppedEvents', 1))
        self.reject(lambda r: r['failureAndBackground'].__setitem__('history', []))

    def test_wrong_target_preroll_only_and_no_continuation_are_rejected(self):
        self.reject(lambda r: r['reuse']['result'].__setitem__('ptsMs', 99999))
        self.reject(lambda r: r['reuse']['result'].__setitem__('evidence', 'preroll_prepared_not_output'))
        self.reject(lambda r: r['reuse'].__setitem__('continuingPositionMs', 2000))
        self.reject(lambda r: r['reuse']['progressingFrame'].__setitem__('evidence', 'rendered_first_frame'))

    def test_stale_slot_and_l2_cannot_be_relabelled_l3(self):
        self.reject(lambda r: r['invalidatedStandby']['result'].__setitem__('path', 'l3_reuse'))
        self.reject(lambda r: r['fallback']['result'].__setitem__('level', 'l3_decoded_texture'))
        self.reject(lambda r: r['budgetReduction']['state'].__setitem__('playingIntent', True))
        self.reject(lambda r: r['nativeGuards'].__setitem__('thirdRejected', False))

    def test_secrets_and_unverified_acceptance_are_rejected(self):
        self.reject(lambda r: r['reuse']['result'].__setitem__('feedToken', 'private'))
        self.reject(lambda r: r.__setitem__('visibleFrameAcceptance', 'passed'))
        self.reject(lambda r: r.__setitem__('physicalDeviceAcceptance', True))
        self.reject(lambda r: r['portraitPage'].__setitem__('portrait', False))


if __name__ == '__main__':
    unittest.main()
