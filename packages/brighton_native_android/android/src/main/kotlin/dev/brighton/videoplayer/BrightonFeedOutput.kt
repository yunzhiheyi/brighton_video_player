package dev.brighton.videoplayer

import kotlin.math.abs

/** Bounded cross-thread evidence for ONE decoder stream and actual Surface.
 * Metadata PTS and renderer first-frame remain separate. No visibility claim. */
internal class BrightonFeedOutput(private val nowMs: () -> Long) {
  data class Context(val epoch: Long, val surfaceGeneration: Long)
  private var epoch = 0L
  private var surfaceGeneration = 0L
  private var surface: Any? = null
  private var targetMs = 0L
  private var armedAt = nowMs()
  private var metadata: Map<String, Any>? = null
  private var rendered: Map<String, Any>? = null

  @Synchronized fun context() = Context(epoch, surfaceGeneration)
  @Synchronized fun reset(target: Long) {
    epoch++; targetMs = target; armedAt = nowMs(); metadata = null; rendered = null
  }
  @Synchronized fun surfaceChanged(value: Any?) {
    surfaceGeneration++; surface = value; reset(targetMs)
  }
  @Synchronized fun metadata(context: Context, ptsUs: Long) {
    if (context != context() || surface == null || metadata != null || ptsUs < 0) return
    val ptsMs = ptsUs / 1000.0
    if (ptsMs > 9e12 || abs(ptsMs - targetMs) > 200) return
    metadata = mapOf("evidence" to "video_frame_about_to_render", "ptsMs" to ptsMs,
      "nativeUptimeMs" to nowMs(), "outputEpoch" to epoch, "surfaceGeneration" to surfaceGeneration)
  }
  @Synchronized fun rendered(context: Context, output: Any, renderTimeMs: Long) {
    if (context != context() || output !== surface || rendered != null || renderTimeMs <= armedAt) return
    rendered = mapOf("evidence" to "rendered_first_frame", "nativeUptimeMs" to renderTimeMs,
      "outputEpoch" to epoch, "surfaceGeneration" to surfaceGeneration)
  }
  @Synchronized fun ready(target: Long): Boolean = surface != null && target == targetMs && metadata != null && rendered != null
  @Synchronized fun snapshot(): Map<String, Any> = mapOf("outputEpoch" to epoch, "surfaceGeneration" to surfaceGeneration,
    "targetMs" to targetMs, "surfaceAvailable" to (surface != null)) +
    (metadata?.let { mapOf("metadata" to it) } ?: emptyMap()) +
    (rendered?.let { mapOf("renderer" to it) } ?: emptyMap())
}
