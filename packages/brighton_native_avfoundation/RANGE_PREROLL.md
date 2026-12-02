# Experimental iOS MP4 resource loading and preroll

The separate example flag `IOS_RANGE_PREROLL=true` selects this optional iOS
backend and exposes “iOS 区间与准备”. No-flag runs retain the official backend.
This route is independent of the existing Direct / Range proxy / Legacy proxy
comparison and does not run a parallel Dart prefetcher or local HTTP proxy.

Requirements remain Flutter >=3.47 / Dart >=3.13, iOS >=15, pinned video_player
2.14.1. Only the isolated adapters read its testing-only playerId; revalidate
before upgrading. This is progressive MP4 with an authorized ResourceKey, strong
ETag and known length (1 byte through 512 MiB), not HLS interception, DRM, offline
download or a stable general-purpose backend API.

```dart
AVFoundationVideoPlayer.registerWith(); // from this optional package
final lease = await BrightonIOSRangeCache().register(
  authorizedSource, contentLength: knownLength,
);
final controller = BrightonVideoController(
  sourceUrl: lease.playbackUri.toString(),
  cacheAdapter: BrightonIOSVideoCacheAdapter(lease),
  playbackStrategy: BrightonPlaybackStrategy.directOnly,
  enableBackgroundCaching: false,
);
await controller.initialize();
await controller.pause();
await controller.seekTo(const Duration(seconds: 2));
final attempt = BrightonIOSPreroll().prepare(
  controller.videoPlayerControllerOrNull!,
  lease: lease, target: const Duration(seconds: 2),
);
final preparation = await attempt.done;
// preparation['outcome'] == 'ready' means prepared at this point, not displayed.
// Only explicit user intent should call controller.play().
await controller.close();
await lease.release();
```

An engine-local opaque `brighton-ios-range://…/media.mp4` lease maps to a retained
AVURLAsset resource-loader delegate. Never persist/log that capability or pass it
to another backend. Credentials and exact signed URLs stay in memory. Content
information uses the authorized known length and MP4 type. Data requests advance
from max(requestedOffset, currentOffset), clamp to known EOF and honor
requestsAllDataToEndOfResource. respond(with:) supplies immutable data increments;
finishLoading is issued only after the requested window is satisfied. Cancelled
requests receive no further data/finish calls once observed.

A shared serial store owns one ephemeral URLSession, at most two active HTTP
requests and eight queued operations, at most 64 subscribers and a 32 MiB / 512
block process-memory LRU. Each asset loader accepts at most eight pending loading
requests; each engine has at most 32 leases and three prefetch tasks. Playback
misses fetch aligned windows up to 1 MiB and incrementally satisfy 64 KiB readers,
without waiting for the window to finish. Compatible overlapping readers share
that window. A short satisfied AV request may let its current window finish for
cache reuse; releasing its source revokes that interest. Prefetch still fetches
64 KiB units and tasks are at
most 256 KiB, aligned to 64 KiB except the final object tail, and complete only
after their units are validated and published.

Completed cache keys bind ResourceKey digest + strong ETag + total length.
In-flight sharing additionally binds the exact URL and normalized credentials.
Late subscribers can consume the bounded in-flight history. Cancelling one
subscriber/lease does not abort another; a task losing all interest is detached
before cancellation so replacement reads cannot join its cancelling transport.
Its connection slot remains charged until URLSession confirms teardown. Queued
requests recheck access/URL expiry when actually starting, not just when queued.

Validate ETag, identity encoding, content type, Content-Length, exact
Content-Range and total before exposing network bytes. Redirects are rejected.
Full 200 is accepted only for an entire object starting at zero; other reads need
206. A nonzero text/plain gateway range additionally requires an actually observed
complete MP4 ftyp prefix bound to the exact resource digest, strong ETag and size;
HTML, changed validators, incorrect offsets/lengths and cross-scope proof are
rejected. HTTP uses If-Match and never persists signed URLs or credentials. Only a
complete successful window enters cache, split into 64 KiB blocks; partial/cancelled data can serve existing
valid subscribers but is not a completed-cache hit. Request expiry blocks network
reads; authorized completed-cache hits can outlive a URL. Source revocation/access
expiry blocks new supply, but business code must still stop already-buffered
playback on authorization changes. Complete validated fragments now also persist to disk.

The shared cache now has a 32MiB memory tier and a 256MiB persistent tier in the
application Caches directory. Disk startup/tail fragments have a separate 64MiB
budget; body fragments use 192MiB. Both use LRU with seven-day idle expiry. Only
complete validated 64KiB fragments (or the exact final fragment) are atomically
written. File headers contain hashed identity, offset, count and SHA-256, without
URLs, headers or source capabilities. Every disk read checks integrity and the
current source lease still checks access; request expiry blocks misses from
starting network I/O. Corrupt/unavailable/evicted files become misses. Memory
and disk coverage is a union, not a sum. Disk I/O has a separate serial queue and
at most 32 captured write fragments. Selected reads overtake the pending optional
write backlog; diagnostics can flush writes submitted before the query. Playback
does not wait for writes. The OS
may purge Caches. Source tokens and cancellation belong to each engine.

Feed data prefetch uses high/low buffer hysteresis (5s/1.5s, reduced near EOF)
with 200ms checks of in-flight tasks. Selected cold preparation prefers 0.5s forward buffering,
then 6s after a real texture takeover, standby 2s; these are AVPlayer preferences, not guarantees.
Actual app process restart, corruption and hysteresis checks are recorded in the
[batch 18 validation](../../docs/playback-engine-batch18-ios-persistence-validation.md).
Multi-engine stress, physical display/audio and physical-device performance
remain unaccepted.

Preroll requires ready player/item, rate zero and current position within 200ms
of the requested target. It primes at 1× and returns a separate
`preroll_prepared_not_output` receipt with player ID, resource digest, monotonic
ticket, revision, target/current position and zero current rate. No PTS is
invented and no output event is generated. Never turn it into a texture/visible
frame claim or automatic play. Play, pause, seek, speed change, time jump,
background and disposal invalidate current preparation. A stale cancellation
cannot cancel a newer ticket; late completion cannot restore an invalid revision.
Native timeout is eight seconds; Dart timeout is ten and signals cancellation.
`current()` rechecks position, rate, source access and revision. Cancellation and
interruption are ordinary outcomes, not successful preparation.

The example preserves portrait startup, contained video and portrait fullscreen/
restoration. It cancels preparation/prefetch on background intent, and waits for
player disposal before releasing the source and restoring the original single
player. The extension also ignores stale item/status callbacks after disposal,
reserves initialization once before adding output and rechecks ownership after
asynchronous duration loading. No pub-cache or official backend source is edited.

Stats distinguish validated upstream body bytes, memory-cache reads, shared
in-flight supply and bytes actually responded to AVFoundation. They are
cumulative and may exceed object length after repeated requests/seeks; a cache
read racing cancellation need not become a respond call. Origin bytes are owned
by the initiating lease even if another survives its cancellation. A survivor's
zero upstream counter alone does not imply zero network traffic; the integration
suite also checks media-request counts at the fixture server. Retained range
records are capped at 64, with dropped count; completed windows must contain
all requested bytes. Counters exclude HTTP headers/kernel buffering and do not
measure visible latency, battery savings or real-CDN performance.

Primary contracts: [resource-loader delegate](https://developer.apple.com/documentation/avfoundation/avassetresourceloaderdelegate),
[incremental data responses](https://developer.apple.com/documentation/avfoundation/avassetresourceloadingdatarequest/respond(with:)),
[preroll](https://developer.apple.com/documentation/avfoundation/avplayer/preroll(atrate:completionhandler:)).
Runtime reports and remaining limits: [batch D validation](../../docs/playback-engine-batch9-ios-range-preroll-validation.md).
