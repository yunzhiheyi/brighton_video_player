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

// Protocol for an display link factory. Used for injecting display links in tests.
protocol DisplayLinkFactory {
  func displayLink(
    with viewProvider: ViewProvider,
    callback: @escaping () -> Void
  ) -> DisplayLink
}

/// Non-test implementation of the display link factory.
final class DefaultDisplayLinkFactory: DisplayLinkFactory {
  func displayLink(
    with viewProvider: ViewProvider,
    callback: @escaping () -> Void
  ) -> DisplayLink {
    #if os(iOS)
      return CoreAnimationDisplayLink(viewProvider: viewProvider, callback: callback)
    #elseif os(macOS)
      if #available(macOS 14.0, *) {
        return CoreAnimationDisplayLink(viewProvider: viewProvider, callback: callback)
      }
      return CoreVideoDisplayLink(viewProvider: viewProvider, callback: callback)
    #endif
  }
}

/// Non-test implementation of AssetProvider, wrapping a Flutter plugin
/// registrar.
final class DefaultAssetProvider: AssetProvider {
  private weak var registrar: FlutterPluginRegistrar?

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
  }

  func lookupKey(forAsset asset: String) -> String? {
    return registrar?.lookupKey(forAsset: asset)
  }

  func lookupKey(forAsset asset: String, fromPackage package: String) -> String? {
    return registrar?.lookupKey(forAsset: asset, fromPackage: package)
  }
}

// TODO(stuartmorgan): Make this entire class @MainActor once the protocols allow it. See
// https://github.com/flutter/flutter/issues/160969 and
// https://github.com/flutter/flutter/issues/194655
public final class BrightonVideoPlayerPlugin: NSObject, FlutterPlugin, AVFoundationVideoPlayerApi {
  private let binaryMessenger: FlutterBinaryMessenger
  private let textureRegistry: FlutterTextureRegistry
  private let displayLinkFactory: DisplayLinkFactory
  private let avFactory: WrappedAVObjectFactory
  private let viewProvider: ViewProvider
  private let assetProvider: AssetProvider
  private var nextPlayerIdentifier: Int64 = 1
  private(set) var playersByIdentifier: [Int64: VideoPlayer] = [:]
  @MainActor private var rangeManager: BrightonRangeManager?
  private var rangeChannel: FlutterMethodChannel?
  private var frameChannel: FlutterMethodChannel?
  private var feedChannel: FlutterMethodChannel?
  @MainActor private var feedCoordinator: BrightonFeedCoordinator?
  @MainActor private var pendingFeedCreations = 0

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = BrightonVideoPlayerPlugin(registrar: registrar)
    // Publish the instance so that it receives detachFromEngine.
    registrar.publish(instance)

    #if os(iOS)
      let messenger = registrar.messenger()
    #else
      let messenger = registrar.messenger
    #endif
    let factory = NativeVideoViewFactory(
      messenger: messenger,
      playerByIdentifierProvider: {
        [weak instance] (playerIdentifier: Int64) -> VideoPlayer? in
        return instance?.playersByIdentifier[playerIdentifier]
      }
    )
    registrar.register(factory, withId: "brighton.dev/native_video_ios")

    AVFoundationVideoPlayerApiSetup.setUp(binaryMessenger: messenger, api: instance)
  }

  convenience init(registrar: FlutterPluginRegistrar) {
    #if os(iOS)
      let messenger = registrar.messenger()
      let textures = registrar.textures()
    #else
      let messenger = registrar.messenger
      let textures = registrar.textures
    #endif
    self.init(
      avFactory: DefaultAVFactory(),
      displayLinkFactory: DefaultDisplayLinkFactory(),
      binaryMessenger: messenger,
      textureRegistry: textures,
      viewProvider: DefaultViewProvider(registrar: registrar),
      assetProvider: DefaultAssetProvider(registrar: registrar)
    )
  }

  init(
    avFactory: WrappedAVObjectFactory,
    displayLinkFactory: DisplayLinkFactory,
    binaryMessenger: FlutterBinaryMessenger,
    textureRegistry: FlutterTextureRegistry,
    viewProvider: ViewProvider,
    assetProvider: AssetProvider
  ) {
    self.binaryMessenger = binaryMessenger
    self.textureRegistry = textureRegistry
    self.assetProvider = assetProvider
    self.viewProvider = viewProvider
    self.displayLinkFactory = displayLinkFactory
    self.avFactory = avFactory
    super.init()
    MainActor.assumeIsolated { rangeManager = BrightonRangeManager() }
    let ranges = FlutterMethodChannel(name: "brighton.dev/ios_ranges", binaryMessenger: binaryMessenger)
    rangeChannel = ranges
    ranges.setMethodCallHandler { [weak self] call, result in
      MainActor.assumeIsolated {
        guard let self else { result(nil); return }
        if ["preroll", "cancelPreroll", "readPreroll"].contains(call.method) {
          guard let args = call.arguments as? [String: Any],
            let id = BrightonRangeDescriptor.integer(args["playerId"]),
            let driver = self.playersByIdentifier[id]?.brightonPrerollDriver else {
            result(["outcome": "unavailable"]); return
          }
          if self.playersByIdentifier[id]?.brightonFeedManaged == true { result(["outcome": "unavailable"]); return }
          if call.method == "readPreroll" { result(driver.snapshot()); return }
          guard let ticket = BrightonRangeDescriptor.integer(args["ticket"]) else { result(["outcome": "unavailable"]); return }
          if call.method == "cancelPreroll" { driver.invalidate(through: ticket); result(nil); return }
          guard let target = BrightonRangeDescriptor.integer(args["targetMs"]),
            let digest = args["resourceDigest"] as? String else { result(["outcome": "unavailable"]); return }
          driver.begin(ticket: ticket, target: target, playerID: id, digest: digest, completion: { result($0) })
        } else { self.rangeManager?.handle(call, result: result) }
      }
    }
    let feeds = FlutterMethodChannel(name: "brighton.dev/ios_feed", binaryMessenger: binaryMessenger)
    feedChannel = feeds
    feeds.setMethodCallHandler { [weak self] call, result in
      MainActor.assumeIsolated {
        guard let self else { result(nil); return }
        if call.method == "open" {
          guard self.feedCoordinator == nil, self.playersByIdentifier.isEmpty, self.pendingFeedCreations == 0 else {
            result(FlutterError(code: "feed_busy", message: "Release existing players before opening Feed", details: nil)); return
          }
          let limit = (call.arguments as? [String: Any])?["maxPlayers"] as? Int ?? 2
          guard [2, 3].contains(limit) else { result(FlutterError(code: "feed_budget", message: "Invalid Feed budget", details: nil)); return }
          let feed = BrightonFeedCoordinator(maxPlayers: limit); self.feedCoordinator = feed
          result(["feedToken": feed.token, "maxPlayers": feed.maxPlayers, "backend": "ios_avfoundation", "output": "texture"])
        } else if let feed = self.feedCoordinator {
          feed.handle(call, result: result)
          if call.method == "close", (call.arguments as? [String: Any])?["feedToken"] as? String == feed.token {
            self.feedCoordinator = nil
          }
        } else { result(FlutterError(code: "feed_closed", message: "Feed lease unavailable", details: nil)) }
      }
    }
    let channel = FlutterMethodChannel(name: "brighton.dev/frame_evidence", binaryMessenger: binaryMessenger)
    frameChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      MainActor.assumeIsolated {
        guard let self, let args = call.arguments as? [String: Any],
          let playerId = (args["playerId"] as? NSNumber)?.int64Value,
          let player = self.playersByIdentifier[playerId] as? TextureBasedVideoPlayer else {
          result(nil)
          return
        }
        switch call.method {
        case "arm":
          if let loader = player.brightonResourceLoader,
            !loader.authorized || args["resourceDigest"] as? String != loader.lease.descriptor.digest {
            result(false); return
          }
          let armed = player.brightonFrameProbe.arm(args)
          if armed {
            player.brightonFrameProbe.onEvent = { [weak self] event in
              DispatchQueue.main.async {
                self?.frameChannel?.invokeMethod("frame", arguments: ["playerId": playerId, "event": event])
              }
            }
            let targetMs = (args["targetMs"] as? NSNumber)?.doubleValue
            player.replayVerifiedSampledFrameIfMatching(targetMs: targetMs)
          }
          result(armed)
        case "read": result(player.brightonFrameProbe.snapshot())
        case "disarm":
          if let ticket = (args["ticket"] as? NSNumber)?.int64Value {
            player.brightonFrameProbe.disarm(through: ticket)
          }
          result(nil)
        default: result(FlutterMethodNotImplemented)
        }
      }
    }
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    // Work around the lack of actor annotations on FlutterPlugin; this method is
    // guaranteed to be called from the main thread.
    // See https://github.com/flutter/flutter/issues/160969
    MainActor.assumeIsolated {
      for player in playersByIdentifier.values {
        // Remove the channel and texture cleanup, and the event listener, to ensure that the player
        // doesn't message the engine that is no longer connected.
        player.onDisposed = nil
        player.removeEventListener()
        player.dispose()
      }
      playersByIdentifier.removeAll()
      feedCoordinator?.close()
      feedCoordinator = nil
      feedChannel?.setMethodCallHandler(nil)
      rangeManager?.close()
      rangeManager = nil
      rangeChannel?.setMethodCallHandler(nil)
      frameChannel?.setMethodCallHandler(nil)
      #if os(iOS)
        let messenger = registrar.messenger()
      #else
        let messenger = registrar.messenger
      #endif
      AVFoundationVideoPlayerApiSetup.setUp(binaryMessenger: messenger, api: nil)
    }
  }

  func initialize() throws {
    // Work around the lack of annotations on HostApi protocols; this method is
    // guaranteed to be called from the main thread.
    // See https://github.com/flutter/flutter/issues/194655
    MainActor.assumeIsolated {
      #if os(iOS)
        // Allow audio playback when the Ring/Silent switch is set to silent
        upgradeAudioSessionCategory(
          session: avFactory.sharedAudioSession(),
          requestedCategory: .playback,
          options: [],
          clearOptions: []
        )
      #endif

      if !playersByIdentifier.isEmpty { feedCoordinator?.close(); feedCoordinator = nil }
      for player in Array(playersByIdentifier.values) {
        player.dispose()
      }
      playersByIdentifier.removeAll()
    }
  }

  func createPlatformViewPlayer(options creationOptions: CreationOptions) async throws -> Int64 {
    return try await createPlatformViewPlayerInternal(options: creationOptions)
  }

  // Workaround for the lack of annotations on HostApi protocols; see
  // See https://github.com/flutter/flutter/issues/194655
  @MainActor private func createPlatformViewPlayerInternal(options creationOptions: CreationOptions)
    async throws -> Int64
  {
    guard feedCoordinator == nil else { throw BrightonRangeError(reason: "feed_requires_texture") }
    let (item, loader, startPositionMs, _) = try playerItem(with: creationOptions)
    let player = VideoPlayer(
      playerItem: item,
      avFactory: avFactory,
      viewProvider: viewProvider,
      initialStartPositionMs: startPositionMs
    )
    player.brightonResourceLoader = loader
    return try await configurePlayer(player, extraDisposeHandler: nil)
  }

  func createTexturePlayer(options creationOptions: CreationOptions) async throws
    -> TexturePlayerIds
  {
    return try await createTexturePlayerInternal(options: creationOptions)
  }

  // Workaround for the lack of annotations on HostApi protocols; see
  // See https://github.com/flutter/flutter/issues/194655
  @MainActor private func createTexturePlayerInternal(options creationOptions: CreationOptions)
    async throws -> TexturePlayerIds
  {
    let inFeed = feedCoordinator != nil
    if inFeed {
      guard creationOptions.uri.hasPrefix("brighton-ios-range:"),
        playersByIdentifier.count + pendingFeedCreations < (feedCoordinator?.maxPlayers ?? 2) else { throw BrightonRangeError(reason: "feed_player_budget") }
      pendingFeedCreations += 1
    }
    defer { if inFeed { pendingFeedCreations -= 1 } }
    let (item, loader, startPositionMs, isLoopbackProxy) = try playerItem(with: creationOptions)
    let frameUpdater = FrameUpdater(registry: textureRegistry)
    let displayLink = displayLinkFactory.displayLink(with: viewProvider) {
      frameUpdater.displayLinkFired()
    }

    let player = TextureBasedVideoPlayer(
      playerItem: item,
      frameUpdater: frameUpdater,
      displayLink: displayLink,
      avFactory: avFactory,
      viewProvider: viewProvider,
      initialStartPositionMs: startPositionMs,
      isLoopbackProxy: isLoopbackProxy
    )

    let textureId = textureRegistry.register(player)
    player.brightonResourceLoader = loader
    player.setTextureIdentifier(textureId)

    let playerId = try await configurePlayer(player) { [weak self] in
      self?.textureRegistry.unregisterTexture(textureId)
    }

    return TexturePlayerIds(playerId: playerId, textureId: textureId)
  }

  func setMixWithOthers(_ mixWithOthers: Bool) throws {
    #if os(iOS)
      let session = avFactory.sharedAudioSession()
      if mixWithOthers {
        upgradeAudioSessionCategory(
          session: session,
          requestedCategory: session.category,
          options: .mixWithOthers,
          clearOptions: []
        )
      } else {
        upgradeAudioSessionCategory(
          session: session,
          requestedCategory: session.category,
          options: [],
          clearOptions: .mixWithOthers
        )
      }
    #endif
    // AVAudioSession doesn't exist on macOS, and audio always mixes, so just no-op.
  }

  func fileURLForAsset(name asset: String, package: String?) throws -> String? {
    let resource =
      if let package {
        assetProvider.lookupKey(forAsset: asset, fromPackage: package)
      } else {
        assetProvider.lookupKey(forAsset: asset)
      }

    var path = Bundle.main.path(forResource: resource, ofType: nil)
    #if os(macOS)
      // See https://github.com/flutter/flutter/issues/135302
      // TODO(stuartmorgan): Remove this if the asset APIs are adjusted to work better for macOS.
      if path == nil, let resource = resource {
        path = URL(string: resource, relativeTo: Bundle.main.bundleURL)?.path
      }
    #endif

    guard let validPath = path else {
      return nil
    }
    return URL(fileURLWithPath: validPath).absoluteString
  }

  // MARK: - Private

  @MainActor private func configurePlayer(
    _ player: VideoPlayer,
    extraDisposeHandler: (() -> Void)?
  ) async throws -> Int64 {
    let playerId = nextPlayerIdentifier
    nextPlayerIdentifier += 1
    if let feedCoordinator {
      guard let texture = player as? TextureBasedVideoPlayer else { throw BrightonRangeError(reason: "feed_requires_texture") }
      try feedCoordinator.enroll(texture, id: playerId)
    }
    playersByIdentifier[playerId] = player
    if let loader = player.brightonResourceLoader {
      player.brightonPrerollDriver = BrightonPrerollDriver(player: player.player, loader: loader)
    }

    let channelSuffix = "\(playerId)"
    // Set up the player-specific API handler, and its onDispose unregistration.
    VideoPlayerInstanceApiSetup.setUp(
      binaryMessenger: binaryMessenger, api: player.hostApiBridge,
      messageChannelSuffix: channelSuffix)

    player.onDisposed = { [weak self] in
      guard let strongSelf = self else { return }
      VideoPlayerInstanceApiSetup.setUp(
        binaryMessenger: strongSelf.binaryMessenger, api: nil, messageChannelSuffix: channelSuffix)
      extraDisposeHandler?()
      strongSelf.feedCoordinator?.removed(playerId)
      strongSelf.playersByIdentifier.removeValue(forKey: playerId)
    }

    // Set up the event channel.
    let eventBridge = EventBridge(
      messenger: binaryMessenger,
      channelSuffix: channelSuffix
    )
    eventBridge.onInitializationEventDelivered = { [weak player] queued in
      player?.markInitializationEventDelivered(queued: queued)
    }
    await player.setEventListener(eventBridge)

    return playerId
  }

  @MainActor private func playerItem(with options: CreationOptions) throws -> (WrappedAVPlayerItem, BrightonAssetLoader?, Int64?, Bool) {
    let (sanitizedHeaders, startPositionMs) = brightonExtractStartPositionHeader(options.httpHeaders)
    if options.uri.hasPrefix("brighton-ios-range:") {
      guard sanitizedHeaders.isEmpty, let rangeManager else { throw BrightonRangeError(reason: "invalid_source") }
      let (asset, loader) = try rangeManager.asset(uri: options.uri)
      return (avFactory.playerItem(with: DefaultAVAsset(asset: asset)), loader, startPositionMs, false)
    }
    let itemOptions = sanitizedHeaders.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": sanitizedHeaders]
    guard let url = URL(string: options.uri) else {
      throw PigeonError(code: "video_player", message: "Invalid URI", details: nil)
    }
    let host = url.host?.lowercased()
    let isLoopbackProxy = host == "127.0.0.1" || host == "localhost" || host == "::1"
    let asset = avFactory.urlAsset(with: url, options: itemOptions)
    return (avFactory.playerItem(with: asset), nil, startPositionMs, isLoopbackProxy)
  }
}

#if os(iOS)
  // This function, although slightly modified, is also in camera_avfoundation.
  // Both need to do the same thing and run on the same thread (for example main thread).
  // Do not overwrite PlayAndRecord with Playback which causes inability to record
  // audio, do not overwrite all options.
  // Only change category if it is considered an upgrade which means it can only enable
  // ability to play in silent mode or ability to record audio but never disables it,
  // that could affect other plugins which depend on this global state. Only change
  // category or options if there is change to prevent unnecessary lags and silence.
  private func upgradeAudioSessionCategory(
    session: WrappedAVAudioSession,
    requestedCategory: AVAudioSession.Category,
    options: AVAudioSession.CategoryOptions,
    clearOptions: AVAudioSession.CategoryOptions
  ) {
    let playCategories: Set<AVAudioSession.Category> = [.playback, .playAndRecord]
    let recordCategories: Set<AVAudioSession.Category> = [.record, .playAndRecord]
    let requiredCategories: Set<AVAudioSession.Category> = [requestedCategory, session.category]

    let requiresPlay = !requiredCategories.isDisjoint(with: playCategories)
    let requiresRecord = !requiredCategories.isDisjoint(with: recordCategories)

    var finalCategory = requestedCategory
    if requiresPlay && requiresRecord {
      finalCategory = .playAndRecord
    } else if requiresPlay {
      finalCategory = .playback
    } else if requiresRecord {
      finalCategory = .record
    }

    let newOptions = session.categoryOptions.subtracting(clearOptions).union(options)

    if finalCategory == session.category && newOptions == session.categoryOptions {
      return
    }

    try? session.setCategory(finalCategory, options: newOptions)
  }
#endif
