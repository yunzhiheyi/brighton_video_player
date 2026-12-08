// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation
import CoreMedia

#if os(iOS)
  import Flutter
#elseif os(macOS)
  import FlutterMacOS
#else
  #error("Unsupported platform.")
#endif

// Forwarding bridge to handle Pigeon callbacks without preventing VideoPlayer from
// being annotated as @MainActor. Synchronous methods use assumeIsolated since they
// are guaranteed to be called on the main thread, and async methods rely on the `await`
// moving to the correct thread if the call to this bridge jumped off of main.
// TODO(stuartmorgan): Remove this once https://github.com/flutter/flutter/issues/194655
// is fixed, by making VideoPlayerInstanceApi a @MainActor protocol and returning to
// having VideoPlayer conform to it.
class VideoPlayerInstanceBridge: VideoPlayerInstanceApi {
  private weak var player: VideoPlayer?

  init(player: VideoPlayer) {
    self.player = player
  }

  func setLooping(_ looping: Bool) throws {
    MainActor.assumeIsolated {
      player?.setLooping(looping)
    }
  }

  func setVolume(_ volume: Double) throws {
    MainActor.assumeIsolated {
      player?.setVolume(volume)
    }
  }

  func setPlaybackSpeed(_ speed: Double) throws {
    MainActor.assumeIsolated {
      player?.setPlaybackSpeed(speed)
    }
  }

  func play() throws {
    MainActor.assumeIsolated {
      player?.play()
    }
  }

  func getPosition() throws -> Int64 {
    MainActor.assumeIsolated {
      return player?.getPosition() ?? 0
    }
  }

  func seek(to position: Int64) async throws {
    try await player?.seek(to: position)
  }

  func pause() throws {
    MainActor.assumeIsolated {
      player?.pause()
    }
  }

  func dispose() throws {
    MainActor.assumeIsolated {
      player?.dispose()
    }
  }

  func getAudioTracks() async throws -> [MediaSelectionAudioTrackData] {
    return try await player?.getAudioTracks() ?? []
  }

  func selectAudioTrack(atIndex trackIndex: Int64) async throws {
    try await player?.selectAudioTrack(atIndex: trackIndex)
  }

  func getVideoTracks() async throws -> NativeVideoTrackData {
    return try await player?.getVideoTracks() ?? NativeVideoTrackData()
  }

  func selectVideoTrack(withBitrate bitrate: Int64) throws {
    MainActor.assumeIsolated {
      player?.selectVideoTrack(withBitrate: bitrate)
    }
  }

  func setPreventsDisplaySleepDuringVideoPlayback(_ preventsDisplaySleepDuringVideoPlayback: Bool)
    throws
  {
    MainActor.assumeIsolated {
      player?.setPreventsDisplaySleepDuringVideoPlayback(preventsDisplaySleepDuringVideoPlayback)
    }
  }

}

/// VideoPlayer manages video playback using AVPlayer.
/// It provides methods for controlling playback, adjusting volume, and handling seeking.
/// This class contains all functionalities needed to manage video playback in platform views and is
/// typically used alongside NativeVideoViewFactory. If you need to display a video using a
/// texture, use TextureBasedVideoPlayer instead.
// TODO(stuartmorgan): Consider moving TextureBasedVideoPlayer's FlutterTexture implementation
// to a small bridge object to avoid the need to inherit from NSObject here.
// TODO(stuartmorgan): Add VideoPlayerInstanceApi conformance here once it has actor
// annotations. See TODO on VideoPlayerInstanceBridge above.
@MainActor
class VideoPlayer: NSObject {
  /// The AVPlayer instance used for video playback.
  let player: AVPlayer
  var brightonResourceLoader: BrightonAssetLoader?
  var brightonPrerollDriver: BrightonPrerollDriver?
  var brightonFeedManaged = false
  var brightonSeekWillBegin: (() -> Void)?
  var brightonSeekDidEnd: (() -> Void)?
  private var brightonFeedMayPlay = false
  private(set) var brightonFeedBufferingSince: TimeInterval?
  private(set) var brightonFeedBufferFailed = false

  func brightonFailFeedBuffering() {
    brightonFeedBufferFailed = true
    brightonFeedOutput(playing: false, audible: false)
    eventListener?.videoPlayerDidError(withMessage: "Video buffer recovery timed out")
  }

  func brightonSetFeedBuffering(_ buffering: Bool) {
    guard buffering != (brightonFeedBufferingSince != nil) else { return }
    brightonFeedBufferingSince = buffering ? ProcessInfo.processInfo.systemUptime : nil
    updatePlayingState()
    if buffering { eventListener?.videoPlayerDidStartBuffering() }
    else { eventListener?.videoPlayerDidEndBuffering() }
  }

  /// Only the native Feed coordinator can grant playback/audio ownership.
  func brightonFeedOutput(playing: Bool, audible: Bool) {
    brightonFeedMayPlay = playing && !brightonFeedBufferFailed
    if !brightonFeedMayPlay { brightonSetFeedBuffering(false) }
    player.isMuted = !audible || brightonFeedBufferFailed
    player.volume = audible && !brightonFeedBufferFailed ? 1 : 0
    if brightonFeedMayPlay { play() } else { pause() }
  }
  func brightonInvalidatePrepared() {
    (self as? TextureBasedVideoPlayer)?.brightonPreparedTexture.invalidate()
  }

  /// The VideoPlayerInstanceApi implementation that forwards calls to this object.
  private(set) var hostApiBridge: VideoPlayerInstanceBridge!
  /// Indicates whether the video player has been disposed.
  private(set) var disposed = false
  /// Indicates whether the video player is set to loop.
  private(set) var isLooping = false
  /// Indicates whether the video player is currently playing.
  private(set) var isPlaying = false
  /// The event listener to report video events to.
  private(set) var eventListener: VideoEventListener?
  /// A block that will be called when dispose is called.
  var onDisposed: (() -> Void)?

  /// The pixel buffer source associated with this video player.
  let pixelBufferSource: PixelBufferSource
  /// The view provider, to obtain view information from.
  let viewProvider: ViewProvider
  /// The preferred transform for the video. It can be used to handle the rotation of the video.
  private var preferredTransform: CGAffineTransform = .identity
  private var textureRotationCorrection: Int64 = 0
  private var texturePresentationSize: CGSize?
  private var outputConfiguration: Task<Void, Never>?
  private static var nextBrightonTimingId: Int64 = 1
  private let brightonTimingId: Int64
  private let brightonInitTimingLogEnabled: Bool
  private let brightonInitStarted = ProcessInfo.processInfo.systemUptime
  private(set) var brightonInitializationTiming: [String: Double] = [:]
  private func brightonElapsedMs() -> Double {
    (ProcessInfo.processInfo.systemUptime - brightonInitStarted) * 1000
  }
  private func brightonLogInitStage(_ stage: String, elapsedMs: Double? = nil, detail: String? = nil) {
    guard brightonInitTimingLogEnabled else { return }
    let t = elapsedMs ?? brightonElapsedMs()
    let target = initialStartPositionMs.map(String.init) ?? "none"
    let suffix = (detail?.isEmpty == false) ? " " + detail! : ""
    NSLog(
      "[BrightonInitTiming] p=%lld targetMs=%@ stage=%@ t=%.1fms%@",
      brightonTimingId, target, stage, t, suffix)
  }
  private func markInitialization(_ key: String, stage: String? = nil, detail: String? = nil) {
    if !disposed && brightonInitializationTiming[key] == nil {
      let elapsed = brightonElapsedMs()
      brightonInitializationTiming[key] = elapsed
      if let stage {
        brightonLogInitStage(stage, elapsedMs: elapsed, detail: detail)
      }
    }
  }
  func markInitializationEventDelivered(queued: Bool) {
    markInitialization("initEventDeliveredMs", stage: "flutterEventDelivered", detail: "queued=\(queued ? 1 : 0)")
  }
  func markFirstTextureFrame(ptsMs: Double) {
    hasObservedFirstTextureFrame = true
    let restoredCap = markPlaybackAdvancedIfNeeded()
    let ptsText = ptsMs.isFinite ? String(Int64(ptsMs.rounded())) : "nan"
    markInitialization(
      "initFirstFrameMs",
      stage: "firstFrame",
      detail:
        "ptsMs=\(ptsText) curMs=\(getPosition()) tcs=\(brightonTimeControlSummary()) fwdBufCapRestored=\(restoredCap ? 1 : 0)"
    )
  }
  @discardableResult
  private func markPlaybackAdvancedIfNeeded() -> Bool {
    guard !disposed, let startMs = initialStartPositionMs, startMs > 0 else {
      return false
    }
    guard isPlaying, player.timeControlStatus == .playing else {
      return false
    }
    let curMs = convertCMTimeToMillis(player.currentTime())
    let advanced = (curMs >= startMs + 100) || (curMs >= 0 && curMs + 1000 < startMs)
    guard advanced else { return false }
    hasObservedPlaybackAdvance = true
    initialStartSeekEndedEmpty = false
    cancelEmptyBufferStallRecovery()
    let restored = restorePreFirstFrameForwardBufferCapIfNeeded()
    if restored {
      brightonLogInitStage(
        "fwdBufCapRestored",
        detail: "curMs=\(curMs) tcs=\(brightonTimeControlSummary())"
      )
    }
    return restored
  }
  func logFrameEvidenceStage(_ stage: String, ptsMs: Double) {
    let ptsText = ptsMs.isFinite ? String(Int64(ptsMs.rounded())) : "nan"
    brightonLogInitStage(
      stage,
      detail: "ptsMs=\(ptsText) curMs=\(getPosition()) tcs=\(brightonTimeControlSummary())"
    )
  }
  /// The target playback speed requested by the plugin client.
  private var targetPlaybackSpeed: Double?
  /// Indicates whether an "initialized" message has been sent to the current Flutter event listener.
  ///
  /// The video player sends an "initialized" message to the event listener when its underlying
  /// AVPlayerItem is ready to play and the event listener is set to a non-nil value, whichever occurs
  /// last.
  ///
  /// This flag is set to true when the "initialized" message is first sent, and is never set to
  /// false again.
  private var isInitialized = false
  private var isReportingInitialization = false
  private var isSeeking = false
  private(set) var seekGeneration: UInt64 = 0
  private var reportedBuffering: Bool?
  private var lastPlayImmediatelyUptime: TimeInterval = 0
  let initialStartPositionMs: Int64?
  let isLoopbackProxy: Bool
  private var forwardBufferCapApplied = false
  private var initialStartSeekEndedEmpty = false
  private var hasObservedFirstTextureFrame = false
  private var hasObservedPlaybackAdvance = false
  private var emptyBufferStallRecoveryTask: Task<Void, Never>?
  private var emptyBufferStallRecoveryGeneration: UInt64 = 0
  private var emptyBufferStallRecoveryUsed = false
  private var brightonTcsLogCount = 0
  private var brightonLastLoggedTcsKey: String?
  private var brightonBufLogCount = 0
  private var brightonLastLoggedBufKey: String?

  private var keyValueObservations: [NSKeyValueObservation] = []
  private var playToEndObserver: NSObjectProtocol?
  private var playbackStalledObserver: NSObjectProtocol?
  private var errorLogEntryObserver: NSObjectProtocol?

  /// Initializes a new instance of VideoPlayer with the given AVPlayerItem, AV factory, and view
  /// provider.
  init(
    playerItem: WrappedAVPlayerItem,
    avFactory: WrappedAVObjectFactory,
    viewProvider: ViewProvider,
    initialStartPositionMs: Int64? = nil,
    isLoopbackProxy: Bool = false
  ) {
    self.brightonTimingId = VideoPlayer.nextBrightonTimingId
    VideoPlayer.nextBrightonTimingId += 1
    self.brightonInitTimingLogEnabled = brightonIsInitTimingLogEnabled()
    self.viewProvider = viewProvider
    self.initialStartPositionMs = initialStartPositionMs
    self.isLoopbackProxy = isLoopbackProxy

    let asset = playerItem.asset

    player = avFactory.player(with: playerItem)
    player.actionAtItemEnd = .none

    #if os(iOS)
      // Allow the video to follow an AirPlay route to an external device.
      //
      // allowsExternalPlayback already defaults to YES, but
      // usesExternalPlaybackWhileExternalScreenIsActive defaults to NO, so the
      // player deliberately keeps the picture on the device whenever an external
      // screen is active. The result is that selecting an AirPlay route changes the
      // audio route while the video stays on the phone and the TV only receives a
      // mirrored copy of the screen.
      //
      // Verified on an Apple TV: with both set, the receiver plays the stream
      // itself and the local surface is released.
      player.allowsExternalPlayback = true
      player.usesExternalPlaybackWhileExternalScreenIsActive = true
    #endif

    // Configure output. AVVideoColorPropertiesKey must be declared on the output settings (not on
    // pixel buffer attributes, where AVFoundation silently ignores it) so that HDR sources are
    // tone-mapped to BT.709 SDR for the Flutter texture.
    // See https://github.com/flutter/flutter/issues/91241
    #if os(iOS)
      // Prefer bi-planar NV12 (420v) on iOS for zero-copy Metal/Impeller sampling
      // (~62% less pixel buffer memory bandwidth than 32BGRA) while preserving BT.709 tone-mapping.
      let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    #else
      let pixelFormat = kCVPixelFormatType_32BGRA
    #endif
    let outputSettings: [String: Any] = [
      AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
      ],
      kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: pixelFormat),
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
    pixelBufferSource = avFactory.videoOutput(outputSettings: outputSettings)

    super.init()
    brightonLogInitStage("created", elapsedMs: 0)

    hostApiBridge = VideoPlayerInstanceBridge(player: self)

    outputConfiguration = Task { @MainActor [weak self] in
      defer {
        if let self {
          self.markInitialization(
            "initMetadataMs",
            stage: "metadata",
            detail: "rot=\(self.textureRotationCorrection)"
          )
        }
      }
      do {
        let tracks = try await asset.load(.tracks, isolation: #isolation)
        let videoTracks = tracks.filter { $0.mediaType == .video }
        if !videoTracks.isEmpty {
          let videoTrack = videoTracks[0]
          let transform = try await videoTrack.load(.preferredTransform)
          guard let self = self else { return }
          if self.disposed { return }
          // Rotate the video by using a videoComposition and the preferredTransform
          self.preferredTransform = standardizedTrackTransform(
            transform: transform, size: try await videoTrack.load(.naturalSize))
          // Orthogonal texture orientation belongs in Flutter's RotatedBox.
          // Avoid an extra AV video-composition pipeline for these tracks.
          if self is TextureBasedVideoPlayer,
            let rotation = brightonTextureRotation(self.preferredTransform) {
            let size = try await videoTrack.load(.naturalSize)
            self.textureRotationCorrection = rotation
            if size.width > 0 && size.height > 0 {
              self.texturePresentationSize = rotation == 90 || rotation == 270
                ? CGSize(width: size.height, height: size.width) : size
            }
            return
          }
          // Do not use video composition when it is not needed.
          if self.preferredTransform.isIdentity || self.disposed { return }
          // Note:
          // https://developer.apple.com/documentation/avfoundation/avplayeritem/1388818-videocomposition
          // Video composition can only be used with file-based media and is not supported for
          // use with media served using HTTP Live Streaming.
          let composition = try await self.createVideoComposition(
            transform: self.preferredTransform, asset: asset, videoTrack: videoTrack)
          if self.disposed { return }
          playerItem.videoComposition = composition
        }
      } catch {
        NSLog("Error loading tracks: %@", error.localizedDescription)
      }
    }
  }

  deinit {
    if let playToEndObserver {
      NotificationCenter.default.removeObserver(playToEndObserver)
    }
    if let playbackStalledObserver {
      NotificationCenter.default.removeObserver(playbackStalledObserver)
    }
    if let errorLogEntryObserver {
      NotificationCenter.default.removeObserver(errorLogEntryObserver)
    }
  }

  func setEventListener(_ eventListener: VideoEventListener) async {
    self.eventListener = eventListener
    markInitialization(
      "initListenerMs",
      stage: "listener",
      detail: "itemStatus=\(brightonItemStatusSummary(player.currentItem))"
    )
    // The first time an event listener is set, set up video event listeners to relay status changes
    // changes to the event listener.
    if keyValueObservations.isEmpty && !disposed,
      let item = player.currentItem
    {
      // Return the native handle without awaiting track/duration/output setup.
      // Dart must be able to dispose a superseded, still-initializing player.
      // EventBridge queues initialization until Dart subscribes to its stream.
      Task { @MainActor [weak self] in
        await self?.reportStatus(playerItem: item)
      }
      // Set up all necessary observers to report video events.
      // In theory these callbacks should all be on the main thread, so could use
      // MainActor.assumeIsolated instead, but for now use Tasks in case they
      // are on an unexpected thread.
      keyValueObservations.append(
        item.observe(
          \.loadedTimeRanges,
          options: [.new]
        ) { [weak self] object, _ in
          Task { @MainActor in
            guard let self = self, !self.disposed, self.player.currentItem === object else { return }
            let values = object.loadedTimeRanges.map { rangeValue in
              let range = rangeValue.timeRangeValue
              return PlatformDurationRange(
                startMilliseconds: self.convertCMTimeToMillis(range.start),
                durationMilliseconds: self.convertCMTimeToMillis(range.duration),
              )
            }
            self.eventListener?.videoPlayerDidUpdateBufferRegions(values)
            _ = self.markPlaybackAdvancedIfNeeded()
            self.brightonLogBufferChangeIfEnabled(for: object)
            self.maybeResumeFromMinimizeStallsIfBuffered(for: object)
            self.updateEmptyBufferStallRecovery(for: object)
          }
        }
      )
      keyValueObservations.append(
        item.observe(
          \.isPlaybackLikelyToKeepUp,
          options: [.new]
        ) { [weak self] object, _ in
          Task { @MainActor in
            guard let self = self, !self.disposed, self.player.currentItem === object else { return }
            self.updatePlayingState()
            if self.brightonFeedManaged {
              if object.isPlaybackLikelyToKeepUp && self.brightonFeedBufferingSince == nil {
                self.eventListener?.videoPlayerDidEndBuffering()
              } else {
                self.eventListener?.videoPlayerDidStartBuffering()
              }
            } else {
              self.syncBufferingState(for: object)
              self.maybeResumeFromMinimizeStallsIfBuffered(for: object)
            }
          }
        }
      )
      keyValueObservations.append(
        item.observe(
          \.isPlaybackBufferEmpty,
          options: [.new]
        ) { [weak self] object, _ in
          Task { @MainActor in
            guard let self, !self.disposed, !self.brightonFeedManaged,
              self.player.currentItem === object else { return }
            self.syncBufferingState(for: object)
            self.maybeResumeFromMinimizeStallsIfBuffered(for: object)
            self.updateEmptyBufferStallRecovery(for: object)
          }
        }
      )
      keyValueObservations.append(
        item.observe(
          \.status,
          options: [.new]
        ) { [weak self] object, _ in
          Task { @MainActor in
            await self?.reportStatus(playerItem: object as AVPlayerItem)
          }
        }
      )
      keyValueObservations.append(
        player.observe(
          \.timeControlStatus,
          options: [.new]
        ) { [weak self] object, _ in
          Task { @MainActor in
            guard let self, !self.disposed else { return }
            if object.timeControlStatus == .playing {
              self.lastPlayImmediatelyUptime = 0
              self.cancelEmptyBufferStallRecovery()
            }
            if let currentItem = object.currentItem {
              self.brightonLogTimeControlIfEnabled(for: currentItem)
              self.syncBufferingState(for: currentItem)
              self.maybeResumeFromMinimizeStallsIfBuffered(for: currentItem)
              self.updateEmptyBufferStallRecovery(for: currentItem)
            }
          }
        }
      )
      keyValueObservations.append(
        player.observe(
          \.reasonForWaitingToPlay,
          options: [.new]
        ) { [weak self] object, _ in
          Task { @MainActor in
            guard let self, !self.disposed, let currentItem = object.currentItem else { return }
            self.brightonLogTimeControlIfEnabled(for: currentItem)
            self.maybeResumeFromMinimizeStallsIfBuffered(for: currentItem)
            self.updateEmptyBufferStallRecovery(for: currentItem)
          }
        }
      )
      keyValueObservations.append(
        player.observe(
          \.rate,
          options: [.new]
        ) { [weak self] object, _ in
          Task { @MainActor in
            guard let self, !self.disposed else { return }
            self.eventListener?.videoPlayerDidSetPlaying(object.rate > 0)
          }
        }
      )

      playToEndObserver = NotificationCenter.default.addObserver(
        forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
      ) { [weak self] notification in
        MainActor.assumeIsolated {
          guard let item = notification.object as? AVPlayerItem else { return }
          self?.itemDidPlayToEndTime(item)
        }
      }
      playbackStalledObserver = NotificationCenter.default.addObserver(
        forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
      ) { [weak self] notification in
        MainActor.assumeIsolated {
          guard let self, !self.disposed, let item = notification.object as? AVPlayerItem,
            self.player.currentItem === item else { return }
          self.brightonLogInitStage(
            "itemStalled",
            detail:
              "curMs=\(self.getPosition()) loaded=\(self.brightonLoadedRangesSummary(for: item)) tcs=\(self.brightonTimeControlSummary()) wait=\(self.brightonWaitReasonSummary())"
          )
          self.updateEmptyBufferStallRecovery(for: item)
        }
      }
      errorLogEntryObserver = NotificationCenter.default.addObserver(
        forName: .AVPlayerItemNewErrorLogEntry, object: item, queue: .main
      ) { [weak self] notification in
        MainActor.assumeIsolated {
          guard let self, !self.disposed, let item = notification.object as? AVPlayerItem,
            self.player.currentItem === item, let entry = item.errorLog()?.events.last else { return }
          let domain = entry.errorDomain.replacingOccurrences(of: " ", with: "_")
          self.brightonLogInitStage(
            "itemErrorLog",
            detail: "code=\(entry.errorStatusCode) domain=\(domain) curMs=\(self.getPosition())"
          )
        }
      }
    }
  }

  func removeEventListener() {
    eventListener = nil
  }

  // MARK: VideoPlayerInstanceApi

  func setLooping(_ looping: Bool) {
    isLooping = looping
  }

  func setVolume(_ volume: Double) {
    if brightonFeedManaged { return }
    player.volume = Float(min(max(volume, 0.0), 1.0))
  }

  func setPlaybackSpeed(_ speed: Double) {
    if brightonFeedManaged && !brightonFeedMayPlay { return }
    brightonInvalidatePrepared()
    brightonPrerollDriver?.invalidate()
    targetPlaybackSpeed = speed
    updatePlayingState()
  }

  func play() {
    if brightonFeedManaged && !brightonFeedMayPlay { return }
    brightonPrerollDriver?.invalidate()
    isPlaying = true
    markInitialization(
      "initFirstPlayMs",
      stage: "play",
      detail:
        "isInit=\(isInitialized ? 1 : 0) isSeeking=\(isSeeking ? 1 : 0) curMs=\(getPosition()) loaded=\(brightonLoadedRangesSummary(for: player.currentItem)) tcs=\(brightonTimeControlSummary()) wait=\(brightonWaitReasonSummary())"
    )
    updatePlayingState()
  }

  func getPosition() -> Int64 {
    if forwardBufferCapApplied {
      _ = markPlaybackAdvancedIfNeeded()
    }
    return convertCMTimeToMillis(player.currentTime())
  }

  func seek(to position: Int64) async throws {
    guard !disposed else { return }
    initialStartSeekEndedEmpty = false
    _ = restorePreFirstFrameForwardBufferCapIfNeeded()
    cancelEmptyBufferStallRecovery()
    seekGeneration &+= 1
    let mySeekGeneration = seekGeneration
    (self as? TextureBasedVideoPlayer)?.beginSampledFrameSeek(generation: mySeekGeneration)
    isSeeking = true
    lastPlayImmediatelyUptime = 0
    brightonSeekWillBegin?()
    defer {
      if seekGeneration == mySeekGeneration {
        isSeeking = false
      }
      (self as? TextureBasedVideoPlayer)?.endSampledFrameSeek(generation: mySeekGeneration)
      brightonSeekDidEnd?()
    }
    brightonInvalidatePrepared()
    brightonPrerollDriver?.invalidate()
    let targetCMTime = CMTime(value: position, timescale: 1000)
    var duration: Int64 = 0
    if let asset = player.currentItem?.asset {
      duration = convertCMTimeToMillis(try await asset.load(.duration))
    }
    if disposed { return }
    // Without adding tolerance when seeking to duration,
    // seek(to:) will never complete, and this call will hang.
    // see issue https://github.com/flutter/flutter/issues/124475.
    let tolerance = duration > 0 && position >= duration ? CMTime(value: 1, timescale: 1000) : .zero
    await player.seek(to: targetCMTime, toleranceBefore: tolerance, toleranceAfter: tolerance)
    if seekGeneration == mySeekGeneration {
      isSeeking = false
    }
    (self as? TextureBasedVideoPlayer)?.endSampledFrameSeek(generation: mySeekGeneration)
    if !disposed, let item = player.currentItem {
      syncBufferingState(for: item)
      maybeResumeFromMinimizeStallsIfBuffered(for: item)
    }
  }

  func pause() {
    cancelEmptyBufferStallRecovery()
    brightonPrerollDriver?.invalidate()
    isPlaying = false
    updatePlayingState()
  }

  func dispose() {
    // In some hot restart scenarios, dispose can be called twice, so no-op after the first time.
    if disposed { return }
    _ = restorePreFirstFrameForwardBufferCapIfNeeded()
    cancelEmptyBufferStallRecovery()
    if !isInitialized {
      let recorded = brightonInitializationTiming.keys.sorted().joined(separator: ",")
      brightonLogInitStage(
        "disposeBeforeInit",
        detail:
          "isSeeking=\(isSeeking ? 1 : 0) itemStatus=\(brightonItemStatusSummary(player.currentItem)) curMs=\(getPosition()) loaded=\(brightonLoadedRangesSummary(for: player.currentItem)) recorded=\(recorded)"
      )
    }
    disposed = true
    outputConfiguration?.cancel()
    outputConfiguration = nil
    brightonInvalidatePrepared()
    brightonPrerollDriver?.invalidate()
    brightonPrerollDriver = nil
    brightonResourceLoader?.setSupplyEnabled(false)
    brightonResourceLoader?.close()
    brightonResourceLoader = nil

    // Remove all observers.
    if let playToEndObserver {
      NotificationCenter.default.removeObserver(playToEndObserver)
      self.playToEndObserver = nil
    }
    if let playbackStalledObserver {
      NotificationCenter.default.removeObserver(playbackStalledObserver)
      self.playbackStalledObserver = nil
    }
    if let errorLogEntryObserver {
      NotificationCenter.default.removeObserver(errorLogEntryObserver)
      self.errorLogEntryObserver = nil
    }
    keyValueObservations.removeAll()

    player.replaceCurrentItem(with: nil)

    onDisposed?()
    eventListener?.videoPlayerWasDisposed()
  }

  func getAudioTracks() async throws -> [MediaSelectionAudioTrackData] {
    guard let currentItem = player.currentItem else { return [] }

    let asset = currentItem.asset

    // Get tracks from media selection (for HLS streams)
    let audioGroup = try await asset.loadMediaSelectionGroup(for: .audible)
    guard let audioGroup = audioGroup else { return [] }
    if disposed { return [] }

    let mediaSelection = currentItem.currentMediaSelection
    let currentSelection = mediaSelection.selectedMediaOption(in: audioGroup)
    var trackData: [MediaSelectionAudioTrackData] = []
    for (i, option) in audioGroup.options.enumerated() {
      let titleItems = AVMetadataItem.metadataItems(
        from: option.commonMetadata, withKey: AVMetadataKey.commonKeyTitle, keySpace: .common)
      let languageCode =
        if #available(iOS 16.0, macOS 13.0, *) {
          option.locale?.language.languageCode?.identifier
        } else {
          option.locale?.languageCode
        }
      // Ignore failure to load a title, since titles are optional anyway.
      let title = try? await titleItems.first?.load(.stringValue)
      if disposed { return [] }
      trackData.append(
        MediaSelectionAudioTrackData(
          index: Int64(i),
          displayName: option.displayName,
          languageCode: languageCode,
          isSelected: currentSelection == option,
          commonMetadataTitle: title))
    }
    return trackData
  }

  func selectAudioTrack(atIndex trackIndex: Int64) async throws {
    guard let currentItem = player.currentItem else { return }
    let asset = currentItem.asset

    if let audioGroup = try await asset.loadMediaSelectionGroup(for: .audible) {
      if !disposed && trackIndex >= 0 && trackIndex < audioGroup.options.count {
        let option = audioGroup.options[Int(trackIndex)]
        currentItem.select(option, in: audioGroup)
      }
    }
  }

  func getVideoTracks() async throws -> NativeVideoTrackData {
    guard let currentItem = player.currentItem else {
      throw PigeonError(code: "State Error", message: "No current player item", details: nil)
    }

    guard let urlAsset = currentItem.asset as? AVURLAsset else {
      throw PigeonError(code: "State Error", message: "No current player asset", details: nil)
    }

    let variants = try await urlAsset.load(.variants)
    if disposed { return NativeVideoTrackData(assetTracks: nil, mediaSelectionTracks: nil) }
    var mediaSelectionTracks: [MediaSelectionVideoTrackData] = []
    let currentBitrate = max(currentItem.preferredPeakBitRate, 0)

    var variantIndex = 0
    for variant in variants {
      let peakBitRate = variant.peakBitRate ?? 0.0
      var videoSize = CGSize.zero
      var frameRate = 0.0
      var codec: String?

      // Get video attributes if available
      if let videoAttrs = variant.videoAttributes {
        videoSize = videoAttrs.presentationSize
        frameRate = videoAttrs.nominalFrameRate ?? 0.0
        // Get codec from media sub types
        let codecTypes = videoAttrs.codecTypes
        if !codecTypes.isEmpty {
          codec = codecStringFromFourCharCode(codecTypes[0])
        }
      }

      // Determine if this variant is currently selected by comparing
      // bitrates. Since AVPlayer doesn't expose the exact selected variant,
      // we use a 10% tolerance to account for minor bitrate variations in
      // adaptive streaming.
      let isSelected =
        currentBitrate > 0 && abs(peakBitRate - currentBitrate) < peakBitRate * 0.1

      // Generate a human-readable resolution label (e.g., "1080p")
      let resolutionLabel: String? =
        videoSize.height > 0 ? String(format: "%.0fp", videoSize.height) : nil

      let trackData = createVideoTrackData(
        index: variantIndex,
        label: resolutionLabel,
        peakBitRate: peakBitRate,
        videoSize: videoSize,
        frameRate: frameRate,
        codec: codec,
        isSelected: isSelected)
      mediaSelectionTracks.append(trackData)
      variantIndex += 1
    }

    return NativeVideoTrackData(
      assetTracks: nil,
      mediaSelectionTracks: mediaSelectionTracks)
  }

  func selectVideoTrack(withBitrate bitrate: Int64) {
    guard let currentItem = player.currentItem else { return }

    // Set preferredPeakBitRate to select the quality
    // 0 means auto quality (adaptive streaming)
    currentItem.preferredPeakBitRate = Double(bitrate)
  }

  func setPreventsDisplaySleepDuringVideoPlayback(_ preventsDisplaySleepDuringVideoPlayback: Bool) {
    player.preventsDisplaySleepDuringVideoPlayback = preventsDisplaySleepDuringVideoPlayback
  }

  // MARK: Accessible for subclass

  /// Updates the playing state of the video player.
  func updatePlayingState() {
    if !isInitialized { return }
    if isPlaying && (!brightonFeedManaged || (brightonFeedMayPlay && brightonFeedBufferingSince == nil)) {
      // Calling play is the same as setting the rate to 1.0 (or to defaultRate depending on iOS
      // version) so last set playback speed must be set here if any instead.
      // https://github.com/flutter/flutter/issues/71264
      // https://github.com/flutter/flutter/issues/73643
      if forwardBufferCapApplied, initialStartSeekEndedEmpty, !hasObservedPlaybackAdvance,
        let rate = resolvedPlaybackRate(), rate > 0 {
        // Let a pre-positioned loopback item start as soon as AVPlayer has samples.
        if player.timeControlStatus != .playing {
          brightonLogInitStage("emptyStartPlayImmediately", detail: "curMs=\(getPosition())")
          player.playImmediately(atRate: rate)
        }
      } else if targetPlaybackSpeed != nil {
        updateRate()
      } else {
        player.play()
      }
      if !brightonFeedManaged, let item = player.currentItem {
        syncBufferingState(for: item)
        maybeResumeFromMinimizeStallsIfBuffered(for: item)
        updateEmptyBufferStallRecovery(for: item)
      }
    } else {
      lastPlayImmediatelyUptime = 0
      player.pause()
      if !brightonFeedManaged, let item = player.currentItem {
        syncBufferingState(for: item)
      }
    }
  }

  // MARK: Private

  private func itemDidPlayToEndTime(_ item: AVPlayerItem) {
    if isLooping {
      item.seek(to: .zero) { _ in }
    } else {
      eventListener?.videoPlayerDidComplete()
    }
  }

  private func convertCMTimeToMillis(_ time: CMTime) -> Int64 {
    // For indefinite times return a value that matches TIME_UNSET from ExoPlayer2 on Android.
    // Fixes https://github.com/flutter/flutter/issues/48670
    if time.isIndefinite { return -9_223_372_036_854_775_807 }
    if time.timescale == 0 { return 0 }
    return CMTimeConvertScale(time, timescale: 1000, method: .roundTowardZero).value
  }

  private func radiansToDegrees(_ radians: CGFloat) -> Float {
    // Input range [-pi, pi] or [-180, 180]
    var degrees = Float(radians) * 180.0 / .pi
    // Convert -90 to 270 and -180 to 180
    if degrees < 0 { degrees += 360 }
    // Output degrees in between [0, 360]
    return degrees
  }

  private func createVideoComposition(
    transform: CGAffineTransform,
    asset: WrappedAVAsset,
    videoTrack: AVAssetTrack
  ) async throws -> AVMutableVideoComposition {
    let videoComposition = AVMutableVideoComposition()

    let instruction = AVMutableVideoCompositionInstruction()
    let duration = try await asset.load(.duration, isolation: #isolation)
    instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
    let layerInstruction = AVMutableVideoCompositionLayerInstruction(
      assetTrack: videoTrack)
    layerInstruction.setTransform(transform, at: .zero)

    instruction.layerInstructions = [layerInstruction]
    videoComposition.instructions = [instruction]

    // If in portrait mode, switch the width and height of the video
    let naturalSize = try await videoTrack.load(.naturalSize, isolation: #isolation)
    var width = naturalSize.width
    var height = naturalSize.height
    let rotationDegrees =
      Int(round(radiansToDegrees(atan2(transform.b, transform.a))))
    if rotationDegrees == 90 || rotationDegrees == 270 {
      width = naturalSize.height
      height = naturalSize.width
    }
    videoComposition.renderSize = CGSize(width: width, height: height)

    videoComposition.sourceTrackIDForFrameTiming = videoTrack.trackID
    let minFrameDuration = try await videoTrack.load(.minFrameDuration)
    if frameDurationIsValid(minFrameDuration) {
      videoComposition.frameDuration = minFrameDuration
    } else {
      NSLog(
        "Warning: videoTrack.minFrameDuration for input video is invalid, please report this to "
          + "https://github.com/flutter/flutter/issues with input video attached.")
      videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
    }

    return videoComposition
  }

  private func reportStatus(playerItem item: AVPlayerItem) async {
    guard !disposed, eventListener != nil, player.currentItem === item else { return }
    switch item.status {
    case .failed:
      sendFailedToLoadVideoEvent()
    case .readyToPlay:
      if !isInitialized {
        await reportInitialized(item: item)
        if disposed { return }
        updatePlayingState()
      }
    case .unknown:
      break
    @unknown default:
      break
    }
  }

  /// Synchronizes the player's playback rate with targetPlaybackSpeed, constrained by the playback
  /// rate capabilities of the player's current item.
  private func updateRate() {
    guard let rate = resolvedPlaybackRate() else { return }
    player.rate = rate
  }

  private func resolvedPlaybackRate() -> Float? {
    // See https://developer.apple.com/library/archive/qa/qa1772/_index.html for an explanation of
    // these checks.
    // If status is not AVPlayerItemStatusReadyToPlay then both canPlayFastForward
    // and canPlaySlowForward are always false and it is unknown whether video can
    // be played at these speeds, updatePlayingState will be called again when
    // status changes to AVPlayerItemStatusReadyToPlay.
    var speed = targetPlaybackSpeed ?? 1.0
    let readyToPlay = player.currentItem?.status == .readyToPlay
    if speed > 2.0 && !(player.currentItem?.canPlayFastForward ?? false) {
      if !readyToPlay { return nil }
      speed = 2.0
    }
    if speed < 1.0 && !(player.currentItem?.canPlaySlowForward ?? false) {
      if !readyToPlay { return nil }
      speed = 1.0
    }
    return Float(speed)
  }

  private func bufferedAheadMilliseconds(for item: AVPlayerItem) -> Double {
    let position = player.currentTime().seconds
    guard position.isFinite else { return 0 }
    return item.loadedTimeRanges.compactMap { value -> Double? in
      let range = value.timeRangeValue
      let start = range.start.seconds
      let end = CMTimeRangeGetEnd(range).seconds
      guard start.isFinite, end.isFinite, start <= position + 0.05, end >= position else {
        return nil
      }
      return max(0, (end - position) * 1000)
    }.max() ?? 0
  }

  private func syncBufferingState(for item: AVPlayerItem) {
    guard !disposed, !brightonFeedManaged, isInitialized, player.currentItem === item else { return }
    let isBuffering: Bool
    switch player.timeControlStatus {
    case .playing:
      isBuffering = false
    case .waitingToPlayAtSpecifiedRate:
      isBuffering = true
    case .paused:
      isBuffering = !item.isPlaybackLikelyToKeepUp && item.isPlaybackBufferEmpty
    @unknown default:
      isBuffering = !item.isPlaybackLikelyToKeepUp
    }
    if reportedBuffering == isBuffering { return }
    reportedBuffering = isBuffering
    if isBuffering {
      eventListener?.videoPlayerDidStartBuffering()
    } else {
      eventListener?.videoPlayerDidEndBuffering()
    }
  }

  private func brightonLogTimeControlIfEnabled(for item: AVPlayerItem) {
    guard brightonInitTimingLogEnabled, brightonTcsLogCount < 12 else { return }
    let tcs = brightonTimeControlSummary()
    let wait = brightonWaitReasonSummary()
    let key = "\(tcs)|\(wait)"
    if brightonLastLoggedTcsKey == key { return }
    brightonLastLoggedTcsKey = key
    brightonTcsLogCount += 1
    brightonLogInitStage(
      "tcs",
      detail:
        "tcs=\(tcs) wait=\(wait) curMs=\(getPosition()) loaded=\(brightonLoadedRangesSummary(for: item)) likelyKeepUp=\(item.isPlaybackLikelyToKeepUp ? 1 : 0) bufEmpty=\(item.isPlaybackBufferEmpty ? 1 : 0)"
    )
  }

  private func brightonLogBufferChangeIfEnabled(for item: AVPlayerItem) {
    guard brightonInitTimingLogEnabled, brightonBufLogCount < 10 else { return }
    let loaded = brightonLoadedRangesSummary(for: item)
    if brightonLastLoggedBufKey == loaded { return }
    brightonLastLoggedBufKey = loaded
    brightonBufLogCount += 1
    brightonLogInitStage(
      "buf",
      detail:
        "curMs=\(getPosition()) loaded=\(loaded) likelyKeepUp=\(item.isPlaybackLikelyToKeepUp ? 1 : 0) bufEmpty=\(item.isPlaybackBufferEmpty ? 1 : 0) tcs=\(brightonTimeControlSummary())"
    )
  }

  @discardableResult
  private func restorePreFirstFrameForwardBufferCapIfNeeded() -> Bool {
    guard forwardBufferCapApplied else { return false }
    forwardBufferCapApplied = false
    player.currentItem?.preferredForwardBufferDuration = 0
    return true
  }

  private func cancelEmptyBufferStallRecovery() {
    emptyBufferStallRecoveryGeneration &+= 1
    emptyBufferStallRecoveryTask?.cancel()
    emptyBufferStallRecoveryTask = nil
  }

  /// Narrowly guards against iOS 16 AVPlayer completing a native pre-positioned
  /// mid-video start seek with no playable data (`loadedTimeRanges` empty) and
  /// remaining in `.waitingToPlayAtSpecifiedRate` without producing a first
  /// frame after activation. Issues at most one exact re-seek per player after
  /// 1.5s of continuous empty-buffer stall, with generation guards so a stale
  /// or cancelled task never clears a newer task or overrides pause/seek/background.
  private func updateEmptyBufferStallRecovery(for item: AVPlayerItem) {
    #if os(iOS)
      let aheadMs = bufferedAheadMilliseconds(for: item)
      let eligible = brightonShouldArmEmptyStartSeekRecovery(
        hasInitialStartPosition: (initialStartPositionMs ?? 0) > 0,
        initialStartSeekEndedEmpty: initialStartSeekEndedEmpty,
        hasObservedFirstFrame: hasObservedPlaybackAdvance,
        alreadyRecovered: emptyBufferStallRecoveryUsed,
        isInitialized: isInitialized,
        isPlaying: isPlaying,
        isSeeking: isSeeking,
        isWaitingToPlay: player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
        isBufferEmpty: item.isPlaybackBufferEmpty,
        bufferedAheadMs: aheadMs
      )
      guard !disposed, !brightonFeedManaged, player.currentItem === item,
        item.status == .readyToPlay, eligible else {
        if emptyBufferStallRecoveryTask != nil {
          cancelEmptyBufferStallRecovery()
        }
        return
      }
      guard emptyBufferStallRecoveryTask == nil else { return }
      emptyBufferStallRecoveryGeneration &+= 1
      let generation = emptyBufferStallRecoveryGeneration
      let expectedSeekGen = seekGeneration
      emptyBufferStallRecoveryTask = Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard let self else { return }
        if self.emptyBufferStallRecoveryGeneration == generation {
          self.emptyBufferStallRecoveryTask = nil
        } else {
          return
        }
        guard !Task.isCancelled, !self.disposed, !self.brightonFeedManaged,
          self.seekGeneration == expectedSeekGen,
          let currentItem = self.player.currentItem, currentItem === item,
          currentItem.status == .readyToPlay,
          brightonShouldArmEmptyStartSeekRecovery(
            hasInitialStartPosition: (self.initialStartPositionMs ?? 0) > 0,
            initialStartSeekEndedEmpty: self.initialStartSeekEndedEmpty,
            hasObservedFirstFrame: self.hasObservedPlaybackAdvance,
            alreadyRecovered: self.emptyBufferStallRecoveryUsed,
            isInitialized: self.isInitialized,
            isPlaying: self.isPlaying,
            isSeeking: self.isSeeking,
            isWaitingToPlay: self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
            isBufferEmpty: currentItem.isPlaybackBufferEmpty,
            bufferedAheadMs: self.bufferedAheadMilliseconds(for: currentItem)
          ) else {
          return
        }
        self.emptyBufferStallRecoveryUsed = true
        self.initialStartSeekEndedEmpty = false
        let currentMs = self.getPosition()
        let targetMs = currentMs > 0 ? currentMs : (self.initialStartPositionMs ?? 0)
        let targetCMTime = CMTime(value: max(0, targetMs), timescale: 1000)
        self.brightonLogInitStage(
          "emptyBufferKickBegin",
          detail:
            "targetMs=\(targetMs) loaded=\(self.brightonLoadedRangesSummary(for: currentItem)) tcs=\(self.brightonTimeControlSummary()) wait=\(self.brightonWaitReasonSummary())"
        )
        self.seekGeneration &+= 1
        let recoverySeekGen = self.seekGeneration
        (self as? TextureBasedVideoPlayer)?.beginSampledFrameSeek(generation: recoverySeekGen)
        self.isSeeking = true
        let finished = await self.player.seek(
          to: targetCMTime,
          toleranceBefore: .zero,
          toleranceAfter: .zero
        )
        if self.seekGeneration == recoverySeekGen {
          self.isSeeking = false
        }
        (self as? TextureBasedVideoPlayer)?.endSampledFrameSeek(generation: recoverySeekGen)
        guard !self.disposed, self.player.currentItem === currentItem,
          self.emptyBufferStallRecoveryGeneration == generation,
          self.seekGeneration == recoverySeekGen,
          self.isPlaying, !self.hasObservedPlaybackAdvance else {
          return
        }
        self.brightonLogInitStage(
          "emptyBufferKickEnd",
          detail:
            "targetMs=\(targetMs) finished=\(finished ? 1 : 0) curMs=\(self.getPosition()) loaded=\(self.brightonLoadedRangesSummary(for: currentItem)) tcs=\(self.brightonTimeControlSummary()) wait=\(self.brightonWaitReasonSummary())"
        )
        if finished {
          (self as? TextureBasedVideoPlayer)?.expectFrame()
        }
        self.updatePlayingState()
      }
    #endif
  }

  /// Exits AVPlayer's conservative `.toMinimizeStalls` wait once real buffered
  /// headroom is already available ahead of the current playhead, while keeping
  /// `automaticallyWaitsToMinimizeStalling = true` for genuine empty-buffer stalls.
  private func maybeResumeFromMinimizeStallsIfBuffered(for item: AVPlayerItem) {
    guard !disposed, !brightonFeedManaged, isInitialized, isPlaying, !isSeeking,
      player.currentItem === item, item.status == .readyToPlay,
      player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
      player.reasonForWaitingToPlay == .toMinimizeStalls else { return }
    let aheadMs = bufferedAheadMilliseconds(for: item)
    let durationSec = item.duration.seconds
    let positionSec = player.currentTime().seconds
    let remainingMs: Double? =
      item.duration.isNumeric && durationSec.isFinite && durationSec > 0 && positionSec.isFinite
      ? max(0, (durationSec - positionSec) * 1000)
      : nil
    guard brightonShouldPlayImmediatelyToExitStallWait(
      bufferedAheadMs: aheadMs,
      remainingMs: remainingMs,
      isBufferEmpty: item.isPlaybackBufferEmpty
    ) else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now - lastPlayImmediatelyUptime >= 0.25 else { return }
    guard let rate = resolvedPlaybackRate(), rate > 0 else { return }
    lastPlayImmediatelyUptime = now
    player.playImmediately(atRate: rate)
  }

  private func sendFailedToLoadVideoEvent() {
    // Prefer more detailed error information from tracks loading.
    var error = player.currentItem?.error
    if case .failed(let trackError)? = player.currentItem?.asset.status(of: .tracks) {
      error = trackError
    }
    let details = NSMutableOrderedSet(object: "Failed to load video")
    let addToDetails: (String?) -> Void = { detail in
      if let detail {
        details.add(detail)
      }
    }
    let underlyingError = (error as? NSError)?.userInfo[NSUnderlyingErrorKey] as? NSError
    addToDetails(error?.localizedDescription)
    addToDetails((error as? NSError)?.localizedFailureReason)
    addToDetails(underlyingError?.localizedDescription)
    addToDetails(underlyingError?.localizedFailureReason)
    eventListener?.videoPlayerDidError(
      withMessage: (details.array as! [String]).joined(separator: ": "))
  }

  private func brightonLoadedRangesSummary(for item: AVPlayerItem?) -> String {
    guard let ranges = item?.loadedTimeRanges, !ranges.isEmpty else { return "empty" }
    return ranges.prefix(4).map { value in
      let range = value.timeRangeValue
      let startMs = convertCMTimeToMillis(range.start)
      let endMs = convertCMTimeToMillis(CMTimeRangeGetEnd(range))
      return "\(startMs)..\(endMs)"
    }.joined(separator: ",")
  }

  private func brightonItemStatusSummary(_ item: AVPlayerItem?) -> String {
    guard let item else { return "nil" }
    switch item.status {
    case .unknown: return "unknown"
    case .readyToPlay: return "ready"
    case .failed: return "failed"
    @unknown default: return "other"
    }
  }

  private func brightonTimeControlSummary() -> String {
    switch player.timeControlStatus {
    case .paused: return "paused"
    case .waitingToPlayAtSpecifiedRate: return "waiting"
    case .playing: return "playing"
    @unknown default: return "unknown"
    }
  }

  private func brightonWaitReasonSummary() -> String {
    guard let reason = player.reasonForWaitingToPlay else { return "none" }
    switch reason {
    case .toMinimizeStalls: return "minimizeStalls"
    case .evaluatingBufferingRate: return "evalBufRate"
    case .noItemToPlay: return "noItem"
    default: return "other"
    }
  }

  private func reportInitialized(item: AVPlayerItem) async {
    guard !disposed, eventListener != nil, !isInitialized, !isReportingInitialization,
      player.currentItem === item, item.status == .readyToPlay else { return }
    isReportingInitialization = true
    defer { isReportingInitialization = false }
    markInitialization(
      "initItemReadyMs",
      stage: "itemReady",
      detail:
        "loaded=\(brightonLoadedRangesSummary(for: item)) likelyKeepUp=\(item.isPlaybackLikelyToKeepUp ? 1 : 0) bufEmpty=\(item.isPlaybackBufferEmpty ? 1 : 0)"
    )
    await outputConfiguration?.value
    guard !disposed, eventListener != nil, player.currentItem === item,
      item.status == .readyToPlay else { return }
    if self is TextureBasedVideoPlayer {
      item.add(pixelBufferSource.videoOutput)
    }
    markInitialization("initOutputMs", stage: "output")
    let duration = await duration()
    guard !disposed, eventListener != nil, player.currentItem === item,
      item.status == .readyToPlay else { return }
    markInitialization("initDurationMs", stage: "duration", detail: "durationMs=\(duration)")
    if !brightonFeedManaged, let requestedStartMs = initialStartPositionMs, requestedStartMs > 0 {
      let targetMs = duration > 0 ? min(requestedStartMs, duration) : requestedStartMs
      if targetMs > 0 {
        #if os(iOS)
          if isLoopbackProxy && !hasObservedFirstTextureFrame {
            item.preferredForwardBufferDuration = 2.0
            forwardBufferCapApplied = true
          }
        #endif
        let targetCMTime = CMTime(value: targetMs, timescale: 1000)
        let tolerance = duration > 0 && targetMs >= duration ? CMTime(value: 1, timescale: 1000) : .zero
        markInitialization(
          "initStartSeekBeginMs",
          stage: "startSeekBegin",
          detail:
            "seekTargetMs=\(targetMs) curMs=\(getPosition()) loaded=\(brightonLoadedRangesSummary(for: item)) tcs=\(brightonTimeControlSummary()) wait=\(brightonWaitReasonSummary()) fwdBufCap=\(forwardBufferCapApplied ? "2.0" : "0")"
        )
        seekGeneration &+= 1
        let startSeekGen = seekGeneration
        (self as? TextureBasedVideoPlayer)?.beginSampledFrameSeek(generation: startSeekGen)
        isSeeking = true
        let finished = await player.seek(to: targetCMTime, toleranceBefore: tolerance, toleranceAfter: tolerance)
        if seekGeneration == startSeekGen {
          isSeeking = false
        }
        (self as? TextureBasedVideoPlayer)?.endSampledFrameSeek(generation: startSeekGen)
        let seekEndDetail =
          "seekTargetMs=\(targetMs) finished=\(finished ? 1 : 0) disposed=\(disposed ? 1 : 0) curMs=\(getPosition()) loaded=\(brightonLoadedRangesSummary(for: item)) tcs=\(brightonTimeControlSummary()) wait=\(brightonWaitReasonSummary())"
        if disposed {
          brightonLogInitStage("startSeekEnd", detail: seekEndDetail)
          return
        }
        markInitialization("initStartSeekEndMs", stage: "startSeekEnd", detail: seekEndDetail)
        guard eventListener != nil, player.currentItem === item,
          item.status == .readyToPlay else { return }
        initialStartSeekEndedEmpty =
          finished &&
          (item.isPlaybackBufferEmpty || bufferedAheadMilliseconds(for: item) <= 0)
        if finished {
          (self as? TextureBasedVideoPlayer)?.expectFrame()
        }
      }
    }
    if brightonFeedManaged { brightonResourceLoader?.primeStartup(durationMs: duration) }
    isInitialized = true
    markInitialization(
      "initCompleteMs",
      stage: "complete",
      detail:
        "durationMs=\(duration) curMs=\(getPosition()) loaded=\(brightonLoadedRangesSummary(for: item))"
    )
    eventListener?.videoPlayerDidInitialize(
      withDuration: duration, size: texturePresentationSize ?? item.presentationSize,
      rotationCorrection: textureRotationCorrection)
    markInitialization("initEventSentMs", stage: "flutterEventSent")
  }

  private func duration() async -> Int64 {
    // Note: https://openradar.appspot.com/radar?id=4968600712511488
    // `AVPlayerItem.duration` can be `kCMTimeIndefinite`, so
    // use its `AVAsset.duration` instead.
    guard let asset = player.currentItem?.asset else { return 0 }
    return convertCMTimeToMillis((try? await asset.load(.duration)) ?? .zero)
  }

}

/// Converts a FourCharCode codec type to a human-readable string for display in the UI.
/// These codec names help users understand the video encoding format of each quality variant.
private func codecStringFromFourCharCode(_ code: FourCharCode) -> String? {
  switch code {
  case kCMVideoCodecType_H264:
    return "avc1"
  case kCMVideoCodecType_HEVC:
    return "hevc"
  case kCMVideoCodecType_VP9:
    return "vp9"
  default:
    return nil
  }
}

/// Creates a video track data object with the given parameters, replacing invalid/zero values with nil.
private func createVideoTrackData(
  index: Int,
  label: String?,
  peakBitRate: Double,
  videoSize: CGSize,
  frameRate: Double,
  codec: String?,
  isSelected: Bool
) -> MediaSelectionVideoTrackData {
  return MediaSelectionVideoTrackData(
    variantIndex: Int64(index),
    label: label,
    bitrate: peakBitRate > 0 ? Int64(peakBitRate) : nil,
    width: videoSize.width > 0 ? Int64(videoSize.width) : nil,
    height: videoSize.height > 0 ? Int64(videoSize.height) : nil,
    frameRate: frameRate > 0 ? frameRate : nil,
    codec: codec,
    isSelected: isSelected)
}

/// Returns true when AVPlayer is waiting in `.toMinimizeStalls` even though
/// sufficient buffered media is already available ahead of the playhead.
func brightonShouldPlayImmediatelyToExitStallWait(
  bufferedAheadMs: Double,
  remainingMs: Double?,
  isBufferEmpty: Bool
) -> Bool {
  guard !isBufferEmpty, bufferedAheadMs.isFinite, bufferedAheadMs > 0 else {
    return false
  }
  let requiredMs: Double
  if let remainingMs, remainingMs.isFinite, remainingMs > 0 {
    if remainingMs <= 250.0 {
      requiredMs = max(50.0, remainingMs - 50.0)
    } else {
      requiredMs = min(1500.0, max(250.0, remainingMs - 50.0))
    }
  } else {
    requiredMs = 1500.0
  }
  return bufferedAheadMs >= requiredMs
}

/// Strips `X-Brighton-Start-Position-Ms` (case-insensitively) from outbound
/// HTTP headers and parses a positive start offset in milliseconds.
func brightonExtractStartPositionHeader(
  _ headers: [String: String]
) -> (sanitizedHeaders: [String: String], startPositionMs: Int64?) {
  guard !headers.isEmpty else { return (headers, nil) }
  var sanitized: [String: String] = [:]
  var parsedMs: Int64?
  for (key, value) in headers {
    if key.caseInsensitiveCompare("X-Brighton-Start-Position-Ms") == .orderedSame {
      if let ms = Int64(value.trimmingCharacters(in: .whitespacesAndNewlines)), ms > 0 {
        parsedMs = ms
      }
    } else {
      sanitized[key] = value
    }
  }
  return (sanitized, parsedMs)
}

/// Parses the explicit QA-only native initialization timing log toggle.
/// Disabled by default in normal builds.
func brightonParseInitTimingLogFlag(
  environmentValue: String?,
  userDefaultsEnabled: Bool,
  infoPlistEnabled: Bool
) -> Bool {
  if userDefaultsEnabled || infoPlistEnabled {
    return true
  }
  guard let raw = environmentValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
    !raw.isEmpty else {
    return false
  }
  return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
}

private func brightonIsInitTimingLogEnabled() -> Bool {
  brightonParseInitTimingLogFlag(
    environmentValue: ProcessInfo.processInfo.environment["BRIGHTON_IOS_INIT_TIMING_LOG"],
    userDefaultsEnabled: UserDefaults.standard.bool(forKey: "BRIGHTON_IOS_INIT_TIMING_LOG"),
    infoPlistEnabled: (Bundle.main.object(forInfoDictionaryKey: "BrightonIOSInitTimingLog") as? Bool) == true
  )
}

/// Returns true only for the narrow iOS recovery case where a native
/// pre-positioned mid-video start seek finished with no playable buffered data,
/// playback has become active without producing a first texture frame yet, and
/// this player has not already attempted recovery.
func brightonShouldArmEmptyStartSeekRecovery(
  hasInitialStartPosition: Bool,
  initialStartSeekEndedEmpty: Bool,
  hasObservedFirstFrame: Bool,
  alreadyRecovered: Bool,
  isInitialized: Bool,
  isPlaying: Bool,
  isSeeking: Bool,
  isWaitingToPlay: Bool,
  isBufferEmpty: Bool,
  bufferedAheadMs: Double
) -> Bool {
  guard hasInitialStartPosition,
    initialStartSeekEndedEmpty,
    !hasObservedFirstFrame,
    !alreadyRecovered,
    isInitialized,
    isPlaying,
    !isSeeking,
    isWaitingToPlay,
    isBufferEmpty else {
    return false
  }
  return bufferedAheadMs.isFinite && bufferedAheadMs <= 0
}
