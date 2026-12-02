import Foundation

@main struct RangePriorityChecks {
  static func main() throws {
    let args = CommandLine.arguments
    let store = BrightonRangeStore(disk: BrightonRangeDiskCache(directory: URL(fileURLWithPath: args[4])))
    func lease(_ name: String, selectedStartup: Bool = false) -> BrightonRangeLease {
      BrightonRangeLease(token: name, source: BrightonRangeDescriptor(
        digest: BrightonRangeDescriptor.hash(Data(name.utf8)), url: URL(string: args[1] + "/" + name)!,
        etag: args[2], length: Int64(args[3])!, headers: [:], requestExpiry: nil, accessExpiry: nil), selectedStartup: selectedStartup)
    }
    let a = lease("slow-a"), b = lease("slow-b"), c = lease("fast")
    let first = DispatchSemaphore(value: 0)
    for source in [a, b] {
      _ = store.read(source, offset: 0, end: 64, purpose: "playback", data: { data in
        precondition(data.count == 64)
      }, done: { error in precondition(error == nil); first.signal() })
    }
    precondition(first.wait(timeout: .now() + 8) == .success)
    precondition(first.wait(timeout: .now() + 8) == .success)
    let watch = ProcessInfo.processInfo.systemUptime
    let third = DispatchSemaphore(value: 0)
    _ = store.read(c, offset: 0, end: 64, purpose: "playback", data: { data in
      precondition(data.count == 64)
    }, done: { error in precondition(error == nil); third.signal() })
    precondition(third.wait(timeout: .now() + 8) == .success)
    let elapsed = (ProcessInfo.processInfo.systemUptime - watch) * 1000
    let snapshot = DispatchSemaphore(value: 0); var stats: [String: Any] = [:]
    store.snapshot(c) { value in stats = value ?? [:]; snapshot.signal() }
    precondition(snapshot.wait(timeout: .now() + 5) == .success)
    let d = lease("slow-c")
    let head = DispatchSemaphore(value: 0)
    _ = store.read(d, offset: 0, end: 64, purpose: "playback", data: { _ in }, done: { error in precondition(error == nil); head.signal() })
    precondition(head.wait(timeout: .now() + 8) == .success)
    let far = DispatchSemaphore(value: 0)
    let farStarted = ProcessInfo.processInfo.systemUptime
    _ = store.read(d, offset: 512 * 1024, end: 512 * 1024 + 64, purpose: "playback", data: { data in
      precondition(data.count == 64 && data.allSatisfy { $0 == 37 })
    }, done: { error in precondition(error == nil); far.signal() })
    precondition(far.wait(timeout: .now() + 8) == .success)
    let farMs = (ProcessInfo.processInfo.systemUptime - farStarted) * 1000
    let probe = lease("probe")
    let probeDone = DispatchSemaphore(value: 0)
    _ = store.read(probe, offset: 2 * 1024 * 1024, end: 2 * 1024 * 1024 + 17,
      purpose: "playback", data: { data in precondition(data.count == 17) },
      done: { error in precondition(error == nil); probeDone.signal() })
    precondition(probeDone.wait(timeout: .now() + 8) == .success)
    for source in [a, b, c, d, probe] { store.cancelLease(source) }
    let overlap = lease("overlap")
    let overlapHead = DispatchSemaphore(value: 0)
    _ = store.read(overlap, offset: 0, end: 64, purpose: "playback", data: { _ in },
      done: { error in precondition(error == nil); overlapHead.signal() })
    precondition(overlapHead.wait(timeout: .now() + 8) == .success)
    let overlapped = DispatchSemaphore(value: 0)
    var overlapOK = false, overlapBytes = 0
    let overlapStart = ProcessInfo.processInfo.systemUptime
    _ = store.read(overlap, offset: 512 * 1024, end: 512 * 1024 + 64,
      purpose: "playback", data: { data in
        precondition(data.allSatisfy { $0 == 37 }); overlapBytes += data.count
      }, done: { error in overlapOK = error == nil; overlapped.signal() })
    precondition(overlapped.wait(timeout: .now() + 8) == .success)
    let overlapMs = (ProcessInfo.processInfo.systemUptime - overlapStart) * 1000
    store.cancelLease(overlap)
    let selected = lease("startup-probe", selectedStartup: true)
    let ordinary = lease("ordinary-probe")
    let parked = lease("parked-probe", selectedStartup: true)
    let bounded = lease("bounded-startup-probe", selectedStartup: true)
    for source in [selected, ordinary] { store.primeStartup(source, durationMs: 2000) }
    func readLong(_ source: BrightonRangeLease, offset: Int64) {
      let done = DispatchSemaphore(value: 0)
      var count = 0
      _ = store.read(source, offset: offset, end: source.descriptor.length, purpose: "playback",
        data: { bytes in precondition(bytes.allSatisfy { $0 == 37 }); count += bytes.count },
        done: { error in precondition(error == nil && count == 65536); done.signal() })
      precondition(done.wait(timeout: .now() + 8) == .success)
    }
    readLong(selected, offset: 1024 * 1024)
    readLong(selected, offset: 6 * 1024 * 1024)
    readLong(ordinary, offset: 1024 * 1024)
    store.primeStartup(parked, durationMs: 2000)
    store.parkPlayback(parked)
    readLong(parked, offset: 1024 * 1024)
    store.primeStartup(bounded, durationMs: 2000)
    let boundedDone = DispatchSemaphore(value: 0)
    var boundedCount = 0
    _ = store.read(bounded, offset: 1024 * 1024 + 1, end: 2 * 1024 * 1024 + 1,
      purpose: "playback", data: { bytes in precondition(bytes.allSatisfy { $0 == 37 }); boundedCount += bytes.count },
      done: { error in precondition(error == nil && boundedCount == 65535); boundedDone.signal() })
    precondition(boundedDone.wait(timeout: .now() + 8) == .success)
    readLong(bounded, offset: 3 * 1024 * 1024)
    let startupDone = DispatchSemaphore(value: 0)
    var startupStats: [String: Any] = [:]
    store.snapshot(selected) { value in startupStats = value ?? [:]; startupDone.signal() }
    precondition(startupDone.wait(timeout: .now() + 5) == .success)
    precondition(startupStats["startupWindowUses"] as? Int64 == 1)
    precondition(startupStats["startupWindowMaxBytes"] as? Int64 == 4 * 1024 * 1024)
    precondition((startupStats["peakTransportBufferedBytes"] as? Int64 ?? Int64.max) <= 8 * 1024 * 1024)
    for source in [selected, ordinary, parked, bounded] { store.cancelLease(source) }
    func readSnapshot(_ source: BrightonRangeLease) -> [String: Any] {
      let done = DispatchSemaphore(value: 0); var value: [String: Any] = [:]
      store.snapshot(source) { value = $0 ?? [:]; done.signal() }
      precondition(done.wait(timeout: .now() + 5) == .success)
      return value
    }
    let cold = lease("cold-not-ready", selectedStartup: true)
    store.primeStartup(cold, durationMs: 2000)
    readLong(cold, offset: 1024 * 1024)
    let coldDeadline = ProcessInfo.processInfo.systemUptime + 5
    while (readSnapshot(cold)["cachedBytes"] as? Int64 ?? 0) < 4 * 1024 * 1024,
      ProcessInfo.processInfo.systemUptime < coldDeadline { Thread.sleep(forTimeInterval: 0.02) }
    Thread.sleep(forTimeInterval: 0.2)
    precondition(readSnapshot(cold)["cachedBytes"] as? Int64 == 4 * 1024 * 1024)
    precondition(readSnapshot(cold)["playbackHttpRequests"] as? Int64 == 1)
    store.cancelLease(cold)
    let continuation = lease("continuation", selectedStartup: true)
    store.primeStartup(continuation, durationMs: 2000)
    readLong(continuation, offset: 1024 * 1024)
    store.disarmStartup(continuation)
    let continuationDeadline = ProcessInfo.processInfo.systemUptime + 5
    var continuationStats = readSnapshot(continuation)
    while (continuationStats["cachedBytes"] as? Int64 ?? 0) < 5 * 1024 * 1024,
      ProcessInfo.processInfo.systemUptime < continuationDeadline {
      Thread.sleep(forTimeInterval: 0.02); continuationStats = readSnapshot(continuation)
    }
    precondition(continuationStats["cachedBytes"] as? Int64 == 5 * 1024 * 1024)
    Thread.sleep(forTimeInterval: 0.2)
    precondition(readSnapshot(continuation)["playbackHttpRequests"] as? Int64 == 2)
    let continuationReadStarted = ProcessInfo.processInfo.systemUptime
    readLong(continuation, offset: 5 * 1024 * 1024)
    let continuationReadMs = (ProcessInfo.processInfo.systemUptime - continuationReadStarted) * 1000
    precondition(readSnapshot(continuation)["playbackHttpRequests"] as? Int64 == 2)
    store.cancelLease(continuation)
    let preempted = lease("preempt-continuation", selectedStartup: true)
    store.primeStartup(preempted, durationMs: 2000)
    readLong(preempted, offset: 1024 * 1024); store.disarmStartup(preempted)
    let preemptWait = DispatchSemaphore(value: 0); var preemptWaitOK = false
    URLSession.shared.dataTask(with: URL(string: args[1] + "/wait-preempt-continuation")!) { _, response, _ in
      preemptWaitOK = (response as? HTTPURLResponse)?.statusCode == 200; preemptWait.signal()
    }.resume()
    precondition(preemptWait.wait(timeout: .now() + 6) == .success && preemptWaitOK)
    let urgentSource = lease("continuation-urgent")
    let urgentStarted = ProcessInfo.processInfo.systemUptime
    readLong(urgentSource, offset: 1024 * 1024)
    let continuationUrgentMs = (ProcessInfo.processInfo.systemUptime - urgentStarted) * 1000
    let preemptDeadline = ProcessInfo.processInfo.systemUptime + 5
    while (readSnapshot(preempted)["cachedBytes"] as? Int64 ?? 0) < 4 * 1024 * 1024,
      ProcessInfo.processInfo.systemUptime < preemptDeadline { Thread.sleep(forTimeInterval: 0.02) }
    precondition(readSnapshot(preempted)["cachedBytes"] as? Int64 == 4 * 1024 * 1024)
    store.cancelLease(preempted); store.cancelLease(urgentSource)
    let parkedContinuation = lease("park-continuation", selectedStartup: true)
    store.primeStartup(parkedContinuation, durationMs: 2000)
    readLong(parkedContinuation, offset: 1024 * 1024)
    store.disarmStartup(parkedContinuation)
    let waitDone = DispatchSemaphore(value: 0); var waitOK = false
    URLSession.shared.dataTask(with: URL(string: args[1] + "/wait-park-continuation")!) { _, response, _ in
      waitOK = (response as? HTTPURLResponse)?.statusCode == 200; waitDone.signal()
    }.resume()
    precondition(waitDone.wait(timeout: .now() + 6) == .success && waitOK)
    store.parkPlayback(parkedContinuation)
    Thread.sleep(forTimeInterval: 0.3)
    let parkedBytes = readSnapshot(parkedContinuation)["cachedBytes"] as? Int64 ?? -1
    Thread.sleep(forTimeInterval: 0.8)
    let parkedFinal = readSnapshot(parkedContinuation)
    precondition(parkedBytes > 0 && parkedBytes < 2 * 1024 * 1024)
    precondition(parkedFinal["cachedBytes"] as? Int64 == parkedBytes)
    precondition(parkedFinal["playbackHttpRequests"] as? Int64 == 2)
    store.cancelLease(parkedContinuation)
    // A different live lease may keep a shared task alive after its original
    // owner parks. That parked owner must not start optional work later.
    let sharedOwner = lease("park-shared", selectedStartup: true)
    store.primeStartup(sharedOwner, durationMs: 2000)
    readLong(sharedOwner, offset: 1024 * 1024)
    store.disarmStartup(sharedOwner)
    let peer = BrightonRangeLease(token: "shared-peer", source: sharedOwner.descriptor)
    let peerDone = DispatchSemaphore(value: 0); var peerBytes = 0; var ownerParked = false
    _ = store.read(peer, offset: 1024 * 1024 + 65536, end: peer.descriptor.length, purpose: "playback",
      data: { bytes in
        precondition(bytes.allSatisfy { $0 == 37 }); peerBytes += bytes.count
        if !ownerParked { ownerParked = true; store.parkPlayback(sharedOwner) }
      }, done: { error in precondition(error == nil && peerBytes == 65536); peerDone.signal() })
    precondition(peerDone.wait(timeout: .now() + 5) == .success && ownerParked)
    let sharedDeadline = ProcessInfo.processInfo.systemUptime + 5
    var sharedStats = readSnapshot(peer)
    while (sharedStats["cachedBytes"] as? Int64 ?? 0) < 4 * 1024 * 1024,
      ProcessInfo.processInfo.systemUptime < sharedDeadline {
      Thread.sleep(forTimeInterval: 0.02); sharedStats = readSnapshot(peer)
    }
    Thread.sleep(forTimeInterval: 0.3)
    precondition(readSnapshot(peer)["cachedBytes"] as? Int64 == 4 * 1024 * 1024)
    precondition(readSnapshot(sharedOwner)["playbackHttpRequests"] as? Int64 == 1)
    store.cancelLease(sharedOwner); store.cancelLease(peer)
    // The final 32 bytes lie beyond the normal one-block sharing horizon.
    // With both connections occupied, preserve the head only while the small
    // tail can satisfy the urgent request within the bounded grace period.
    func readTailDuringHead(_ name: String) -> Double {
      let source = lease(name, selectedStartup: true)
      let length = source.descriptor.length
      let headReady = DispatchSemaphore(value: 0), tailReady = DispatchSemaphore(value: 0)
      _ = store.read(source, offset: 0, end: 64, purpose: "playback", data: { _ in },
        done: { error in precondition(error == nil); headReady.signal() })
      _ = store.read(source, offset: length - 4 * 65536, end: length, purpose: "prefetch",
        data: { _ in tailReady.signal() }, done: { _ in })
      precondition(headReady.wait(timeout: .now() + 4) == .success)
      precondition(tailReady.wait(timeout: .now() + 4) == .success)
      let began = ProcessInfo.processInfo.systemUptime
      let finished = DispatchSemaphore(value: 0)
      var count = 0
      _ = store.read(source, offset: length - 32, end: length, purpose: "playback",
        data: { bytes in precondition(bytes.allSatisfy { $0 == 37 }); count += bytes.count },
        done: { error in precondition(error == nil && count == 32); finished.signal() })
      precondition(finished.wait(timeout: .now() + 4) == .success)
      store.cancelLease(source)
      return (ProcessInfo.processInfo.systemUptime - began) * 1000
    }
    let overlappingTailMs = readTailDuringHead("tail-overlap")
    let stalledTailMs = readTailDuringHead("tail-stalled")
    func readNearHead(_ name: String) -> Double {
      let head = lease(name), peer = lease("near-peer")
      let ready = DispatchSemaphore(value: 0)
      _ = store.read(peer, offset: 2 * 1024 * 1024, end: 2 * 1024 * 1024 + 65536,
        purpose: "prefetch", data: { _ in }, done: { _ in })
      _ = store.read(head, offset: 0, end: 64, purpose: "playback", data: { _ in },
        done: { error in precondition(error == nil); ready.signal() })
      precondition(ready.wait(timeout: .now() + 4) == .success)
      let began = ProcessInfo.processInfo.systemUptime
      let finished = DispatchSemaphore(value: 0)
      var count = 0
      _ = store.read(head, offset: 3 * 65536, end: 3 * 65536 + 32,
        purpose: "playback", data: { bytes in
          precondition(bytes.allSatisfy { $0 == 37 }); count += bytes.count
        }, done: { error in precondition(error == nil && count == 32); finished.signal() })
      if name == "near-stalled" {
        for delay in [0.2, 0.4] {
          store.queue.asyncAfter(deadline: .now() + delay) {
            _ = store.read(head, offset: 3 * 65536, end: 3 * 65536 + 32,
              purpose: "playback", data: { _ in }, done: { _ in })
          }
        }
      }
      precondition(finished.wait(timeout: .now() + 4) == .success)
      let elapsed = (ProcessInfo.processInfo.systemUptime - began) * 1000
      store.cancelLease(head); store.cancelLease(peer)
      return elapsed
    }
    let nearHeadMs = readNearHead("near-head")
    let nearStalledMs = readNearHead("near-stalled")
    let nearQuickMs = readNearHead("near-quick")
    let metricLease = lease("metrics-probe")
    for index in 0..<70 {
      let ready = DispatchSemaphore(value: 0)
      let start = Int64(index * 65536)
      var received = 0
      _ = store.read(metricLease, offset: start, end: start + 65536, purpose: "prefetch",
        data: { bytes in received += bytes.count },
        done: { error in precondition(error == nil && received == 65536); ready.signal() })
      precondition(ready.wait(timeout: .now() + 3) == .success)
    }
    let metricsDeadline = ProcessInfo.processInfo.systemUptime + 3
    var metricStats = readSnapshot(metricLease)
    while (metricStats["droppedTransportRecords"] as? Int ?? 0) < 6,
      ProcessInfo.processInfo.systemUptime < metricsDeadline {
      Thread.sleep(forTimeInterval: 0.01); metricStats = readSnapshot(metricLease)
    }
    let metricRows = metricStats["transportRecords"] as! [[String: Any]]
    precondition(metricRows.count == 64 && metricStats["droppedTransportRecords"] as? Int == 6)
    precondition(metricRows.allSatisfy { row in
      (row["transactions"] as? [[String: Any]])?.isEmpty == false &&
      row["url"] == nil && row["headers"] == nil && row["completedUptimeMs"] != nil &&
      row["startedEpochMs"] != nil && row["responseEpochMs"] != nil &&
      (row["cdnResponse"] as? [String: Any])?["qnmCache"] as? String == "Hit" &&
      (row["cdnResponse"] as? [String: Any])?["qiniuRequestId"] as? String == "metrics_request" &&
      (row["cdnResponse"] as? [String: Any])?["ageSeconds"] as? Int64 == 123 &&
      (row["cdnResponse"] as? [String: Any])?["Set-Cookie"] == nil
    })
    let normalSessionRotations = metricStats["sessionRotations"] as? Int64 ?? -1
    precondition(normalSessionRotations == 0)
    store.cancelLease(metricLease)

    let timeoutStore = BrightonRangeStore(
      disk: BrightonRangeDiskCache(directory: URL(fileURLWithPath: args[4]).appendingPathComponent("timeout")),
      requestTimeout: 1.0,
      resourceTimeout: 5.0
    )
    func timeoutSnapshot(_ source: BrightonRangeLease) -> [String: Any] {
      let done = DispatchSemaphore(value: 0); var value: [String: Any] = [:]
      timeoutStore.snapshot(source) { value = $0 ?? [:]; done.signal() }
      precondition(done.wait(timeout: .now() + 5) == .success)
      return value
    }
    let stalledLease = lease("stalled-rotate")
    let stalledDone = DispatchSemaphore(value: 0); var stalledOK = false; var stalledBytes = 0
    _ = timeoutStore.read(stalledLease, offset: 0, end: 64, purpose: "playback", data: { bytes in
      stalledBytes += bytes.count
    }, done: { error in stalledOK = error == nil && stalledBytes == 64; stalledDone.signal() })
    precondition(stalledDone.wait(timeout: .now() + 6) == .success && stalledOK)
    let stalledDeadline = ProcessInfo.processInfo.systemUptime + 2
    var stalledStats = timeoutSnapshot(stalledLease)
    while ((stalledStats["transportRecords"] as? [[String: Any]])?.count ?? 0) < 2 ||
      (((stalledStats["transportRecords"] as? [[String: Any]])?.last?["transactions"] as? [[String: Any]])?.isEmpty ?? true),
      ProcessInfo.processInfo.systemUptime < stalledDeadline {
      Thread.sleep(forTimeInterval: 0.01)
      stalledStats = timeoutSnapshot(stalledLease)
    }
    let stalledAttempts = stalledStats["transportRecords"] as? [[String: Any]] ?? []
    let stalledRetryFresh = stalledAttempts.count == 2 &&
      (stalledAttempts[0]["errorCode"] as? Int) == 1001 &&
      (stalledAttempts[0]["bytesReceived"] as? Int) == 0 &&
      (stalledAttempts[1]["statusCode"] as? Int) == 206 &&
      ((stalledAttempts[1]["transactions"] as? [[String: Any]])?.first?["reusedConnection"] as? Bool) == false
    precondition((stalledStats["sessionRotations"] as? Int64) == 1)
    precondition((stalledStats["transportRetries"] as? Int64) == 1)
    precondition(stalledRetryFresh)
    timeoutStore.cancelLease(stalledLease)

    let followupLease = lease("stalled-rotate-followup")
    let followupDone = DispatchSemaphore(value: 0); var followupOK = false; var followupBytes = 0
    _ = timeoutStore.read(followupLease, offset: 0, end: 64, purpose: "playback", data: { bytes in
      followupBytes += bytes.count
    }, done: { error in followupOK = error == nil && followupBytes == 64; followupDone.signal() })
    precondition(followupDone.wait(timeout: .now() + 6) == .success && followupOK)
    let followupDeadline = ProcessInfo.processInfo.systemUptime + 2
    var followupStats = timeoutSnapshot(followupLease)
    while ((followupStats["transportRecords"] as? [[String: Any]])?.isEmpty ?? true) ||
      (((followupStats["transportRecords"] as? [[String: Any]])?.first?["transactions"] as? [[String: Any]])?.isEmpty ?? true),
      ProcessInfo.processInfo.systemUptime < followupDeadline {
      Thread.sleep(forTimeInterval: 0.01)
      followupStats = timeoutSnapshot(followupLease)
    }
    let followupAttempts = followupStats["transportRecords"] as? [[String: Any]] ?? []
    let timeoutSessionRotations = followupStats["sessionRotations"] as? Int64 ?? -1
    let stalledFollowupReused = followupAttempts.count == 1 &&
      ((followupAttempts[0]["transactions"] as? [[String: Any]])?.first?["reusedConnection"] as? Bool) == true
    precondition(timeoutSessionRotations == 1 && stalledFollowupReused)
    timeoutStore.cancelLease(followupLease)

    let result: [String: Any] = ["scenario": "urgent_read_overtakes_background_remainders", "thirdReadMs": elapsed,
      "nearHeadMs": nearHeadMs, "nearStalledMs": nearStalledMs, "nearQuickMs": nearQuickMs,
      "overlappingTailMs": overlappingTailMs, "stalledTailMs": stalledTailMs,
      "farReadMs": farMs, "passed": elapsed < 1500 && farMs < 1500 && overlapOK && overlapBytes == 64 && overlapMs < 1000 && normalSessionRotations == 0 && timeoutSessionRotations == 1 && stalledOK && stalledRetryFresh && stalledFollowupReused, "stats": stats, "boundedTransportMetrics": true,
      "normalSessionRotations": normalSessionRotations, "timeoutSessionRotations": timeoutSessionRotations,
      "stalledRotateSucceeded": stalledOK && stalledRetryFresh, "stalledFollowupReused": stalledFollowupReused,
      "transportMetricRecords": metricRows.count, "transportMetricDropped": 6,
      "transportMetricSample": Array(metricRows.suffix(2)),
      "cacheOvertakeMs": overlapMs, "cacheOvertakeSucceeded": overlapOK, "cacheOvertakeBytes": overlapBytes,
      "startupStats": startupStats, "continuationReadMs": continuationReadMs,
      "continuationUrgentReadMs": continuationUrgentMs,
      "parkedContinuationBytes": parkedBytes, "parkedContinuationStable": true]
    print("BRIGHTON_RANGE_PRIORITY_JSON=" + String(data: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), encoding: .utf8)!)
  }
}
