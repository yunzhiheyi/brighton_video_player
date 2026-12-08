package dev.brighton.videoplayer

import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.res.Configuration
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import dev.brighton.videoplayer.texture.TextureVideoPlayer
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.UUID
import kotlin.math.abs

/** Opt-in engine-exclusive two-slot Feed. All grants execute on the main looper.
 * Standby decodes paused into its retained Surface with Media3 focus disabled.
 * Flutter attachment ack is a binding declaration, not a GPU/visibility signal. */
@OptIn(UnstableApi::class)
internal class BrightonFeedCoordinator(
  private val context: Context,
  val maxPlayers: Int = 2,
  hostActivity: Activity? = null,
  private val onState: (String, Map<String, Any?>) -> Unit,
) {
  private var hostActivityRef: WeakReference<Activity>? = hostActivity?.let { WeakReference(it) }
  fun setHostActivity(activity: Activity?) {
    hostActivityRef = activity?.let { WeakReference(it) }
  }
  private fun isHostActivity(activity: Activity): Boolean {
    val host = hostActivityRef?.get()
    return host == null || host === activity
  }
  val token: String = UUID.randomUUID().toString()
  private val handler = Handler(Looper.getMainLooper())
  private val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
  private val app = context.applicationContext as Application
  private data class Slot(val id: Long, val player: TextureVideoPlayer, val source: BrightonCacheDescriptor,
    val listener: Player.Listener)
  private data class Prepared(val id: Long, val target: Long, val item: MediaItem,
    val epoch: Long, val surfaceGeneration: Long, val level: String)
  private data class PendingPrepare(val id: Long, val gen: Long, val target: Long, val item: MediaItem,
    val deep: Boolean, val reply: MethodChannel.Result, val deadline: Long)
  private data class Take(val id: Long, val old: Long?, val gen: Long, val ready: Prepared,
    val reply: MethodChannel.Result, val deadline: Long, var attachment: Map<String, Any>? = null)
  private val slots = linkedMapOf<Long, Slot>()
  private var active: Long? = null
  private var activeSurfaceGeneration: Long? = null
  private var generation = 0L
  private var controlRevision = 0L
  private var holdActive = false
  private var desiredPlay = true
  private var foreground = true
  private var activityForeground = true
  private var closed = false
  private var deepAllowed = !(context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).isLowRamDevice &&
    !(context.getSystemService(Context.POWER_SERVICE) as PowerManager).isPowerSaveMode
  private var focusHeld = false
  private var focusRequested = false
  private var prepared: Prepared? = null
  private val preparedSlots = linkedMapOf<Long, Prepared>()
  private fun remember(value: Prepared) { preparedSlots[value.id] = value; prepared = value }
  private fun forget(id: Long) { preparedSlots.remove(id); if (prepared?.id == id) prepared = preparedSlots.values.lastOrNull() }
  private fun clearPrepared() { preparedSlots.clear(); prepared = null }
  private var preparing: PendingPrepare? = null
  private var taking: Take? = null
  private val events = ArrayList<Map<String, Any?>>()
  private var dropped = 0
  private var timer: Runnable? = null
  private val accessTimers = mutableMapOf<Long, Runnable>()
  private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
    if (change < 0) handler.post {
      if (!closed) { focusHeld = false; pauseAll("audio_focus_lost", false, true) }
    }
  }
  private val focusRequest: AudioFocusRequest? = if (Build.VERSION.SDK_INT >= 26) {
    AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
      .setAudioAttributes(android.media.AudioAttributes.Builder().setUsage(android.media.AudioAttributes.USAGE_MEDIA)
        .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MOVIE).build())
      .setAcceptsDelayedFocusGain(false).setWillPauseWhenDucked(true)
      .setOnAudioFocusChangeListener(focusListener, handler).build()
  } else null
  private val lifecycle = object : Application.ActivityLifecycleCallbacks {
    override fun onActivityPaused(activity: Activity) {
      if (!isHostActivity(activity)) return
      activityForeground = false
      if (!closed) pauseAll("activity_paused", true, true)
    }
    override fun onActivityResumed(activity: Activity) {
      if (!isHostActivity(activity)) return
      activityForeground = true
      if (!closed) { foreground = true; publish() }
    }
    override fun onActivityCreated(activity: Activity, state: Bundle?) {}
    override fun onActivityStarted(activity: Activity) {}
    override fun onActivityStopped(activity: Activity) {}
    override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) {}
    override fun onActivityDestroyed(activity: Activity) {}
  }
  @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION") // Keep pre-35 memory callbacks on supported older Android versions.
  private val memory = object : ComponentCallbacks2 {
    override fun onTrimMemory(level: Int) { if (level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW || level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL || level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) reduceBudget() }
    override fun onLowMemory() { reduceBudget() }
    override fun onConfigurationChanged(configuration: Configuration) {}
  }
  init { app.registerActivityLifecycleCallbacks(lifecycle); app.registerComponentCallbacks(memory) }

  fun enroll(id: Long, player: TextureVideoPlayer, source: BrightonCacheDescriptor) {
    check(!closed && slots.size < maxPlayers && player.brightonFeedManaged)
    player.brightonFeedGrant(false, false)
    val listener = object : Player.Listener {
      override fun onPlaybackStateChanged(playbackState: Int) {
        if (!closed && active == id && playbackState == Player.STATE_ENDED) {
          player.brightonFeedGrant(false, false)
          abandonFocus(); log("ended", id); publish()
        }
      }
      override fun onPlayerError(error: PlaybackException) {
        if (preparing?.id == id) finishPrepare("unavailable")
        if (taking?.id == id || taking?.old == id) rollback("player_failed", true)
        if (id == active) pauseAll("active_player_failed", false, true)
        if (error.errorCode in listOf(PlaybackException.ERROR_CODE_DECODER_INIT_FAILED,
            PlaybackException.ERROR_CODE_DECODER_QUERY_FAILED, PlaybackException.ERROR_CODE_DECODING_FAILED)) reduceBudget()
      }
    }
    slots[id] = Slot(id, player, source, listener)
    player.brightonOnInvalidated = { invalidated(id) }
    player.exoPlayer.addListener(listener)
    log("enrolled", id)
    source.accessExpiresAt?.let { expiry ->
      val check = Runnable {
        if (!closed && slots[id] != null) {
          if (active == id) pauseAll("access_expired", false, true)
          else {
            controlRevision++; invalidated(id)
            player.brightonFeedGrant(false, false); player.exoPlayer.stop()
            log("standby_access_expired", id); publish()
          }
        }
      }
      accessTimers[id] = check
      handler.postDelayed(check, (expiry - System.currentTimeMillis()).coerceAtLeast(0))
    }
  }
  fun removed(id: Long) {
    val expiryCheck = accessTimers[id]
    accessTimers.keys.removeAll { it == id }
    expiryCheck?.let { handler.removeCallbacks(it) }
    if (preparing?.id == id) finishPrepare("cancelled")
    if (taking?.id == id || taking?.old == id) rollback("player_disposed", false)
    forget(id)
    if (active == id) { active = null; activeSurfaceGeneration = null }
    val removed = slots[id]
    slots.keys.removeAll { it == id }
    removed?.let { it.player.brightonOnInvalidated = null; it.player.exoPlayer.removeListener(it.listener) }
    log("retired", id)
  }
  private fun invalidated(id: Long) {
    if (taking?.old == id && taking?.id != id) {
      // The previous output is already muted and stopped. Flutter may deliver
      // its completion seek or retire its offscreen texture during the take.
      // Those callbacks cannot revoke the independently validated candidate.
      // Rollback still checks whether the previous player is usable.
      log("previous_output_invalidated", id)
      return
    }
    if (active == id && slots[id]?.player?.brightonFeedOutput?.context()?.surfaceGeneration != activeSurfaceGeneration) {
      pauseAll("active_surface_changed", false, true); return
    }
    if (slots[id]?.player?.brightonSurfaceValid() == false) {
      if (active == id) { pauseAll("active_surface_lost", false, true); return }
      controlRevision++
      forget(id)
      if (preparing?.id == id) finishPrepare("cancelled")
      if (taking?.id == id) rollback("output_invalidated", true)
      log("standby_surface_lost", id); publish(); return
    }
    forget(id)
    if (preparing?.id == id) finishPrepare("cancelled")
    if (taking?.id == id || taking?.old == id) rollback("output_invalidated", true)
  }
  internal fun log(type: String, id: Long? = null, extra: Map<String, Any?> = emptyMap()) {
    if (events.size == 128) { events.removeAt(0); dropped++ }
    events.add(mapOf("type" to type, "generation" to generation, "controlRevision" to controlRevision, "nativeUptimeMs" to now()) +
      (id?.let { mapOf("playerId" to it) } ?: emptyMap()) + extra)
  }
  private fun now() = SystemClock.elapsedRealtime()
  private fun accessible(id: Long): Slot? = slots[id]?.takeIf {
    !it.player.brightonDisposed && it.player.exoPlayer.playerError == null &&
      it.player.brightonSurfaceValid()
  }?.takeIf { try { it.source.checkAccess(System.currentTimeMillis()); true } catch (_: BrightonCacheRejected) { false } }
  private fun usable(id: Long): Slot? = accessible(id)?.takeIf {
    it.player.exoPlayer.playbackState == Player.STATE_READY
  }
  private fun prioritizeActive() {
    slots.values.forEach {
      it.player.brightonBufferRole = if (foreground && !holdActive && it.id == active)
        BrightonFeedBufferRole.SELECTED else BrightonFeedBufferRole.HELD
    }
  }
  private fun valid(ready: Prepared): Slot? = usable(ready.id)?.takeIf {
    it.player.exoPlayer.currentMediaItem === ready.item && !it.player.exoPlayer.playWhenReady &&
      abs(it.player.exoPlayer.currentPosition - ready.target) <= 200 &&
      it.player.brightonFeedOutput.context() == BrightonFeedOutput.Context(ready.epoch, ready.surfaceGeneration) &&
      (ready.level == "cold" || it.player.brightonFeedOutput.ready(ready.target))
  }
  private fun stopTimer() { timer?.let { handler.removeCallbacks(it) }; timer = null }
  private fun later(action: () -> Unit) { val task = Runnable { action() }; timer = task; handler.postDelayed(task, 20) }
  internal fun finishPrepare(outcome: String) {
    val op = preparing ?: return
    preparing = null; stopTimer()
    if (outcome != "ready") { forget(op.id); slots[op.id]?.player?.brightonFeedOutput?.reset(op.target) }
    op.reply.success(mapOf("outcome" to outcome, "generation" to op.gen))
  }
  internal fun rollback(reason: String, restore: Boolean) {
    val tx = taking ?: return
    taking = null; stopTimer()
    slots[tx.id]?.player?.brightonFeedGrant(false, false)
    forget(tx.id)
    active = tx.old
    val old = tx.old?.let { usable(it) }
    if (old != null) activeSurfaceGeneration = old.player.brightonFeedOutput.context().surfaceGeneration
    val play = restore && desiredPlay && !holdActive && foreground && old != null && requestFocus()
    old?.player?.brightonFeedGrant(play, play)
    log("rolled_back", tx.id, mapOf("reason" to reason))
    tx.reply.success(mapOf("outcome" to "rolled_back", "generation" to tx.gen, "activePlayerId" to active, "reason" to reason))
  }
  internal fun publish() { if (!closed) onState(token, snapshot()) }
  internal fun pauseAll(reason: String, background: Boolean, nativeControl: Boolean = false) {
    if (nativeControl) controlRevision++
    desiredPlay = false
    if (background) foreground = false
    finishPrepare("cancelled"); rollback(reason, false)
    slots.values.forEach { it.player.brightonBufferRole = BrightonFeedBufferRole.HELD; it.player.brightonFeedGrant(false, false); it.player.brightonFeedOutput.reset(it.player.exoPlayer.currentPosition) }
    clearPrepared(); abandonFocus(); log("suspended", extra = mapOf("reason" to reason)); publish()
  }
  internal fun reduceBudget(nativeControl: Boolean = true) {
    if (closed) return
    if (nativeControl) controlRevision++
    deepAllowed = false; finishPrepare("cancelled"); rollback("resource_pressure", true); clearPrepared()
    slots.values.filter { it.id != active }.forEach { it.player.brightonBufferRole = BrightonFeedBufferRole.HELD; it.player.brightonFeedGrant(false, false); it.player.exoPlayer.stop() }
    log("degraded_to_l2"); publish()
  }
  @Suppress("DEPRECATION")
  private fun requestFocus(): Boolean {
    if (focusHeld) return true
    focusRequested = true
    val result = if (Build.VERSION.SDK_INT >= 26) audio.requestAudioFocus(checkNotNull(focusRequest))
      else audio.requestAudioFocus(focusListener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
    focusHeld = result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    log(if (focusHeld) "focus_granted" else "focus_denied")
    return focusHeld
  }
  @Suppress("DEPRECATION")
  internal fun abandonFocus() {
    if (focusRequested) {
      if (Build.VERSION.SDK_INT >= 26) audio.abandonAudioFocusRequest(checkNotNull(focusRequest))
      else audio.abandonAudioFocus(focusListener)
    }
    focusRequested = false; focusHeld = false
  }
  fun close() {
    if (closed) return
    pauseAll("closed", true); closed = true
    app.unregisterActivityLifecycleCallbacks(lifecycle); app.unregisterComponentCallbacks(memory)
    slots.values.toList().forEach { it.player.brightonOnInvalidated = null; it.player.dispose() }
    accessTimers.values.forEach { handler.removeCallbacks(it) }; accessTimers.clear()
    abandonFocus()
  }
  fun handle(call: MethodCall, result: MethodChannel.Result) {
    val args = call.arguments as? Map<*, *>
    if (closed || args?.get("feedToken") != token) { result.error("feed_closed", "Feed lease unavailable", null); return }
    if (call.method == "snapshot") { result.success(snapshot()); return }
    if (call.method == "close") { close(); result.success(null); return }
    // Attachment belongs to an existing take and must not advance global intent.
    if (call.method == "attached") {
      val tx = taking
      val slot = tx?.let { slots[it.id] }
      if (tx == null || slot == null || integer(args["generation"]) != tx.gen ||
        integer(args["playerId"]) != tx.id || integer(args["textureId"]) != slot.player.brightonTextureID ||
        integer(args["surfaceGeneration"]) != tx.ready.surfaceGeneration || tx.gen != generation ||
        slot.player.brightonFeedOutput.context().surfaceGeneration != tx.ready.surfaceGeneration) {
        result.success(false); return
      }
      tx.attachment = mapOf("evidence" to "flutter_texture_attachment_ack", "generation" to tx.gen,
        "surfaceGeneration" to tx.ready.surfaceGeneration, "textureId" to slot.player.brightonTextureID,
        "nativeUptimeMs" to now())
      log("attached", tx.id, tx.attachment!!); result.success(true); return
    }
    if (call.method !in listOf("intent", "resume", "budget", "prepare", "take")) { result.notImplemented(); return }
    if (integer(args["controlRevision"]) != controlRevision) {
      result.success(snapshot() + mapOf("outcome" to "stale_control")); return
    }
    val gen = integer(args["generation"])
    if (gen == null || gen <= generation) { result.success(mapOf("outcome" to "stale", "generation" to generation)); return }
    generation = gen
    when (call.method) {
      "intent" -> {
        desiredPlay = args["playing"] == true
        holdActive = args["holdActive"] == true
        finishPrepare("cancelled"); rollback("new_intent", true)
        if (args["suspended"] == true) pauseAll("client_suspended", true)
        else {
          // Intent also applies while the authorized active source is buffering.
          val slot = active?.let { accessible(it) }
          if (!foreground) desiredPlay = false
          if (slot != null) {
            val play = desiredPlay && !holdActive && foreground && requestFocus()
            if (desiredPlay && !holdActive && !play) desiredPlay = false
            slot.player.brightonFeedGrant(play, play)
            activeSurfaceGeneration = slot.player.brightonFeedOutput.context().surfaceGeneration
          }
          if (!desiredPlay || holdActive || active == null) abandonFocus()
        }
        prioritizeActive()
        log("intent", extra = mapOf("playing" to desiredPlay)); result.success(snapshot())
      }
      "resume" -> { desiredPlay = false; foreground = activityForeground; finishPrepare("cancelled"); rollback("resumed_paused", false)
        slots.values.forEach { it.player.brightonFeedGrant(false, false) }; prioritizeActive(); abandonFocus(); result.success(snapshot()) }
      "budget" -> { if (args["allowL3"] != true) reduceBudget(false); result.success(snapshot()) }
      "prepare" -> {
        finishPrepare("cancelled"); rollback("new_preparation", true)
        val id = integer(args["playerId"]); val target = integer(args["targetMs"]); val deep = args["deep"] == true
        id?.let { slots[it]?.player?.brightonEnsureSurface() }
        val slot = id?.let { accessible(it) }
        if (!foreground || slot == null || id == active || target == null || target < 0 ||
          target >= slot.player.exoPlayer.duration || args["resourceDigest"] != slot.source.digest || (deep && !deepAllowed)) {
          result.success(mapOf("outcome" to "unavailable", "generation" to gen)); return
        }
        forget(slot.id)
        val p = slot.player
        p.brightonBufferRole = BrightonFeedBufferRole.STANDBY
        p.brightonFeedGrant(false, false)
        if (!p.brightonFeedOutput.ready(target) || abs(p.exoPlayer.currentPosition - target) > 200) {
          p.brightonSeek(target); p.brightonResetOutput()
        }
        val item = p.exoPlayer.currentMediaItem ?: run { result.success(mapOf("outcome" to "unavailable", "generation" to gen)); return }
        preparing = PendingPrepare(slot.id, gen, target, item, deep, result, now() + 8000)
        pollPrepare()
      }
      "take" -> {
        finishPrepare("cancelled"); rollback("superseded", false)
        val id = integer(args["playerId"]); val ready = id?.let { preparedSlots[it] }
        val slot = ready?.let { valid(it) }
        if (!foreground || ready == null || slot == null || id != ready.id ||
          args["resourceDigest"] != slot.source.digest || integer(args["targetMs"]) != ready.target ||
          integer(args["oldPlayerId"]) != active || integer(args["surfaceGeneration"]) != ready.surfaceGeneration) {
          result.success(mapOf("outcome" to "unavailable", "generation" to gen)); return
        }
        val old = active
        old?.let { slots[it] }?.let {
          it.player.brightonFeedGrant(false, false)
          if (it.player.exoPlayer.playWhenReady || it.player.exoPlayer.volume != 0f) {
            result.success(mapOf("outcome" to "stop_unconfirmed", "generation" to gen)); return
          }
          log("old_stopped", it.id)
        }
        taking = Take(slot.id, old, gen, ready, result, now() + 2000)
        log("take_started", slot.id, mapOf("textureId" to slot.player.brightonTextureID, "level" to ready.level))
        if (ready.level == "cold" && !slot.player.brightonFeedOutput.ready(ready.target)) slot.player.brightonFeedGrant(true, false)
        pollTake()
      }
    }
  }
  private fun pollPrepare() {
    val op = preparing ?: return
    if (op.gen != generation) { finishPrepare("cancelled"); return }
    val slot = usable(op.id)
    if (slot != null && slot.player.exoPlayer.currentMediaItem === op.item &&
      !slot.player.exoPlayer.playWhenReady && slot.player.exoPlayer.volume == 0f &&
      abs(slot.player.exoPlayer.currentPosition - op.target) <= 200 &&
      (!op.deep || slot.player.brightonFeedOutput.ready(op.target))) {
      val evidence = slot.player.brightonFeedOutput.snapshot()
      val ctx = slot.player.brightonFeedOutput.context()
      val ready = Prepared(slot.id, op.target, op.item, ctx.epoch, ctx.surfaceGeneration, if (op.deep) "l3_renderer_surface" else "cold")
      remember(ready); preparing = null; stopTimer()
      val receipt = mapOf("outcome" to "ready", "generation" to op.gen, "playerId" to slot.id,
        "textureId" to slot.player.brightonTextureID, "resourceDigest" to slot.source.digest,
        "targetMs" to op.target, "playWhenReady" to false, "volume" to 0.0, "level" to ready.level) + evidence
      log("prepared", slot.id, receipt); op.reply.success(receipt); return
    }
    if (slots[op.id]?.player?.exoPlayer?.playerError != null || now() >= op.deadline) { finishPrepare("unavailable"); return }
    later { pollPrepare() }
  }
  private fun pollTake() {
    val tx = taking ?: return
    if (tx.gen != generation) { rollback("superseded", false); return }
    val slot = usable(tx.id)
    val p = slot?.player
    if (!foreground || p == null || p.exoPlayer.currentMediaItem !== tx.ready.item ||
      p.brightonFeedOutput.context() != BrightonFeedOutput.Context(tx.ready.epoch, tx.ready.surfaceGeneration)) {
      rollback("output_invalidated", true); return
    }
    val outputReady = p.brightonFeedOutput.ready(tx.ready.target)
    // Hold the validated target silently while Flutter attaches. Advancing a
    // cold candidate during a delayed frame can otherwise miss the 200ms gate.
    if (outputReady) p.brightonFeedGrant(false, false)
    if (tx.attachment != null && outputReady) {
      p.brightonFeedGrant(false, false)
      if (abs(p.exoPlayer.currentPosition - tx.ready.target) > 200) { rollback("target_missed", true); return }
      if (desiredPlay && !requestFocus()) { rollback("audio_focus_denied", true); return }
      try { slot.source.checkAccess(System.currentTimeMillis()) }
      catch (_: BrightonCacheRejected) { rollback("access_expired", true); return }
      active = tx.id; activeSurfaceGeneration = tx.ready.surfaceGeneration; taking = null; forget(tx.id); stopTimer()
      holdActive = false
      prioritizeActive()
      p.brightonFeedGrant(desiredPlay, desiredPlay)
      val receipt = mapOf("outcome" to "committed", "generation" to tx.gen, "playerId" to tx.id,
        "textureId" to p.brightonTextureID, "resourceDigest" to slot.source.digest,
        "targetMs" to tx.ready.target, "level" to tx.ready.level, "oldStopped" to true,
        "playingIntent" to desiredPlay, "audioOwnerPlayerId" to if (desiredPlay) tx.id else null,
        "focusHeld" to focusHeld, "evidence" to "renderer_surface_and_flutter_attachment",
        "attachment" to tx.attachment) + p.brightonFeedOutput.snapshot()
      log("committed", tx.id, receipt); tx.reply.success(receipt); return
    }
    if (now() >= tx.deadline) { rollback("output_not_attached", true); return }
    later { pollTake() }
  }
  fun snapshot(): Map<String, Any?> = mapOf("outcome" to "state", "generation" to generation,
    "controlRevision" to controlRevision, "activePlayerId" to active, "playingIntent" to desiredPlay, "foreground" to foreground,
    "allowL3" to deepAllowed, "maxPlayers" to maxPlayers,
    "preparedSlots" to preparedSlots.values.map { mapOf("playerId" to it.id, "targetMs" to it.target, "ready" to (valid(it) != null)) },
    "mayWarmDeep" to (active == null || (active?.let { usable(it) }?.player?.exoPlayer?.let { it.isPlaying && it.totalBufferedDuration >= 1000 } == true)),
    "focusHeld" to focusHeld,
    "audioOwnerPlayerId" to active?.takeIf { slots[it]?.player?.exoPlayer?.volume == 1f && slots[it]?.player?.exoPlayer?.playWhenReady == true },
    "pendingPlayerId" to taking?.id, "preparingPlayerId" to preparing?.id,
    "preparedPlayerId" to prepared?.id, "preparedTargetMs" to prepared?.target,
    "preparedReady" to (prepared?.let { valid(it) } != null), "droppedEvents" to dropped,
    "players" to slots.values.map { mapOf("playerId" to it.id, "textureId" to it.player.brightonTextureID,
      "resourceDigest" to it.source.digest, "playWhenReady" to it.player.exoPlayer.playWhenReady,
      "playbackState" to it.player.exoPlayer.playbackState,
      "bufferRole" to it.player.brightonBufferRole.name.lowercase(),
      "bufferedPositionMs" to it.player.exoPlayer.bufferedPosition,
      "bufferedDurationMs" to it.player.exoPlayer.totalBufferedDuration,
      "isPlaying" to it.player.exoPlayer.isPlaying, "volume" to it.player.exoPlayer.volume.toDouble(),
      "disposed" to it.player.brightonDisposed, "positionMs" to it.player.exoPlayer.currentPosition) + it.player.brightonFeedOutput.snapshot() },
    "events" to events.toList())

  private fun integer(value: Any?): Long? = when(value) { is Long -> value; is Int -> value.toLong(); else -> null }
}
