// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation

#if os(iOS)
  import Flutter
#elseif os(macOS)
  import FlutterMacOS
#else
  #error("Unsupported platform.")
#endif

/// A subclass of VideoPlayer that adds functionality related to texture-based view as a way of
/// displaying the video in the app. It manages the CALayer associated with the Flutter view,
/// updates frames, and handles display link callbacks.
/// If you need to display a video using platform view, use VideoPlayer instead.
class TextureBasedVideoPlayer: VideoPlayer, FlutterTexture {

  let brightonFrameProbe = BrightonFrameProbe()
  let brightonPreparedTexture = BrightonPreparedTexture()
  private(set) var brightonTextureID: Int64 = -1

  @MainActor func brightonCapture(target: Int64) -> Bool {
    brightonPreparedTexture.lock.lock()
    defer { brightonPreparedTexture.lock.unlock() }
    if brightonPreparedTexture.ready(target: target) { return true }
    // Some MP4 edit lists start the video tens of milliseconds after audio.
    // Query inside the existing 200ms target tolerance, keeping the clock paused.
    for offset in [Int64(0), 100, 200] {
      var displayTime = CMTime.invalid
      let time = CMTime(value: target + offset, timescale: 1000)
      if pixelBufferSource.hasNewPixelBuffer(forItemTime: time),
        let buffer = pixelBufferSource.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime),
        brightonPreparedTexture.capture(buffer, ptsMs: displayTime.seconds * 1000, targetMs: target) { return true }
    }
    return false
  }

  @MainActor func brightonArmHandoff(generation: Int64, coldTarget: Int64? = nil) {
    if let coldTarget {
      if !brightonPreparedTexture.armPreparedCold(generation: generation, target: coldTarget) {
        brightonPreparedTexture.armCold(generation: generation, target: coldTarget)
      }
    }
    else { brightonPreparedTexture.arm(generation: generation) }
    expectFrame()
  }


  // The updater that drives callbacks to the engine to indicate that a new frame is ready.
  private let frameUpdater: FrameUpdater
  // The display link that drives frameUpdater.
  private var displayLink: DisplayLink?
  // The latest buffer obtained from video output. This is stored so that it can be returned from
  // copyPixelBuffer again if nothing new is available, since the engine has undefined behavior when
  // returning NULL.
  private var latestPixelBuffer: CVPixelBuffer?
  // The time that represents when the next frame displays.
  private var targetTime: CFTimeInterval = 0
  // Whether to enqueue textureFrameAvailable from copyPixelBuffer.
  private var selfRefresh = true
  // The time that represents the start of average frame duration measurement.
  private var startTime: CFTimeInterval = 0
  // The number of frames since the start of average frame duration measurement.
  private var framesCount: Int = 0
  // The latest frame duration since there was significant change.
  private var latestDuration: CFTimeInterval = 0
  // Whether a new frame needs to be provided to the engine regardless of the current play/pause state
  // (e.g., after a seek while paused). If true, the display link should continue to run until the next
  // frame is successfully provided.
  private var waitingForFrame = false
  // Cross-thread state synchronized via brightonPreparedTexture.lock so copyPixelBuffer()
  // on the Flutter raster thread never touches @MainActor properties or displayLink directly.
  private var lockedIsPlaying = false
  private var lockedDisplayLinkRunning = false
  private var lockedDisposed = false
  private var lockedLoggedFirstFrame = false
  private var lockedSeekGeneration: UInt64 = 0
  private var lockedSeekInFlight = false
  private var lockedSampledPtsMs: Double?
  private var lockedSampledSeekGeneration: UInt64 = 0

  /// The AVPlayerLayer used to display the video content.
  /// This is to fix 2 bugs: 1. blank video for encrypted video streams on iOS 16
  /// (https://github.com/flutter/flutter/issues/111457) and 2. swapped width and height for some
  /// video streams (not just iOS 16).  (https://github.com/flutter/flutter/issues/109116). An
  /// invisible AVPlayerLayer is used to overwrite the protection of pixel buffers in those streams
  /// for issue #1, and restore the correct width and height for issue #2.
  private(set) var playerLayer: AVPlayerLayer?

  /// Initializes a new instance of TextureBasedVideoPlayer with the given player item,
  /// frame updater, display link, AV factory, and view provider.
  init(
    playerItem: WrappedAVPlayerItem,
    frameUpdater: FrameUpdater,
    displayLink: DisplayLink,
    avFactory: WrappedAVObjectFactory,
    viewProvider: ViewProvider,
    initialStartPositionMs: Int64? = nil,
    isLoopbackProxy: Bool = false
  ) {
    self.frameUpdater = frameUpdater
    self.displayLink = displayLink
    self.frameUpdater.displayLink = displayLink
    super.init(
      playerItem: playerItem,
      avFactory: avFactory,
      viewProvider: viewProvider,
      initialStartPositionMs: initialStartPositionMs,
      isLoopbackProxy: isLoopbackProxy
    )

    // This is to fix 2 bugs: 1. blank video for encrypted video streams on iOS 16
    // (https://github.com/flutter/flutter/issues/111457) and 2. swapped width and height for some
    // video streams (not just iOS 16).  (https://github.com/flutter/flutter/issues/109116). An
    // invisible AVPlayerLayer is used to overwrite the protection of pixel buffers in those streams
    // for issue #1, and restore the correct width and height for issue #2.
    let layer = AVPlayerLayer(player: player)
    #if os(iOS)
      let flutterLayer = viewProvider.viewController?.view.layer
    #else
      let flutterLayer = viewProvider.view?.layer
    #endif
    playerLayer = layer
    flutterLayer?.addSublayer(layer)
    #if os(iOS)
      self.frameUpdater.onDisplayLinkFired = { [weak self] in
        if Thread.isMainThread {
          MainActor.assumeIsolated {
            self?.probeFirstFrameIfArmed()
          }
        }
      }
    #endif
  }

  /// Sets the texture Identifier for the frame updater. This method should be called once the texture
  /// identifier is obtained from the texture registry.
  func setTextureIdentifier(_ textureIdentifier: Int64) {
    frameUpdater.textureIdentifier = textureIdentifier
    brightonTextureID = textureIdentifier

    // Ensure that the first frame is drawn once available, even if the video isn't played, since
    // the engine is now expecting the texture to be populated.
    expectFrame()
  }

  @MainActor private func syncDisplayLinkRunning() {
    brightonPreparedTexture.lock.lock()
    let shouldRun = !lockedDisposed && lockedDisplayLinkRunning
    brightonPreparedTexture.lock.unlock()
    displayLink?.running = shouldRun
  }

  /// Ensures that the frame updater runs until a frame is rendered, regardless of play/pause state.
  func expectFrame() {
    brightonPreparedTexture.lock.lock()
    waitingForFrame = true
    if !lockedDisposed {
      lockedDisplayLinkRunning = true
    }
    let shouldRun = !lockedDisposed
    brightonPreparedTexture.lock.unlock()
    displayLink?.running = shouldRun
  }

  // MARK: Overrides

  @MainActor override func updatePlayingState() {
    super.updatePlayingState()
    // If the texture is still waiting for an expected frame, the display link needs to keep
    // running until it arrives regardless of the play/pause state.
    brightonPreparedTexture.lock.lock()
    lockedIsPlaying = isPlaying
    let shouldRun = !lockedDisposed && (isPlaying || waitingForFrame)
    lockedDisplayLinkRunning = shouldRun
    brightonPreparedTexture.lock.unlock()
    displayLink?.running = shouldRun
  }

  @MainActor override func seek(to position: Int64) async throws {
    let previousCMTime = player.currentTime()
    try await super.seek(to: position)
    if self.player.currentTime() != previousCMTime {
      // Ensure that a frame is drawn once available, even if currently paused. In theory a
      // race is possible here where the new frame has already drawn by the time this code
      // runs, and the display link stays on indefinitely, but that should be relatively
      // harmless. This must use the display link rather than just informing the engine that a
      // new frame is available because the seek completing doesn't guarantee that the pixel
      // buffer is already available.
      self.expectFrame()
    }
  }

  @MainActor func beginSampledFrameSeek(generation: UInt64) {
    brightonPreparedTexture.lock.lock()
    lockedSeekGeneration = generation
    lockedSeekInFlight = true
    lockedSampledPtsMs = nil
    brightonPreparedTexture.lock.unlock()
  }

  @MainActor func endSampledFrameSeek(generation: UInt64) {
    brightonPreparedTexture.lock.lock()
    if lockedSeekGeneration == generation {
      lockedSeekInFlight = false
    }
    brightonPreparedTexture.lock.unlock()
  }

  /// Replays a previously sampled real pixel buffer to the armed frame probe
  /// only for iOS loopback mid-video resumes with an explicit non-zero target,
  /// when the buffer belongs to this player instance, no seek is in flight,
  /// it matches the current seek generation, and its PTS matches target.
  @MainActor func replayVerifiedSampledFrameIfMatching(targetMs: Double?) {
    #if os(iOS)
      guard !brightonFeedManaged, isLoopbackProxy,
        (initialStartPositionMs ?? 0) > 0,
        let targetMs, targetMs.isFinite, targetMs > 0 else { return }
      brightonPreparedTexture.lock.lock()
      let hasBuffer = !lockedDisposed && !lockedSeekInFlight && latestPixelBuffer != nil
      let sampledPts = lockedSampledPtsMs
      let matchesSeekGen = lockedSampledSeekGeneration == lockedSeekGeneration
      brightonPreparedTexture.lock.unlock()
      guard hasBuffer, matchesSeekGen, let sampledPts else { return }
      let ticket = brightonFrameProbe.currentTicket()
      if brightonFrameProbe.record(ptsMs: sampledPts, ticket: ticket) {
        logFrameEvidenceStage("frameEvidenceReplay", ptsMs: sampledPts)
      }
    #endif
  }

  /// Samples the first real decoded pixel buffer directly from
  /// `AVPlayerItemVideoOutput` on display-link ticks for an armed iOS loopback
  /// mid-video resume while Flutter still holds the texture at `opacity: 0`.
  /// Avoids waiting up to 500ms for Dart's position poll once AVPlayer starts
  /// decoding, and caches the verified buffer in `latestPixelBuffer` so the
  /// reveal frame renders immediately.
  @MainActor func probeFirstFrameIfArmed() {
    #if os(iOS)
      guard !brightonFeedManaged, isLoopbackProxy,
        let startMs = initialStartPositionMs, startMs > 0 else { return }
      guard let ticket = brightonFrameProbe.currentTicket() else { return }
      brightonPreparedTexture.lock.lock()
      let shouldProbe = brightonShouldProbeArmedFirstFrame(
        isFeedManaged: brightonFeedManaged,
        isLoopbackProxy: isLoopbackProxy,
        hasInitialStartPosition: startMs > 0,
        isDisposed: lockedDisposed,
        isSeekInFlight: lockedSeekInFlight,
        hasLoggedFirstFrame: lockedLoggedFirstFrame,
        isPlaying: lockedIsPlaying,
        hasArmedTicket: true
      )
      guard shouldProbe else {
        brightonPreparedTexture.lock.unlock()
        return
      }
      let itemTime = pixelBufferSource.itemTime(forHostTime: CACurrentMediaTime())
      guard itemTime.isValid, pixelBufferSource.hasNewPixelBuffer(forItemTime: itemTime) else {
        brightonPreparedTexture.lock.unlock()
        return
      }
      var displayTime = CMTime.invalid
      guard let buffer = pixelBufferSource.copyPixelBuffer(
        forItemTime: itemTime,
        itemTimeForDisplay: &displayTime
      ) else {
        brightonPreparedTexture.lock.unlock()
        return
      }
      let ptsMs = CMTimeGetSeconds(displayTime) * 1000
      let seekGen = lockedSeekGeneration
      brightonPreparedTexture.lock.unlock()

      guard ptsMs.isFinite, ptsMs >= 0 else { return }
      let recorded = brightonFrameProbe.record(ptsMs: ptsMs, ticket: ticket)
      guard recorded else { return }

      brightonPreparedTexture.lock.lock()
      let stillValid = !lockedDisposed && !lockedSeekInFlight && lockedSeekGeneration == seekGen
      if stillValid {
        latestPixelBuffer = buffer
        lockedSampledPtsMs = ptsMs
        lockedSampledSeekGeneration = seekGen
        lockedLoggedFirstFrame = true
        waitingForFrame = false
        brightonPreparedTexture.observeCold(buffer, ptsMs: ptsMs)
      }
      brightonPreparedTexture.lock.unlock()
      guard stillValid else { return }
      markFirstTextureFrame(ptsMs: ptsMs)
      logFrameEvidenceStage("frameEvidenceProbed", ptsMs: ptsMs)
      frameUpdater.registry?.textureFrameAvailable(frameUpdater.textureIdentifier)
    #endif
  }

  @MainActor override func dispose() {
    frameUpdater.onDisplayLinkFired = nil
    brightonPreparedTexture.lock.lock()
    lockedDisposed = true
    lockedIsPlaying = false
    lockedDisplayLinkRunning = false
    lockedLoggedFirstFrame = true
    lockedSeekInFlight = false
    lockedSampledPtsMs = nil
    waitingForFrame = false
    latestPixelBuffer = nil
    brightonPreparedTexture.lock.unlock()

    brightonPreparedTexture.invalidate()
    brightonFrameProbe.disarm(through: Int64.max)
    super.dispose()

    playerLayer?.removeFromSuperlayer()

    displayLink?.running = false
    displayLink = nil
  }

  // MARK: FlutterTexture

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    brightonPreparedTexture.lock.lock()
    defer { brightonPreparedTexture.lock.unlock() }
    if lockedDisposed { return nil }
    if let prepared = brightonPreparedTexture.provide() {
      latestPixelBuffer = prepared
      lockedSampledPtsMs = nil
      waitingForFrame = false
      if !lockedIsPlaying && lockedDisplayLinkRunning {
        lockedDisplayLinkRunning = false
        Task { @MainActor [weak self] in
          self?.syncDisplayLinkRunning()
        }
      }
      return Unmanaged.passRetained(prepared)
    }

    // Freeze ownership at callback entry. A later main-thread arm must not
    // relabel a buffer sampled by an already-running raster callback.
    let evidenceTicket = brightonFrameProbe.currentTicket()
    // If the difference between target time and current time is longer than this fraction of frame
    // duration then reset target time.
    let resetThreshold = 0.5

    // Ensure video sampling at regular intervals. This function is not called at exact time intervals
    // so CACurrentMediaTime returns irregular timestamps which causes missed video frames. The range
    // outside of which targetTime is reset should be narrow enough to make possible lag as small as
    // possible and at the same time wide enough to avoid too frequent resets which would lead to
    // irregular sampling.
    // TODO: Ideally there would be a targetTimestamp of display link used by the flutter engine.
    // https://github.com/flutter/flutter/issues/159087
    let currentTime = CACurrentMediaTime()
    let duration = frameUpdater.frameDuration
    if abs(targetTime - currentTime) > duration * resetThreshold {
      targetTime = currentTime
    }
    targetTime += duration

    var buffer: CVPixelBuffer?
    let outputItemTime = pixelBufferSource.itemTime(forHostTime: targetTime)
    if pixelBufferSource.hasNewPixelBuffer(forItemTime: outputItemTime) {
      var displayTime = CMTime.invalid
      buffer = pixelBufferSource.copyPixelBuffer(
        forItemTime: outputItemTime,
        itemTimeForDisplay: &displayTime)
      if let buffer {
        latestPixelBuffer = buffer
        let ptsMs = CMTimeGetSeconds(displayTime) * 1000
        if !lockedSeekInFlight && ptsMs.isFinite && ptsMs >= 0 {
          lockedSampledPtsMs = ptsMs
          lockedSampledSeekGeneration = lockedSeekGeneration
        } else {
          lockedSampledPtsMs = nil
        }
        if !lockedLoggedFirstFrame {
          lockedLoggedFirstFrame = true
          Task { @MainActor [weak self] in
            self?.markFirstTextureFrame(ptsMs: ptsMs)
          }
        }
        brightonPreparedTexture.observeCold(buffer, ptsMs: ptsMs)
        if brightonFrameProbe.record(ptsMs: ptsMs, ticket: evidenceTicket) {
          Task { @MainActor [weak self] in
            self?.logFrameEvidenceStage("frameEvidenceLive", ptsMs: ptsMs)
          }
        }
      }
    }

    var shouldSyncDisplayLink = false
    if waitingForFrame && buffer != nil {
      waitingForFrame = false
      // If the display link was only running temporarily to pick up a new frame while the video was
      // paused, stop it again.
      if !lockedIsPlaying && lockedDisplayLinkRunning {
        lockedDisplayLinkRunning = false
        shouldSyncDisplayLink = true
      }
    }

    // Calling textureFrameAvailable only from within displayLinkFired would require a non-trivial
    // solution to minimize missed video frames due to race between displayLinkFired, copyPixelBuffer
    // and place where is _textureFrameAvailable reset to false in the flutter engine.
    // TODO: Ideally FlutterTexture would support mode of operation where the copyPixelBuffer is
    // called always or some other alternative, instead of on demand by calling textureFrameAvailable.
    // https://github.com/flutter/flutter/issues/159162
    if lockedDisplayLinkRunning && selfRefresh {
      // The number of frames over which to measure average frame duration.
      let windowSize = 10
      // If measured average frame duration is shorter than this fraction of frame duration obtained
      // from display link then rely solely on refreshes from display link.
      let durationThreshold = 0.5
      // If duration changes by this fraction or more then reset average frame duration measurement.
      let resetFraction = 0.01

      if abs(duration - latestDuration) >= latestDuration * resetFraction {
        startTime = currentTime
        framesCount = 0
        latestDuration = duration
      }
      if framesCount == windowSize {
        let averageDuration = (currentTime - startTime) / Double(windowSize)
        if averageDuration < duration * durationThreshold {
          NSLog(
            "Warning: measured average duration between frames is unexpectedly short (%f/%f), "
              + "please report this to https://github.com/flutter/flutter/issues.",
            averageDuration, duration)
          selfRefresh = false
        }
        startTime = currentTime
        framesCount = 0
      }
      framesCount += 1

      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        frameUpdater.registry?.textureFrameAvailable(
          frameUpdater.textureIdentifier)
      }
    }

    if shouldSyncDisplayLink {
      Task { @MainActor [weak self] in
        self?.syncDisplayLinkRunning()
      }
    }

    if let buffer = latestPixelBuffer {
      // Add a retain for the engine, since the engine expects an owning reference.
      return Unmanaged.passRetained(buffer)
    }
    return nil
  }

  /// Called when the texture is unregistered.
  /// This method is used to clean up resources associated with the texture.
  func onTextureUnregistered(_ texture: any FlutterTexture) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if !disposed {
        dispose()
      }
    }
  }

}

/// Returns true only when an iOS loopback mid-video resume has an armed frame
/// probe and is actively playing without having observed its first texture
/// frame yet.
func brightonShouldProbeArmedFirstFrame(
  isFeedManaged: Bool,
  isLoopbackProxy: Bool,
  hasInitialStartPosition: Bool,
  isDisposed: Bool,
  isSeekInFlight: Bool,
  hasLoggedFirstFrame: Bool,
  isPlaying: Bool,
  hasArmedTicket: Bool
) -> Bool {
  !isFeedManaged &&
    isLoopbackProxy &&
    hasInitialStartPosition &&
    !isDisposed &&
    !isSeekInFlight &&
    !hasLoggedFirstFrame &&
    isPlaying &&
    hasArmedTicket
}
