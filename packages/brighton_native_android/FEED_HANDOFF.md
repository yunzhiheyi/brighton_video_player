# Android native Feed and retained Surface handoff

Opt-in MP4 prototype: `ANDROID_NATIVE_FEED=true`. It uses the pinned optional Media3 1.9.2 backend and video_player 2.14.1. Default official playback, the existing Dart Feed and iOS integration remain separately selected. This is partial T21/T23 implementation, not physical-device or visible-output acceptance.

## Ownership and bounded preparation

Open `BrightonAndroidFeedSession` after awaiting release of the previous route's players; await `close()` before leaving. One Feed lease per optional engine owns at most two players: the selected entry and one predicted standby. Only registered authorized MP4 cache leases are accepted. Resource matching binds permission/version/rendition ResourceKey, strong ETag, known length, fixed default tracks, and exact millisecond start target. Renewed URLs may match; original lease authorization still applies.

The standby retains the same ExoPlayer, its prepared MediaItem/internal MediaSource, decoder and actual SurfaceProducer Surface/texture ID. It initializes and seeks paused, volume zero, with automatic Media3 audio focus disabled at construction. Native code requires STATE_READY, unchanged item reference, target position, matching output/surface generations, real target metadata PTS and an independent renderer first-frame callback for that Surface. It does not use DefaultPreloadManager source/sample preparation as evidence of L3.

Every Feed player uses DefaultLoadControl thresholds of 1.5s minimum / 5s maximum, 1s playback / 1s rebuffer, and a soft 2 MiB target buffer with time-over-size prioritization enabled. High-bitrate clips must reach the time minimum even when they exceed the byte target; otherwise they can exhaust the byte budget with less than 500ms available and stall. These are allocator/loading thresholds, not total decoder/GPU memory ceilings or a bound on all parser/network overhead. The source/cache path retains the prior 32 MiB disk LRU and 64 KiB cache units. Deep warm is deferred while the selected player is not playing steadily with at least 250ms buffered. The page waits until selection settles, then predicts after 120ms, with at most three attempts when current buffering defers preparation.

Low-RAM or power-save mode at open, explicit disable, memory callbacks, or decoder failures can disable L3 for this Feed lease. The fallback retains only a bounded data window, then disposes the old player before creating the selected current player. It performs initialization/seek and muted selected-target decoding, rather than depending on a predecoded standby. A 256 KiB data window is not a guarantee of full minimal decode dependencies. Native loading supplies gaps.

## Evidence and transfer

The output observations deliberately stay distinct:

| Evidence | Meaning |
| --- | --- |
| `video_frame_about_to_render` | Actual Media3 metadata PTS, checked within 200ms of the target |
| `rendered_first_frame` | Renderer callback for the actual Surface/binding; contains no PTS |
| `flutter_texture_attachment_ack` | The companion Flutter view declared this texture mounted after a frame; not native raster consumption or compositor visibility |

A renderer callback never receives a borrowed PTS. Metadata/renderer observations are bound to the same output epoch and Surface generation; old callback contexts, ambiguous pre-arm render times and other Surface objects are rejected. Surface loss clears preparation; selected Surface loss pauses/mutes and revokes control, while standby loss retires that prediction. A changed standby target is rebuilt as cold preparation.

On take, native code revalidates source access, item reference, output identity, paused position and preparation. It first pauses/mutes A and checks playWhenReady=false/volume=0. Flutter mounts B's existing texture using `BrightonAndroidFeedView`. The view acknowledges the exact player/texture/Surface generation; native waits for that acknowledgment and valid target metadata plus renderer evidence. It then requests/checks the engine's one audio-focus grant and starts B only if the latest play intent permits. A remains stopped until disposed before warming C.

If no valid attachment/output arrives within two seconds, source/item/Surface changes, or focus is denied, native rolls back to a still-valid A only when current intent permits. Pause, new selection, suspension and close cancel pending work. Standalone plugin play/volume calls cannot grant standby audio. The Feed's exposed controller exists for rendering and diagnostics; applications should use Feed intent methods rather than mutate tracks/rate/seek directly.

After A has been stopped for a pending B take, A's completion seek or retiring offscreen output cannot invalidate B's independent output lease. B's own source/Surface/target checks and interruption checks still apply. A must remain usable to qualify for rollback. Dart removes a retiring controller from its published view before awaiting disposal, retaining its release barrier until cleanup finishes.

The coordinator alone requests audio focus; individual Feed ExoPlayers have automatic focus disabled. Focus loss/duck, Activity pause and selected authorization expiry stop/mute buffered playback and relinquish focus. Foreground return/focus regain do not automatically resume. Playback completion relinquishes focus while retaining the user's intent to play the next entry. A new explicit user action can reacquire focus. Decoder/player counts are enforced; hardware codec counts and acoustic overlap are not measured by these checks.

Native revocation increments a separate `controlRevision`. Commands queued before focus/lifecycle/permission revocation carry the old revision and are rejected. The Dart adapter handles native state changes and stale-control replies, invalidates local operations and retires standby before accepting a new explicit action. A late reply cannot retry playback under a refreshed authority implicitly. Access-expiry timers also stop already-buffered content; cache reads alone do not provide that protection.

## Rendering and lifecycle API

```dart
final feed = await BrightonAndroidFeedSession.open();
// Include this in the mounted route before awaiting activation:
BrightonAndroidFeedView(session: feed);
await feed.activate(firstEntry);
await feed.warm(nextEntry);
await feed.activate(nextEntry); // can reuse the standby player and Surface
await feed.setPlaying(false);
await feed.close();            // handoff/release barrier before returning
```

`BrightonAndroidFeedView` keeps video aspect ratio and sends one binding acknowledgment for each take. Mounting bare VideoPlayer does not acknowledge a Feed output lease and will roll back. The binding declaration is trusted application cooperation; offscreen/occluded widgets and a completed Flutter frame are not OS-visible-frame proof. Actual final image content, GPU consumption and audio synchronization require device measurement.

Use `suspend()`/`foreground()` from application lifecycle handling as in the portrait demo. Native Activity/memory/focus hooks independently revoke playback. Open only from the foreground playback route, with exclusive application-level audio coordination. Multi-engine/audio-plugin integration, API 24 runtime, dynamic power/thermal policy and real interruption devices still require validation. Synchronous dispose is best-effort; only awaited close can prove the release barrier. Release failure blocks further creation.

Reports retain at most 128 native and 128 Dart records with dropped counts, export only whitelisted identities/control fields, and omit URLs, credentials and capability tokens. The independent acceptance tool rejects incomplete native histories. Native monotonic timestamps describe ordering only; there is no Dart/native clock mapping or first-visible latency/speedup claim. Data cache persistence and recovery retain the preceding batch's limitations.

See [batch evidence](../../docs/playback-engine-batch10-android-native-feed-validation.md), [shared cache contract](SHARED_CACHE.md), Android's [renderer callback contract](https://developer.android.com/reference/androidx/media3/common/Player.Listener#onRenderedFirstFrame()), [audio focus guidance](https://developer.android.com/media/optimize/audio-focus), and Flutter's [SurfaceProducer contract](https://api.flutter.dev/javadoc/io/flutter/view/TextureRegistry.SurfaceProducer.html).
