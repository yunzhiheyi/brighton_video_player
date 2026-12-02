package dev.brighton.videoplayer

/** Fixed-size, cross-thread observations. The renderer callback never invents a PTS. */
internal class BrightonFrameProbe(private val nowMs: () -> Long) {
  private var context: Map<String, Any>? = null
  private var metadata: Map<String, Any>? = null
  private var rendered: Map<String, Any>? = null
  private var lastTicket = 0L
  private var armedAt = 0L

  @Synchronized fun arm(args: Map<*, *>): Boolean {
    val ticket = integer(args["ticket"]) ?: return false
    val digest = args["resourceDigest"] as? String ?: return false
    if (ticket <= lastTicket || !digest.matches(Regex("[0-9a-f]{64}"))) return false
    val clean = mutableMapOf<String, Any>("ticket" to ticket, "resourceDigest" to digest)
    for (key in listOf("sessionId", "generation", "operationId", "surfaceGeneration")) {
      val value = integer(args[key]) ?: return false
      if (value < 0) return false
      clean[key] = value
    }
    args["targetMs"]?.let {
      val value = (it as? Number)?.toDouble() ?: return false
      if (!value.isFinite() || value < 0 || value > 9e12) return false
      clean["targetMs"] = value
    }
    lastTicket = ticket
    armedAt = nowMs()
    context = clean
    metadata = null
    rendered = null
    return true
  }

  @Synchronized fun ticket(): Long? {
    val captured = context ?: return null
    return captured["ticket"] as? Long
  }

  @Synchronized fun disarm(through: Long) {
    if (through < lastTicket) return
    lastTicket = through
    context = null
    metadata = null
    rendered = null
  }

  @Synchronized fun recordMetadata(ticket: Long?, ptsUs: Long) {
    val captured = context ?: return
    if (ticket == null || captured["ticket"] != ticket || metadata != null || ptsUs < 0) return
    val ptsMs = ptsUs / 1000.0
    if (ptsMs > 9e12) return
    val target = captured["targetMs"] as? Double
    if (target != null && kotlin.math.abs(target - ptsMs) > 200) return
    metadata = captured + mapOf("ptsMs" to ptsMs, "nativeUptimeMs" to nowMs().toDouble(),
      "evidence" to "video_frame_about_to_render")
  }

  @Synchronized fun recordRendered(ticket: Long?, renderTimeMs: Long) {
    val captured = context ?: return
    // Media3 provides elapsedRealtime for the actual render. Reject old/ambiguous
    // callbacks queued before arm; do not attach any nearby metadata PTS to it.
    if (ticket == null || captured["ticket"] != ticket || rendered != null || renderTimeMs <= armedAt) return
    rendered = captured + mapOf("nativeUptimeMs" to renderTimeMs.toDouble(),
      "evidence" to "rendered_first_frame")
  }

  @Synchronized fun snapshot(): List<Map<String, Any>> = listOfNotNull(metadata, rendered)

  private fun integer(value: Any?): Long? = when (value) {
    is Long -> value
    is Int -> value.toLong()
    else -> null
  }
}
