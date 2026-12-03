# brighton_video_player

A Flutter video player package with built-in caching support.

[中文快速接入](#中文快速接入)

## Demo

The package gallery shows an iOS simulator recording of opening a local MP4, playing and pausing, seeking, and entering fullscreen. The sample uses an excerpt from [Big Buck Bunny](https://peach.blender.org/about/) © 2008 Blender Foundation / www.bigbuckbunny.org, licensed under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

## 中文快速接入

1. 使用 Flutter 3.44.0 和 Dart 3.12.0 或更新版本，执行 `flutter pub add brighton_video_player:^2.0.0`。移动端要求 Android API 24 / iOS 15 或更高版本。Android 播放网络视频时，在主应用的 Manifest 中添加 [联网权限](#1-install)。
2. 将[完整示例](#2-play-a-network-video)复制到 `lib/main.dart`，执行 `flutter run`。页面用 `BrightonVideoPlayer` 显示视频和控件，在 `dispose()` 中释放控制器。
3. 播放本地视频时，把 `sourceUrl` 换成文件选择器返回的路径或已授权的 Android `content://` 地址。内置素材先在应用的 `pubspec.yaml` [声明 assets](#3-play-a-local-file-or-bundled-video)，再传入 `assets/videos/intro.mp4`。
4. 全屏默认沿用应用的方向锁。竖屏应用若需要横屏全屏，可按[全屏示例](#4-configure-fullscreen)传入 `restoreOrientations: const [DeviceOrientation.portraitUp]`。网络视频离线播放前，用 `isCached(checkFull: true)` 确认完整缓存。

## Flutter short-video Feed

`BrightonFeedView<T>` and `BrightonFeedController<T>` provide vertical paging, Flutter business overlays, horizontal scrubbing, pull-to-refresh and cursor pagination. Optional native adapters use up to three players. See the [integration contract](docs/flutter-feed-integration.md) for API callbacks, cancellation and route disposal. Validation and demo packages are in the [batch report](docs/playback-engine-batch15-flutter-feed-validation.md).

## Features

- Unified controller API for play/pause/seek/fullscreen
- Caching helpers (`preCache`, background download, cache check, cache removal)
- Proxy-to-origin fallback for safer playback startup
- `BoxFit` support for both poster and video rendering
- A ready-to-use player widget: `BrightonVideoPlayer`
- UI delegate extension point for custom skins

The MP4 engine provides an opt-in `RangeVideoCacheAdapter`, revocable Feed sessions, aligned L2 prefetch and an awaitable `controller.close()`. It remains behind explicit selection pending real HTTP and device acceptance. See [integration and validation](docs/playback-engine-batch3-validation.md).

## 1. Install

Use Flutter 3.44.0 or later and Dart 3.12.0 or later. For the current mobile backends, target Android API 24 or later and iOS 15 or later.

From your Flutter app directory, run:

```bash
flutter pub add brighton_video_player:^2.0.0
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

- `BrightonPlaybackStrategy.auto`: prefer direct playback, but use proxy when the file is already fully cached
- `BrightonPlaybackStrategy.directOnly`: always play the original URL
- `BrightonPlaybackStrategy.proxyPreferred`: prefer local proxy first and fall back to origin if proxy startup fails

For most apps, `auto` is the safest default.

## Cache API

`BrightonVideoController` exposes:

- `Future<void> preCache({bool downloadNow = true})`
- `Future<void> downloadInBackground()`
- `Future<bool> isCached({bool checkFull = false})`
- `Future<void> cancelBackgroundDownload()`
- `Future<void> removeCache({bool singleFile = false})`

Direct playback needs no bootstrap. Cache operations initialize the proxy on demand. You can call `BrightonVideoBootstrap.ensureInitialized()` to configure or warm it before the first cache operation.

```dart
final cached = await _controller.isCached(checkFull: true);
if (!cached) {
  await _controller.preCache(downloadNow: true);
}
```

Use `downloadInBackground()` to request the full file. With the default cache adapter, the call schedules work. Check `isCached(checkFull: true)` before showing the video as ready for offline playback. To clear only the current video's cache, call `await _controller.removeCache(singleFile: true)`.

For authenticated media, pass `httpHeaders` to the controller so playback and cache lookup use the same request headers.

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

## Notes

- `BrightonVideoPlayer` owns presentation only. Playback state and cache actions live on `BrightonVideoController`.
- `fit` applies to the video surface as well as the poster.
- The default UI is intentionally minimal. Use a custom delegate if you need branding, extra buttons, or different gestures.

## Migration Notes

Old names are still available as compatibility aliases:
- `CachedVideoPlayer` -> `BrightonVideoPlayer`
- `JVideoController` -> `BrightonVideoController`
- `BrightonVideoUiDelegate` -> `JVideoUIDelegate`

For new code, use the `Brighton*` names.


## Optional playback engines and validation

The repository example and its optional local native adapters require Flutter 3.47.0 or later and Dart 3.13.0 or later. Physical-device acceptance of the optional backends remains pending.

Auto routing now uses only an optional in-memory full-cache hint. Unknown cache state starts directly, with cache inspection after initialization. Direct playback does not require awaiting proxy bootstrap before runApp. Background full-file caching is disabled by default; the explicit download method schedules work and does not certify full-file completion.

The controller serializes initialization, seek and play intent, and exposes monotonic diagnostic events through `controller.events`. Native initialization, position progress and completion of a seek call are not proof of a visible frame. Custom adapters may implement the optional synchronous `VideoCachePlaybackHint` interface without changing the existing cache interface.

See the [implementation checklist](docs/playback-engine-tasks.md) and [latest validation record](docs/playback-engine-batch6-validation.md). Run `./tool/check.sh` in a normal development environment. The example accepts VIDEO_URL and PLAYBACK_STRATEGY (`direct`, `proxy`, `auto`, `range`) through dart-define.

The optional iOS Texture experiment and portrait demo are documented in the [native validation](docs/playback-engine-batch9-native-validation.md). Default published backends remain unchanged. The experiment/example require Flutter >=3.47 / Dart >=3.13; visible-frame and device acceptance remain pending.

The optional Android Media3 experiment and emulator route matrix are documented in [batch 9 Android validation](docs/playback-engine-batch9-android-validation.md). Pre-render PTS metadata and no-PTS first-render callbacks remain separate; the official default backend and portrait demo are preserved.

Android native MP4 prefetch and playback can now share an explicitly authorized cache in a separate experiment: [batch 9 native cache validation](docs/playback-engine-batch9-native-cache-validation.md). Enable `NATIVE_SHARED_CACHE=true` in the example; the no-flag default is unchanged.

iOS MP4 incremental resource loading, shared memory ranges and cancellable preroll are available behind `IOS_RANGE_PREROLL=true`; see [iOS range/preroll validation](docs/playback-engine-batch9-ios-range-preroll-validation.md). The demo stays portrait and preparation remains separate from output evidence.

The optional iOS native Feed prototype reuses a decoded standby player/item/texture with native audio grants, output-consumption rollback and data-only fallback. Enable `IOS_NATIVE_FEED=true` for the portrait example. See [batch validation and limits](docs/playback-engine-batch10-ios-native-feed-validation.md); this is not complete cross-platform or physical-device L3 acceptance.

Android now has an opt-in native Feed prototype (`ANDROID_NATIVE_FEED=true`) that retains the same ExoPlayer/Surface, coordinates audio focus, rejects revoked control revisions and falls back to data-only reprepare. The demo stays portrait. See [Android Feed validation and limits](docs/playback-engine-batch10-android-native-feed-validation.md); physical-device output/audio/performance gates remain open.

The Housebell portrait Feed demo now uses 15 real source videos, page-owned textures and bounded prediction; Android Profile playback and later target metadata checks passed for all 15. iOS cold startup and rotation are now fixed; its simulator swipe/continued-playback/later-target checks also pass 15/15 with 11 retained L3 takes. Physical-device and release performance acceptance remain open. See [Android batch 11](docs/playback-engine-batch11-housebell-swipe-validation.md) and [iOS follow-up](docs/playback-engine-batch12-ios-cold-start-validation.md).

The first fast-swipe batch cancels obsolete native initialization/preparation/prefetch waits, coalesces pending selections, and preserves control-command ordering on both platforms. It retains two slots and portrait page swipes. Controlled preemption and real-source network failures are recorded separately in the [fast-swipe validation](docs/playback-engine-batch13-fast-swipe-validation.md).

The next batch adds negotiated three-slot native Feed pooling, independent neighbour preparation, finite validated supply resume and selected-source recovery. Housebell remains a portrait swipe demo; cold-source waits and physical-device acceptance remain open. See [three-slot recovery validation](docs/playback-engine-batch14-three-slot-recovery-validation.md).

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

See the [optimization completion evaluation](docs/optimization-completion-2026-12-02.md) for retained fixes, rejected candidates, and remaining acceptance gates.
