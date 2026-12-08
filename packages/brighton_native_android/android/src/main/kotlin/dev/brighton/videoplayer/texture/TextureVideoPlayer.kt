// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package dev.brighton.videoplayer.texture

import android.content.Context
import androidx.annotation.OptIn
import androidx.annotation.RestrictTo
import androidx.annotation.VisibleForTesting
import androidx.media3.common.MediaItem
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import dev.brighton.videoplayer.BrightonFeedBufferRole
import dev.brighton.videoplayer.BrightonFeedLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import dev.brighton.videoplayer.ExoPlayerEventListener
import dev.brighton.videoplayer.VideoAsset
import dev.brighton.videoplayer.VideoPlayer
import dev.brighton.videoplayer.VideoPlayerCallbacks
import dev.brighton.videoplayer.VideoPlayerOptions
import io.flutter.view.TextureRegistry.SurfaceProducer
import kotlin.math.min

/**
 * A subclass of [VideoPlayer] that adds functionality related to texture view as a way of
 * displaying the video in the app.
 *
 * It manages the lifecycle of the texture and ensures that the video is properly displayed on the
 * texture.
 */
internal class TextureVideoPlayer
@OptIn(UnstableApi::class)
@VisibleForTesting
constructor(
    events: VideoPlayerCallbacks,
    surfaceProducer: SurfaceProducer,
    mediaItem: MediaItem,
    options: VideoPlayerOptions,
    exoPlayerProvider: () -> ExoPlayer
) :
    VideoPlayer(events, mediaItem, options, surfaceProducer, exoPlayerProvider),
    SurfaceProducer.Callback {
  // True when the ExoPlayer instance has a null surface.
  @Volatile var brightonBufferRole = BrightonFeedBufferRole.STANDBY
  private var needsSurface = true
  val brightonTextureID: Long get() = checkNotNull(surfaceProducer).id()
  var brightonSurface: android.view.Surface? = null
    private set
  fun brightonResetOutput() {
    val surface = checkNotNull(surfaceProducer).surface
    brightonSurface = surface
    needsSurface = surface == null
    exoPlayer.clearVideoSurface()
    brightonFeedOutput.surfaceChanged(surface)
    exoPlayer.setVideoSurface(surface)
  }
  fun brightonEnsureSurface() { onSurfaceAvailable() }
  fun brightonSurfaceValid() = brightonSurface?.isValid == true && !needsSurface &&
    checkNotNull(surfaceProducer).surface === brightonSurface

  // TODO: Migrate to stable API, see https://github.com/flutter/flutter/issues/147039.
  init {
    surfaceProducer.setCallback(this)

    val surface = surfaceProducer.surface
    brightonSurface = surface
    if (brightonFeedManaged) brightonFeedOutput.surfaceChanged(surface)
    this.exoPlayer.setVideoSurface(surface)
    needsSurface = surface == null
  }

  override fun createExoPlayerEventListener(
      exoPlayer: ExoPlayer,
      surfaceProducer: SurfaceProducer?
  ): ExoPlayerEventListener {
    requireNotNull(surfaceProducer) {
      ("surfaceProducer cannot be null to create an ExoPlayerEventListener for" +
          " TextureVideoPlayer.")
    }
    val surfaceProducerHandlesCropAndRotation = surfaceProducer.handlesCropAndRotation()
    return TextureExoPlayerEventListener(
        exoPlayer, videoPlayerEvents, surfaceProducerHandlesCropAndRotation)
  }

  @RestrictTo(RestrictTo.Scope.LIBRARY)
  override fun onSurfaceAvailable() {
    if (brightonDisposed) return
    // Re-fetch at binding boundaries; resizing can replace a producer Surface.
    val surface = checkNotNull(surfaceProducer).surface
    if (needsSurface || surface !== brightonSurface) {
      // TextureVideoPlayer must always set a surfaceProducer.
      brightonSurface = surface
      needsSurface = false
      if (brightonFeedManaged) { brightonFeedOutput.surfaceChanged(surface); brightonOnInvalidated?.invoke() }
      exoPlayer.setVideoSurface(surface)
    }
  }

  @RestrictTo(RestrictTo.Scope.LIBRARY)
  override fun onSurfaceCleanup() {
    if (brightonDisposed) return
    brightonSurface = null
    if (brightonFeedManaged) { brightonFeedOutput.surfaceChanged(null); brightonOnInvalidated?.invoke() }
    exoPlayer.setVideoSurface(null)
    needsSurface = true
  }

  override fun dispose() {
    if (brightonDisposed) return
    surfaceProducer?.setCallback(null)
    // Super must be called first to ensure the player is released before the surface.
    super.dispose()

    // TextureVideoPlayer must always set a surfaceProducer.
    checkNotNull(surfaceProducer)
    surfaceProducer.release()
  }

  companion object {
    /**
     * Creates a texture video player.
     *
     * @param context application context.
     * @param events event callbacks.
     * @param surfaceProducer produces a texture to render to.
     * @param asset asset to play.
     * @param options options for playback.
     * @return a video player instance.
     */
    // TODO: Migrate to stable API, see https://github.com/flutter/flutter/issues/147039.
    @OptIn(UnstableApi::class)
    fun create(
        context: Context,
        events: VideoPlayerCallbacks,
        surfaceProducer: SurfaceProducer,
        asset: VideoAsset,
        options: VideoPlayerOptions
    ): TextureVideoPlayer {
      var owner: TextureVideoPlayer? = null
      val result = TextureVideoPlayer(events, surfaceProducer, asset.mediaItem, options) {
        val builder =
            ExoPlayer.Builder(
                context,
                DefaultRenderersFactory(context).setEnableDecoderFallback(true))
        val backBufferDurationMs = options.backBufferDurationMs
        if (backBufferDurationMs != null) {
          require(backBufferDurationMs >= 0) { "backBufferDurationMs must be at least 0" }
          if (backBufferDurationMs > 0) {
            // Clamp the value to ensure it fits within the int range expected by
            // DefaultLoadControl.
            val backBufferInt = min(backBufferDurationMs, Int.MAX_VALUE.toLong()).toInt()
            val loadControl =
                DefaultLoadControl.Builder()
                    .setBackBuffer(backBufferInt, /* retainBackBufferFromKeyframe= */ true)
                    .build()
            builder.setLoadControl(loadControl)
          }
        }
        if (options.nativeFeed) {
          builder.setLoadControl(BrightonFeedLoadControl(DefaultLoadControl.Builder()
            .setBufferDurationsMs(1500, 5000, 250, 1000)
            .setTargetBufferBytes(2 * 1024 * 1024)
            // Start/seek promptly once a short target window is available;
            // keep a full second for depletion recovery and continue loading
            // toward the unchanged time window.
            // High-bitrate clips can fill 2 MiB before 500 ms is buffered.
            // Keep loading to the time minimum so rebuffering can complete.
            // The byte target remains soft; three players and the time window
            // still bound the Feed's loading policy.
            .setPrioritizeTimeOverSizeThresholds(true).build()) { owner?.brightonBufferRole ?: BrightonFeedBufferRole.STANDBY })
        }
        val mediaSourceFactory = asset.getMediaSourceFactory(context)
        if (options.nativeFeed && mediaSourceFactory is ProgressiveMediaSource.Factory) {
          // Re-check priority before another large block of a stale clip is read.
          mediaSourceFactory.setContinueLoadingCheckIntervalBytes(128 * 1024)
        }
        val trackSelector = DefaultTrackSelector(context)
        builder
            .setTrackSelector(trackSelector)
            .setMediaSourceFactory(mediaSourceFactory)
        builder.build()
      }
      owner = result
      return result
    }
  }
}
