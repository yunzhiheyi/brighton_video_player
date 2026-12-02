# Experimental Android MP4 shared cache

Enable `NATIVE_SHARED_CACHE=true` in the example to register this Android backend
and expose its separate native-cache demo. The official backend remains the
no-flag default. This route is separate from Direct / Range proxy / Legacy proxy;
it does not silently cache their HTTP URLs or reuse Dart's span-file format.

The authorized `MediaSource` must have a complete ResourceKey, a strong ETag and
known content length (1 byte through 512 MiB). The native source is progressive
MP4 only; HLS, DASH and RTSP are excluded. URL signatures, credentials and resource
identity are separate. An opaque, engine-local `brighton-cache://` lease maps to
memory-only URL/headers; do not persist or log this capability. Cache keys combine
the resource digest with a hash of ETag and object length, independent of byte
ranges, URL queries and request credentials. Scope/version changes cannot alias
the same bytes. Register descriptors only after business authorization.

```dart
final lease = await BrightonAndroidSharedCache().register(
  authorizedSource,
  contentLength: knownLength,
);
final prefetch = lease.prefetch(length: 64 * 1024);
// Waiting for this is optional; it does not declare media ready.
await prefetch.done;
final player = BrightonVideoController(
  sourceUrl: lease.playbackUri.toString(),
  cacheAdapter: BrightonNativeVideoCacheAdapter(lease),
  playbackStrategy: BrightonPlaybackStrategy.directOnly,
  enableBackgroundCaching: false,
);
await player.initialize();
await player.play();
// After the UI/player has finished using the lease:
await player.close();
await lease.release();
```

Register `AndroidVideoPlayer` from this package explicitly before creating these
players. The example does that only with its feature flags. This adapter reports
actual span coverage and never initializes the legacy proxy. It exposes bounded
native prefetch, not unbounded background download or an independent disk remover.
The caller owns the source lease; closing one player does not implicitly revoke a
lease that another player might still use.

A process-wide SimpleCache owns one application cache directory, with a 32 MiB LRU
budget. Each engine has at most 32 source leases, one running prefetch plus two
queued tasks, and a separate bounded stats queue. Native playback and prefetch
use the same cache/key factory and hole locks. Prefetch tasks are at most 256 KiB,
published in 64 KiB units. Cancelling/releasing one lease cancels only its jobs;
other leases can consume completed spans. CacheWriter may skip covered spans
without reading them, so cached-read counters do not count those skips.

Foreground cache misses stream bytes through CacheDataSource while the native
extractor parses the MP4. Concurrent playback can wait for a prefetch's current
64 KiB locked unit; this is not an in-flight byte broadcast or a zero-wait
preemption scheduler. The experiment does not use DefaultPreloadManager, share a
prepared MediaSource/decoder, or implement L3 takeover. Connections are not
claimed to share a pool with Dart HTTP or guarantee any negotiated protocol.

Before exposing upstream bytes, validate ETag, identity encoding, MP4 content
type, Content-Length and exact Content-Range/total length. Partial/offset requests
require correct 206 responses; a complete 200 is accepted only for an entire
object request starting at zero. HTTP requests use If-Match and retain the exact
signed URI and authorized headers. Cross-protocol redirects are disabled, and
redirect URLs are not persisted in cache metadata. A mismatched response is not
published. Valid prefixes may remain after cancellation or truncated transfer;
full coverage always uses actual spans, not expected metadata length.

Access/revocation is checked around cached and upstream reads; request expiry is
checked around upstream reads. Authorized bytes already cached may be consumed
after URL expiry. An expired existing lease fails through DataSource.open after
player creation has returned its identifier, so video_player can dispose the
failed player. Credentials remain only in memory. Native read authorization does
not replace the business layer's responsibility to stop already-buffered playback
when user authorization is revoked.

Connect/read timeouts are 5 seconds. CacheWriter cancellation is cooperative: a
blocked read may finish or time out before its future settles. Dart prefetch has
a 20-second deadline and signals native cancellation on timeout. Release revokes
future reads immediately and does not cancel another lease's work. Dispose all
players before releasing their source; the demo waits for release before return.

Stats are per lease: actual cached coverage, validated upstream body bytes and
CacheDataSource cached reads, split by prefetch/playback. They exclude protocol
headers, kernel buffering, and bytes internally discarded by HTTP on invalid
responses, so they are not total wire cost. Fault rejection with zero accepted
bytes does not imply zero server traffic. The local test separately compares
server request counts before/after warm playback. No output visibility, time
savings, battery benefit or real-CDN acceptance is inferred from cache hits.

Disk corruption injection, persistent quarantine/crash recovery, automatic cache-error fallback,
priority/lock-wait tuning, physical devices and business media remain validation
work. The native route fails closed for invalid descriptors/responses; it does
not silently bypass its authorization contract with a direct URL. Existing demo
routes remain available independently. See the [batch record](../../docs/playback-engine-batch9-native-cache-validation.md).

Primary Media3 contracts:
[CacheDataSource.Factory](https://developer.android.com/reference/androidx/media3/datasource/cache/CacheDataSource.Factory),
[CacheWriter](https://developer.android.com/reference/androidx/media3/datasource/cache/CacheWriter),
[caching media](https://developer.android.com/media/media3/exoplayer/network-stacks#caching).
