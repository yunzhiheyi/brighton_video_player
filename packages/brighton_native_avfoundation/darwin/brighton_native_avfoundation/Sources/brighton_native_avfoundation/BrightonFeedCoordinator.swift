import AVFoundation
#if os(iOS)
import UIKit
import Flutter
#else
import FlutterMacOS
#endif

/// One opt-in Feed per plugin/engine. Owns grants, not Dart controller lifetimes.
/// A standby remains paused and muted. Only a raster callback for the retained
/// decoded buffer can commit a new audio owner. No OS-visible-frame claim.
@MainActor
final class BrightonFeedCoordinator {
  let token = UUID().uuidString
  private var players: [Int64: TextureBasedVideoPlayer] = [:]
  private var generation: Int64 = 0
  private var used = Set<Int64>()
  private var preparationStarted = Set<Int64>()
  private var active: Int64?
  private var holdActive = false
  private var desiredPlay = true
  private var foreground = true
  private var deepAllowed = true
  private var closed = false
  private var activatedAudio = false
  private var preparation: (id: Int64, generation: Int64, reply: FlutterResult)?
  private var preparationTask: Task<Void, Never>?
  private var prepared: (id: Int64, target: Int64, item: AVPlayerItem, level: String)?
  private var transaction: (id: Int64, old: Int64?, generation: Int64, reply: FlutterResult, level: String)?
  private var timer: DispatchWorkItem?
  private var observers: [NSObjectProtocol] = []
  private var bufferObservers: [Int64: NSKeyValueObservation] = [:]
  private var bufferWatch: DispatchWorkItem?
  private var bufferWatchRevision: Int64 = 0
  private var events: [[String: Any]] = []
  private var droppedEvents = 0
  private var dataBuffer = BrightonFeedBufferPolicy()
  private var dataBufferPlayer: Int64?

  let maxPlayers: Int
  private typealias Ready = (id: Int64, target: Int64, item: AVPlayerItem, level: String)
  private var preparedSlots: [Int64: Ready] = [:]
  private func remember(_ value: Ready) { preparedSlots[value.id] = value; prepared = value }
  private func forget(_ id: Int64) { preparedSlots.removeValue(forKey: id); if prepared?.id == id { prepared = preparedSlots.values.first } }
  private func clearPrepared() { preparedSlots.removeAll(); prepared = nil }

  init(maxPlayers: Int = 2) {
    self.maxPlayers = maxPlayers
    #if os(iOS)
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.suspend(reason: "lifecycle", backgrounded: true) }
    })
    observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
      // Never automatically resume after an interruption ends.
      guard (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue else { return }
      Task { @MainActor in self?.suspend(reason: "audio_interruption", backgrounded: false) }
    })
    observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.foreground = true }
    })
    observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
      guard (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
      Task { @MainActor in self?.suspend(reason: "audio_route_lost", backgrounded: false) }
    })
    for name in [UIApplication.didReceiveMemoryWarningNotification, ProcessInfo.thermalStateDidChangeNotification] {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        Task { @MainActor in self?.reduceBudget() }
      })
    }
    #endif
  }
  deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

  func enroll(_ player: TextureBasedVideoPlayer, id: Int64) throws {
    guard !closed, players.count < maxPlayers else { throw BrightonRangeError(reason: "feed_player_budget") }
    player.brightonFeedManaged = true
    player.brightonFeedOutput(playing: false, audible: false)
    player.player.allowsExternalPlayback = false
    player.player.automaticallyWaitsToMinimizeStalling = false
    player.player.currentItem?.preferredForwardBufferDuration = 2
    player.player.preventsDisplaySleepDuringVideoPlayback = false
    players[id] = player
    player.brightonSeekWillBegin = { [weak self] in
      guard let self, self.foreground, !self.closed,
        self.active == id || self.preparation?.id == id || self.transaction?.id == id || self.preparedSlots[id] != nil else { return }
      self.setSupply(id, true)
    }
    player.brightonSeekDidEnd = { [weak self] in self?.parkIfIdle(id) }
    bufferObservers[id] = player.player.currentItem?.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
      Task { @MainActor in self?.recoverBuffer(id) }
    }
    log("enrolled", id: id)
  }
  private func setSupply(_ id: Int64, _ enabled: Bool) {
    guard let loader = players[id]?.brightonResourceLoader, loader.supplyEnabled != enabled else { return }
    loader.setSupplyEnabled(enabled)
    log(enabled ? "supply_resumed" : "supply_parked", id: id)
  }
  private func parkIfIdle(_ id: Int64) {
    let needed = foreground && !closed && ((active == id && !holdActive) ||
      preparation?.id == id || transaction?.id == id)
    setSupply(id, needed)
  }
  func removed(_ id: Int64) {
    bufferObservers.removeValue(forKey: id)?.invalidate()
    if preparation?.id == id { cancelPreparation() }
    if transaction?.id == id || transaction?.old == id { rollback("player_disposed", restore: false) }
    if active == id { active = nil }
    forget(id)
    players.removeValue(forKey: id); used.remove(id); preparationStarted.remove(id)
    log("retired", id: id)
  }
  private func log(_ type: String, id: Int64? = nil, extra: [String: Any] = [:]) {
    var value: [String: Any] = ["type": type, "generation": generation,
      "nativeUptimeMs": ProcessInfo.processInfo.systemUptime * 1000]
    if let id { value["playerId"] = id }
    value.merge(extra) { _, new in new }
    if events.count == 128 { events.removeFirst(); droppedEvents += 1 }
    events.append(value)
  }
  private func usable(_ id: Int64) -> TextureBasedVideoPlayer? {
    guard let p = players[id], !p.disposed, !p.brightonFeedBufferFailed, p.brightonResourceLoader?.authorized == true,
      p.player.status == .readyToPlay, p.player.currentItem?.status == .readyToPlay else { return nil }
    return p
  }
  private func bufferedAhead(_ p: TextureBasedVideoPlayer) -> Double {
    let position = p.player.currentTime().seconds
    return p.player.currentItem?.loadedTimeRanges.compactMap { value -> Double? in
      let range = value.timeRangeValue
      let start = range.start.seconds, end = CMTimeRangeGetEnd(range).seconds
      return position.isFinite && start <= position && end.isFinite && end >= position ? (end - position) * 1000 : nil
    }.max() ?? 0
  }
  private func dataSupplyState() -> [String: Any] {
    if dataBufferPlayer != active { dataBuffer.reset(); dataBufferPlayer = active }
    let p = active.flatMap { usable($0) }
    let ahead = p.map { bufferedAhead($0) } ?? 0
    let remaining = p.map { ($0.player.currentItem?.duration.seconds ?? 0) * 1000 - Double($0.getPosition()) } ?? 0
    let wasAllowed = dataBuffer.allowed
    let allowed = dataBuffer.update(aheadMs: ahead, remainingMs: remaining,
      permitted: !closed && foreground && desiredPlay && !holdActive && deepAllowed && transaction == nil && p != nil)
    if allowed != wasAllowed {
      log(allowed ? "data_water_high" : "data_water_low", id: active,
        extra: ["bufferedAheadMs": ahead, "highMs": dataBuffer.highMs, "lowMs": dataBuffer.lowMs])
    }
    return ["allowed": allowed, "bufferedAheadMs": ahead, "highMs": dataBuffer.highMs, "lowMs": dataBuffer.lowMs]
  }
  private func recoverBuffer(_ id: Int64) {
    if active == id { _ = dataSupplyState() }
    guard !closed, foreground, desiredPlay, !holdActive, active == id, transaction == nil,
      let p = usable(id), p.isPlaying,
      let item = p.player.currentItem else { return }
    // Compare ranges against the same precise clock. Rounded millisecond
    // positions can require a fraction beyond the fully buffered tail.
    let remaining = (item.duration.seconds - p.player.currentTime().seconds) * 1000
    let ahead = bufferedAhead(p)
    guard remaining.isFinite, remaining > 0 else { return }
    if let since = p.brightonFeedBufferingSince {
      if ProcessInfo.processInfo.systemUptime - since >= 8 {
        p.brightonFailFeedBuffering()
        setSupply(id, false)
        log("buffer_timed_out", id: id)
        return
      }
      guard ahead >= min(500, remaining) else { return }
      p.brightonSetFeedBuffering(false)
      log("buffer_recovered", id: id, extra: ["bufferedAheadMs": ahead])
      return
    }
    if remaining > 200 && ahead <= 100 {
      p.brightonSetFeedBuffering(true)
      log("buffer_held", id: id, extra: ["bufferedAheadMs": ahead])
      return
    }
    guard p.player.rate == 0, ahead >= min(1000, remaining) else { return }
    // Resume buffering only while the coordinator's existing play/audio grant
    // remains valid. Pause, interruption and background revoke that grant.
    p.brightonFeedOutput(playing: true, audible: true)
    log("buffer_recovered", id: id, extra: ["bufferedAheadMs": ahead])
  }
  private func refreshBufferWatch() {
    bufferWatchRevision += 1; bufferWatch?.cancel(); bufferWatch = nil
    scheduleBufferWatch(revision: bufferWatchRevision)
  }
  private func scheduleBufferWatch(revision: Int64) {
    guard revision == bufferWatchRevision, !closed, foreground, desiredPlay,
      !holdActive, transaction == nil, let id = active, players[id]?.isPlaying == true else { return }
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, revision == self.bufferWatchRevision else { return }
        self.bufferWatch = nil
        self.recoverBuffer(id)
        self.scheduleBufferWatch(revision: revision)
      }
    }
    bufferWatch = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
  }
  private func cancelPreparation() {
    preparationTask?.cancel()
    preparationTask = nil
    guard let pending = preparation else { return }
    preparation = nil; timer?.cancel(); timer = nil
    setSupply(pending.id, false)
    players[pending.id]?.brightonPrerollDriver?.invalidate(through: pending.generation)
    players[pending.id]?.brightonInvalidatePrepared()
    forget(pending.id)
    pending.reply(["outcome": "cancelled", "generation": pending.generation])
  }
  private func rollback(_ reason: String, restore: Bool) {
    guard let tx = transaction else { return }
    var details: [String: Any] = ["reason": reason]
    if let candidate = players[tx.id] {
      details.merge(candidate.brightonPreparedTexture.coldDiagnostics()) { _, new in new }
      details["positionMs"] = candidate.getPosition()
      details["timeControlStatus"] = candidate.player.timeControlStatus.rawValue
    }
    transaction = nil; timer?.cancel(); timer = nil
    setSupply(tx.id, false)
    players[tx.id]?.brightonFeedOutput(playing: false, audible: false)
    players[tx.id]?.brightonInvalidatePrepared(); forget(tx.id)
    active = tx.old
    if let old = tx.old, let p = usable(old) {
      setSupply(old, restore && foreground && !holdActive)
      p.brightonFeedOutput(playing: restore && desiredPlay && !holdActive && foreground,
        audible: restore && desiredPlay && !holdActive && foreground)
    }
    log("rolled_back", id: tx.id, extra: details)
    refreshBufferWatch()
    tx.reply(["outcome": "rolled_back", "generation": tx.generation,
      "activePlayerId": active as Any? ?? NSNull(), "reason": reason])
  }
  private func suspend(reason: String, backgrounded: Bool = true) {
    if backgrounded { foreground = false }
    desiredPlay = false
    refreshBufferWatch()
    cancelPreparation(); rollback(reason, restore: false)
    for (id, p) in players { setSupply(id, false); p.brightonFeedOutput(playing: false, audible: false); p.brightonInvalidatePrepared() }
    clearPrepared(); log("suspended", extra: ["reason": reason])
  }
  private func reduceBudget() {
    deepAllowed = false; cancelPreparation(); rollback("resource_pressure", restore: true)
    clearPrepared()
    let standby = players.filter { $0.key != active }.map { $0.value }
    for p in standby { p.brightonResourceLoader?.setSupplyEnabled(false); p.brightonFeedOutput(playing: false, audible: false); p.brightonInvalidatePrepared(); p.player.replaceCurrentItem(with: nil) }
    log("degraded_to_l2")
  }
  func close() {
    guard !closed else { return }
    closed = true; desiredPlay = false; foreground = false
    refreshBufferWatch()
    bufferObservers.removeAll()
    cancelPreparation(); rollback("closed", restore: false)
    for p in Array(players.values) { p.brightonFeedOutput(playing: false, audible: false); p.dispose() }
    players.removeAll(); active = nil; clearPrepared()
    #if os(iOS)
    if activatedAudio { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    #endif
    activatedAudio = false
  }
  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard !closed, let args = call.arguments as? [String: Any], args["feedToken"] as? String == token else {
      result(FlutterError(code: "feed_closed", message: "Feed lease unavailable", details: nil)); return
    }
    if call.method == "snapshot" { result(snapshot()); return }
    if call.method == "dataWater" {
      let supply = dataSupplyState()
      result(["mayPrefetchData": supply["allowed"] ?? false, "dataBuffer": supply])
      return
    }
    if call.method == "close" { close(); result(nil); return }
    guard ["resume", "intent", "budget", "prepare", "take"].contains(call.method) else { result(FlutterMethodNotImplemented); return }
    guard let gen = BrightonRangeDescriptor.integer(args["generation"]), gen > generation else {
      result(["outcome": "stale", "generation": generation]); return
    }
    generation = gen
    defer { refreshBufferWatch() }
    switch call.method {
    case "resume":
      desiredPlay = false; cancelPreparation(); rollback("resumed_paused", restore: false)
      if let active { players[active]?.brightonFeedOutput(playing: false, audible: false) }
      #if os(iOS)
      foreground = UIApplication.shared.applicationState == .active
      #else
      foreground = true
      #endif
      if foreground, let active { setSupply(active, true) }
      result(snapshot())
    case "intent":
      guard let play = args["playing"] as? Bool else { result(nil); return }
      desiredPlay = play; holdActive = args["holdActive"] as? Bool == true
      cancelPreparation(); rollback("new_intent", restore: true)
      if args["suspended"] as? Bool == true { suspend(reason: "client_suspended", backgrounded: true) }
      else if foreground, let id = active, let p = usable(id) {
        // Paused active items still need supply for an explicit seek. Held old
        // selections and inactive pool members must not compete with the target.
        setSupply(id, !holdActive)
        do {
          if desiredPlay && !holdActive { try activateAudio() }
          p.brightonFeedOutput(playing: desiredPlay && !holdActive, audible: desiredPlay && !holdActive)
        } catch { desiredPlay = false; p.brightonFeedOutput(playing: false, audible: false) }
      }
      for id in players.keys where id != active { setSupply(id, false) }
      log("intent", extra: ["playing": desiredPlay]); result(snapshot())
    case "budget":
      if args["allowL3"] as? Bool != true { reduceBudget() }
      result(snapshot())
    case "prepare":
      cancelPreparation(); rollback("new_preparation", restore: true)
      guard foreground, let id = BrightonRangeDescriptor.integer(args["playerId"]), id != active,
        let p = usable(id), let target = BrightonRangeDescriptor.integer(args["targetMs"]),
        args["resourceDigest"] as? String == p.brightonResourceLoader?.lease.descriptor.digest,
        let item = p.player.currentItem, Double(target) < item.duration.seconds * 1000,
        (args["deep"] as? Bool != true || deepAllowed) else {
        result(["outcome": "unavailable", "generation": gen]); return
      }
      setSupply(id, true)
      p.brightonFeedOutput(playing: false, audible: false); p.brightonInvalidatePrepared()
      forget(id); preparation = (id, gen, result)
      let deep = args["deep"] as? Bool == true
      let firstPreparation = preparationStarted.insert(id).inserted
      // Cold first-frame preparation should not wait for the steady-state
      // buffer. After a real texture take commits, the active target becomes 6s.
      item.preferredForwardBufferDuration = deep ? 2 : 0.5
      preparationTask = Task { @MainActor [weak self, weak p] in
        guard !Task.isCancelled, self?.preparation?.generation == gen, self?.foreground == true,
          p?.player.currentItem === item else { return }
        do {
          // A very fast reversal can return to an already-consumed time-zero
          // sample. A no-op seek produces no NEW VideoOutput buffer. Rewind
          // through a distinct paused position on the same item/decoder first.
          if let self, let p, self.maxPlayers == 3, self.used.contains(id),
            abs(p.player.currentTime().seconds * 1000 - Double(target)) < 1,
            item.duration.seconds * 1000 > Double(target + 250) {
            try await p.seek(to: target + 250)
            guard self.preparation?.generation == gen else { return }
          }
          // A fresh item already at zero has no stale decoder output. Seeking
          // to zero again can discard initial range work before preroll starts.
          if let p, brightonCanSkipInitialSeek(firstPreparation: firstPreparation,
            currentMs: p.player.currentTime().seconds * 1000, target: target) {
            self?.log("initial_seek_skipped", id: id)
          } else {
            try await p?.seek(to: target)
          }
        } catch { self?.finishPreparation(id: id, gen: gen, outcome: "unavailable"); return }
        guard !Task.isCancelled, let self, let p, self.preparation?.generation == gen, p.player.currentItem === item else { return }
        let coldDeadline = ProcessInfo.processInfo.systemUptime + 8
        p.brightonPrerollDriver?.begin(ticket: gen, target: target, playerID: id,
          digest: p.brightonResourceLoader!.lease.descriptor.digest) { [weak self] receipt in
          guard let self, self.preparation?.generation == gen else { return }
          guard receipt["outcome"] as? String == "ready" else { self.finishPreparation(id: id, gen: gen, outcome: "unavailable", reason: "preroll_" + (receipt["outcome"] as? String ?? "unavailable")); return }
          if !deep {
            // The independent cold poll waits for an actual target pixel. A
            // preroll completion or buffered time alone is not a decoded frame.
            return
          }
          self.pollPreparation(id: id, gen: gen, target: target, item: item, deep: deep,
            deadline: ProcessInfo.processInfo.systemUptime + 2)
        }
        if !deep { self.pollColdBuffer(id: id, gen: gen, target: target, item: item, deadline: coldDeadline) }
      }
    case "take":
      cancelPreparation(); rollback("superseded", restore: false)
      guard foreground, let id = BrightonRangeDescriptor.integer(args["playerId"]), let p = usable(id),
        let ready = preparedSlots[id], ready.id == id, p.player.currentItem === ready.item,
        p.player.rate == 0, abs(p.player.currentTime().seconds * 1000 - Double(ready.target)) <= 200,
        p.brightonPreparedTexture.ready(target: ready.target),
        (ready.level == "cold" || p.brightonPrerollDriver?.snapshot() != nil),
        args["resourceDigest"] as? String == p.brightonResourceLoader?.lease.descriptor.digest,
        BrightonRangeDescriptor.integer(args["targetMs"]) == ready.target,
        (args["oldPlayerId"] as? NSNumber)?.int64Value == active else {
        result(["outcome": "unavailable", "generation": gen]); return
      }
      setSupply(id, true)
      let old = active
      if let old, let previous = players[old] {
        previous.brightonFeedOutput(playing: false, audible: false)
        guard previous.player.rate == 0, previous.player.isMuted else {
          result(["outcome": "stop_unconfirmed", "generation": gen]); return
        }
        setSupply(old, false)
        log("old_stopped", id: old)
      }
      transaction = (id, old, gen, result, ready.level)
      p.brightonArmHandoff(generation: gen, coldTarget: ready.level == "cold" ? ready.target : nil)
      // Keep the prepared target paused until Flutter consumes it. Starting the
      // clock here can skip target zero while cold video decoding catches up.
      log("take_started", id: id, extra: ["textureId": p.brightonTextureID, "level": ready.level])
      pollTake(gen: gen, deadline: ProcessInfo.processInfo.systemUptime + 2)
    default: result(FlutterMethodNotImplemented)
    }
  }
  private func coldSourceReady(id: Int64, gen: Int64, target: Int64, item: AVPlayerItem) {
    guard let pending = preparation, pending.id == id, pending.generation == gen,
      generation == gen, let p = usable(id), p.player.currentItem === item,
      p.player.rate == 0, p.player.isMuted,
      abs(p.player.currentTime().seconds * 1000 - Double(target)) <= 200,
      p.brightonPreparedTexture.ready(target: target) else { return }
    // The selected target is decoded and paused. No output or audio grant
    // exists until the texture consumer acknowledges this retained frame.
    preparation = nil; timer?.cancel(); timer = nil
    remember((id, target, item, "cold"))
    p.brightonResourceLoader?.disarmStartup()
    log("cold_decoded_ready", id: id, extra: ["bufferedAheadMs": bufferedAhead(p)])
    pending.reply(["outcome": "ready", "generation": gen, "playerId": id, "textureId": p.brightonTextureID,
      "resourceDigest": p.brightonResourceLoader!.lease.descriptor.digest, "targetMs": target,
      "rate": p.player.rate, "muted": p.player.isMuted, "level": "cold", "evidence": "source_ready_not_output"])
  }
  private func pollColdBuffer(id: Int64, gen: Int64, target: Int64, item: AVPlayerItem, deadline: Double) {
    guard preparation?.id == id, preparation?.generation == gen, generation == gen,
      foreground, let p = usable(id), p.player.currentItem === item else { return }
    if p.brightonPrerollDriver?.snapshot() != nil, p.brightonCapture(target: target) {
      coldSourceReady(id: id, gen: gen, target: target, item: item)
      return
    }
    guard ProcessInfo.processInfo.systemUptime < deadline else {
      finishPreparation(id: id, gen: gen, outcome: "unavailable", reason: "cold_decode_timed_out")
      p.brightonPrerollDriver?.invalidate(through: gen); return
    }
    after { [weak self] in self?.pollColdBuffer(id: id, gen: gen, target: target, item: item, deadline: deadline) }
  }
  private func finishPreparation(id: Int64, gen: Int64, outcome: String, reason: String? = nil) {
    guard let pending = preparation, pending.id == id, pending.generation == gen else { return }
    preparation = nil; timer?.cancel(); timer = nil
    setSupply(id, false)
    log("preparation_" + outcome, id: id)
    pending.reply(["outcome": outcome, "generation": gen, "reason": reason as Any? ?? NSNull()])
  }
  private func pollPreparation(id: Int64, gen: Int64, target: Int64, item: AVPlayerItem, deep: Bool, deadline: Double) {
    guard preparation?.generation == gen, generation == gen else { return }
    guard let p = usable(id), p.player.currentItem === item, p.player.rate == 0,
      p.player.isMuted, p.brightonPrerollDriver?.snapshot() != nil else { finishPreparation(id: id, gen: gen, outcome: "unavailable"); return }
    if p.brightonCapture(target: target) {
      remember((id, target, item, deep ? "l3_decoded_texture" : "cold"))
      let reply = preparation!.reply; preparation = nil
      if deep { setSupply(id, false) }
      log("prepared", id: id, extra: ["textureId": p.brightonTextureID, "targetMs": target,
        "ptsMs": p.brightonPreparedTexture.preparedPTS()!, "level": prepared!.level])
      reply(["outcome": "ready", "generation": gen, "playerId": id, "textureId": p.brightonTextureID,
        "resourceDigest": p.brightonResourceLoader!.lease.descriptor.digest, "targetMs": target,
        "ptsMs": p.brightonPreparedTexture.preparedPTS()!, "rate": p.player.rate,
        "muted": p.player.isMuted, "level": prepared!.level]); return
    }
    guard ProcessInfo.processInfo.systemUptime < deadline else { finishPreparation(id: id, gen: gen, outcome: "output_unavailable"); return }
    after { [weak self] in self?.pollPreparation(id: id, gen: gen, target: target, item: item, deep: deep, deadline: deadline) }
  }
  private func activateAudio() throws {
    #if os(iOS)
    try AVAudioSession.sharedInstance().setActive(true)
    #endif
    activatedAudio = true
  }
  private func pollTake(gen: Int64, deadline: Double) {
    guard let tx = transaction, tx.generation == gen, generation == gen else { return }
    guard let p = usable(tx.id), let ready = preparedSlots[tx.id], ready.id == tx.id,
      p.player.currentItem === ready.item,
      (ready.level == "cold" || (p.player.rate == 0 && p.brightonPrerollDriver?.snapshot() != nil)) else { rollback("preparation_invalidated", restore: true); return }
    if var receipt = p.brightonPreparedTexture.receipt(generation: gen) {
      if ready.level == "cold" {
        p.brightonFeedOutput(playing: false, audible: false)
        guard abs(p.player.currentTime().seconds * 1000 - Double(ready.target)) <= 200 else {
          rollback("cold_target_missed", restore: true); return
        }
      }
      do { if desiredPlay { try activateAudio() } }
      catch { rollback("audio_session_unavailable", restore: true); return }
      // All checks and the audio grant run together on MainActor. No await can
      // admit a new generation between stopping A and granting B.
      active = tx.id; used.insert(tx.id); transaction = nil; forget(tx.id)
      p.player.currentItem?.preferredForwardBufferDuration = 6
      if let old = tx.old, old != tx.id { players[old]?.player.currentItem?.preferredForwardBufferDuration = 2 }
      holdActive = false
      p.brightonFeedOutput(playing: desiredPlay, audible: desiredPlay)
      refreshBufferWatch()
      receipt.merge(["outcome": "committed", "generation": gen, "playerId": tx.id,
        "textureId": p.brightonTextureID, "resourceDigest": p.brightonResourceLoader!.lease.descriptor.digest,
        "targetMs": ready.target, "level": tx.level, "playingIntent": desiredPlay,
        "oldStopped": true, "audioOwnerPlayerId": desiredPlay ? tx.id as Any : NSNull()]) { _, new in new }
      log("committed", id: tx.id, extra: receipt)
      tx.reply(receipt); return
    }
    guard ProcessInfo.processInfo.systemUptime < deadline else { rollback("output_not_consumed", restore: true); return }
    after { [weak self] in self?.pollTake(gen: gen, deadline: deadline) }
  }
  private func after(_ work: @escaping @MainActor () -> Void) {
    let task = DispatchWorkItem { MainActor.assumeIsolated { work() } }
    timer = task; DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: task)
  }
  private func readyValid(_ ready: Ready) -> Bool {
    guard let p = usable(ready.id), p.player.currentItem === ready.item, p.player.rate == 0,
      abs(p.player.currentTime().seconds * 1000 - Double(ready.target)) <= 200 else { return false }
    return p.brightonPreparedTexture.ready(target: ready.target) && (ready.level == "cold" || p.brightonPrerollDriver?.snapshot() != nil)
  }
  func snapshot() -> [String: Any] {
    let audioOwner: Int64? = active.flatMap { id in
      guard let p = players[id], !p.player.isMuted, p.isPlaying else { return nil }
      return id
    }
    let preparationValid: Bool = prepared.map { ready in
      guard let p = usable(ready.id), p.player.currentItem === ready.item, p.player.rate == 0,
        abs(p.player.currentTime().seconds * 1000 - Double(ready.target)) <= 200 else { return false }
      return p.brightonPreparedTexture.ready(target: ready.target) && (ready.level == "cold" || p.brightonPrerollDriver?.snapshot() != nil)
    } ?? false
    let supply = dataSupplyState()
    return ["outcome": "state", "generation": generation, "activePlayerId": active as Any? ?? NSNull(),
      "playingIntent": desiredPlay, "foreground": foreground, "allowL3": deepAllowed, "maxPlayers": maxPlayers,
      "mayPrefetchData": supply["allowed"] ?? false, "dataBuffer": supply,
      // Decoding a neighbour also fetches media. Protect the selected player
      // with the same hysteresis as data prefetch; one second is not enough
      // headroom on a link close to the video's bitrate.
      "mayWarmDeep": active.flatMap { players[$0] }.map {
        desiredPlay ? (supply["allowed"] as? Bool ?? false) : bufferedAhead($0) >= 1000
      } ?? true,
      "preparedSlots": preparedSlots.values.map { ["playerId": $0.id, "targetMs": $0.target, "ready": readyValid($0)] as [String: Any] },
      "pendingPlayerId": transaction?.id as Any? ?? NSNull(),
      "preparingPlayerId": preparation?.id as Any? ?? NSNull(),
      "preparedPlayerId": prepared?.id as Any? ?? NSNull(),
      "preparedTargetMs": prepared?.target as Any? ?? NSNull(), "preparedReady": preparationValid,
      "audioOwnerPlayerId": audioOwner as Any? ?? NSNull(),
      "players": players.sorted { $0.key < $1.key }.map { id, p in
        var row: [String: Any] = ["playerId": id, "textureId": p.brightonTextureID, "rate": p.player.rate,
          "muted": p.player.isMuted, "supplyEnabled": p.brightonResourceLoader?.supplyEnabled ?? false, "disposed": p.disposed, "positionMs": p.getPosition(),
          "bufferedAheadMs": bufferedAhead(p), "timeControlStatus": p.player.timeControlStatus.rawValue,
          "waitingToMinimizeStalls": p.player.reasonForWaitingToPlay == .toMinimizeStalls,
          "bufferEmpty": p.player.currentItem?.isPlaybackBufferEmpty ?? true,
          "bufferGateClosed": p.brightonFeedBufferingSince != nil,
          "resourceDigest": p.brightonResourceLoader?.lease.descriptor.digest ?? ""]
        row.merge(p.brightonInitializationTiming.mapValues { $0 as Any }) { _, new in new }
        return row
      }, "events": events, "droppedEvents": droppedEvents]
  }
}
