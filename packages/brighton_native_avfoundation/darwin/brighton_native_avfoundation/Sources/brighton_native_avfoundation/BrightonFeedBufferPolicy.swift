import Foundation

/// Hysteresis belongs to one selected player. Near EOF both thresholds shrink,
/// so a short clip does not need five seconds of impossible future data.
struct BrightonFeedBufferPolicy {
  private(set) var allowed = false
  private(set) var highMs: Double = 5000
  private(set) var lowMs: Double = 1500
  mutating func reset() { allowed = false }
  mutating func update(aheadMs: Double, remainingMs: Double, permitted: Bool) -> Bool {
    guard permitted, aheadMs.isFinite, remainingMs.isFinite, remainingMs > 200 else {
      reset(); return false
    }
    highMs = min(5000, max(200, remainingMs * 0.8))
    lowMs = min(1500, highMs * 0.3)
    if aheadMs < lowMs { allowed = false }
    else if aheadMs >= highMs { allowed = true }
    return allowed
  }
}

/// Only the first preparation of a new item may use its untouched zero frame.
/// Re-preparation still seeks, including a cancelled take that consumed a frame.
func brightonCanSkipInitialSeek(firstPreparation: Bool, currentMs: Double, target: Int64) -> Bool {
  firstPreparation && target == 0 && currentMs.isFinite && abs(currentMs) < 1
}
