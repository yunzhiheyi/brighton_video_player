# brighton_video_player

Brighton is a Flutter video player for Android and iOS. Embed it as a single player in an app screen or use it to build a vertically scrolling short-video Feed.

[中文快速接入](#chinese-quick-start) · [API Reference](#api-reference)

## Technology stack

| Area | Implementation |
| --- | --- |
| UI and controls | Flutter and Dart provide the player widget, playback controller, and Feed UI. |
| Native playback | Flutter’s `video_player` uses Media3 ExoPlayer on Android and AVFoundation’s AVPlayer on iOS. |
| Default network cache | `flutter_video_caching` provides the local HTTP proxy, segment caching, and background download queue. |
| Optional MP4 cache | Brighton’s Dart engine uses HTTP Range requests, a loopback proxy, and a disk cache for byte ranges. Enable it with `RangeVideoCacheAdapter`. |
| Optional native Feed adapters | The repository includes Android Media3 and iOS AVFoundation adapters that keep up to three players for the current and neighboring videos. |

## Architecture

Brighton uses a 4-layer modular architecture so apps can adopt the full player, swap skins, or reuse individual primitives (cache engine, history, playlist, or Feed prewarm pool) independently:

```mermaid
flowchart TB
  subgraph UI["UI Layer (lib/src/ui/)"]
    Skins["Skins: Modern · LiquidGlass · StreamingPro"]
    Atoms["Atoms: SeekBar · Actions · Motion · Tokens"]
    Overlays["Overlays: GestureHUD · NetworkStatus · DiagnosticsOverlay"]
  end
  subgraph Interaction["Interaction Layer (lib/src/interaction/)"]
    Gestures["PlayerGestureLayer · KeyboardHandler · SystemUiCoordinator"]
    Bridge["BrightonSystemBridge · CallbackBrightonSystemBridge"]
  end
  subgraph CoreFeed["Core & Feed Layer (lib/src/core/ & lib/src/feed/)"]
    Controller["BrightonVideoController + Metrics · CacheCoordinator · FrameTracker"]
    Extras["PlaybackHistoryStore · PlaylistController"]
    Feed["BrightonFeedPrewarmPool (L2/L1) · BrightonPrewarmFeedView"]
  end
  subgraph Engine["Engine Layer (lib/src/engine/)"]
    Range["Mp4RangeLoader · Mp4LoopbackProxy · prefetchMp4Head"]
    Cache["FileSpanCache (LRU · TTL · Stats · Clear)"]
  end

  UI --> Interaction --> CoreFeed --> Engine
```

## Features

- **Play network and local video** from HTTP(S) URLs with optional request headers, local files, `file:` URIs, bundled Flutter assets, and readable Android `content://` URIs.
- **Built-in skins & pure-icon adaptive UI**: Choose from `ModernUIDelegate`, `LiquidGlassUIDelegate`, or `StreamingProUIDelegate`, or pass a custom `BrightonVideoUiDelegate`. Supports reactive `volume`, `isMuted`, `playbackSpeed`, `videoFit`, and pluggable `overlays` (`PlayerNetworkStatusOverlay`, `BrightonDiagnosticsOverlay`).
- **Full gesture & keyboard suite**: Horizontal scrub-to-seek, left/right brightness & volume swipes, 3-zone double-tap seek (`-10s` / play-pause / `+10s`), long-press `2.0x` boost, desktop keyboard shortcuts, and optional `BrightonSystemBridge` / `CallbackBrightonSystemBridge` for OS brightness, volume, wake-lock, PiP, and audio focus.
- **Douyin-style vertical Feed prewarming**: `BrightonFeedPrewarmPool` + `BrightonPrewarmFeedView` combine an L2 3-slot sliding-window decoder pool with L1 head-byte prefetch (`prefetchMp4Head`, active-page bandwidth priority), seamless poster fallback, background neighbor release, and `didHaveMemoryPressure` auto-trimming.
- **Bounded LRU disk cache**: `FileSpanCache` enforces persistent cross-restart LRU storage/entry budgets and optional `maxAge` TTL, with `stats()`, `clear()`, `pruneTo()`, and `pruneExpired()`.
- **Standalone history & playlist modules**: Persist resume positions with `MemoryPlaybackHistoryStore`, `FilePlaybackHistoryStore`, and `BrightonPlaybackHistoryBinder`, or coordinate multi-item playback with `BrightonPlaylistController`.
- **Runtime telemetry & developer diagnostics**: Inspect `controller.metrics` (TTFF, init latency, buffer stall count/ratio, route fallbacks) or mount `BrightonDiagnosticsOverlay` to view live playback, disk cache, and Feed L1/L2 prewarm stats.

## Demo

The package gallery shows an iOS simulator recording of opening a local MP4, playing and pausing, seeking, and entering fullscreen. The sample uses an excerpt from [Big Buck Bunny](https://peach.blender.org/about/) © 2008 Blender Foundation / www.bigbuckbunny.org, licensed under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

## Chinese Quick Start

1. 使用 Flutter 3.44.0 和 Dart 3.12.0 或更新版本，执行 `flutter pub add brighton_video_player:^2.0.2`。移动端要求 Android API 24 / iOS 15 或更高版本。Android 播放网络视频时，在主应用的 Manifest 中添加 [联网权限](#1-install)。
2. 将[完整示例](#2-play-a-network-video)复制到 `lib/main.dart`，执行 `flutter run`。页面用 `BrightonVideoPlayer` 显示视频和控件，在 `dispose()` 中释放控制器。
3. 播放本地视频时，把 `sourceUrl` 换成文件选择器返回的路径或已授权的 Android `content://` 地址。内置素材先在应用的 `pubspec.yaml` [声明 assets](#3-play-a-local-file-or-bundled-video)，再传入 `assets/videos/intro.mp4`。
4. 全屏默认沿用应用的方向锁。竖屏应用若需要横屏全屏，可按[全屏示例](#4-configure-fullscreen)传入 `restoreOrientations: const [DeviceOrientation.portraitUp]`。网络视频离线播放前，用 `isCached(checkFull: true)` 确认完整缓存。

## 1. Install

Use Flutter 3.44.0 or later and Dart 3.12.0 or later. For the current mobile backends, target Android API 24 or later and iOS 15 or later.

From your Flutter app directory, run:

```bash
flutter pub add brighton_video_player:^2.0.2
```

For network videos on Android, add the internet permission directly under `<manifest>` in `android/app/src/main/AndroidManifest.xml` so it also applies to release builds:

```xml
<uses-permission android:name="android.permission.INTERNET" />
```

Use HTTPS for network videos on iOS.

## 2. Play a network video

Copy this complete example into `lib/main.dart`, then run `flutter run`. The widget initializes the controller and provides the playback controls. The page disposes its controller when it leaves the widget tree.

```dart
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';

void main() => runApp(const MaterialApp(home: VideoPage()));

class VideoPage extends StatefulWidget {
  const VideoPage({super.key});

  @override
  State<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<VideoPage> {
  late final BrightonVideoController _controller = BrightonVideoController(
    sourceUrl: 'https://flutter.github.io/assets-for-api-docs/assets/videos/bee.mp4',
    autoPlay: true,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: BrightonVideoPlayer(
              controller: _controller,
              fit: BoxFit.contain,
            ),
          ),
        ),
      ),
    );
  }
}
```

To switch videos, create a controller with the new `sourceUrl` and release the old one. If the next player must wait for native resources to be released, call `await oldController.close()`.

## 3. Play a local file or bundled video

Use the same `sourceUrl` parameter with one of these values:

| Source | Value |
| --- | --- |
| File chosen or recorded by the app | The readable file path, for example `pickedFile.path` |
| File URI | A `file:///...` URI, for example `File(path).uri.toString()` |
| Bundled Flutter asset | `assets/videos/intro.mp4` or `asset:///assets/videos/intro.mp4` |
| Android document picker | A `content://...` URI with read access granted to the app |

For bundled video, copy the file into your app and add it under `flutter` in the app's `pubspec.yaml`. Run `flutter pub get` and restart the app.

```yaml
flutter:
  assets:
    - assets/videos/intro.mp4
```

Replace `sourceUrl` in step 2 with `'assets/videos/intro.mp4'` or the path from your file picker. Local playback bypasses network caching. `isCached()` returns `false`, and `removeCache()` leaves your file intact.

## 4. Configure fullscreen

The built-in fullscreen button preserves the app's orientation by default. If your app is normally portrait and should rotate when entering fullscreen, add `import 'package:flutter/services.dart';` and pass the orientations that the host uses outside fullscreen:

```dart
BrightonVideoPlayer(
  controller: _controller,
  restoreOrientations: const [DeviceOrientation.portraitUp],
)
```

The fullscreen route uses landscape by default when orientation management is enabled. Set `fullscreenOrientations` to choose a different orientation.

## Playback Strategy

`BrightonVideoController` supports three routing modes for network videos:

- `BrightonPlaybackStrategy.auto`: start directly unless a local full-cache routing hint is available
- `BrightonPlaybackStrategy.directOnly`: always play the original URL
- `BrightonPlaybackStrategy.proxyPreferred`: prefer local proxy first and fall back to origin if proxy startup fails

For most apps, `auto` is the safest default.

## API Reference

The tables cover the public APIs used to embed the single player and vertical Feed. Constructor parameters are named. Method arguments shown inside braces are named and optional unless marked required.

### BrightonVideoController constructor

| Parameter | Type | Default | Purpose |
| --- | --- | --- | --- |
| `sourceUrl` | `String` | Required | Network URL, local file path, `file:` URI, Flutter asset, or readable Android `content://` URI. |
| `autoPlay` | `bool` | `false` | Request playback when the controller is ready. |
| `loop` | `bool` | `false` | Repeat the video when it ends. |
| `httpHeaders` | `Map<String, String>?` | `null` | Headers used for network playback and caching, such as `Authorization`. |
| `customCacheId` | `String?` | `null` | Optional cache identifier passed to the default adapter as `CUSTOM-CACHE-ID`. |
| `enableBackgroundCaching` | `bool` | `false` | Schedule a background download after initialization when a network source plays directly. |
| `backgroundCacheDelay` | `Duration` | 2 seconds | Delay before scheduling that automatic download. |
| `playbackStrategy` | `BrightonPlaybackStrategy` | `auto` | Choose how network playback routes to the origin or local proxy. |
| `cacheAdapter` | `VideoCacheAdapter?` | `FlutterVideoCacheAdapter()` | Cache and playback-route implementation. |
| `initializationTimeout` | `Duration` | 12 seconds | Time limit for initializing the player on a direct or local source. |
| `proxyTimeout` | `Duration` | 3 seconds | Time limit for initializing the player on a resolved local proxy URL. |
| `viewType` | `VideoViewType?` | Texture view | Render with a texture by default. Pass a view type to override it. |
| `playerFactory` | `BrightonPlayerFactory?` | `null` | Override native player creation. The factory takes `(Uri uri, Map<String, String> headers, VideoViewType viewType)` and returns a `VideoPlayerController`. |
| `frameBinding` | `BrightonFrameBinding?` | `null` | Optional native frame diagnostics binding. |

### Playback methods and state

| Method | Returns | Behavior |
| --- | --- | --- |
| `initialize()` | `Future<void>` | Prepare the player. `BrightonVideoPlayer` calls it automatically. After a manual call, read `isInitialized` and `hasError` to get the outcome. |
| `play()` | `Future<void>` | Request playback. If the video reached the end, replay from the beginning. |
| `pause()` | `Future<void>` | Request a pause, including while the player is buffering. |
| `seekTo(Duration target)` | `Future<void>` | Seek to a position from the start of the video, clamped to zero and the known duration. |
| `enterFullscreen()`, `exitFullscreen()`, `toggleFullscreen()` | `void` | Update the fullscreen state. The attached `BrightonVideoPlayer` manages the fullscreen route. |
| `recoverAfterResume()` | `Future<void>` | Recover a proxy-backed player after the app resumes. The widget calls it automatically. |
| `dispose()` | `void` | Dispose the controller and begin releasing player resources. Use in the owning widget's `State.dispose()`. |
| `close()` | `Future<void>` | Dispose and await resource release. Use before handing playback to a new controller when the old native player must release first. |

Read `position` and `duration` as `Duration` values. `isPlaying` reports the player's current state, while `isPlayRequested` tracks play/pause intent during buffering. Use `isBuffering`, `isCompleted`, and `hasError` to drive controls. Read `errorType` and `errorMessage` when `hasError` is true. Listen to the controller for progress and state changes, `presentation` for changes that affect the video surface and controls, and `events` for playback diagnostics.

### BrightonVideoPlayer constructor

| Parameter | Type | Default | Purpose |
| --- | --- | --- | --- |
| `controller` | `BrightonVideoController` | Required | Playback controller owned by the caller. |
| `key` | `Key?` | `null` | Standard Flutter widget key. |
| `posterUrl` | `String?` | `null` | Poster image shown until the player observes playback progress. |
| `fit` | `BoxFit` | `BoxFit.contain` | Fit mode for the video and poster. |
| `uiDelegate` | `BrightonVideoUiDelegate?` | Built-in UI | Optional delegate for controls and feedback. |
| `showDebugInfo` | `bool` | `false` | Display route, host, and cache state in the player. |
| `autoRotate` | `bool` | `false` | Rotate for landscape video after initialization when `restoreOrientations` is supplied. |
| `fullscreenOrientations` | `List<DeviceOrientation>` | `landscapeLeft` and `landscapeRight` | Orientations used when the player manages fullscreen rotation. |
| `restoreOrientations` | `List<DeviceOrientation>?` | `null` | Host orientations to restore. Leaving it unset preserves the host's orientation policy. |

### Cache API

These methods operate on the controller's `sourceUrl`. Local sources bypass network cache operations, and `isCached()` returns `false` for them.

| Method | Returns | Parameters and behavior |
| --- | --- | --- |
| `preCache({bool downloadNow = true})` | `Future<void>` | Preload the start of the video. The default adapter targets the first two segments. `true` requests downloads immediately, and `false` queues them with the default adapter. |
| `downloadInBackground()` | `Future<void>` | Request full caching. The default adapter schedules downloads. Check full cache status before showing offline availability. |
| `isCached({bool checkFull = false})` | `Future<bool>` | `checkFull: false` checks the initial cache segments. Pass `checkFull: true` to check the full video. The controller bounds each check to 3 seconds. |
| `refreshCacheState()` | `Future<void>` | Update `cacheState` and `cacheStateError`, then notify listeners. |
| `cancelBackgroundDownload()` | `Future<void>` | Cancel pending preparation and downloads for the URL when the adapter supports cancellation. Players sharing that URL may be affected. |
| `removeCache({bool singleFile = false})` | `Future<void>` | Cancel the download and clear cache for the URL. With the default adapter, `false` clears its segment directory and `true` removes the single URL-keyed entry. Use the default for segmented MP4 cache. |

For authenticated sources, supply `httpHeaders` when creating the controller so playback and cache operations use the same headers.

```dart
final cached = await _controller.isCached(checkFull: true);
if (!cached) {
  await _controller.preCache(downloadNow: true);
}
```

### Cache initialization and configuration

Both `BrightonVideoBootstrap.ensureInitialized({BrightonVideoCacheConfig config = const BrightonVideoCacheConfig()})` and `BrightonVideoBootstrap.restorePlaybackHints({BrightonVideoCacheConfig config = const BrightonVideoCacheConfig()})` return `Future<void>`. The first starts the default proxy and loads cache routing hints. The second restores hints without starting the proxy. Set the same configuration once at startup, before the default adapter initializes.

| `BrightonVideoCacheConfig` parameter | Type | Default | Purpose |
| --- | --- | --- | --- |
| `maxMemoryCacheSize` | `int` | 32 MB | Proxy memory cache limit. |
| `maxStorageCacheSize` | `int` | 512 MB | Proxy disk cache limit. |
| `maxConcurrentDownloads` | `int` | 2 | Maximum concurrent proxy downloads. |
| `segmentSize` | `int` | 2 MB | Segment size for the default proxy. |
| `cacheDir` | `String` | `''` | Use the default application cache directory, or pass a custom path. |
| `logPrint` | `bool` | `false` | Enable logs from the default proxy. |

Cache sizes use decimal MB. The optional `RangeVideoCacheAdapter` takes `source: MediaSource`, `loader: Mp4RangeLoader`, and `proxy: Mp4LoopbackProxy` as required arguments. `preloadBytes: int?` defaults to `loader.maxRangeBytes` and must match it. `maxFullDownloadBytes: int` defaults to 512 MiB. With this adapter, use the same URL and headers in the controller and `MediaSource`. `preCache(downloadNow: false)` skips the preload, and full download waits for complete cache coverage. See the [Range adapter source](lib/src/range_cache_adapter.dart) and the [custom cache interface](lib/src/cache_adapter.dart).

### Custom controls and error UI

`ModernUIDelegate` accepts `errorTitle: String = '视频加载失败'`, `retryLabel: String = '点击重试'`, and `errorBuilder: BrightonVideoErrorBuilder? = null`. The builder takes `(BuildContext context, String message, VoidCallback retry)` and returns a `Widget`.

All `BrightonVideoUiDelegate` callbacks return a `Widget`. The shared types are `BuildContext` for `context`, `BrightonVideoController` for `controller`, and `bool` for `showControls` and `isScrubbing`.

| Method | Callback parameters |
| --- | --- |
| `buildBackground(context, showControls)` | Flutter context and control visibility. |
| `buildTopBar(context, controller, showControls)` | Context, active controller, and control visibility. |
| `buildCenterControl(context, controller, showControls, isScrubbing, restartControls)` | Context, controller, control visibility, drag state, and a `VoidCallback` that restarts the auto-hide timer for visible controls. |
| `buildBottomBar(context, controller, showControls, isScrubbing, displayPosition, onSeek)` | Context, controller, visibility, drag state, drag position as `Duration`, and `ValueChanged<Duration>` to submit a seek target. Use `controller.position` outside a drag. |
| `buildLoading(context)` | Context for loading feedback. |
| `buildError(context, errorMsg, onRetry)` | Context, a `String` display message, and a `VoidCallback` to retry. |
| `buildPoster(context, posterUrl, fit)` | Context, poster URL as `String?`, and `BoxFit`. |

### Vertical Feed

| `BrightonFeedController<T>` parameter | Default | Purpose |
| --- | --- | --- |
| `loadPage: BrightonFeedLoader<T>` | Required | Receives a `BrightonFeedRequest` and returns `Future<BrightonFeedPage<T>>`. |
| `itemId: String Function(T item)` | Required | Stable ID for item selection and deduplication. |
| `mediaBuilder: BrightonFeedMedia Function(T item)` | Required | Map each item to its authorized media source and byte length. |
| `playback: BrightonFeedPlayback` | Required | Playback adapter for the feed. |
| `loadAhead: int` | `2` | Request another page when at most this many items remain after the current item. |
| `initialIndex: int` | `0` | Zero-based item to select on the first loaded page. Later refreshes select the first item. |
| `requestTimeout: Duration` | 15 seconds | Time limit for each metadata request. |

The loader reads `request.cursor` (an `Object?`), `request.isRefresh`, and `request.isTailCheck`. Connect `request.cancelled` (`Future<void>`) to the HTTP client to cancel obsolete requests. `request.isCancelled` reports whether cancellation was requested. Return `BrightonFeedPage<T>(items: ..., hasMore: ..., nextCursor: ...)`. The list and availability flag are required. The cursor defaults to `null`. `BrightonFeedMedia` requires `source: MediaSource` and `contentLength: int` in bytes.

| `BrightonFeedView<T>` parameter | Default | Purpose |
| --- | --- | --- |
| `controller: BrightonFeedController<T>` | Required | Controller for this view. |
| `key: Key?` | `null` | Standard Flutter widget key. |
| `overlayBuilder: BrightonFeedOverlayBuilder<T>` | Required | Receives `(BuildContext context, T item, int index)` and returns a page overlay. |
| `posterBuilder: Widget Function(BuildContext context, T item)?` | `null` | Build the poster for an item. |
| `strings: BrightonFeedStrings` | Built-in Chinese copy | Supply localized loading, empty-state, and error labels. |
| `errorBuilder: BrightonFeedErrorBuilder?` | `null` | Receives `(BuildContext context, BrightonFeedErrorKind kind, VoidCallback? retry)` and returns a widget. The retry action is null on a release failure. |

`BrightonFeedStrings` uses default Chinese text for any omitted field. Set `empty`, `noMore`, and `checkForMore` for list states, `checking`, `loadingNext`, `buffering`, and `preparing` for loading states, `loadingLabel` for accessibility, and `releaseFailed`, `refreshFailed`, `playbackFailed`, and `pageFailed` for error states.

| `BrightonFeedController<T>` method | Returns | Behavior |
| --- | --- | --- |
| `initialize()`, `refresh()` | `Future<void>` | Load the first page or reload from the beginning. The view initializes its controller automatically. |
| `loadMore({bool retry = false})` | `Future<void>` | Append the next page. Pass `retry: true` after a pagination failure. |
| `checkTail()` | `Future<void>` | At the last item in the foreground, check for new items even after reaching the end. |
| `select(int index, {bool force = false})` | `Future<void>` | Select a zero-based item. Use `force: true` to reselect the current item explicitly. |
| `setPlaying(bool playing)` | `Future<void>` | Request play with `true` or pause with `false`. |
| `seek(Duration target)` | `Future<bool>` | Seek within the current item. Returns `false` if seeking is unavailable or fails. |
| `suspend()`, `foreground()` | `Future<void>` | Notify the feed when a route or tab becomes hidden or visible. Returning to the foreground leaves it paused. |
| `close()`, `dispose()` | `Future<void>`, `void` | Await `close()` before handing playback to a new route. Call `dispose()` from the owning State to dispose the controller and its adapter. |

Read `items`, `index`, `currentItem`, `hasMore`, and the load/error fields for list state. Listen to `playback.progress` for `BrightonFeedProgress`, which contains the active item ID, position, duration, play/buffer state, and optional error. For a full setup with pagination and native adapters, see the [Feed integration guide](docs/flutter-feed-integration.md).

For lower-level integrations that manage a single active controller, use `BrightonFeedSession(prefetch: ..., controllerFactory: ..., activationTimeout: ...)`. Pass a `FeedPrefetchCoordinator` and a factory that takes a `MediaSource` and returns a `BrightonVideoController`. `activationTimeout` defaults to 15 seconds for release and initialization waits.

| Method | Returns | Behavior |
| --- | --- | --- |
| `activate(MediaSource source, {MediaSource? next})` | `BrightonFeedActivation` | Select `source` and optionally prefetch `next`. Await `activation.ready` for the controller. It resolves to `null` if cancelled before readiness and reports initialization failures as errors. |
| `activation.cancel()`, `activation.cancelAndWait()` | `void`, `Future<void>` | Revoke the activation immediately. Use `cancelAndWait()` to await player release. |
| `close()` | `Future<void>` | Close the session and await pending activation and release work. |

## Example

The GitHub repository includes a full example app with local native adapters. It demonstrates:

- standard playback with poster support
- fullscreen toggle
- cache status inspection
- pre-cache, full download, and remove-cache actions
- debug route overlay for proxy/direct playback

Run it with:

```bash
git clone https://github.com/yunzhiheyi/brighton_video_player.git
cd brighton_video_player/example
flutter pub get
flutter run
```

## Custom UI Delegate

Pass your own delegate to `BrightonVideoPlayer(uiDelegate: ...)`:

```dart
import 'package:flutter/material.dart';
import 'package:brighton_video_player/brighton_video_player.dart';

class SimpleUiDelegate extends BrightonVideoUiDelegate {
  @override
  Widget buildBackground(BuildContext context, bool showControls) {
    return Container(color: showControls ? Colors.black38 : Colors.transparent);
  }

  @override
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  ) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildCenterControl(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    VoidCallback restartControls,
  ) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildBottomBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    Duration displayPosition,
    ValueChanged<Duration> onSeek,
  ) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildLoading(BuildContext context) =>
      const Center(child: CircularProgressIndicator());

  @override
  Widget buildError(
    BuildContext context,
    String errorMsg,
    VoidCallback onRetry,
  ) {
    return Center(child: Text(errorMsg));
  }

  @override
  Widget buildPoster(BuildContext context, String? posterUrl, BoxFit fit) {
    return Container(color: Colors.black);
  }
}
```

## Quick Recipes (Skins, Prewarmed Feed, Cache, Bridge & Diagnostics)

### Douyin-style vertical Feed (L2 3-slot decoder pool + L1 head-byte prefetch)

```dart
final pool = BrightonFeedPrewarmPool<MyVideoItem>(
  dataPrefetchAhead: 4,
  dataPrefetcher: (item, token) => prefetchMp4Head(
    rangeLoader,
    item.toMediaSource(),
    chunks: 2,
    registerCancel: token.onCancel,
    isCancelled: () => token.isCancelled,
  ),
  controllerBuilder: (item, autoPlay) => BrightonVideoController(
    sourceUrl: item.url,
    autoPlay: autoPlay,
    loop: true,
    playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
    cacheAdapter: RangeVideoCacheAdapter(
      source: item.toMediaSource(),
      loader: rangeLoader,
      proxy: loopbackProxy,
    ),
  ),
);

BrightonPrewarmFeedView<MyVideoItem>(
  pool: pool,
  fit: BoxFit.contain,
  posterUrlBuilder: (item) => item.posterUrl,
  overlayBuilder: (context, item, index, controller, isActive) =>
      MyFeedOverlay(item: item, controller: controller, isActive: isActive),
);
```

### Skins, System Bridge & Developer Diagnostics Overlay

```dart
BrightonVideoPlayer(
  controller: controller,
  uiDelegate: LiquidGlassUIDelegate(title: 'Demo Video'),
  systemBridge: CallbackBrightonSystemBridge(
    onSetScreenBrightness: (v) async => /* screen_brightness */,
    onSetSystemVolume: (v) async => /* volume_controller */,
    onSetKeepScreenOn: (on) async => /* wakelock_plus */,
    onRequestAudioFocus: () async => true,
  ),
  overlays: [
    PlayerNetworkStatusOverlay(controller: controller, status: networkStatus),
    BrightonDiagnosticsOverlay(
      controller: controller,
      visible: showDiagnostics,
      cacheStatsLoader: spanCache.stats,
    ),
  ],
);
```

### Bounded LRU Disk Cache Management

```dart
final cache = FileSpanCache(
  cacheDir,
  maxStorageBytes: 512 * 1024 * 1024,
  maxEntries: 1024,
  maxAge: const Duration(days: 7),
);
final stats = await cache.stats();
final freedBytes = await cache.clear();
```

## Notes

- `BrightonVideoPlayer` owns presentation only. Playback state and cache actions live on `BrightonVideoController`.
- `fit` applies to the video surface as well as the poster.
- The default UI is intentionally minimal. Use a custom delegate if you need branding, extra buttons, or different gestures.

## Optional playback engines

The repository example and its optional local native adapters require Flutter 3.47.0 or later and Dart 3.13.0 or later.

Auto routing now uses only an optional in-memory full-cache hint. Unknown cache state starts directly, with cache inspection after initialization. Direct playback does not require awaiting proxy bootstrap before runApp. Background full-file caching is disabled by default; the explicit download method schedules work and does not certify full-file completion.

The controller serializes initialization, seek and play intent, and exposes monotonic diagnostic events through `controller.events`. Native initialization, position progress and completion of a seek call are not proof of a visible frame. Custom adapters may implement the optional synchronous `VideoCachePlaybackHint` interface without changing the existing cache interface.

Pass `VIDEO_URL` and `PLAYBACK_STRATEGY` (`direct`, `proxy`, `auto`, or `range`) to the example through `--dart-define`. Use these flags to try an optional backend or diagnostics.

| Flag | Example feature |
| --- | --- |
| `NATIVE_FRAME_EVIDENCE=true` | Native frame diagnostics on iOS and Android |
| `NATIVE_SHARED_CACHE=true` | Android native shared MP4 cache |
| `IOS_RANGE_PREROLL=true` | iOS MP4 range loading and preroll |
| `IOS_NATIVE_FEED=true` | iOS native vertical Feed |
| `ANDROID_NATIVE_FEED=true` | Android native vertical Feed |

## Startup Cache Hints & Recent API Updates

- **Cold-start routing hints**: Call `await BrightonVideoBootstrap.restorePlaybackHints()` during app startup to restore up to 128 SHA-256 full-cache routing hints without starting the proxy or scanning media files. `BrightonVideoBootstrap.ensureInitialized()` also restores hints automatically.
- **Orientation lock safety**: `BrightonVideoPlayer.restoreOrientations` now defaults to `null`, so the player does not overwrite the host app's orientation lock unless `restoreOrientations` is explicitly supplied (including when using `autoRotate: true` or fullscreen rotation).
- **Cleartext HTTP header guard**: `MediaSource(allowInsecureHeaders: false, ...)` rejects plaintext `http://` URLs with host headers (default remains `true` for compatibility).
- **Feed customization, prewarming, and native disk cache sizing**:
  - `BrightonFeedView` supports `strings` (`BrightonFeedStrings`) and `errorBuilder`; `ModernUIDelegate` supports `errorTitle`, `retryLabel`, and `errorBuilder`. See the [integration contract](docs/flutter-feed-integration.md).
  - `BrightonIOSFeedPlayback(fit: ...)` and `BrightonAndroidFeedPlayback(fit: ...)` support `BoxFit` (default `BoxFit.contain`).
  - Before opening a Feed route, call `BrightonIOSRangeCache().prewarm(...)` or `BrightonAndroidSharedCache().prewarm(...)` to warm the first item's leading bytes.
  - Before first native cache read/write, call `BrightonIOSRangeCache().configure(maxStorageBytes: ...)` (default 256 MiB) or `BrightonAndroidSharedCache().configure(maxStorageBytes: ...)` (default 128 MiB) to configure the disk budget.
- **Collector host allowlist**: `tool/collect_housebell_samples.py --verify` requires explicit `--allow-media-host` entries for every media and redirect host.
