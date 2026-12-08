package dev.brighton.videoplayer

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.core.net.toUri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.cache.CacheDataSink
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.CacheWriter
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.EOFException
import java.io.IOException
import java.security.SecureRandom
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.min

/** One cache owner per process/path, shared across Flutter engines and player sessions. */
@OptIn(UnstableApi::class)
internal object BrightonCacheStore {
  @Volatile private var instance: SimpleCache? = null
  private var maxStorageBytes = 128L * 1024 * 1024
  @Synchronized fun configure(bytes: Long) {
    if (bytes !in (1024L * 1024)..(2L * 1024 * 1024 * 1024)) {
      throw BrightonCacheRejected("invalid_cache_budget")
    }
    if (instance != null && bytes != maxStorageBytes) {
      throw BrightonCacheRejected("cache_already_initialized")
    }
    maxStorageBytes = bytes
  }
  @Synchronized fun get(context: Context): SimpleCache {
    return instance ?: SimpleCache(File(context.cacheDir, "brighton-media3-v1"),
        LeastRecentlyUsedCacheEvictor(maxStorageBytes), StandaloneDatabaseProvider(context))
        .also { instance = it }
  }
}

@OptIn(UnstableApi::class)
internal class BrightonSharedCache(private val context: Context) : MethodChannel.MethodCallHandler {
  class Lease(val source: BrightonCacheDescriptor) {
    val playbackUpstream = AtomicLong()
    val prefetchUpstream = AtomicLong()
    val playbackCached = AtomicLong()
    val prefetchCached = AtomicLong()
  }
  private val leases = ConcurrentHashMap<String, Lease>()
  private val jobs = ConcurrentHashMap<String, Job>()
  private val main = Handler(Looper.getMainLooper())
  private val random = SecureRandom()
  private val downloads = executor(2)
  private val queries = executor(64)
  private val closed = AtomicBoolean(false)

  /** Warms up SimpleCache + SQLite index off the main thread at plugin attach. */
  fun warmUp() {
    if (closed.get()) return
    try {
      queries.execute {
        if (!closed.get()) {
          try {
            BrightonCacheStore.get(context)
          } catch (_: Exception) {}
        }
      }
    } catch (_: Exception) {}
  }

  private fun executor(queueSize: Int) = ThreadPoolExecutor(1, 1, 0, TimeUnit.MILLISECONDS,
      ArrayBlockingQueue<Runnable>(queueSize))

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    try {
      if (closed.get()) throw BrightonCacheRejected("cache_closed")
      val args = call.arguments as? Map<*, *> ?: throw BrightonCacheRejected("invalid_arguments")
      when (call.method) {
        "configure" -> {
          BrightonCacheStore.configure(number(args["maxStorageBytes"])
              ?: throw BrightonCacheRejected("invalid_cache_budget"))
          result.success(null)
        }
        "register" -> {
          if (leases.size >= 32) throw BrightonCacheRejected("source_budget")
          val source = BrightonCacheDescriptor.parse(args)
          source.checkAccess(System.currentTimeMillis())
          val token = ByteArray(24).also { random.nextBytes(it) }.joinToString("") { "%02x".format(it) }
          leases[token] = Lease(source)
          result.success("brighton-cache://$token")
        }
        "release" -> {
          val token = token(args)
          leases.computeIfPresent(token) { _, lease -> lease.source.revoked.set(true); null }
          jobs.values.filter { it.token == token }.forEach { it.cancel() }
          result.success(null)
        }
        "cancel" -> {
          jobs[jobKey(token(args), jobId(args))]?.cancel()
          result.success(null)
        }
        "prefetch" -> {
          val token = token(args)
          val lease = lease(token)
          val offset = number(args["offset"]) ?: throw BrightonCacheRejected("invalid_range")
          val length = number(args["length"]) ?: throw BrightonCacheRejected("invalid_range")
          if (offset < 0 || length !in 1..(256L * 1024) || offset > lease.source.length - length) {
            throw BrightonCacheRejected("invalid_range")
          }
          val job = Job(token, jobId(args), lease, offset, length, result)
          if (jobs.putIfAbsent(job.key, job) != null) throw BrightonCacheRejected("duplicate_job")
          try { downloads.execute(job) } catch (_: Exception) {
            jobs.computeIfPresent(job.key) { _, value -> if (value === job) null else value }
            throw BrightonCacheRejected("job_budget")
          }
        }
        "stats" -> {
          val lease = lease(token(args))
          queries.execute {
            try {
              lease.source.checkAccess(System.currentTimeMillis())
              val cached = BrightonCacheStore.get(context).getCachedBytes(lease.source.cacheKey, 0, lease.source.length)
              val value = mapOf("resourceDigest" to lease.source.digest, "totalBytes" to lease.source.length,
                  "cachedBytes" to cached, "playbackUpstreamBytes" to lease.playbackUpstream.get(),
                  "prefetchUpstreamBytes" to lease.prefetchUpstream.get(), "playbackCachedBytes" to lease.playbackCached.get(),
                  "prefetchCachedBytes" to lease.prefetchCached.get())
              main.post { result.success(value) }
            } catch (_: Exception) { main.post { result.error("cache_unavailable", "Cache unavailable", null) } }
          }
        }
        else -> result.notImplemented()
      }
    } catch (error: Exception) {
      result.error((error as? BrightonCacheRejected)?.reason ?: "cache_unavailable", "Cache request rejected", null)
    }
  }

  fun descriptor(uri: String): BrightonCacheDescriptor {
    val token = uri.toUri().host ?: throw BrightonCacheRejected("invalid_source")
    if (uri != "brighton-cache://$token") throw BrightonCacheRejected("invalid_source")
    return (leases[token] ?: throw BrightonCacheRejected("source_revoked")).source
  }
  fun asset(uri: String): VideoAsset {
    val token = uri.toUri().host ?: throw BrightonCacheRejected("invalid_source")
    if (uri != "brighton-cache://$token") throw BrightonCacheRejected("invalid_source")
    // Existing expired leases fail through DataSource.open, after creation has
    // returned a player ID. Throwing here strands video_player's creation wait
    // during dispose. No media bytes are exposed before the access check.
    val lease = leases[token] ?: throw BrightonCacheRejected("source_revoked")
    return object : VideoAsset(lease.source.url) {
      override val mediaItem: MediaItem get() = MediaItem.Builder().setUri(lease.source.url)
          .setCustomCacheKey(lease.source.cacheKey).setMimeType(MimeTypes.VIDEO_MP4).build()
      override fun getMediaSourceFactory(context: Context): MediaSource.Factory =
          ProgressiveMediaSource.Factory(factory(lease, false)).setLoadErrorHandlingPolicy(object : DefaultLoadErrorHandlingPolicy(0) {
            // Our validated DataSource owns the complete two-retry budget.
            // A minimum retry count alone does not disable Media3 retries.
            override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo): Long = C.TIME_UNSET
          })
    }
  }

  fun factory(lease: Lease, prefetch: Boolean): DataSource.Factory = DataSource.Factory {
    val source = lease.source
    val upstreamBytes = if (prefetch) lease.prefetchUpstream else lease.playbackUpstream
    val cachedBytes = if (prefetch) lease.prefetchCached else lease.playbackCached
    val httpFactory = DefaultHttpDataSource.Factory().setConnectTimeoutMs(5000).setReadTimeoutMs(5000)
        .setAllowCrossProtocolRedirects(false).setDefaultRequestProperties(source.headers +
            mapOf("If-Match" to source.etag, "Accept-Encoding" to "identity"))
    val cache = CacheDataSource.Factory().setCache(BrightonCacheStore.get(context))
        .setCacheWriteDataSinkFactory(CacheDataSink.Factory().setCache(BrightonCacheStore.get(context)).setFragmentSize(if (prefetch) 64L * 1024 else 128L * 1024))
        .setUpstreamDataSourceFactory { BrightonValidatedHttpSource(httpFactory.createDataSource(), source, upstreamBytes) }
        .setCacheKeyFactory { spec ->
          if (spec.key != source.cacheKey) throw BrightonCacheRejected("cache_identity_mismatch")
          source.cacheKey
        }
        // Share hole locks with prefetch instead of bypassing an in-flight write.
        .setFlags(CacheDataSource.FLAG_BLOCK_ON_CACHE)
        .setEventListener(object : CacheDataSource.EventListener {
          override fun onCachedBytesRead(cacheSizeBytes: Long, cachedBytesRead: Long) { cachedBytes.addAndGet(cachedBytesRead) }
          override fun onCacheIgnored(reason: Int) {}
        }).createDataSource()
    if (prefetch) cache else BrightonAuthorizedDataSource(cache, source)
  }

  private inner class Job(val token: String, id: String, val lease: Lease,
      val offset: Long, val length: Long, val result: MethodChannel.Result) : Runnable {
    val key = "$token:$id"
    private val cancelled = AtomicBoolean(false)
    @Volatile private var writer: CacheWriter? = null
    fun cancel() { cancelled.set(true); writer?.cancel() }
    override fun run() {
      var outcome = "completed"
      try {
        if (cancelled.get()) throw BrightonCacheRejected("cancelled")
        lease.source.checkAccess(System.currentTimeMillis())
        val dataSource = factory(lease, true).createDataSource() as CacheDataSource
        val spec = DataSpec.Builder().setUri(lease.source.url).setKey(lease.source.cacheKey)
            .setPosition(offset).setLength(length)
            .setFlags(DataSpec.FLAG_ALLOW_CACHE_FRAGMENTATION).build()
        // One bounded range per cache hole; disk fragments do not reopen HTTP.
        // CacheWriter checks cancellation between reads and closes its source.
        val active = CacheWriter(dataSource, spec, ByteArray(16 * 1024)) { _, _, _ ->
          lease.source.checkAccess(System.currentTimeMillis())
          if (cancelled.get()) throw BrightonCacheRejected("cancelled")
        }
        writer = active
        if (cancelled.get()) active.cancel()
        active.cache()
        if (cancelled.get()) throw BrightonCacheRejected("cancelled")
      } catch (error: Exception) {
        outcome = if (cancelled.get()) "cancelled" else (error as? BrightonCacheRejected)?.reason ?: "cache_unavailable"
      } finally {
        writer = null
        jobs.computeIfPresent(key) { _, value -> if (value === this) null else value }
      }
      val value = outcome
      main.post { result.success(mapOf("outcome" to value)) }
    }
  }

  private fun lease(token: String): Lease = leases[token]?.also {
    it.source.checkAccess(System.currentTimeMillis())
  } ?: throw BrightonCacheRejected("source_revoked")
  private fun token(args: Map<*, *>): String = (args["token"] as? String)
      ?.takeIf { it.matches(Regex("[0-9a-f]{48}")) } ?: throw BrightonCacheRejected("invalid_source")
  private fun jobId(args: Map<*, *>): String = (args["jobId"] as? String)
      ?.takeIf { it.matches(Regex("[0-9a-f]{32}")) } ?: throw BrightonCacheRejected("invalid_job")
  private fun jobKey(token: String, id: String) = "$token:$id"
  private fun number(value: Any?): Long? = when (value) { is Int -> value.toLong(); is Long -> value; else -> null }

  fun close() {
    closed.set(true)
    leases.values.forEach { it.source.revoked.set(true) }
    leases.clear()
    jobs.values.forEach { it.cancel() }
    // Queued operations must run their cancellation completion, not get orphaned.
    downloads.shutdown()
    queries.shutdown()
  }
}

@OptIn(UnstableApi::class)
private class BrightonAuthorizedDataSource(private val delegate: DataSource,
    private val source: BrightonCacheDescriptor) : DataSource by delegate {
  override fun open(dataSpec: DataSpec): Long { source.checkAccess(System.currentTimeMillis()); return delegate.open(dataSpec.buildUpon().setFlags(dataSpec.flags or DataSpec.FLAG_ALLOW_CACHE_FRAGMENTATION).build()) }
  override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
    source.checkAccess(System.currentTimeMillis())
    val count = delegate.read(buffer, offset, length)
    source.checkAccess(System.currentTimeMillis())
    return count
  }
}

@OptIn(UnstableApi::class)
private class BrightonValidatedHttpSource(private val delegate: DefaultHttpDataSource,
    private val source: BrightonCacheDescriptor, private val bytes: AtomicLong) : DataSource {
  private var opened = false
  private var remaining = 0L
  private var cursor = 0L
  private var retries = 0
  private lateinit var spec: DataSpec
  override fun addTransferListener(listener: TransferListener) = delegate.addTransferListener(listener)
  override fun getUri(): Uri = source.url.toUri() // Do not persist signed redirect URLs in cache metadata.
  override fun getResponseHeaders(): Map<String, List<String>> = delegate.responseHeaders
  override fun open(dataSpec: DataSpec): Long {
    source.checkRequest(System.currentTimeMillis())
    if (dataSpec.position < 0 || dataSpec.position > source.length || dataSpec.uri.toString() != source.url) {
      throw BrightonCacheRejected("invalid_range")
    }
    remaining = min(if (dataSpec.length == C.LENGTH_UNSET.toLong()) source.length else dataSpec.length,
        source.length - dataSpec.position)
    if (remaining == 0L) return 0
    cursor = dataSpec.position; retries = 0; spec = dataSpec
    connect()
    return remaining
  }
  private fun recover(error: IOException) {
    val retryable = when (error) {
      is BrightonCacheRejected -> false
      is HttpDataSource.InvalidResponseCodeException -> error.responseCode in listOf(408, 429, 500, 502, 503, 504)
      is HttpDataSource.HttpDataSourceException -> true
      is EOFException -> true
      else -> false
    }
    if (!retryable || retries >= 2 || Thread.currentThread().isInterrupted) throw error
    source.checkRequest(System.currentTimeMillis())
    retries++
    delegate.close(); opened = false
    // Cache cancellation/revocation is checked again before any resumed byte.
    try { Thread.sleep(retries * 100L) } catch (_: InterruptedException) {
      Thread.currentThread().interrupt(); throw IOException("Cancelled media read")
    }
    source.checkRequest(System.currentTimeMillis())
  }
  private fun connect() {
    while (true) {
      source.checkRequest(System.currentTimeMillis())
      try {
        delegate.open(spec.buildUpon().setPosition(cursor).setLength(remaining).setFlags(0).build())
        opened = true
        BrightonCacheResponsePolicy.validate(source, cursor, remaining,
            delegate.responseCode, delegate.responseHeaders)
        return
      } catch (error: IOException) {
        delegate.close(); opened = false
        recover(error)
      }
    }
  }
  override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
    source.checkRequest(System.currentTimeMillis())
    if (length == 0) return 0
    if (remaining == 0L) return C.RESULT_END_OF_INPUT
    while (true) {
      try {
        val count = delegate.read(buffer, offset, min(length.toLong(), remaining).toInt())
        source.checkRequest(System.currentTimeMillis())
        if (count == C.RESULT_END_OF_INPUT) throw EOFException("Truncated media response")
        remaining -= count; cursor += count
        bytes.addAndGet(count.toLong())
        return count
      } catch (error: IOException) {
        recover(error)
        connect()
      }
    }
  }
  override fun close() { if (opened) delegate.close(); opened = false }
}
