import AVFoundation
#if os(iOS)
import UIKit
#endif

@MainActor
final class BrightonPrerollDriver {
  private weak var player: AVPlayer?
  private let loader: BrightonAssetLoader
  private let fence = BrightonPrerollFence()
  private var pending: (([String: Any]) -> Void)?
  private var receipt: [String: Any]?
  private var target: Int64 = 0
  private var timeout: DispatchWorkItem?
  private var observers: [NSObjectProtocol] = []
  private var rateObserver: NSKeyValueObservation?
  init(player: AVPlayer, loader: BrightonAssetLoader) {
    self.player = player; self.loader = loader
    rateObserver = player.observe(\.rate, options: [.new]) { [weak self] object, _ in
      if object.rate != 0 { Task { @MainActor in
        guard let self, let player = self.player, player.rate != 0 else { return }
        self.invalidate()
      } }
    }
    if let item = player.currentItem {
      observers.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification,
        object: item, queue: .main) { [weak self] _ in Task { @MainActor in
          guard let self, !self.validPosition() else { return }
          self.invalidate()
        } })
    }
    #if os(iOS)
    observers.append(NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification,
      object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.invalidate() } })
    #endif
  }
  deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
  private func validPosition() -> Bool {
    guard let player, loader.authorized, player.rate == 0,
      player.status == .readyToPlay, player.currentItem?.status == .readyToPlay else { return false }
    let seconds = player.currentTime().seconds
    return seconds.isFinite && abs(seconds * 1000 - Double(target)) <= 200
  }
  func begin(ticket: Int64, target: Int64, playerID: Int64, digest: String,
    completion: @escaping ([String: Any]) -> Void) {
    guard ticket > fence.lastTicket else { completion(["outcome": "stale"]); return }
    invalidate()
    guard let revision = fence.begin(ticket: ticket) else { completion(["outcome": "stale"]); return }
    self.target = target
    guard target >= 0, digest == loader.lease.descriptor.digest, validPosition(),
      let player, player.currentItem!.duration.seconds.isFinite,
      Double(target) <= player.currentItem!.duration.seconds * 1000 else {
      _ = fence.invalidate(); completion(["outcome": "unavailable"]); return
    }
    pending = completion
    let context: [String: Any] = ["ticket": ticket, "revision": revision, "playerId": playerID,
      "resourceDigest": digest, "targetMs": target, "evidence": "preroll_prepared_not_output"]
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.fence.accepts(ticket: ticket, revision: revision) else { return }
        self.invalidate(outcome: "timed_out")
      }
    }
    timeout = work; DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    player.preroll(atRate: 1) { [weak self] finished in
      Task { @MainActor in
        guard let self, self.fence.accepts(ticket: ticket, revision: revision), self.pending != nil else { return }
        self.timeout?.cancel(); self.timeout = nil
        let callback = self.pending; self.pending = nil
        if finished && self.validPosition() {
          var value = context
          value["outcome"] = "ready"; value["rate"] = self.player?.rate ?? 0
          value["positionMs"] = (self.player!.currentTime().seconds * 1000).rounded()
          self.receipt = value; callback?(value)
        } else {
          self.receipt = nil; _ = self.fence.invalidate()
          callback?(["outcome": "interrupted"])
        }
      }
    }
  }
  func snapshot() -> [String: Any]? {
    guard validPosition(), let receipt, let ticket = receipt["ticket"] as? Int64,
      let revision = receipt["revision"] as? Int64, fence.accepts(ticket: ticket, revision: revision) else {
      self.receipt = nil; return nil
    }
    return receipt
  }
  func invalidate(through: Int64? = nil, outcome: String = "cancelled") {
    guard fence.invalidate(through: through) else { return }
    timeout?.cancel(); timeout = nil; receipt = nil
    let callback = pending; pending = nil
    player?.cancelPendingPrerolls()
    callback?(["outcome": outcome])
  }
}
