# Changelog

## Unreleased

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
