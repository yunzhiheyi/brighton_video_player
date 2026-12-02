import AVFoundation

/// A decoded buffer captured from this item's output while paused. This is
/// independent of the public new-frame probe and never claims OS visibility.
/// Raster callbacks and main-actor capture share the same lock.
final class BrightonPreparedTexture {
  let lock = NSRecursiveLock()
  private var buffer: CVPixelBuffer?
  private var pts: Double = 0
  private var capturedAt: Double = 0
  private var generation: Int64?
  private var providedAt: Double?
  private var coldTarget: Int64?
  private var coldSamples = 0
  private var firstColdPTS: Double?
  private var retainedCold = false

  func capture(_ value: CVPixelBuffer, ptsMs: Double, targetMs: Int64) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard ptsMs.isFinite, ptsMs >= 0, abs(ptsMs - Double(targetMs)) <= 200 else { return false }
    buffer = value; pts = ptsMs; capturedAt = ProcessInfo.processInfo.systemUptime * 1000
    generation = nil; providedAt = nil; coldTarget = nil; retainedCold = false
    return true
  }
  func invalidate() {
    lock.lock(); defer { lock.unlock() }
    buffer = nil; generation = nil; providedAt = nil; coldTarget = nil; retainedCold = false
  }
  func ready(target: Int64) -> Bool {
    lock.lock(); defer { lock.unlock() }
    return buffer != nil && abs(pts - Double(target)) <= 200
  }
  func arm(generation: Int64) {
    lock.lock(); defer { lock.unlock() }
    self.generation = generation; providedAt = nil; coldTarget = nil; retainedCold = false
  }
  func armCold(generation: Int64, target: Int64) {
    lock.lock(); defer { lock.unlock() }
    buffer = nil; self.generation = generation; providedAt = nil; coldTarget = target
    coldSamples = 0; firstColdPTS = nil
    retainedCold = false
  }
  func armPreparedCold(generation: Int64, target: Int64) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard buffer != nil, abs(pts - Double(target)) <= 200 else { return false }
    self.generation = generation; providedAt = nil; coldTarget = target; retainedCold = true
    coldSamples = 0; firstColdPTS = nil
    return true
  }
  func observeCold(_ value: CVPixelBuffer, ptsMs: Double) {
    lock.lock(); defer { lock.unlock() }
    if coldTarget != nil && ptsMs.isFinite {
      coldSamples += 1
      if firstColdPTS == nil { firstColdPTS = ptsMs }
    }
    guard let target = coldTarget, providedAt == nil, ptsMs.isFinite,
      ptsMs >= 0, abs(ptsMs - Double(target)) <= 200 else { return }
    buffer = value; pts = ptsMs
    capturedAt = ProcessInfo.processInfo.systemUptime * 1000; providedAt = capturedAt
  }
  func provide() -> CVPixelBuffer? {
    lock.lock(); defer { lock.unlock() }
    guard (coldTarget == nil || retainedCold), generation != nil, providedAt == nil, let buffer else { return nil }
    providedAt = ProcessInfo.processInfo.systemUptime * 1000
    if retainedCold { coldSamples += 1; firstColdPTS = pts }
    return buffer
  }
  func receipt(generation: Int64) -> [String: Any]? {
    lock.lock(); defer { lock.unlock() }
    guard self.generation == generation, let providedAt else { return nil }
    return ["evidence": coldTarget == nil ? "prepared_texture_buffer_provided" : "cold_texture_buffer_provided", "ptsMs": pts,
      "capturedUptimeMs": capturedAt, "providedUptimeMs": providedAt]
  }
  func preparedPTS() -> Double? {
    lock.lock(); defer { lock.unlock() }
    return buffer == nil ? nil : pts
  }
  func coldDiagnostics() -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    return ["coldSampleCount": coldSamples, "coldFirstPTS": firstColdPTS as Any? ?? NSNull()]
  }
}
