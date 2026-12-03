# Changelog

## 2.0.0

### Upgrade notes

- Requires Flutter 3.44.0 or later and Dart 3.12.0 or later. The resolved mobile backends require Android API 24 or later and iOS 15 or later.
- `BrightonVideoPlayer` now preserves the host app's orientation policy by default. To let the player rotate in fullscreen or through `autoRotate`, pass the host's permitted orientations in `restoreOrientations`.

### Playback and controls

- Play native file paths, `file:` URIs, bundled Flutter assets and readable Android `content://` URIs through the existing `sourceUrl` parameter. Local playback bypasses network caching and cache removal leaves the source file intact.
- Update the built-in controls with a compact bottom play/pause control, a lower timeline, distinct fullscreen entry and exit icons, and a landscape fullscreen back control.
- Fix play/pause intent during buffering, rewind after completion, and fullscreen behavior when replacing or disposing a controller. Use the official Texture default for single-player playback on Android.

### Caching and Feed

- Cancel default mobile HTTPS MP4 preparation during the TLS handshake. Released versions of the third-party cache proxy still have an outstanding whole-file request issue. The repository contains the tested upstream patch.
- Check default MP4 cache status locally, restore hashed routing hints without starting the proxy, and run large span-cache validation and cold index loading off the UI isolate.
- Add the Flutter vertical Feed API with paging, overlays, scrubbing, refresh, and cursor pagination. Optional repository-only Android and iOS adapters provide native three-slot playback and configurable shared caches.
- Keep the MP4 Range cache adapter opt-in. It supports revocable loopback routes and validated range caching.

### Documentation

- Add runnable English and Chinese onboarding examples, local and bundled video setup, fullscreen migration, cache usage, and an iOS simulator recording.

## 1.0.3-rc.1 (GitHub preview)

- Rotate the iOS `BrightonRangeStore` `URLSession` cleanly on confirmed 0-byte `URLError.timedOut` stalls (`finishTasksAndInvalidate`), preserve valid ranges across sessions, and expose `BrightonIOSRangeCache.configure(maxStorageBytes: ...)`.
- Add host-callable `prewarm(...)` helpers on `BrightonAndroidSharedCache` and `BrightonIOSRangeCache` for first-item cold-start warmup, and avoid evicting persisted positive full-cache hints when checking uncached items.
- Relax `BrightonFeedView` tail-check and pull-to-refresh gesture start thresholds against sub-pixel/spring-settle residuals (`extentAfter` / `extentBefore`), and evict the stale `_reserve` slot before `_standby` in Android 3-slot L3 pooling.
- Add reusable vertical Feed view/controller with Flutter overlays, directional scrubbing, refresh and cursor pagination; native three-slot adapters share selection cancellation and bounded supply recovery. See `docs/flutter-feed-integration.md`.

- Restore bounded hash-only full-cache routing hints at startup, with a hint-only bootstrap that does not open the proxy. Persist status changes asynchronously and suppress results invalidated by cache removal.
- Memoize immutable resource identities and request fingerprints; retain the existing span-cache byte accounting after measuring insufficient practical benefit from a mutable counter candidate.
- Add opt-in rejection of headers on cleartext `MediaSource` URLs and explicit media/redirect hostname allowlists in the internal sample collector. Declare the platform interface used by tests as a dev dependency.

- Add host-provided Feed strings (including accessibility loading text) and error UI builders with existing retry actions. Add configurable error copy and an error builder to `ModernUIDelegate`, preserving Chinese defaults and existing calls.

- Give Android Feed selections the same shared 16-second budget as iOS after first entry, including bounded recovery. Revoke native work before releasing expired candidates, reconcile commits whose replies arrive late, and reject stale preparation results.

- Move span-cache cold index traversal, metadata decoding and orphan cleanup to a background isolate. Keep span validation, quarantine markers and atomic commits.
- Raise the Android shared disk-cache default to 128 MiB, add configuration before first use, and prefetch contiguous cache holes with one bounded CacheWriter while publishing 64 KiB fragments.
- Add shared `BoxFit` video layout and invalid-dimension protection to both native Feed adapters. Preserve the host orientation policy by default; supply `restoreOrientations` explicitly to enable player-managed fullscreen rotation or `autoRotate`.

- Abort the default MP4 preparation HEAD on explicit cancellation and release its per-request client on success, failure and Content-Range returns; preserve SDK request settings and existing playback/download policies.

- Wait for the default official player's pending EOF pause/seek chain before applying a user rewind, while preserving newer seek, pause and close operations. Redact outward controller errors and reuse immutable Feed metadata snapshots between updates. Playback and buffering policies remain unchanged.

- Isolate cache-status work across explicit cancellation: allow a new refresh to run independently, and prevent errors from superseded automatic background work from replacing current state. Preserve current errors and playback policies.

- Wake the existing cache scheduler after explicit cancellation releases an occupied download slot; preserve quiet deferred queues when the cancelled URL was inactive. No playback, priority or concurrency policy changes.

- Abort existing cache-download request tokens on explicit URL cancellation, so stalled Range GET response headers do not keep connections alive after cancel/remove. Preserve SDK queue cancellation and playback policies.

- Cancel pending default MP4 precache preparation before a late HEAD can enqueue new work; preserve explicit restart, unrelated URLs and real errors. Already issued SDK HEAD requests finish independently; playback policies remain unchanged.

- Inspect default MP4 cache status locally without remote HEAD requests; validate completed range sizes and clamp new precache tails to match playback cache keys. Preserve real I/O errors and existing download budgets.

- Submit play/pause intent even when buffering makes actual playback stop; expose `isPlayRequested` for Flutter controls, fix double-tap pause during buffering and retain explicit resume and EOF replay. Network/cache/buffer policies are unchanged.

- Restore the official Texture default for single-player output on Android after reproducing PlatformView black video with an unwrapped official player; preserve explicit `viewType` overrides. No buffering or preload policy changes.

- Add negotiated three-slot native Feed pooling with independent neighbour preparation, finite validated range resume and selected-source recovery; preserve complete cache fragments after cancellation and park Android cold output until Flutter attachment.

- Coalesce native Feed selections on both platforms, cancel superseded initialization/preparation/prefetch waits, and retain release and control-command barriers; return iOS native handles before asynchronous metadata setup.

- Fix iOS Housebell cold-start range validation and bounded streaming, preroll selected sources before the texture gate, preserve texture rotation without unnecessary native composition, and recover buffering only under the current Feed play grant.

- Add opt-in Android native Feed with retained ExoPlayer/Surface preparation, separate metadata/renderer/binding evidence, native focus/control-revision handoff and rollback, authorization-expiry stop and portrait demo.

- Add opt-in iOS native Feed decoded-player/texture reuse, generation-fenced audio handoff and rollback, data-only reprepare fallback, and portrait demo integration. Explicit progressive-read cancellation now stays within its generator cleanup boundary.

- Add an opt-in iOS MP4 resource loader with incremental shared ranges, bounded memory cache, independently cancelled subscribers and revision-fenced preroll; preserve portrait and the official default backend.
- Guard deferred native item initialization after disposal and normalize expected proxy/transport cancellation cleanup.

- Add a separate opt-in Android MP4 native shared cache with authorized version-bound leases, bounded prefetch, actual playback reuse counters, cancellation isolation and a portrait demo.
- Add an opt-in Android Media3 backend with separate pre-render PTS and no-PTS first-render signals, bounded observation, cancellation isolation and a three-route emulator matrix; keep prepared-source takeover and physical-device acceptance pending.
- Add an opt-in, namespace-isolated iOS Texture backend with fresh-buffer PTS evidence and session/seek/output-generation filtering; keep visible-frame and full native backend acceptance pending.
- Keep the demo in portrait, including fullscreen and restoration, and contain video without cropping.
- Collect optional per-check output frames separately from native position success; bound frame observation and validate exported identities/target timestamps.

- Wait for native release before replacing single-demo samples/routes; prevent handoff after failed, timed-out or abandoned release.
- Add fixed-category range failure diagnostics, bounded aggregate report counters, report validation and repeatable local MP4 fixtures.
- Install/run the iOS Simulator demo and pass 30 local native-position checks across three routes; public-network runs still time out or fall back.

- Add cancellable in-app playback checks with native position queries, bounded plans and explicit frame-evidence limits; await activation teardown before reporting release.
- Migrate the iOS example to UIScene and build Android/iOS Profile artifacts for demo 0.1.1; device playback remains unverified.
- Validate released dependencies with 149 standard Flutter tests and 15 real HTTP checks; keep native playback acceptance pending.
- Report Housebell Cloudflare challenges separately from connection failures while preserving existing sample configurations.
- Align the example's iOS deployment target with the resolved AVFoundation backend's iOS 15 requirement and document the tested native version floor.
- Update the Android example to a checksum-verified Gradle 8.14.4 wrapper and API 24 minimum; build and inspect an ARM64 Profile APK with 11 HTTPS-verified public MP4 samples.
- Add a vertical Feed demo with route comparisons, reopen/replay/seek controls, foreground intent handling and bounded JSON report export.
- Add complete accepted-activation outcomes, phase-specific failures/timeouts and explicit controller-ready timing; distinguish post-ready deactivation from cancellation.
- Attribute shared prefetch costs to the initiating lease, deduplicate consumed cache intersections and disclose bounded tracking.
- Await startup origin recovery before reporting Feed readiness; bound demo teardown and stop new playback after failed release.
- Add an opt-in MP4 loopback gateway/cache adapter, per-controller route revocation, credential separation and an awaitable player close operation; real HTTP checks pass, native acceptance remains pending.
- Add revocable Feed activation with a release barrier, one-window L2 prefetch, cancellation/consumption statistics and Seek preemption of pure prefetch work.
- Separate presentation state from progress updates and avoid treating paused Seek as playback output evidence.
- Add an isolated MP4 range loader with resource identity, bounded shared reads, atomic span storage and protocol/cache regressions; native player acceptance remains pending.
- Add multi-sample direct/legacy-proxy demo sessions and a public Housebell sample collector with bounded MP4/206 verification.
- Require Flutter >= 3.44.0 / Dart >= 3.12.0 for video_player 2.14.1; dependency upgrade device validation is pending.
- Remove remote cache scanning from startup; auto routing uses an optional local cache hint.
- Serialize initialization, seek and play intent; preserve settings and latest intent during proxy recovery.
- Add monotonic controller diagnostics without claiming visible-frame timing.
- Fix fullscreen route/controller replacement and defer native disposal beyond notifier callbacks.
- Add regression coverage, a configurable MP4 example, an implementation checklist and validation limits.

## 1.0.2

- Exported UI delegate APIs for package consumers.
- Fixed scrub-to-seek resume behavior and controller swap handling.
- Applied `fit` to the video surface, not just the poster.
- Improved auto-rotate cleanup and background cache completion behavior.
- Reworked docs, example app, and tests for publish readiness.

## 1.0.1

- Renamed package to `brighton_video_player`.
- Added `BrightonVideoPlayer` as the primary widget API.
- Added compatibility aliases for old names.
- Improved README for pub.dev usage and examples.
- Updated example app to use new package and widget names.

## 1.0.0

- Initial release.

- Demo: real Housebell portrait page swipes, selection-before-preload scheduling, looped current playback and disposal-safe view publication. Android Feed fixes previous-output completion invalidation and high-bitrate buffering; real-source Profile/target-frame evidence is recorded in batch 11.
