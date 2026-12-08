package dev.brighton.videoplayer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class BrightonStartPositionHeaderTest {
  @Test
  fun extractsPositiveStartPositionAndStripsInternalHeader() {
    val (startMs, clean) =
        BrightonVideoPlayerPlugin.extractStartPositionMs(
            mapOf(
                "Authorization" to "Bearer token",
                "x-brighton-start-position-ms" to "33419",
                "X-Custom" to "ok",
            )
        )
    assertEquals(33419L, startMs)
    assertEquals(mapOf("Authorization" to "Bearer token", "X-Custom" to "ok"), clean)
    assertFalse(clean.keys.any { it.equals(BrightonVideoPlayerPlugin.START_POSITION_MS_HEADER, ignoreCase = true) })
  }

  @Test
  fun stripsInvalidOrZeroStartPositionWithoutForwarding() {
    val (zeroMs, cleanZero) =
        BrightonVideoPlayerPlugin.extractStartPositionMs(
            mapOf("X-Brighton-Start-Position-Ms" to "0")
        )
    assertNull(zeroMs)
    assertEquals(emptyMap<String, String>(), cleanZero)

    val (badMs, cleanBad) =
        BrightonVideoPlayerPlugin.extractStartPositionMs(
            mapOf("X-Brighton-Start-Position-Ms" to "not-a-number", "Accept" to "*/*")
        )
    assertNull(badMs)
    assertEquals(mapOf("Accept" to "*/*"), cleanBad)
  }
}
