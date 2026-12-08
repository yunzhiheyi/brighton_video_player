// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package dev.brighton.videoplayer

import android.app.Activity
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.LongSparseArray
import androidx.annotation.VisibleForTesting
import androidx.core.util.size
import androidx.core.util.isEmpty
import io.flutter.FlutterInjector
import io.flutter.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import java.lang.ref.WeakReference
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.BinaryMessenger
import dev.brighton.videoplayer.AndroidVideoPlayerApi.Companion.setUp
import dev.brighton.videoplayer.VideoPlayerInstanceApi.Companion.setUp
import dev.brighton.videoplayer.platformview.PlatformVideoViewFactory
import dev.brighton.videoplayer.platformview.PlatformViewVideoPlayer
import dev.brighton.videoplayer.texture.TextureVideoPlayer
import io.flutter.view.TextureRegistry
import io.flutter.view.TextureRegistry.SurfaceProducer

internal typealias PlatformViewPlayerConstructor =
    (
        context: Context,
        events: VideoPlayerCallbacks,
        asset: VideoAsset,
        options: VideoPlayerOptions) -> PlatformViewVideoPlayer

internal typealias TexturePlayerConstructor =
    (
        context: Context,
        events: VideoPlayerCallbacks,
        surfaceProducer: SurfaceProducer,
        asset: VideoAsset,
        options: VideoPlayerOptions) -> TextureVideoPlayer

/** Android platform implementation of the BrightonVideoPlayerPlugin. */
class BrightonVideoPlayerPlugin
/** Register this with the v2 embedding for the plugin to respond to lifecycle callbacks. */
: FlutterPlugin, ActivityAware, AndroidVideoPlayerApi {
  private val videoPlayers = LongSparseArray<VideoPlayer>()
  private val mainHandler = Handler(Looper.getMainLooper())
  private var frameChannel: MethodChannel? = null
  private var feedChannel: MethodChannel? = null
  private var feed: BrightonFeedCoordinator? = null
  private var hostActivity: WeakReference<Activity>? = null
  private val sources = mutableMapOf<Long, BrightonCacheDescriptor>()
  private var cacheChannel: MethodChannel? = null
  private var sharedCache: BrightonSharedCache? = null
  private var flutterState: FlutterState? = null
  private val sharedOptions = VideoPlayerOptions()
  private var nextPlayerIdentifier: Long = 1

  private val createPlatformViewPlayer: PlatformViewPlayerConstructor
  private val createTexturePlayer: TexturePlayerConstructor

  constructor() : this(null, null)

  @VisibleForTesting
  internal constructor(
      createPlatformViewPlayer: PlatformViewPlayerConstructor?,
      createTexturePlayer: TexturePlayerConstructor?
  ) {
    this.createPlatformViewPlayer = createPlatformViewPlayer ?: PlatformViewVideoPlayer::create
    this.createTexturePlayer = createTexturePlayer ?: TextureVideoPlayer::create
  }

  override fun onAttachedToEngine(binding: FlutterPluginBinding) {
    sharedCache = BrightonSharedCache(binding.applicationContext).also { it.warmUp() }
    cacheChannel = MethodChannel(binding.binaryMessenger, "brighton.dev/android_shared_cache").also {
      it.setMethodCallHandler(sharedCache)
    }
    feedChannel = MethodChannel(binding.binaryMessenger, "brighton.dev/android_feed").also { channel ->
      channel.setMethodCallHandler { call, result ->
        try {
          if (call.method == "open") {
            check(feed == null && videoPlayers.isEmpty()) { "feed_busy" }
            val limit = (call.arguments as? Map<*, *>)?.get("maxPlayers") as? Int ?: 2
            check(limit in 2..3)
            val coordinator = BrightonFeedCoordinator(
              binding.applicationContext,
              limit,
              hostActivity = hostActivity?.get(),
            ) { token, state ->
              channel.invokeMethod("stateChanged", mapOf("feedToken" to token, "state" to state))
            }
            feed = coordinator
            result.success(mapOf("feedToken" to coordinator.token, "maxPlayers" to coordinator.maxPlayers,
              "backend" to "android_media3", "output" to "surface_texture"))
          } else {
            val coordinator = feed
            if (coordinator == null) result.error("feed_closed", "Feed lease unavailable", null)
            else {
              coordinator.handle(call, result)
              if (call.method == "close" && (call.arguments as? Map<*, *>)?.get("feedToken") == coordinator.token) feed = null
            }
          }
        } catch (_: Exception) { result.error("feed_rejected", "Feed request rejected", null) }
      }
    }
    frameChannel = MethodChannel(binding.binaryMessenger, "brighton.dev/android_frame_evidence").also { channel ->
      channel.setMethodCallHandler { call, result ->
        val args = call.arguments as? Map<*, *>
        val id = (args?.get("playerId") as? Number)?.toLong()
        val player = id?.let { videoPlayers[it] }
        if (player == null) {
          result.success(null)
        } else when (call.method) {
          "arm" -> {
            val source = sources[id]
            val authorized = source == null || try { source.checkAccess(System.currentTimeMillis()); source.digest == args["resourceDigest"] } catch (_: BrightonCacheRejected) { false }
            val armed = authorized && player.brightonFrameProbe.arm(args)
            if (armed) {
              player.brightonFrameProbe.onEvent = { event ->
                mainHandler.post {
                  frameChannel?.invokeMethod("frame", mapOf("playerId" to id, "event" to event))
                }
              }
            }
            result.success(armed)
          }
          "read" -> result.success(player.brightonFrameProbe.snapshot())
          "disarm" -> {
            (args["ticket"] as? Number)?.toLong()?.let { player.brightonFrameProbe.disarm(it) }
            result.success(null)
          }
          else -> result.notImplemented()
        }
      }
    }
    val injector = FlutterInjector.instance()
    val flutterState =
        FlutterState(
            binding.applicationContext,
            binding.binaryMessenger,
            { asset: String -> injector.flutterLoader().getLookupKeyForAsset(asset) },
            { asset: String, packageName: String ->
              injector.flutterLoader().getLookupKeyForAsset(asset, packageName)
            },
            binding.textureRegistry)
    this.flutterState = flutterState
    flutterState.startListening(this, binding.binaryMessenger)

    binding.platformViewRegistry.registerViewFactory(
        "brighton.dev/native_video_android", PlatformVideoViewFactory(videoPlayers::get))
  }

  override fun onDetachedFromEngine(binding: FlutterPluginBinding) {
    if (flutterState == null) {
      Log.wtf(TAG, "Detached from the engine before registering to it.")
    }
    feed?.close()
    feed = null
    feedChannel?.setMethodCallHandler(null)
    feedChannel = null
    frameChannel?.setMethodCallHandler(null)
    frameChannel = null
    cacheChannel?.setMethodCallHandler(null)
    cacheChannel = null
    sharedCache?.close()
    sharedCache = null
    flutterState?.stopListening(binding.binaryMessenger)
    flutterState = null
    hostActivity = null
    onDestroy()
  }

  override fun onAttachedToActivity(binding: ActivityPluginBinding) {
    hostActivity = WeakReference(binding.activity)
    feed?.setHostActivity(binding.activity)
  }

  override fun onDetachedFromActivityForConfigChanges() {
    hostActivity = null
    feed?.setHostActivity(null)
  }

  override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
    hostActivity = WeakReference(binding.activity)
    feed?.setHostActivity(binding.activity)
  }

  override fun onDetachedFromActivity() {
    hostActivity = null
    feed?.setHostActivity(null)
  }

  private fun disposeAllPlayers() {
    val owned = (0 until videoPlayers.size).map { videoPlayers.valueAt(it) }
    owned.forEach { it.dispose() }
    videoPlayers.clear()
    sources.clear()
  }

  // TODO(stuartmorgan): Fix the fact that this is called directly from an integration test, and
  //   make it private.
  @VisibleForTesting
  fun onDestroy() {
    // The whole FlutterView is being destroyed. Here we release resources acquired for all
    // instances
    // of VideoPlayer. Once https://github.com/flutter/flutter/issues/19358 is resolved this may
    // be replaced with just asserting that videoPlayers.isEmpty().
    // https://github.com/flutter/flutter/issues/20989 tracks this.
    disposeAllPlayers()
  }

  override fun initialize() {
    if (!videoPlayers.isEmpty()) { feed?.close(); feed = null }
    disposeAllPlayers()
  }

  override fun createForPlatformView(options: CreationOptions): Long {
    check(feed == null) { "Feed requires a texture" }
    val flutterState =
        this.flutterState
            ?: throw IllegalStateException("Cannot create a player when no engine is attached")
    val (startPositionMs, cleanHeaders) = extractStartPositionMs(options.httpHeaders)
    val videoAsset = videoAssetWithOptions(options, cleanHeaders)

    val id = nextPlayerIdentifier++
    val streamInstance = id.toString()
    val playerOptions = VideoPlayerOptions(sharedOptions)
    playerOptions.backBufferDurationMs = options.backBufferDurationMs
    playerOptions.startPositionMs = startPositionMs

    val videoPlayer: VideoPlayer =
        createPlatformViewPlayer(
            flutterState.applicationContext,
            VideoPlayerEventCallbacks.bindTo(flutterState.binaryMessenger, streamInstance),
            videoAsset,
            playerOptions)

    registerPlayerInstance(videoPlayer, id, flutterState.binaryMessenger)
    return id
  }

  override fun createForTextureView(options: CreationOptions): TexturePlayerIds {
    val coordinator = feed
    if (coordinator != null) check(videoPlayers.size < coordinator.maxPlayers && options.uri.startsWith("brighton-cache:")) { "Feed player budget or source rejected" }
    val flutterState =
        this.flutterState
            ?: throw IllegalStateException("Cannot create a player when no engine is attached")
    val (startPositionMs, cleanHeaders) = extractStartPositionMs(options.httpHeaders)
    val videoAsset = videoAssetWithOptions(options, cleanHeaders)

    val id = nextPlayerIdentifier++
    val streamInstance = id.toString()
    val handle = flutterState.textureRegistry.createSurfaceProducer()
    val playerOptions = VideoPlayerOptions(sharedOptions)
    playerOptions.backBufferDurationMs = options.backBufferDurationMs
    playerOptions.nativeFeed = coordinator != null
    playerOptions.startPositionMs = startPositionMs

    val videoPlayer: VideoPlayer =
        createTexturePlayer(
            flutterState.applicationContext,
            VideoPlayerEventCallbacks.bindTo(flutterState.binaryMessenger, streamInstance),
            handle,
            videoAsset,
            playerOptions)

    if (options.uri.startsWith("brighton-cache:")) sources[id] = checkNotNull(sharedCache).descriptor(options.uri)
    if (coordinator != null) coordinator.enroll(id, videoPlayer as TextureVideoPlayer, checkNotNull(sources[id]))
    registerPlayerInstance(videoPlayer, id, flutterState.binaryMessenger)
    return TexturePlayerIds(id, handle.id())
  }

  private fun videoAssetWithOptions(
      options: CreationOptions,
      httpHeaders: Map<String, String>
  ): VideoAsset {
    val uri = options.uri
    if (uri.startsWith("brighton-cache:")) {
      require(httpHeaders.isEmpty() && options.formatHint == null) { "Cache source must use its registered MP4 descriptor" }
      return checkNotNull(sharedCache).asset(uri)
    }
    if (uri.startsWith("asset:")) {
      return VideoAsset.fromAssetUrl(uri)
    } else if (uri.startsWith("rtsp:")) {
      return VideoAsset.fromRtspUrl(uri)
    } else {
      val streamingFormat =
          when (options.formatHint) {
            PlatformVideoFormat.SS -> VideoAsset.StreamingFormat.SMOOTH
            PlatformVideoFormat.DASH -> VideoAsset.StreamingFormat.DYNAMIC_ADAPTIVE
            PlatformVideoFormat.HLS -> VideoAsset.StreamingFormat.HTTP_LIVE
            null -> VideoAsset.StreamingFormat.UNKNOWN
          }
      return VideoAsset.fromRemoteUrl(uri, streamingFormat, httpHeaders, options.userAgent)
    }
  }

  private fun registerPlayerInstance(player: VideoPlayer, id: Long, messenger: BinaryMessenger) {
    // Set up the instance-specific API handler, and make sure it is removed when the player is
    // disposed.
    val channelSuffix = id.toString()
    setUp(messenger, player, channelSuffix)
    player.setDisposeHandler {
      feed?.removed(id)
      sources.keys.removeAll { it == id }
      videoPlayers.remove(id)
      VideoPlayerInstanceApi.setUp(messenger, null, channelSuffix)
    }

    videoPlayers.put(id, player)
  }

  private fun getPlayer(playerId: Long): VideoPlayer {
    val player = videoPlayers.get(playerId)

    // Avoid a very ugly un-debuggable NPE that results in returning a null player.
    if (player == null) {
      var message = "No player found with playerId <$playerId>"
      if (videoPlayers.isEmpty()) {
        message += " and no active players created by the plugin."
      }
      throw IllegalStateException(message)
    }

    return player
  }

  override fun dispose(playerId: Long) {
    val player = getPlayer(playerId)
    player.dispose()
    videoPlayers.remove(playerId)
  }

  override fun setMixWithOthers(mixWithOthers: Boolean) {
    sharedOptions.mixWithOthers = mixWithOthers
  }

  override fun getLookupKeyForAsset(asset: String, packageName: String?): String {
    flutterState?.let {
      return (if (packageName == null) it.keyForAsset(asset)
      else it.keyForAssetAndPackageName(asset, packageName))
    }
    Log.wtf(TAG, "Called lookupKeyForAsset without an engine attached.")
    return ""
  }

  private class FlutterState(
      val applicationContext: Context,
      val binaryMessenger: BinaryMessenger,
      val keyForAsset: (String) -> String,
      val keyForAssetAndPackageName: (asset: String, packageName: String) -> String,
      val textureRegistry: TextureRegistry
  ) {
    fun startListening(methodCallHandler: BrightonVideoPlayerPlugin?, messenger: BinaryMessenger) {
      setUp(messenger, methodCallHandler)
    }

    fun stopListening(messenger: BinaryMessenger) {
      AndroidVideoPlayerApi.setUp(messenger, null)
    }
  }

  companion object {
    private const val TAG = "BrightonVideoPlayerPlugin"
    internal const val START_POSITION_MS_HEADER = "X-Brighton-Start-Position-Ms"

    internal fun extractStartPositionMs(
        headers: Map<String, String>
    ): Pair<Long?, Map<String, String>> {
      var startMs: Long? = null
      var filtered: MutableMap<String, String>? = null
      for ((key, value) in headers) {
        if (key.equals(START_POSITION_MS_HEADER, ignoreCase = true)) {
          val parsed = value.trim().toLongOrNull()
          if (parsed != null && parsed > 0L) {
            startMs = parsed
          }
          if (filtered == null) {
            filtered = LinkedHashMap(headers.size)
            for ((prevKey, prevVal) in headers) {
              if (prevKey == key) break
              filtered[prevKey] = prevVal
            }
          }
        } else {
          filtered?.put(key, value)
        }
      }
      return startMs to (filtered ?: headers)
    }
  }
}
