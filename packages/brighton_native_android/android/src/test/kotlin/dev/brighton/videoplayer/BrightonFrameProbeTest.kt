package dev.brighton.videoplayer

import org.junit.Assert.*
import org.junit.Test

class BrightonFrameProbeTest {
  private fun request(ticket: Long = 1) = mapOf<String, Any>("ticket" to ticket,
    "resourceDigest" to "a".repeat(64), "sessionId" to 1L, "generation" to 1L,
    "operationId" to 1L, "surfaceGeneration" to 1L, "targetMs" to 2000.0)

  @Test fun targetPtsAndOneShot() {
    val p = BrightonFrameProbe { 100 }
    assertTrue(p.arm(request()))
    p.recordMetadata(p.ticket(), 1000000)
    assertTrue(p.snapshot().isEmpty())
    p.recordMetadata(p.ticket(), 2350000)
    p.recordMetadata(p.ticket(), 2050000)
    assertEquals(2350000.0 / 1000.0, p.snapshot().single()["ptsMs"])
    assertEquals("video_frame_about_to_render", p.snapshot().single()["evidence"])
  }
  @Test fun oldAndAmbiguousRenderTimesAreRejected() {
    val p = BrightonFrameProbe { 100 }
    p.arm(request())
    p.recordRendered(p.ticket(), 99)
    p.recordRendered(p.ticket(), 100)
    assertTrue(p.snapshot().isEmpty())
    p.recordRendered(p.ticket(), 101)
    val event = p.snapshot().single()
    assertEquals("rendered_first_frame", event["evidence"])
    assertFalse(event.containsKey("ptsMs"))
    assertEquals(101.0, event["nativeUptimeMs"])
  }
  @Test fun metadataAndRenderedStaySeparate() {
    val p = BrightonFrameProbe { 100 }
    p.arm(request())
    p.recordMetadata(p.ticket(), 2000000)
    p.recordRendered(p.ticket(), 105)
    assertEquals(2, p.snapshot().size)
    assertFalse(p.snapshot().last().containsKey("ptsMs"))
  }
  @Test fun inFlightCallbackCannotAcquireNewTicket() {
    val p = BrightonFrameProbe { 100 }
    p.arm(request()); val old = p.ticket()
    p.arm(request(2)); p.recordMetadata(old, 2000000); p.recordRendered(old, 101)
    assertTrue(p.snapshot().isEmpty())
    p.recordMetadata(p.ticket(), 2000000)
    assertEquals(2L, p.snapshot().single()["ticket"])
  }
  @Test fun cancellationAndOldDisarmAreIsolated() {
    val p = BrightonFrameProbe { 100 }
    p.arm(request()); p.disarm(2)
    assertFalse(p.arm(request()))
    assertNull(p.ticket())
    assertTrue(p.arm(request(3)))
    p.disarm(2); p.recordMetadata(p.ticket(), 2000000)
    assertEquals(1, p.snapshot().size)
    p.disarm(Long.MAX_VALUE); assertTrue(p.snapshot().isEmpty())
  }
  @Test fun invalidInputsCannotArmOrRecord() {
    val p = BrightonFrameProbe { 100 }
    assertFalse(p.arm(request() + ("resourceDigest" to "private URL")))
    assertFalse(p.arm(request() + ("ticket" to 1.5)))
    assertFalse(p.arm(request() + ("targetMs" to Double.NaN)))
    assertTrue(p.arm(request()))
    p.recordMetadata(p.ticket(), -1)
    assertTrue(p.snapshot().isEmpty())
  }
  @Test fun concurrentCaptureRetainsAtMostTwoEvents() {
    val p = BrightonFrameProbe { 100 }
    p.arm(request()); val ticket = p.ticket()
    val threads = (1..16).map { Thread { repeat(100) {
      p.recordMetadata(ticket, 2000000); p.recordRendered(ticket, 101)
    } } }
    threads.forEach { it.start() }; threads.forEach { it.join() }
    assertEquals(2, p.snapshot().size)
  }
}
