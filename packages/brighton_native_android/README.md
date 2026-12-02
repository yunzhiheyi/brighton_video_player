# Brighton experimental Media3 frame backend

An opt-in Android experiment based on the released Flutter
`video_player_android` 2.13.0 sources, using Media3 1.9.2. The root library retains
its official default backend. The example explicitly selects this backend with
`--dart-define=NATIVE_FRAME_EVIDENCE=true` on Android. Native classes, Pigeon
channels, plugin registration and platform-view IDs have independent namespaces.
This package has no Dart plugin auto-registration and uses no dependency override.

`UPSTREAM.json` records the original copied file SHA256 values. `LICENSE` and
`AUTHORS` preserve attribution. Changes to upstream are namespace isolation, the
frame probe and observation channel, Media3 listener registration/disposal and a
bounded Dart polling adapter. Upstream test dependencies were replaced with the
JUnit dependency required by the isolated probe tests; these do not constitute
running the full upstream plugin test suite.

Requirements: Flutter >=3.47, Dart >=3.13, Android API >=24, and the pinned
`video_player` 2.14.1. Only this adapter reads the player's testing-only `playerId`;
revalidate it before upgrading. Both official and optional native plugins are
packaged in the example, but player creation uses the explicitly selected Dart
backend. The integration smoke test checks official playback before opting in.

The two evidence levels remain separate:

- `video_frame_about_to_render`: VideoFrameMetadataListener supplies the PTS of a
  frame about to be rendered. This is a scheduling observation, not a rendering
  or OS display receipt. Target tolerance is 200ms.
- `rendered_first_frame`: AnalyticsListener reports the first frame after a
  surface/reset/stream change, with elapsed-realtime render time but no PTS. It is
  not guaranteed for each seek. No PTS is copied from an adjacent metadata event;
  this signal cannot satisfy a per-record target-frame observation.

See the primary contracts for
[VideoFrameMetadataListener](https://developer.android.com/reference/androidx/media3/exoplayer/video/VideoFrameMetadataListener)
and [AnalyticsListener](https://developer.android.com/reference/androidx/media3/exoplayer/analytics/AnalyticsListener).
Neither event proves OS visibility or exact picture content.

One arm retains at most one event of each kind. The probe freezes the ticket at
callback entry, rejects stale contexts and pre-arm render times, and clears on
cancel/dispose. Ambiguous same-millisecond render callbacks are conservatively
dropped. Dart polls every 50ms until both signals arrive, cancellation, or a
3-second deadline, with a 1-second read timeout. Root controller arm/disarm waits
are capped at 250ms. Optional evidence failure never prevents playback.

Events contain a resource digest, session/generation/operation/output IDs, ticket,
optional target/PTS and native uptime; no source URL or credentials. Logical
output generations are not native Surface or OS display receipts. Native uptime
and controller elapsed time have no clock mapping, so these reports do not
measure visible first-frame latency. Diagnostics add overhead; they are not power
or performance benchmarks.

The subsequent [native MP4 shared-cache experiment](SHARED_CACHE.md) adds a
separate opt-in data route. Prepared-source/L3 takeover and physical-device
acceptance remain pending. Validation uses an API 35 ARM64 emulator and two local MP4 fixtures. The later
shared-cache integration tests explicitly select Texture output; rendering-mode
coverage and physical-device acceptance remain limited to the recorded runs.

Android dual-slot decoded standby/Surface takeover, native focus ownership and data-only fallback are documented in [Feed handoff](FEED_HANDOFF.md). Enable `ANDROID_NATIVE_FEED=true` explicitly; OS-visible output and physical-device audio acceptance remain pending.
