package dev.brighton.videoplayer

import org.junit.Assert.*
import org.junit.Test

class BrightonFeedOutputTest {
  @Test fun metadataAloneIsNotDecodedSurfaceReadiness() {
    val p = BrightonFeedOutput { 100 }
    p.surfaceChanged(Any()); p.reset(2000)
    p.metadata(p.context(), 2000000)
    assertFalse(p.ready(2000)); assertFalse(p.snapshot().containsKey("renderer"))
  }
  @Test fun rendererCallbackNeverGetsInventedPts() {
    val surface = Any(); val p = BrightonFeedOutput { 100 }
    p.surfaceChanged(surface); p.reset(2000)
    p.rendered(p.context(), surface, 110)
    assertFalse(p.ready(2000))
    @Suppress("UNCHECKED_CAST") val renderer = p.snapshot()["renderer"] as Map<String, Any>
    assertEquals("rendered_first_frame", renderer["evidence"])
    assertFalse(renderer.containsKey("ptsMs"))
  }
  @Test fun targetAndSurfaceBothMatchBeforeL3() {
    val surface = Any(); val p = BrightonFeedOutput { 100 }
    p.surfaceChanged(surface); p.reset(2000)
    p.metadata(p.context(), 0); p.rendered(p.context(), surface, 110)
    assertFalse(p.ready(2000))
    p.metadata(p.context(), 2000000)
    assertTrue(p.ready(2000)); assertFalse(p.ready(6000))
  }
  @Test fun differentSurfaceCannotQualifyRenderer() {
    val p = BrightonFeedOutput { 100 }; p.surfaceChanged(Any())
    p.metadata(p.context(), 0); p.rendered(p.context(), Any(), 110)
    assertFalse(p.ready(0))
  }
  @Test fun resetRejectsOldCallbackAndOldRenderTime() {
    val surface = Any(); val p = BrightonFeedOutput { 100 }; p.surfaceChanged(surface)
    val old = p.context(); p.reset(2000)
    p.metadata(old, 2000000); p.rendered(old, surface, 110)
    assertFalse(p.snapshot().containsKey("metadata")); assertFalse(p.snapshot().containsKey("renderer"))
    p.metadata(p.context(), 2000000)
    p.rendered(p.context(), surface, 100)
    assertFalse(p.ready(2000)); p.rendered(p.context(), surface, 101); assertTrue(p.ready(2000))
  }
  @Test fun surfaceLossInvalidatesRetainedOutput() {
    val surface = Any(); val p = BrightonFeedOutput { 100 }; p.surfaceChanged(surface)
    val old = p.context(); p.metadata(old, 0); p.rendered(old, surface, 110); assertTrue(p.ready(0))
    p.surfaceChanged(null); p.metadata(old, 0); p.rendered(old, surface, 120)
    assertFalse(p.ready(0)); assertEquals(false, p.snapshot()["surfaceAvailable"])
  }
  @Test fun replacementRequiresNewEvidenceOnSameResource() {
    val surface = Any(); val p = BrightonFeedOutput { 100 }; p.surfaceChanged(surface)
    val old = p.context(); p.metadata(old, 0); p.rendered(old, surface, 110)
    p.surfaceChanged(surface); assertFalse(p.ready(0))
    p.metadata(old, 0); p.rendered(old, surface, 120); assertFalse(p.ready(0))
    p.metadata(p.context(), 0); p.rendered(p.context(), surface, 121); assertTrue(p.ready(0))
  }
  @Test fun observationsStayOneShotAndBoundedUnderConcurrentCallbacks() {
    val surface = Any(); val p = BrightonFeedOutput { 100 }; p.surfaceChanged(surface)
    val context = p.context()
    val workers = (0..3).map { Thread { repeat(1000) { p.metadata(context, 0); p.rendered(context, surface, 110) } }.also { it.start() } }
    workers.forEach { it.join() }
    assertTrue(p.ready(0)); assertEquals(6, p.snapshot().size)
  }
}
