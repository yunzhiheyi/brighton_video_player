import Foundation

/// Cross-thread, one-shot evidence of a NEW buffer provided by the texture.
/// Cached-buffer returns never call record. No URL or error text is retained.
final class BrightonFrameProbe {
  private let lock = NSLock()
  private var context: [String: Any]?
  private var event: [String: Any]?
  private var lastTicket: Int64 = 0
  var onEvent: (([String: Any]) -> Void)?

  func arm(_ args: [String: Any]) -> Bool {
    guard let ticket = (args["ticket"] as? NSNumber)?.int64Value, ticket > 0,
      let digest = args["resourceDigest"] as? String, digest.count == 64,
      digest.allSatisfy({ "0123456789abcdef".contains($0) }) else { return false }
    var clean: [String: Any] = ["ticket": ticket, "resourceDigest": digest]
    for key in ["sessionId", "generation", "operationId", "surfaceGeneration"] {
      guard let value = (args[key] as? NSNumber)?.int64Value, value >= 0 else { return false }
      clean[key] = value
    }
    if let target = args["targetMs"] {
      guard let value = target as? NSNumber, value.doubleValue.isFinite,
        value.doubleValue >= 0 else { return false }
      clean["targetMs"] = value.doubleValue
    }
    lock.lock()
    defer { lock.unlock() }
    guard ticket > lastTicket else { return false }
    lastTicket = ticket
    context = clean
    event = nil
    return true
  }

  func disarm(through ticket: Int64) {
    lock.lock()
    defer { lock.unlock() }
    guard ticket >= lastTicket else { return }
    lastTicket = ticket
    context = nil
    event = nil
    onEvent = nil
  }

  func currentTicket() -> Int64? {
    lock.lock()
    defer { lock.unlock() }
    return context?["ticket"] as? Int64
  }

  @discardableResult
  func record(ptsMs: Double, ticket: Int64?) -> Bool {
    guard ptsMs.isFinite, ptsMs >= 0 else { return false }
    lock.lock()
    guard let ticket, var captured = context,
      captured["ticket"] as? Int64 == ticket, event == nil else {
      lock.unlock()
      return false
    }
    if let target = captured["targetMs"] as? Double, abs(target - ptsMs) > 200 {
      lock.unlock()
      return false
    }
    captured["ptsMs"] = ptsMs
    captured["nativeUptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000
    captured["evidence"] = "texture_buffer_provided"
    event = captured
    let callback = onEvent
    lock.unlock()
    callback?(captured)
    return true
  }

  func snapshot() -> [String: Any]? {
    lock.lock()
    defer { lock.unlock() }
    return event
  }
}
