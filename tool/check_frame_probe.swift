import Foundation

@main struct CheckProbe {
  static func main() {
    let probe = BrightonFrameProbe()
    let base: [String: Any] = ["ticket": Int64(1), "resourceDigest": String(repeating: "a", count: 64),
      "sessionId": 1, "generation": 1, "operationId": 1, "surfaceGeneration": 1, "targetMs": 2000.0]
    assert(probe.arm(base))
    probe.record(ptsMs: 1000, ticket: probe.currentTicket())
    assert(probe.snapshot() == nil)
    probe.record(ptsMs: Double.nan, ticket: probe.currentTicket())
    assert(probe.snapshot() == nil)
    probe.record(ptsMs: 2010, ticket: probe.currentTicket())
    assert(probe.snapshot()?["ptsMs"] as? Double == 2010)
    probe.record(ptsMs: 2030, ticket: probe.currentTicket())
    assert(probe.snapshot()?["ptsMs"] as? Double == 2010) // one shot
    assert(!probe.arm(base)) // same ticket cannot re-arm old context
    probe.disarm(through: 2)
    assert(probe.snapshot() == nil)
    assert(!probe.arm(base))
    var next = base; next["ticket"] = Int64(3)
    assert(probe.arm(next))
    probe.disarm(through: 2) // late old disarm does not cancel newer work
    probe.record(ptsMs: 2100, ticket: probe.currentTicket())
    assert(probe.snapshot()?["ticket"] as? Int64 == 3)
    var invalid = next; invalid["resourceDigest"] = "not a digest"
    assert(!probe.arm(invalid))
    let concurrent = BrightonFrameProbe()
    next["ticket"] = Int64(4)
    assert(concurrent.arm(next))
    DispatchQueue.concurrentPerform(iterations: 1000) { _ in concurrent.record(ptsMs: 2000, ticket: 4) }
    assert(concurrent.snapshot()?["ptsMs"] as? Double == 2000)
    let inFlight = concurrent.currentTicket()
    next["ticket"] = Int64(5)
    assert(concurrent.arm(next))
    concurrent.record(ptsMs: 2000, ticket: inFlight)
    assert(concurrent.snapshot() == nil) // old raster callback cannot acquire new ownership
    concurrent.record(ptsMs: 2000, ticket: 5)
    assert(concurrent.snapshot() != nil)
    print("PASS native probe: target PTS, finite time, one-shot, stale arm/disarm, identity, concurrent capture")
  }
}
