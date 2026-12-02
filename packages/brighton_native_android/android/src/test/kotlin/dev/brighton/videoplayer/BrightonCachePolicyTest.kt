package dev.brighton.videoplayer

import org.junit.Assert.*
import org.junit.Test

class BrightonCachePolicyTest {
  private fun args() = mutableMapOf<String, Any>("resourceDigest" to "a".repeat(64),
      "url" to "https://cdn.example/a.mp4?signature=secret", "etag" to "\"v1\"", "length" to 1000L)
  private fun source() = BrightonCacheDescriptor.parse(args())
  private fun response() = mutableMapOf("ETag" to listOf("\"v1\""), "Content-Length" to listOf("100"),
      "Content-Range" to listOf("bytes 100-199/1000"), "Content-Type" to listOf("video/mp4"))
  private fun rejects(action: () -> Unit) {
    try { action(); fail("must reject") } catch (_: BrightonCacheRejected) {}
  }
  @Test fun identitySeparatesPermissionsAndVersionsButNotSignedUrls() {
    val original = source()
    assertEquals(original.cacheKey, BrightonCacheDescriptor.parse(args().apply { put("url", "https://other.example/new.mp4?signature=renewed") }).cacheKey)
    for ((key, value) in listOf("resourceDigest" to "b".repeat(64), "etag" to "\"v2\"", "length" to 2000L)) {
      assertNotEquals(original.cacheKey, BrightonCacheDescriptor.parse(args().apply { put(key, value) }).cacheKey)
    }
    assertFalse(original.cacheKey.contains("secret"))
    assertFalse(original.cacheKey.contains("example"))
  }
  @Test fun accessExpiryRevocationAndRequestExpiryAreIndependent() {
    val s = BrightonCacheDescriptor.parse(args().apply { put("requestExpiresAtMs", 100L); put("accessExpiresAtMs", 200L) })
    s.checkAccess(150)
    rejects { s.checkRequest(100) }
    rejects { s.checkAccess(200) }
    s.revoked.set(true)
    rejects { s.checkAccess(0) }
  }
  @Test fun rejectsUnsafeUnboundedOrUnversionedDescriptors() {
    for ((key, value) in listOf("resourceDigest" to "url", "etag" to "W/\"v1\"", "length" to 0,
        "length" to 1.2, "length" to Long.MAX_VALUE, "url" to "file:///private/a",
        "url" to "https://user:pass@cdn.example/a", "headers" to mapOf("Range" to "bytes=0-1"),
        "headers" to mapOf("If-Match" to "anything"), "headers" to mapOf("Authorization" to "a\r\nb"),
        "headers" to mapOf("X-Test" to "a", "x-test" to "b"))) {
      rejects { BrightonCacheDescriptor.parse(args().apply { put(key, value) }) }
    }
  }
  @Test fun exactRangeAndStrongValidatorAreAccepted() {
    BrightonCacheResponsePolicy.validate(source(), 100, 100, 206, response())
  }
  @Test fun rejectsMismatchedRangesLengthsVersionsAndEncodingBeforeDelivery() {
    for ((key, value) in listOf("ETag" to "\"v2\"", "Content-Range" to "bytes 0-99/1000",
        "Content-Range" to "bytes 100-199/1001", "Content-Length" to "99",
        "Content-Type" to "text/html", "Content-Encoding" to "gzip",
        "Content-Range" to "bytes 100-99999999999999999999/1000")) {
      rejects { BrightonCacheResponsePolicy.validate(source(), 100, 100, 206, response().apply { put(key, listOf(value)) }) }
    }
  }
  @Test fun full200IsNotMisplacedAtNonzeroOrPartialOffsets() {
    rejects { BrightonCacheResponsePolicy.validate(source(), 100, 100, 200, response()) }
    val full = response().apply { put("Content-Length", listOf("1000")); remove("Content-Range") }
    BrightonCacheResponsePolicy.validate(source(), 0, 1000, 200, full)
    rejects { BrightonCacheResponsePolicy.validate(source(), 0, 100, 200, response()) }
  }
  @Test fun duplicateAndMissingHeadersCannotMasqueradeAsValidRanges() {
    rejects { BrightonCacheResponsePolicy.validate(source(), 100, 100, 206,
        response().apply { put("etag", listOf("\"v1\"")) }) }
    rejects { BrightonCacheResponsePolicy.validate(source(), 100, 100, 206,
        response().apply { remove("Content-Length") }) }
  }
}
