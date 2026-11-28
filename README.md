# brighton_video_player

A Flutter video player package with built-in caching support.

中文说明请见 [README.zh-CN.md](README.zh-CN.md)。

## Features

- Unified controller API for play/pause/seek/fullscreen
- Caching helpers (`preCache`, background download, cache check, cache removal)
- Proxy-to-origin fallback for safer playback startup
- `BoxFit` support for both poster and video rendering
- A ready-to-use player widget: `BrightonVideoPlayer`
- UI delegate extension point for custom skins

The unreleased MP4 engine adds an opt-in `RangeVideoCacheAdapter`, revocable Feed sessions, aligned L2 prefetch and an awaitable `controller.close()`. It remains behind explicit selection pending real HTTP and device acceptance. See [integration and validation](docs/playback-engine-batch3-validation.md).

## Install

Add to your app `pubspec.yaml`:

```yaml
dependencies:
  brighton_video_player: ^1.0.2
```

Then run:

```bash
flutter pub get
```

## Bootstrap

The default direct startup does not wait for proxy initialization:

```dart
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}
```

Legacy cache operations initialize their proxy on demand. To configure or warm the legacy proxy explicitly, call `BrightonVideoBootstrap.ensureInitialized()` before the first cache operation.

## Quick Start

```dart
import 'package:flutter/material.dart';
import 'package:brighton_video_player/brighton_video_player.dart';

class VideoDemoPage extends StatefulWidget {
  const VideoDemoPage({super.key});

  @override
  State<VideoDemoPage> createState() => _VideoDemoPageState();
}

class _VideoDemoPageState extends State<VideoDemoPage> {
  late final BrightonVideoController _controller;

  @override
  void initState() {
    super.initState();
    _controller = BrightonVideoController(
      sourceUrl: 'https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/BigBuckBunny.mp4',
      autoPlay: true,
      loop: true,
      httpHeaders: const {
        // 'Authorization': 'Bearer <token>',
      },
      // customCacheId: 'user-123-video-A',
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: BrightonVideoPlayer(
          controller: _controller,
          fit: BoxFit.cover,
          posterUrl: 'https://example.com/poster.jpg',
          autoRotate: true,
        ),
      ),
    );
  }
}
```

## Playback Strategy

`BrightonVideoController` supports three playback routing modes:

- `BrightonPlaybackStrategy.auto`: prefer direct playback, but use proxy when the file is already fully cached
- `BrightonPlaybackStrategy.directOnly`: always play the original URL
- `BrightonPlaybackStrategy.proxyPreferred`: prefer local proxy first and fall back to origin if proxy startup fails

For most apps, `auto` is the safest default.

## Cache API

`BrightonVideoController` exposes:

- `Future<void> preCache({bool downloadNow = true})`
- `Future<void> downloadInBackground()`
- `Future<bool> isCached({bool checkFull = false})`
- `Future<void> removeCache({bool singleFile = false})`

Example:

```dart
final cached = await _controller.isCached(checkFull: true);
if (!cached) {
  await _controller.preCache(downloadNow: true);
}
```

For authenticated media, pass the same `httpHeaders` to the controller so playback and cache lookup stay aligned.

## Example

The included example app demonstrates:

- standard playback with poster support
- fullscreen toggle
- cache status inspection
- pre-cache, full download, and remove-cache actions
- debug route overlay for proxy/direct playback

Run it with:

```bash
cd example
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


## Engine development (unreleased)

This development branch requires Flutter >= 3.44.0 and Dart >= 3.12.0. Released dependencies pass 161 standard Flutter tests on Flutter 3.47.5 / Dart 3.13.4, plus 15 real HTTP checks; device playback acceptance remains pending. The resolved native backends in this validation require Android API 24+ and iOS 15+. The example targets iOS 15; applications supporting older systems must validate a compatible dependency set before migrating. Android Gradle 8.14.4 builds use JDK 17.

Auto routing now uses only an optional in-memory full-cache hint. Unknown cache state starts directly, with cache inspection after initialization. Direct playback does not require awaiting proxy bootstrap before runApp. Background full-file caching is disabled by default; the explicit download method schedules work and does not certify full-file completion.

The controller serializes initialization, seek and play intent, and exposes monotonic diagnostic events through `controller.events`. Native initialization, position progress and completion of a seek call are not proof of a visible frame. Custom adapters may implement the optional synchronous `VideoCachePlaybackHint` interface without changing the existing cache interface.

See the [implementation checklist](docs/playback-engine-tasks.md) and [latest validation record](docs/playback-engine-batch6-validation.md). Run `./tool/check.sh` in a normal development environment. The example accepts VIDEO_URL and PLAYBACK_STRATEGY (`direct`, `proxy`, `auto`, `range`) through dart-define.
