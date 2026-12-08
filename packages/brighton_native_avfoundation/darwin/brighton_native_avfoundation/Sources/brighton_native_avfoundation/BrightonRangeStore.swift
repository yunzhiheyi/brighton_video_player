import Foundation
#if os(iOS)
import UIKit
#endif

final class BrightonRangeLease {
  let token: String
  let access: BrightonRangeAccess
  let selectedStartup: Bool
  var startupWindow: Int64 = 1024 * 1024
  var startupContinuationAllowed = false
  var startupFrameReady = false
  var counters: [String: Int64] = ["playbackUpstreamBytes": 0, "prefetchUpstreamBytes": 0,
    "playbackCachedBytes": 0, "prefetchCachedBytes": 0, "playbackSharedBytes": 0,
    "providedBytes": 0, "loadingRequests": 0, "cancelledRequests": 0,
    "playbackHttpRequests": 0, "prefetchHttpRequests": 0, "diskReadBytes": 0, "transportQueueWaitMs": 0, "transportHeaderWaitMs": 0, "transportFirstByteWaitMs": 0, "lastHTTPStatus": 0, "lastTransportError": 0, "backgroundYields": 0, "publishedCacheWakeups": 0, "rangeMimeOverrides": 0, "transportRetries": 0]
  var records: [[String: Any]] = []
  var droppedRecords = 0
  var transportRecords: [[String: Any]] = []
  var droppedTransportRecords = 0
  var descriptor: BrightonRangeDescriptor { access.descriptor }
  init(token: String, source: BrightonRangeDescriptor, selectedStartup: Bool = false) {
    self.token = token; self.selectedStartup = selectedStartup; access = BrightonRangeAccess(source)
  }
}

/// Transport and memory state belong to queue; persistent fragments use their own I/O queue.
final class BrightonRangeStore: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  struct DiagnosticHeaderSpec {
    let header: String
    let key: String
    let pattern: String
  }
  /// Configurable allowlist of bounded CDN diagnostic response headers.
  /// Hosts can customize or clear this list to match their CDN vendor.
  static var diagnosticHeaderAllowlist: [DiagnosticHeaderSpec] = [
    DiagnosticHeaderSpec(header: "X-Qnm-Cache", key: "qnmCache", pattern: "^[A-Za-z,_ -]{1,80}$"),
    DiagnosticHeaderSpec(header: "X-Reqid", key: "qiniuRequestId", pattern: "^[A-Za-z0-9_-]{1,128}$"),
    DiagnosticHeaderSpec(header: "X-M-Reqid", key: "qiniuMiddleRequestId", pattern: "^[A-Za-z0-9_-]{1,128}$"),
    DiagnosticHeaderSpec(header: "X-Qiniu-Zone", key: "qiniuZone", pattern: "^[A-Za-z0-9_-]{1,16}$"),
  ]
  static let shared = BrightonRangeStore()
  let queue = DispatchQueue(label: "brighton.ios.ranges")
  private let blockSize: Int64 = 64 * 1024
  private let playbackWindow: Int64 = 1024 * 1024
  private var tick: Int64 = 0
  private let disk: BrightonRangeDiskCache
  private let requestTimeout: TimeInterval
  private let resourceTimeout: TimeInterval
  private var memoryWarningObserver: NSObjectProtocol?
  init(disk: BrightonRangeDiskCache = .shared, requestTimeout: TimeInterval = 8, resourceTimeout: TimeInterval = 15) {
    self.disk = disk; self.requestTimeout = requestTimeout; self.resourceTimeout = resourceTimeout; super.init()
    #if os(iOS)
    memoryWarningObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
    ) { [weak self] _ in
      self?.evictBodyCacheOnMemoryWarning()
    }
    #endif
  }
  deinit {
    if let memoryWarningObserver {
      NotificationCenter.default.removeObserver(memoryWarningObserver)
    }
  }
  private var pendingReads: [UUID: (BrightonRangeLease, (Error?) -> Void)] = [:]
  private var cache: [String: (Data, Int64, Bool)] = [:]
  private var metadataCacheCount = 0
  private var metadataCacheBytes = 0
  private var bodyCacheCount = 0
  private var bodyCacheBytes = 0
  private var mp4Prefixes: [String: Int64] = [:]
  private var jobs: [String: Job] = [:]
  private var tasks: [ObjectIdentifier: Job] = [:]
  private final class Attempt {
    let lease: BrightonRangeLease
    var row: [String: Any]
    init(_ lease: BrightonRangeLease, _ row: [String: Any]) { self.lease = lease; self.row = row }
  }
  private var attempts: [ObjectIdentifier: Attempt] = [:]
  private var nextRequestId = 0
  private var subscriptions: [UUID: Subscriber] = [:]
  private var running = 0
  private var peakTransportBufferedBytes: Int64 = 0
  private var _session: URLSession?
  private var sessionRotations: Int64 = 0
  func primeStartup(_ lease: BrightonRangeLease, durationMs: Int64) {
    queue.async {
      guard lease.selectedStartup, (try? lease.access.check()) != nil else { return }
      lease.startupWindow = brightonStartupPlaybackWindowBytes(length: lease.descriptor.length, durationMs: durationMs)
      lease.startupContinuationAllowed = lease.startupWindow > self.playbackWindow
      lease.startupFrameReady = false
      lease.counters["startupWindowMaxBytes"] = lease.startupWindow
    }
  }
  func disarmStartup(_ lease: BrightonRangeLease) {
    queue.async {
      lease.startupWindow = self.playbackWindow
      lease.startupFrameReady = true
    }
  }
  private func activeSession() -> URLSession {
    if let existing = _session { return existing }
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil; config.httpShouldSetCookies = false
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = requestTimeout; config.timeoutIntervalForResource = resourceTimeout
    config.httpMaximumConnectionsPerHost = 2
    let delegateQueue = OperationQueue(); delegateQueue.maxConcurrentOperationCount = 1
    delegateQueue.underlyingQueue = queue
    let created = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    _session = created
    return created
  }
  private func rotateSession(ifCurrent failed: URLSession) {
    guard failed === _session else { return }
    _session = nil
    sessionRotations += 1
    failed.finishTasksAndInvalidate()
  }
  private final class Subscriber {
    let id: UUID, lease: BrightonRangeLease, purpose: String
    let end: Int64
    var cursor: Int64
    let data: (Data) -> Void
    let done: (Error?) -> Void
    var job: Job?
    init(id: UUID, lease: BrightonRangeLease, purpose: String, start: Int64, end: Int64,
      data: @escaping (Data) -> Void, done: @escaping (Error?) -> Void) {
      self.id = id; self.lease = lease; self.purpose = purpose; cursor = start; self.end = end
      self.data = data; self.done = done
    }
  }
  private final class Job {
    let key: String, cacheKey: String, source: BrightonRangeDescriptor
    let start: Int64, length: Int64, owner: BrightonRangeLease, purpose: String
    var subscribers: [UUID: Subscriber] = [:]
    var background: [String: BrightonRangeLease] = [:]
    var buffer = Data()
    var published: Int64 = 0
    var accepted = false
    var retries = 0
    var retryAt: TimeInterval = 0
    var requestStart: Int64 = 0
    var transientStatus = false
    var task: URLSessionDataTask?
    var playback = false
    var queuedAt = ProcessInfo.processInfo.systemUptime
    var startedAt: TimeInterval = 0
    var mayPreemptAfter: TimeInterval = 0
    var receivedThisAttempt = false
    var startupContinuationQueued = false
    var optionalStartupContinuation = false
    init(key: String, cacheKey: String, source: BrightonRangeDescriptor, start: Int64,
      length: Int64, owner: BrightonRangeLease, purpose: String) {
      self.key = key; self.cacheKey = cacheKey; self.source = source; self.start = start
      self.length = length; self.owner = owner; self.purpose = purpose; playback = purpose == "playback"
    }
  }

  /// Supplies at most the remainder of one aligned block; callers advance to the next block.
  func read(_ lease: BrightonRangeLease, offset: Int64, end: Int64, purpose: String,
    data: @escaping (Data) -> Void, done: @escaping (Error?) -> Void) -> UUID {
    let id = UUID()
    queue.async { self.startRead(id, lease, offset: offset, end: end, purpose: purpose, diskChecked: false, data: data, done: done) }
    return id
  }
  private func startRead(_ id: UUID, _ lease: BrightonRangeLease, offset: Int64, end: Int64, purpose: String,
    diskChecked: Bool, data: @escaping (Data) -> Void, done: @escaping (Error?) -> Void) {
      do {
        try lease.access.check()
        guard offset >= 0, offset < end, end <= lease.descriptor.length else {
          throw BrightonRangeError(reason: "invalid_range")
        }
        let start = offset / self.blockSize * self.blockSize
        let blockEnd = min(lease.descriptor.length, start + self.blockSize)
        let cacheKey = "\(lease.descriptor.cacheKey):\(start)"
        let consumerEnd = min(end, blockEnd)
        if let hit = self.cache[cacheKey] {
          self.tick += 1; self.cache[cacheKey] = (hit.0, self.tick, hit.2)
          try lease.access.check()
          let result = hit.0.subdata(in: Int(offset - start)..<Int(consumerEnd - start))
          lease.counters[purpose + "CachedBytes", default: 0] += Int64(result.count)
          data(result); done(nil)
          return
        }
        if !diskChecked {
          guard self.subscriptions.count + self.pendingReads.count < 64 else { throw BrightonRangeError(reason: "subscriber_budget") }
          self.pendingReads[id] = (lease, done)
          self.disk.read(lease.descriptor, offset: start) { hit in
            self.queue.async {
              guard self.pendingReads.removeValue(forKey: id) != nil else { return }
              do {
                try lease.access.check()
                if let hit {
                  self.tick += 1
                  self.storeMemoryBlock(cacheKey, data: hit, tick: self.tick, isMetadata: self.isMetadata(start, lease.descriptor.length))
                  self.trimMemory()
                  lease.counters["diskReadBytes", default: 0] += Int64(hit.count)
                  if start == 0 { self.mp4Prefixes[lease.descriptor.cacheKey] = self.tick }
                }
                self.startRead(id, lease, offset: offset, end: end, purpose: purpose, diskChecked: true, data: data, done: done)
              } catch { done(error) }
            }
          }
          return
        }
        try lease.access.check(network: true)
        guard self.subscriptions.count < 64 else { throw BrightonRangeError(reason: "subscriber_budget") }
        let sub = Subscriber(id: id, lease: lease, purpose: purpose, start: offset, end: consumerEnd, data: data, done: done)
        let job: Job
        if let shared = self.jobs.values.first(where: {
          $0.source.cacheKey == lease.descriptor.cacheKey &&
          $0.source.fingerprint == lease.descriptor.fingerprint &&
          $0.start <= offset && $0.start + $0.length >= consumerEnd &&
          // Do not wait for a broad sequential transfer to reach a distant
          // uncached metadata/seek offset. A new range can fetch it directly.
          offset <= $0.start + Int64($0.buffer.count) + self.blockSize
        }) {
          job = shared
        } else {
          let detached = self.tasks.values.filter { self.jobs[$0.key] !== $0 }.count
          guard self.jobs.count + detached < 10 else { throw BrightonRangeError(reason: "request_budget") }
          // Network windows and 64 KiB publication blocks are separate. A bounded
          // 256 KiB prefetch must not incur four serial HTTP header round trips.
          // Preserve startup read-ahead for the initial two-byte MP4 probe.
          // A bounded nonzero codec/seek read needs 256 KiB of continuity, not 1 MiB of
          // unrelated body or keep a connection after its demand is satisfied.
          let primed = purpose == "playback" && start > 0 && end - offset > self.playbackWindow && lease.startupWindow > self.playbackWindow
          let limit = primed ? lease.startupWindow : self.playbackWindow
          let demand = min(limit, end - start)
          let playbackLength = start == 0 ? self.playbackWindow : max(256 * 1024, ((demand - 1) / self.blockSize + 1) * self.blockSize)
          if primed {
            lease.startupWindow = self.playbackWindow
            lease.counters["startupWindowUses", default: 0] += 1
          }
          let window = purpose == "playback" ? playbackLength : min(256 * 1024, end - start)
          let fetchEnd = min(lease.descriptor.length, start + window)
          let jobKey = cacheKey + ":\(fetchEnd - start):" + lease.descriptor.fingerprint
          job = Job(key: jobKey, cacheKey: cacheKey, source: lease.descriptor, start: start,
            length: fetchEnd - start, owner: lease, purpose: purpose)
          self.jobs[jobKey] = job
          // A selected MP4 may ask for a distant offset inside its own small
          // tail probe. Give that validated response one bounded opportunity
          // to publish it before cancelling the in-flight head for a duplicate.
          // A free connection can still start the new read immediately.
          if purpose == "playback", lease.selectedStartup, self.running == 2,
            let tail = self.tasks.values.first(where: {
              $0.owner === lease && $0.purpose == "prefetch" && $0.accepted &&
              $0.start > 0 && $0.length <= 4 * self.blockSize &&
              $0.start + $0.length == lease.descriptor.length && $0.start <= offset &&
              self.jobs[$0.key] === $0
            }), self.tasks.values.contains(where: {
              $0.owner === lease && $0.start == 0 && !$0.background.isEmpty &&
              $0.subscribers.isEmpty && self.jobs[$0.key] === $0
            }) {
            let now = ProcessInfo.processInfo.systemUptime
            let grace = min(0.5, max(0, now - tail.startedAt))
            job.mayPreemptAfter = now + grace
            self.queue.asyncAfter(deadline: .now() + grace) {
              if self.jobs[job.key] === job && job.task == nil { self.schedule() }
            }
          }
        }
        // A nearby decoder read can be published by the validated head before
        // a duplicate HTTP response arrives. Keep that head for at most 500ms
        // when both connections are occupied; a free connection still runs.
        if purpose == "playback", job.task == nil, job.mayPreemptAfter == 0, self.running == 2,
          let head = self.tasks.values.first(where: {
            $0.owner === lease && $0.start == 0 && $0.accepted &&
            $0.published >= self.blockSize && consumerEnd <= $0.length &&
            offset <= Int64($0.buffer.count) + 4 * self.blockSize &&
            $0.subscribers.isEmpty && !$0.background.isEmpty &&
            self.jobs[$0.key] === $0
          }) {
          let now = ProcessInfo.processInfo.systemUptime
          let grace = min(0.5, max(0, now - head.startedAt))
          job.mayPreemptAfter = now + grace
          self.queue.asyncAfter(deadline: .now() + grace) {
            if self.jobs[job.key] === job && job.task == nil { self.schedule() }
          }
        }
        sub.job = job; job.subscribers[id] = sub; self.subscriptions[id] = sub
        job.playback = job.playback || purpose == "playback"
        if purpose == "playback" {
          job.optionalStartupContinuation = false
          job.task?.priority = URLSessionTask.highPriority
        }
        self.deliver(sub, from: job)
        self.schedule()
      } catch { done(error) }
  }

  func cancel(_ id: UUID) {
    queue.async {
      self.pendingReads.removeValue(forKey: id)
      guard let sub = self.subscriptions.removeValue(forKey: id), let job = sub.job else { return }
      job.subscribers.removeValue(forKey: id)
      self.abandonIfUnused(job)
    }
  }
  /// Remove optional read-ahead ownership without revoking the source lease.
  /// Live subscribers of other loaders/prefetches keep their shared transfer.
  func parkPlayback(_ lease: BrightonRangeLease) {
    queue.async {
      lease.startupWindow = self.playbackWindow
      lease.startupContinuationAllowed = false
      lease.startupFrameReady = false
      for job in Array(self.jobs.values) {
        job.background.removeValue(forKey: lease.token)
        self.abandonIfUnused(job)
      }
      self.schedule()
    }
  }
  func cancelLease(_ lease: BrightonRangeLease) {
    lease.access.revoke()
    queue.async {
      for (id, pending) in self.pendingReads where pending.0 === lease {
        self.pendingReads.removeValue(forKey: id); pending.1(BrightonRangeError(reason: "source_revoked"))
      }
      for sub in Array(self.subscriptions.values) where sub.lease === lease {
        self.remove(sub); sub.done(BrightonRangeError(reason: "source_revoked"))
      }
      for job in Array(self.jobs.values) {
        job.background.removeValue(forKey: lease.token)
        self.abandonIfUnused(job)
      }
      self.schedule()
    }
  }
  func snapshot(_ lease: BrightonRangeLease, completion: @escaping ([String: Any]?) -> Void) {
    queue.async {
      guard (try? lease.access.check()) != nil else { completion(nil); return }
      self.disk.snapshot(lease.descriptor) { offsets, diskBytes in
        self.queue.async {
          guard (try? lease.access.check()) != nil else { completion(nil); return }
          let prefix = lease.descriptor.cacheKey + ":"
          let memoryOffsets = self.cache.keys.filter { $0.hasPrefix(prefix) }.compactMap { Int64($0.dropFirst(prefix.count)) }
          let all = offsets.union(memoryOffsets)
          let cached = all.reduce(Int64(0)) { $0 + min(self.blockSize, lease.descriptor.length - $1) }
          var result: [String: Any] = lease.counters.mapValues { $0 as Any }
          result["resourceDigest"] = lease.descriptor.digest; result["totalBytes"] = lease.descriptor.length
          result["cachedBytes"] = cached; result["rangeRecords"] = lease.records
          result["peakTransportBufferedBytes"] = self.peakTransportBufferedBytes
          result["memoryCachedBytes"] = self.cache.filter { $0.key.hasPrefix(prefix) }.values.reduce(0) { $0 + $1.0.count }
          result["diskCachedBytes"] = offsets.reduce(Int64(0)) { $0 + min(self.blockSize, lease.descriptor.length - $1) }
          result["diskResidentBytes"] = diskBytes
          result["droppedRangeRecords"] = lease.droppedRecords
          result["transportRecords"] = Array((lease.transportRecords + self.attempts.values
            .filter { $0.lease === lease }.map { $0.row }).suffix(64))
          result["droppedTransportRecords"] = lease.droppedTransportRecords
          result["sessionRotations"] = self.sessionRotations
          result["cacheScope"] = "memory_and_disk"
          completion(result)
        }
      }
    }
  }
  private func remove(_ sub: Subscriber) {
    subscriptions.removeValue(forKey: sub.id); sub.job?.subscribers.removeValue(forKey: sub.id)
  }
  private func deliver(_ sub: Subscriber, from job: Job) {
    do {
      try sub.lease.access.check(network: true)
      let available = min(sub.end, job.start + Int64(job.buffer.count))
      if available > sub.cursor {
        let bytes = job.buffer.subdata(in: Int(sub.cursor - job.start)..<Int(available - job.start))
        sub.cursor = available
        if sub.lease !== job.owner || sub.purpose != job.purpose {
          sub.lease.counters["playbackSharedBytes", default: 0] += sub.purpose == "playback" ? Int64(bytes.count) : 0
        }
        sub.data(bytes)
      }
      if subscriptions[sub.id] != nil && sub.cursor == sub.end {
        if sub.purpose == "prefetch" { return } // Completion promises a published block.
        // A satisfied short AV request may leave a bounded remainder to cache.
        job.background[sub.lease.token] = sub.lease
        remove(sub); sub.done(nil)
      }
    } catch { remove(sub); sub.done(error); abandonIfUnused(job) }
  }
  private func abandonIfUnused(_ job: Job) {
    job.background = job.background.filter { (try? $0.value.access.check(network: true)) != nil }
    guard job.subscribers.isEmpty && job.background.isEmpty else { return }
    // A replacement request must never join a task already being cancelled.
    // Keep its task slot charged until URLSession confirms completion.
    if jobs[job.key] === job { jobs.removeValue(forKey: job.key) }
    job.task?.cancel()
  }
  private func schedule() {
    let now = ProcessInfo.processInfo.systemUptime
    let urgent = jobs.values.filter { $0.task == nil && $0.playback && !$0.subscribers.isEmpty && $0.retryAt <= Date.timeIntervalSinceReferenceDate && $0.mayPreemptAfter <= now }.count
    if running >= 2 && urgent > 0 {
      let optional = tasks.values.filter { jobs[$0.key] === $0 && $0.subscribers.isEmpty && !$0.background.isEmpty }
        .sorted {
          $0.optionalStartupContinuation != $1.optionalStartupContinuation ?
            $0.optionalStartupContinuation : $0.queuedAt < $1.queuedAt
        }
      for job in optional.prefix(urgent) {
        job.owner.counters["backgroundYields", default: 0] += 1
        job.background.removeAll()
        abandonIfUnused(job)
      }
    }
    while running < 2, let job = jobs.values.filter({ $0.task == nil && $0.retryAt <= Date.timeIntervalSinceReferenceDate }).sorted(by: { $0.playback != $1.playback ? $0.playback : $0.queuedAt < $1.queuedAt }).first {
      for sub in Array(job.subscribers.values) {
        do { try sub.lease.access.check(network: true) }
        catch { remove(sub); sub.done(error) }
      }
      job.background = job.background.filter { (try? $0.value.access.check(network: true)) != nil }
      guard !job.subscribers.isEmpty || !job.background.isEmpty else { jobs.removeValue(forKey: job.key); continue }
      job.requestStart = job.start + Int64(job.buffer.count)
      job.accepted = false; job.transientStatus = false
      job.startedAt = ProcessInfo.processInfo.systemUptime; job.receivedThisAttempt = false
      job.owner.counters["transportQueueWaitMs", default: 0] += max(0, Int64((job.startedAt - job.queuedAt) * 1000))
      var request = URLRequest(url: job.source.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
      for (name, value) in job.source.headers { request.setValue(value, forHTTPHeaderField: name) }
      request.setValue("bytes=\(job.requestStart)-\(job.start + job.length - 1)", forHTTPHeaderField: "Range")
      request.setValue(job.source.etag, forHTTPHeaderField: "If-Match")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      let task = activeSession().dataTask(with: request)
      task.priority = job.playback ? URLSessionTask.highPriority : URLSessionTask.lowPriority
      let taskKey = ObjectIdentifier(task)
      nextRequestId += 1
      job.task = task; tasks[taskKey] = job; running += 1
      attempts[taskKey] = Attempt(job.owner, [
        "requestId": nextRequestId, "attempt": job.retries,
        "startOffset": job.requestStart, "endOffset": job.start + job.length,
        "purpose": job.purpose, "playbackAtStart": job.playback,
        "queuedUptimeMs": job.queuedAt * 1000, "startedUptimeMs": job.startedAt * 1000,
        "startedEpochMs": Date().timeIntervalSince1970 * 1000,
        "bytesReceived": 0, "statusCode": 0, "errorCode": 0, "transactions": [[String: Any]]()
      ])
      job.owner.counters[job.purpose + "HttpRequests", default: 0] += 1
      task.resume()
    }
  }
  private func fail(_ job: Job, _ error: Error) {
    job.accepted = false
    if jobs[job.key] === job { jobs.removeValue(forKey: job.key) }
    for sub in Array(job.subscribers.values) { remove(sub); sub.done(error) }
    job.background.removeAll(); job.task?.cancel()
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    let taskKey = ObjectIdentifier(dataTask)
    guard let job = tasks[taskKey] else { completionHandler(.cancel); return }
    do {
      guard let http = response as? HTTPURLResponse else { throw BrightonRangeError(reason: "invalid_response") }
      attempts[taskKey]?.row["headersUptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000
      attempts[taskKey]?.row["statusCode"] = http.statusCode
      if let attempt = attempts[taskKey] {
        attempt.row["responseEpochMs"] = Date().timeIntervalSince1970 * 1000
        // Only bounded support/cache metadata. Never copy arbitrary headers.
        var cdn: [String: Any] = [:]
        if let raw = http.value(forHTTPHeaderField: "Age"), let age = Int64(raw), age >= 0, age <= 9_000_000_000_000 {
          cdn["ageSeconds"] = age
        }
        for spec in BrightonRangeStore.diagnosticHeaderAllowlist {
          if let value = http.value(forHTTPHeaderField: spec.header),
            value.range(of: spec.pattern, options: .regularExpression) != nil { cdn[spec.key] = value }
        }
        if !cdn.isEmpty { attempt.row["cdnResponse"] = cdn }
      }
      job.owner.counters["lastHTTPStatus"] = Int64(http.statusCode)
      job.owner.counters["transportHeaderWaitMs", default: 0] += Int64((ProcessInfo.processInfo.systemUptime - job.startedAt) * 1000)
      if [408, 429, 500, 502, 503, 504].contains(http.statusCode) {
        job.transientStatus = true; completionHandler(.cancel); return
      }
      try brightonValidateResponse(http, source: job.source, start: job.requestStart,
        length: job.start + job.length - job.requestStart,
        validatedMP4Prefix: mp4Prefixes[job.source.cacheKey] != nil || (job.start == 0 && brightonMP4Prefix(job.buffer) == true))
      if http.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: ";")[0]
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "text/plain" {
        job.owner.counters["rangeMimeOverrides", default: 0] += 1
      }
      job.accepted = true; completionHandler(.allow)
    } catch { fail(job, error); completionHandler(.cancel) }
  }
  private func publishAvailable(_ job: Job) {
    // A cancelled fast swipe can keep complete, validated fragments. Never
    // publish a partial fragment or bytes preceding MP4 prefix validation.
    guard job.accepted, job.start != 0 || brightonMP4Prefix(job.buffer) == true else { return }
    while job.published < job.length {
      let end = min(job.length, job.published + blockSize)
      guard end <= Int64(job.buffer.count) else { break }
      tick += 1
      let offset = job.start + job.published
      let bytes = job.buffer.subdata(in: Int(job.published)..<Int(end))
      let metadata = isMetadata(offset, job.source.length)
      storeMemoryBlock("\(job.source.cacheKey):\(offset)", data: bytes, tick: tick, isMetadata: metadata)
      disk.store(bytes, source: job.source, offset: offset, metadata: metadata)
      job.published = end
    }
    fulfillPublishedReads(excluding: job)
    trimMemory()
  }
  /// After the selected target is decoded, overlap one following ordinary
  /// window with its startup long read. First-frame supply always comes first.
  /// It remains optional: current consumers can preempt it and parking removes
  /// its lease ownership. No continuation is chained from an ordinary window.
  private func continueStartup(_ job: Job) {
    guard !job.startupContinuationQueued, job.owner.startupContinuationAllowed, job.owner.startupFrameReady,
      job.purpose == "playback", job.start > 0, job.length > playbackWindow,
      job.accepted, jobs[job.key] === job,
      Int64(job.buffer.count) >= playbackWindow, Int64(job.buffer.count) < job.length,
      running < 2, !job.background.isEmpty || !job.subscribers.isEmpty,
      (try? job.owner.access.check(network: true)) != nil,
      !jobs.values.contains(where: { $0.task == nil && !$0.subscribers.isEmpty }) else { return }
    let start = job.start + job.length
    guard start < job.source.length else { return }
    let cacheKey = "\(job.source.cacheKey):\(start)"
    guard cache[cacheKey] == nil, !jobs.values.contains(where: {
      $0.source.cacheKey == job.source.cacheKey && $0.source.fingerprint == job.source.fingerprint &&
      $0.start <= start && $0.start + $0.length > start
    }) else { return }
    let detached = tasks.values.filter { jobs[$0.key] !== $0 }.count
    guard jobs.count + detached < 10 else { return }
    let length = min(playbackWindow, job.source.length - start)
    let key = cacheKey + ":\(length):" + job.source.fingerprint
    let next = Job(key: key, cacheKey: cacheKey, source: job.source, start: start,
      length: length, owner: job.owner, purpose: "playback")
    next.playback = false; next.optionalStartupContinuation = true
    next.background[job.owner.token] = job.owner
    jobs[key] = next; job.startupContinuationQueued = true
    job.owner.startupContinuationAllowed = false
    schedule()
  }
  /// A pending network miss can become a verified cache hit while another
  /// overlapping task is publishing blocks. Wake it now instead of waiting
  /// for its duplicate headers (which may fail even though the bytes exist).
  private func fulfillPublishedReads(excluding publisher: Job) {
    for sub in Array(subscriptions.values) where sub.job !== publisher {
      guard subscriptions[sub.id] === sub, let job = sub.job else { continue }
      do {
        try sub.lease.access.check()
        let start = sub.cursor / blockSize * blockSize
        guard let hit = cache["\(sub.lease.descriptor.cacheKey):\(start)"]?.0,
          sub.cursor < sub.end, sub.end <= start + Int64(hit.count) else { continue }
        let bytes = hit.subdata(in: Int(sub.cursor - start)..<Int(sub.end - start))
        sub.cursor = sub.end
        sub.lease.counters[sub.purpose + "CachedBytes", default: 0] += Int64(bytes.count)
        sub.lease.counters["publishedCacheWakeups", default: 0] += 1
        sub.data(bytes)
        guard subscriptions[sub.id] === sub else { continue }
        remove(sub); sub.done(nil)
        abandonIfUnused(job)
      } catch {
        remove(sub); sub.done(error); abandonIfUnused(job)
      }
    }
  }
  private func isMetadata(_ offset: Int64, _ length: Int64) -> Bool {
    offset < 1024 * 1024 || offset + blockSize > length - 256 * 1024
  }
  private func storeMemoryBlock(_ key: String, data: Data, tick: Int64, isMetadata: Bool) {
    if let prev = cache[key] {
      if prev.2 {
        metadataCacheCount -= 1; metadataCacheBytes -= prev.0.count
      } else {
        bodyCacheCount -= 1; bodyCacheBytes -= prev.0.count
      }
    }
    cache[key] = (data, tick, isMetadata)
    if isMetadata {
      metadataCacheCount += 1; metadataCacheBytes += data.count
    } else {
      bodyCacheCount += 1; bodyCacheBytes += data.count
    }
  }
  private func removeMemoryBlock(_ key: String) {
    guard let prev = cache.removeValue(forKey: key) else { return }
    if prev.2 {
      metadataCacheCount -= 1; metadataCacheBytes -= prev.0.count
    } else {
      bodyCacheCount -= 1; bodyCacheBytes -= prev.0.count
    }
  }
  func evictBodyCacheOnMemoryWarning() {
    queue.async {
      let bodyKeys = self.cache.compactMap { $0.value.2 ? nil : $0.key }
      for key in bodyKeys { self.removeMemoryBlock(key) }
    }
  }
  private func trimMemory() {
    // Keep MP4 startup and tail metadata separate from rolling body data.
    // The combined bound remains 512 blocks / 32 MiB (20 MiB + 12 MiB).
    let metadataCountLimit = 320
    let metadataByteLimit = 20 * 1024 * 1024
    while metadataCacheCount > metadataCountLimit || metadataCacheBytes > metadataByteLimit {
      guard let oldest = cache.filter({ $0.value.2 }).min(by: { $0.value.1 < $1.value.1 }) else { break }
      removeMemoryBlock(oldest.key)
    }
    let bodyCountLimit = 192
    let bodyByteLimit = 12 * 1024 * 1024
    while bodyCacheCount > bodyCountLimit || bodyCacheBytes > bodyByteLimit {
      guard let oldest = cache.filter({ !$0.value.2 }).min(by: { $0.value.1 < $1.value.1 }) else { break }
      removeMemoryBlock(oldest.key)
    }
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let taskKey = ObjectIdentifier(dataTask)
    guard let job = tasks[taskKey], job.accepted else { return }
    guard Int64(job.buffer.count + data.count) <= job.length else { fail(job, BrightonRangeError(reason: "oversized_response")); return }
    if let attempt = attempts[taskKey] {
      attempt.row["bytesReceived"] = (attempt.row["bytesReceived"] as? Int ?? 0) + data.count
    }
    if !job.receivedThisAttempt {
      attempts[taskKey]?.row["firstBodyUptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000
      job.receivedThisAttempt = true
      job.owner.counters["transportFirstByteWaitMs", default: 0] += Int64((ProcessInfo.processInfo.systemUptime - job.startedAt) * 1000)
    }
    job.buffer.append(data)
    peakTransportBufferedBytes = max(peakTransportBufferedBytes, tasks.values.reduce(Int64(0)) { $0 + Int64($1.buffer.count) })
    job.owner.counters[job.purpose + "UpstreamBytes", default: 0] += Int64(data.count)
    if job.start == 0 {
      guard let valid = brightonMP4Prefix(job.buffer) else { return }
      guard valid else { fail(job, BrightonRangeError(reason: "invalid_mp4_prefix")); return }
      tick += 1; mp4Prefixes[job.source.cacheKey] = tick
      if mp4Prefixes.count > 512, let oldest = mp4Prefixes.min(by: { $0.value < $1.value }) {
        mp4Prefixes.removeValue(forKey: oldest.key)
      }
    }
    publishAvailable(job)
    for sub in Array(job.subscribers.values) { deliver(sub, from: job) }
    continueStartup(job)
    abandonIfUnused(job)
  }
  // One bounded record per HTTP attempt, including cancellation and retries.
  // Dates are converted to this process's uptime so they can be compared with
  // the exact target-frame receipt; parallel request durations are not summed.
  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    guard let attempt = attempts[ObjectIdentifier(task)] else { return }
    let wall = Date().timeIntervalSince1970 * 1000
    let uptime = ProcessInfo.processInfo.systemUptime * 1000
    attempt.row["transactions"] = metrics.transactionMetrics.prefix(4).map { transaction -> [String: Any] in
      var row: [String: Any] = ["reusedConnection": transaction.isReusedConnection,
        "proxyConnection": transaction.isProxyConnection,
        "protocolName": String((transaction.networkProtocolName ?? "unknown").prefix(24)),
        "fetchType": transaction.resourceFetchType.rawValue]
      func span(_ key: String, _ start: Date?, _ end: Date?) {
        if let start, let end { row[key] = max(0, end.timeIntervalSince(start) * 1000) }
      }
      span("dnsMs", transaction.domainLookupStartDate, transaction.domainLookupEndDate)
      // connectMs includes TLS when present. tlsMs is its subset, not additive.
      span("connectMs", transaction.connectStartDate, transaction.connectEndDate)
      span("tlsMs", transaction.secureConnectionStartDate, transaction.secureConnectionEndDate)
      span("requestToResponseMs", transaction.requestStartDate, transaction.responseStartDate)
      span("responseBodyMs", transaction.responseStartDate, transaction.responseEndDate)
      for (key, date) in [("requestUptimeMs", transaction.requestStartDate), ("responseUptimeMs", transaction.responseStartDate)] {
        if let date { row[key] = max(0, uptime + date.timeIntervalSince1970 * 1000 - wall) }
      }
      return row
    }
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let taskKey = ObjectIdentifier(task)
    if let attempt = attempts.removeValue(forKey: taskKey) {
      attempt.row["completedUptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000
      attempt.row["errorCode"] = abs((error as? URLError)?.code.rawValue ?? 0)
      if attempt.lease.transportRecords.count == 64 {
        attempt.lease.transportRecords.removeFirst(); attempt.lease.droppedTransportRecords += 1
      }
      attempt.lease.transportRecords.append(attempt.row)
    }
    guard let job = tasks.removeValue(forKey: taskKey) else { return }
    running -= 1
    if let error = error as? URLError { job.owner.counters["lastTransportError"] = Int64(abs(error.code.rawValue)) }
    if error == nil && job.accepted && Int64(job.buffer.count) == job.length &&
      (job.start != 0 || brightonMP4Prefix(job.buffer) == true) {
      publishAvailable(job)
      for sub in Array(job.subscribers.values) {
        remove(sub)
        sub.done(sub.cursor == sub.end ? nil : BrightonRangeError(reason: "range_incomplete"))
      }
    } else {
      let code = (error as? URLError)?.code
      if code == .timedOut && !job.accepted && !job.receivedThisAttempt {
        rotateSession(ifCurrent: session)
      }
      let transient = job.transientStatus || (error == nil && job.accepted) ||
        [URLError.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(where: { $0 == code })
      // Resume only validated bytes of the same representation. Cancelled or
      // permanently rejected jobs are detached, so a late callback cannot retry.
      if transient, job.retries < 2, Int64(job.buffer.count) < job.length, jobs[job.key] === job,
        !job.subscribers.isEmpty || !job.background.isEmpty {
        job.retries += 1; job.task = nil
        if job.start == 0 && brightonMP4Prefix(job.buffer) != true { job.buffer.removeAll(); job.published = 0 }
        job.owner.counters["transportRetries", default: 0] += 1
        job.retryAt = Date.timeIntervalSinceReferenceDate + Double(job.retries) * 0.1
        job.queuedAt = ProcessInfo.processInfo.systemUptime + Double(job.retries) * 0.1
        queue.asyncAfter(deadline: .now() + Double(job.retries) * 0.1) { self.schedule() }
        schedule(); return
      }
      for sub in Array(job.subscribers.values) { remove(sub); sub.done(BrightonRangeError(reason: "range_incomplete")) }
    }
    if jobs[job.key] === job { jobs.removeValue(forKey: job.key) }
    schedule()
  }
}
