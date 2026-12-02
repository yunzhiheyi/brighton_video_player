package dev.brighton.videoplayer

import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.Timeline
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.source.TrackGroupArray
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.LoadControl

internal enum class BrightonFeedBufferRole { SELECTED, STANDBY, HELD }

/** The selected video owns supply. Paused neighbours keep only a short window. */
@OptIn(UnstableApi::class)
internal class BrightonFeedLoadControl(
  private val delegate: LoadControl,
  private val role: () -> BrightonFeedBufferRole,
) : LoadControl {
  // Explicit forwarding is required: Kotlin delegation can inherit Java default
  // compatibility stubs instead of the modern Media3 callbacks.
  override fun onPrepared(playerId: PlayerId) = delegate.onPrepared(playerId)
  override fun onTracksSelected(parameters: LoadControl.Parameters, groups: TrackGroupArray,
    selections: Array<ExoTrackSelection?>) = delegate.onTracksSelected(parameters, groups, selections)
  override fun onStopped(playerId: PlayerId) = delegate.onStopped(playerId)
  override fun onReleased(playerId: PlayerId) = delegate.onReleased(playerId)
  override fun getAllocator(playerId: PlayerId) = delegate.getAllocator(playerId)
  override fun getBackBufferDurationUs(playerId: PlayerId) = delegate.getBackBufferDurationUs(playerId)
  override fun retainBackBufferFromKeyframe(playerId: PlayerId) = delegate.retainBackBufferFromKeyframe(playerId)
  override fun shouldStartPlayback(parameters: LoadControl.Parameters) = delegate.shouldStartPlayback(parameters)
  override fun shouldContinuePreloading(playerId: PlayerId, timeline: Timeline,
    period: MediaPeriodId, bufferedDurationUs: Long) = delegate.shouldContinuePreloading(playerId, timeline, period, bufferedDurationUs)

  override fun shouldContinueLoading(parameters: LoadControl.Parameters): Boolean {
    val allowed = when (role()) {
      BrightonFeedBufferRole.SELECTED -> true
      BrightonFeedBufferRole.STANDBY -> parameters.bufferedDurationUs < 1_000_000L
      BrightonFeedBufferRole.HELD -> false
    }
    return allowed && delegate.shouldContinueLoading(parameters)
  }
}
