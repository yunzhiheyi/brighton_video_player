# Changelog

## 2.0.2

- Add a player overview, technology stack, and feature list to the English and Chinese READMEs.

## 2.0.1

- Expand the English and Chinese API reference for playback, caching, and Feed.
- Fix the Chinese quick-start link and streamline the release notes.

## 2.0.0

### Upgrade notes

- Requires Flutter 3.44+, Dart 3.12+, Android API 24+, and iOS 15+ on the respective mobile platforms.
- Fullscreen now follows the host app’s orientation policy. Set `restoreOrientations` to let the player manage rotation.

### Changes

- Play local files, `file:` URIs, bundled Flutter assets, and Android `content://` URIs through `sourceUrl`.
- Refresh the built-in controls with bottom play/pause, a lower timeline, and distinct fullscreen icons.
- Improve pause while buffering, replay after completion, and fullscreen transitions. Restore the default Texture output on Android.
- Cancel mobile MP4 preparation during TLS handshakes and check MP4 cache status locally. See the [whole-file proxy limitation](docs/mp4-known-defects-followup-2026-12-03.md).
- Add a vertical-video Feed with overlays, scrubbing, refresh, and pagination. Native Feed adapters and the MP4 Range cache are opt-in.
- Add English and Chinese setup guides and a local playback demo.

## 1.0.3-rc.1 (GitHub preview)

- Preview the vertical Feed, optional Android and iOS playback adapters, and MP4 Range caching.
- Improve cache startup, playback recovery, and fullscreen lifecycle handling.

[Full preview history](https://github.com/yunzhiheyi/brighton_video_player/blob/v1.0.3-rc.1/CHANGELOG.md)

## 1.0.2

- Exported UI delegate APIs for package consumers.
- Fixed scrub-to-seek resume behavior and controller swap handling.
- Applied `fit` to the video surface, not just the poster.
- Improved auto-rotate cleanup and background cache completion behavior.
- Updated the documentation and example app.

## 1.0.1

- Renamed package to `brighton_video_player`.
- Added `BrightonVideoPlayer` as the primary widget API.
- Added compatibility aliases for old names.
- Improved README for pub.dev usage and examples.
- Updated example app to use new package and widget names.

## 1.0.0

- Initial release.
