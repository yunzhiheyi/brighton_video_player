# iOS native Feed and retained texture handoff

This is an opt-in MP4 prototype, enabled in the example with `IOS_NATIVE_FEED=true`. It does not replace the default official backend or the existing Dart L2 Feed. Android remains on its existing path in this batch. The root SDK constraints and video_player 2.14.1 pin are unchanged.

## Ownership and preparation

Open `BrightonIOSFeedSession` only after awaiting disposal of the previous route's players. One Feed lease is allowed per optional plugin/engine; its opaque token is never included in reports. It owns at most two video players, including pending creation reservations: one selected player and one predicted next player. These are player counts, not measured hardware decoder counts. All Feed sources use the preceding batch's authorized MP4 ResourceLoader leases and process-memory cache.

Entry matching binds ResourceKey (including permission scope, version and rendition), strong ETag, known length, default tracks and exact start target. A refreshed signed URL can match the same resource; both current access and the retained source lease must still be valid. Custom track/rate/rendition changes are outside this prototype. Applications must supply their authorized descriptors rather than the demo's public scope.

The standby initializes, seeks while paused, and prerolls at 1×. It never calls play, stays at rate zero and is muted. Native code captures a new, actual AVPlayerItemVideoOutput pixel buffer within 200ms of its target, retains that buffer and the same item/player/texture. The standby need not be mounted in an invisible Flutter widget to obtain preparation. A preroll callback alone cannot mark it `l3_decoded_texture`.

The page uses a 120ms stable prediction window, cancels outdated predictions, and provides only the selected video widget. No third decoder/player is created for reverse navigation; the next slot is retired before replacement. The prototype does not yet implement a full device-tier or bandwidth/low-power scheduler.

## Takeover and rollback

1. Revalidate native source authorization, resource/target, item identity, paused position, preroll generation and retained output. A Dart ready boolean is insufficient. A changed standby position makes the slot invalid and the selected entry is rebuilt through the cold path.
2. Stop/mute the previous player and check its native rate/mute control state. Native code alone grants play/audio; ordinary plugin play/volume calls cannot make a standby audible.
3. Keep the next player paused and muted while Flutter mounts its existing texture. Arm a new native generation; its raster callback returns the retained decoded buffer once. A different/new player, preroll-only response, cached-frame probe or receipt from an old generation cannot satisfy this gate.
4. Once the matching buffer was supplied to Flutter, explicitly activate the app audio session, grant the new player playback/audio according to the latest user intent, and return a committed receipt. No await admits a new intent between the final checks and grant. Dart then disposes A before warming C.
5. If no matching raster consumption arrives within two seconds, or source/output/audio activation becomes unavailable, pause/mute B and roll back to A only if A is still usable and the current intent allows playback. A new pause, selection, suspension or close cancels the pending transaction; late callbacks cannot resume it.

Native rate=0 and isMuted are control-state acknowledgments, not proof of hardware audio drain, inaudible overlap, lip sync or visible target content. `prepared_texture_buffer_provided` says the retained decoded buffer reached a texture callback. It is distinct from the existing `texture_buffer_provided` new-frame probe, and neither proves OS presentation. Subsequent playback is separately checked using a new frame and a native position query. Audio-session activation may fail; the route requires exclusive application-level audio ownership while open. Other engines/plugins and real interruption devices need separate validation.

## L2 policy and lifecycle

`allowL3:false`, explicit `disableL3()`, memory warnings or thermal notifications disable deep standby preparation for the remainder of that Feed lease. Native pressure handling mutes/unloads the standby item; Dart retires its controller before replacement. Current playback has priority over retaining the extra item. Reopening the route is required to opt into L3 again.

The fallback retains a bounded data window without allocating a standby player. On selection, it first releases the old player, creates one current player, initializes/seeks and prerolls it while paused/muted before starting the two-second texture-consumption deadline. It then decodes the selected target while muted, checks a new target buffer supplied to Flutter, and grants audio or remains paused. Selected cold preroll is not adjacent decoded-standby reuse. Receipts use `cold_texture_buffer_provided` and `data_only_reprepare`, never L3. The bounded window is not a claim that all minimal decode dependencies are cached; native loading fills missing ranges.

Feed players disable automatic stall-minimizing waiting and use a two-second
preferred forward-buffer hint. Loaded-range recovery regrants playback only to
the authorized current player with a valid foreground/play intent, no pending
handoff and at least one second buffered (or the remaining tail). Pause,
interruption, background and close revoke that grant. Late network data may
finish into cache while a paused AVPlayer elects not to decode it; this must not
resume playback. These are buffering controls, not a guarantee of stall-free
playback on an arbitrary connection.

Pause revokes pending work and deep standby. Background/interruption/route loss pause and mute all slots, invalidate retained preparation, and do not automatically resume. Resuming foreground alone remains paused; explicit user play is required. Await `close()` before returning to another playback route. Disposal or source-release errors propagate through that barrier and block further creation. The synchronous `dispose()` is best-effort cleanup and cannot serve as a handoff barrier.

## Dart usage

Register the optional backend once at application startup, then release any previous route's controller before opening:

```dart
final feed = await BrightonIOSFeedSession.open();
feed.addListener(updateView); // mount VideoPlayer(feed.player!) when non-null
await feed.activate(firstEntry); // requires view updates while awaiting
await feed.warm(nextEntry);     // prediction, not activation
await feed.activate(nextEntry); // can reuse the prepared player/item/texture
await feed.setPlaying(false);
await feed.close();             // await before returning to another route
```

Do not call the exposed VideoPlayerController's play/seek/track APIs to control the Feed. Use the Feed's intent API; direct changes invalidate or bypass Dart readiness and may be rejected natively. Exposed player access exists to build the video widget. The unstable native player ID remains confined to this pinned adapter.

Reports retain at most 128 Dart events and 128 native events, with dropped counts. They whitelist identities, control state, native clock times and receipt fields; they omit URLs, headers and lease tokens. A report with dropped evidence does not pass the independent batch acceptance checker. There is no common native/Dart clock mapping and no first-visible-frame latency or speedup claim.

See [batch validation](../../docs/playback-engine-batch10-ios-native-feed-validation.md), [range/preroll contract](RANGE_PREROLL.md), and Apple's [audio session activation guidance](https://developer.apple.com/library/archive/documentation/Audio/Conceptual/AudioSessionProgrammingGuide/ConfiguringanAudioSession/ConfiguringanAudioSession.html). AVFoundation may activate the audio session automatically; muted state alone must not be advertised as proof of focus behavior on real hardware.
