import copy
import json
from pathlib import Path
import unittest

from summarize_android_feed_report import summarize


class AndroidFeedReportTests(unittest.TestCase):
    def setUp(self):
        source = Path(__file__).resolve().parents[1] / 'docs/playback-engine-batch10-android-native-feed.json'
        self.report = json.loads(source.read_text())

    def reject(self, change):
        value = copy.deepcopy(self.report)
        change(value)
        with self.assertRaises((ValueError, KeyError, StopIteration)):
            summarize(value)

    def test_real_gesture_extension_must_be_complete_and_true(self):
        self.report['portraitPage'].update(swipedUpAndDown=True, textureMovesWithPage=True)
        self.assertTrue(summarize(self.report)['checksPassed'])
        self.report['portraitPage']['textureMovesWithPage'] = False
        with self.assertRaises(ValueError):
            summarize(self.report)

    def test_actual_report_retains_acceptance_limits(self):
        result = summarize(self.report)
        self.assertTrue(result['checksPassed'])
        self.assertEqual(result['maximumObservedPlayers'], 2)
        self.assertGreaterEqual(result['observedRetainedL3Takes'], 3)
        self.assertEqual(result['visibleFrameAcceptance'], 'not_evaluated')
        self.assertFalse(result['physicalDeviceAcceptance'])

    def test_changed_player_texture_or_surface_is_not_reuse(self):
        for key in ('playerId', 'textureId', 'surfaceGeneration', 'outputEpoch'):
            self.reject(lambda r: r['reuse']['result'].__setitem__(key, 99999))

    def test_renderer_cannot_borrow_metadata_pts(self):
        self.reject(lambda r: r['reuse']['result']['renderer'].__setitem__('ptsMs', 2000))
        self.reject(lambda r: r['reuse']['result'].__setitem__('ptsMs', 2000))
        self.reject(lambda r: r['reuse']['result']['metadata'].__setitem__('ptsMs', 99999))
        self.reject(lambda r: r['reuse']['result']['metadata'].__setitem__('evidence', 'texture_buffer_provided'))

    def test_audio_requires_focus_and_matching_attachment(self):
        self.reject(lambda r: r['reuse']['result'].__setitem__('focusHeld', False))
        self.reject(lambda r: r['reuse']['result']['attachment'].__setitem__('generation', 99999))
        def premature(r):
            event = [e for e in r['reuse']['after']['events'] if e['type'] == 'committed'][-1]
            event['attachment']['nativeUptimeMs'] = event['nativeUptimeMs'] + 1
        self.reject(premature)

    def test_extra_player_standby_sound_and_incomplete_history_are_rejected(self):
        self.reject(lambda r: r['reuse']['before']['players'].append(copy.deepcopy(r['reuse']['before']['players'][0])))
        def standby_sound(r):
            p = next(p for p in r['reuse']['before']['players'] if p['playerId'] != r['reuse']['before']['activePlayerId'])
            p['volume'] = 1
            p['playWhenReady'] = True
        self.reject(standby_sound)
        self.reject(lambda r: r['reuse']['after'].__setitem__('droppedEvents', 1))

    def test_focus_expiry_and_completion_cannot_be_omitted(self):
        self.reject(lambda r: r['focusLoss']['stillPaused'].__setitem__('playingIntent', True))
        self.reject(lambda r: r['focusLoss']['lost'].__setitem__('controlRevision', 0))
        self.reject(lambda r: r['accessExpiry'].__setitem__('stoppedDecodedPlayback', False))
        self.reject(lambda r: r['completion']['ended'].__setitem__('focusHeld', True))
        self.reject(lambda r: r['nativeGuards'].__setitem__('staleControlRejected', False))

    def test_cold_or_invalidated_slot_and_page_readiness_cannot_claim_l3(self):
        self.reject(lambda r: r['fallback']['result'].__setitem__('level', 'l3_renderer_surface'))
        self.reject(lambda r: r['invalidatedStandby']['result'].__setitem__('path', 'l3_reuse'))
        self.reject(lambda r: r['portraitDiagnostics'].__setitem__('events', []))
        self.reject(lambda r: r['pause']['result'].__setitem__('outcome', 'committed'))

    def test_secrets_and_unverified_visible_claims_are_rejected(self):
        self.reject(lambda r: r['reuse']['result'].__setitem__('feedToken', 'private'))
        self.reject(lambda r: r.__setitem__('visibleFrameAcceptance', 'passed'))
        self.reject(lambda r: r.__setitem__('physicalDeviceAcceptance', True))
        self.reject(lambda r: r['portraitPage'].__setitem__('portrait', False))


if __name__ == '__main__':
    unittest.main()
