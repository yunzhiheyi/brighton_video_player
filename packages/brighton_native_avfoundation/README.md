# Brighton experimental AVFoundation frame backend

This is an **opt-in iOS Texture experiment**, based on the released Flutter
`video_player_avfoundation` 2.12.5 sources. It is not an endorsed replacement for
that plugin. The main Brighton package continues to resolve the official backend.
The example explicitly selects this backend only with
`--dart-define=NATIVE_FRAME_EVIDENCE=true` on iOS. Both plugins have independent
native channels, view identifiers and plugin classes; this package has no Dart
plugin auto-registration. No pub cache source is modified and no
`dependency_overrides` is used.

`UPSTREAM.json` records the original file hashes before namespace changes.
`LICENSE` and `AUTHORS` retain upstream attribution. The copied `lib` and `darwin`
files retain the upstream API and rendering implementation except for:

- namespace/module/plugin/view identifier isolation;
- `BrightonFrameProbe.swift` and a three-method frame observation channel;
- recording the actual `itemTimeForDisplay` when a **new** pixel buffer is acquired
  in `TextureBasedVideoPlayer.copyPixelBuffer`;
- invalidating the probe on native disposal;
- the separate `frame_source.dart` adapter;
- a separately gated resource-loader/preroll channel and disposal-checked item/status initialization.

This experiment requires Flutter >=3.47 / Dart >=3.13, iOS >=15 and is pinned to
`video_player` 2.14.1. The adapter reads that version's testing-only `playerId`
getter; this unstable access is isolated here with an explicit analyzer exclusion,
not embedded in Brighton's public controller. Revalidate or replace this adapter
before upgrading the player. Platform-view output provides no frame evidence.

One arm retains at most one fresh frame. It carries only a resource digest,
session/generation/operation/output identifiers, ticket, PTS and native uptime.
Tickets are frozen at raster callback entry, so an in-flight callback cannot be relabeled by a newer arm. Old tickets cannot re-arm a probe. Seeking observes a fresh buffer within 200ms of
the requested PTS; it never reports a cached-buffer return as a new frame. Dart
observes an armed probe every 50ms and stops on a matching result, cancellation or
a 3-second observation window. Calls are bounded and evidence failures do not
change playback availability. This is diagnostic overhead, not a power benchmark.

`texture_buffer_provided` means a fresh buffer was returned to Flutter's texture
consumer **after arming**. It does not prove the first frame decoded before arm,
the OS display time, exact target-frame identity, or `visibleVerified`.
`nativeUptimeMs` is a different clock from controller elapsed time; do not subtract
the two or turn polling duration into a first-frame latency. See Apple's
[AVPlayerItemVideoOutput buffer contract](https://developer.apple.com/documentation/avfoundation/avplayeritemvideooutput/copypixelbuffer(foritemtime:itemtimefordisplay:)).

The subsequent [iOS range/preroll experiment](RANGE_PREROLL.md) adds a separate
opt-in MP4 resource-loader, shared memory/disk fragment cache and fenced preparation.
Prepared-player/L3 takeover and physical-device acceptance remain pending.

Opt-in native Feed, decoded standby reuse, guarded audio transfer and L2 policy fallback: [Feed contract](FEED_HANDOFF.md).

Ordinary 0/90/180/270-degree texture orientation now uses video_player's
`rotationCorrection`/RotatedBox contract, with oriented presentation dimensions.
Output initialization awaits orientation metadata; mirrored/scaled/sheared tracks
retain native composition. The original Housebell rotation source is verified
without remuxing or rewriting its URL.

The internal Pigeon schema is retained in `pigeons/messages.dart`. Regenerate both
ends together with `flutter pub get` and `dart run pigeon --input pigeons/messages.dart`
from this package; the namespace remains isolated from the official plugin.
See [iOS real-source cold-start validation](../../docs/playback-engine-batch12-ios-cold-start-validation.md).
