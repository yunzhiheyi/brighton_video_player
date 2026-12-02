package dev.brighton.videoplayer

import java.io.IOException
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean

internal class BrightonCacheRejected(val reason: String) : IOException(reason)

/** Immutable, authorized descriptor. Credentials are memory-only and never form cache keys. */
internal class BrightonCacheDescriptor(
    val digest: String,
    val url: String,
    val etag: String,
    val length: Long,
    val headers: Map<String, String>,
    val requestExpiresAt: Long?,
    val accessExpiresAt: Long?
) {
  val revoked = AtomicBoolean(false)
  val cacheKey = digest + "." + MessageDigest.getInstance("SHA-256")
      .digest("$etag\n$length".toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }

  fun checkAccess(now: Long) {
    if (revoked.get()) throw BrightonCacheRejected("source_revoked")
    if (accessExpiresAt != null && now >= accessExpiresAt) throw BrightonCacheRejected("access_expired")
  }

  fun checkRequest(now: Long) {
    checkAccess(now)
    if (requestExpiresAt != null && now >= requestExpiresAt) throw BrightonCacheRejected("request_expired")
  }

  companion object {
    fun parse(args: Map<*, *>): BrightonCacheDescriptor {
      val digest = args["resourceDigest"] as? String ?: throw BrightonCacheRejected("invalid_descriptor")
      val url = args["url"] as? String ?: throw BrightonCacheRejected("invalid_descriptor")
      val etag = args["etag"] as? String ?: throw BrightonCacheRejected("invalid_descriptor")
      val length = integer(args["length"]) ?: throw BrightonCacheRejected("invalid_descriptor")
      val uri = try { URI(url) } catch (_: Exception) { throw BrightonCacheRejected("invalid_descriptor") }
      if (!digest.matches(Regex("[0-9a-f]{64}")) || url.length > 8192 ||
          uri.scheme !in listOf("http", "https") || uri.host.isNullOrEmpty() ||
          uri.userInfo != null || uri.fragment != null || length !in 1..(512L * 1024 * 1024) ||
          etag.length > 512 || !etag.matches(Regex("\"[\\x21\\x23-\\x7e\\x80-\\xff]*\""))) {
        throw BrightonCacheRejected("invalid_descriptor")
      }
      if (args["headers"] != null && args["headers"] !is Map<*, *>) throw BrightonCacheRejected("invalid_descriptor")
      val rawHeaders = args["headers"] as? Map<*, *> ?: emptyMap<Any, Any>()
      if (rawHeaders.size > 32) throw BrightonCacheRejected("invalid_descriptor")
      val headers = mutableMapOf<String, String>()
      for ((rawName, rawValue) in rawHeaders) {
        val name = (rawName as? String)?.lowercase() ?: throw BrightonCacheRejected("invalid_descriptor")
        val value = rawValue as? String ?: throw BrightonCacheRejected("invalid_descriptor")
        if (!name.matches(Regex("[!#$%&'*+.^_`|~0-9a-z-]+")) || name in headers ||
            name in listOf("range", "if-range", "if-match", "accept-encoding", "content-length", "host", "connection", "transfer-encoding") ||
            value.length > 8192 || '\r' in value || '\n' in value) throw BrightonCacheRejected("invalid_descriptor")
        headers[name] = value
      }
      fun expiry(key: String): Long? {
        if (args[key] == null) return null
        val value = integer(args[key]) ?: throw BrightonCacheRejected("invalid_descriptor")
        if (value < 0) throw BrightonCacheRejected("invalid_descriptor")
        return value
      }
      return BrightonCacheDescriptor(digest, url, etag, length, headers.toMap(),
          expiry("requestExpiresAtMs"), expiry("accessExpiresAtMs"))
    }

    private fun integer(value: Any?): Long? = when (value) {
      is Long -> value
      is Int -> value.toLong()
      else -> null
    }
  }
}

/** Validate identity and byte offsets before exposing the first response byte. */
internal object BrightonCacheResponsePolicy {
  fun validate(source: BrightonCacheDescriptor, position: Long, length: Long,
      code: Int, headers: Map<String, List<String>>) {
    fun header(name: String): String? {
      val values = headers.entries.filter { it.key.equals(name, true) }.flatMap { it.value }
      if (values.size > 1) throw BrightonCacheRejected("invalid_response")
      return values.singleOrNull()
    }
    if (header("ETag") != source.etag) throw BrightonCacheRejected("representation_changed")
    val encoding = header("Content-Encoding")
    if (encoding != null && !encoding.equals("identity", true)) throw BrightonCacheRejected("invalid_response")
    val mime = header("Content-Type")?.substringBefore(';')?.trim()?.lowercase()
    if (mime !in listOf("video/mp4", "application/mp4", "application/octet-stream")) throw BrightonCacheRejected("invalid_response")
    val contentLength = header("Content-Length")?.toLongOrNull()
    if (contentLength != length) throw BrightonCacheRejected("invalid_response")
    if (code == 206) {
      val match = Regex("bytes ([0-9]+)-([0-9]+)/([0-9]+)").matchEntire(header("Content-Range") ?: "")
          ?: throw BrightonCacheRejected("invalid_response")
      val numbers = match.groupValues.drop(1).map { it.toLongOrNull() }
      if (numbers != listOf(position, position + length - 1, source.length)) throw BrightonCacheRejected("invalid_response")
    } else if (code != 200 || position != 0L || length != source.length) {
      throw BrightonCacheRejected("range_not_supported")
    }
  }
}
