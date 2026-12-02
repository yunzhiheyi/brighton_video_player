import AVFoundation
import UniformTypeIdentifiers

/// Retained by the player for the asset's lifetime. Delegate calls run on store.queue.
final class BrightonAssetLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
  let lease: BrightonRangeLease
  private let store = BrightonRangeStore.shared
  private var closed = false
  @MainActor private(set) var supplyEnabled = true
  private var supplying = true
  private var supplyRevision: Int64 = 0
  private var pending: [ObjectIdentifier: Request] = [:]
  private final class Request {
    let loading: AVAssetResourceLoadingRequest
    let start: Int64, end: Int64
    var cursor: Int64
    var subscription: UUID?
    init(_ loading: AVAssetResourceLoadingRequest, _ window: BrightonLoadingWindow) {
      self.loading = loading; start = window.start; cursor = window.start; end = window.end
    }
  }
  init(lease: BrightonRangeLease) { self.lease = lease }
  var authorized: Bool { (try? lease.access.check()) != nil }
  @MainActor func primeStartup(durationMs: Int64) {
    if supplyEnabled { store.primeStartup(lease, durationMs: durationMs) }
  }
  func disarmStartup() { store.disarmStartup(lease) }

  /// Park an idle decoder without finishing AV loading requests or losing its
  /// cursor. The current selection can then use both transport connections.
  @MainActor func setSupplyEnabled(_ enabled: Bool) {
    guard supplyEnabled != enabled else { return }
    supplyEnabled = enabled
    store.queue.async {
      guard !self.closed else { return }
      self.supplying = enabled; self.supplyRevision += 1
      for state in Array(self.pending.values) {
        if let id = state.subscription { self.store.cancel(id) }
        state.subscription = nil
      }
      if enabled {
        for state in Array(self.pending.values) { self.pump(state) }
      } else {
        self.store.parkPlayback(self.lease)
      }
    }
  }

  func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
    do {
      guard !closed, pending.count < 8 else { throw BrightonRangeError(reason: "loader_closed_or_busy") }
      try lease.access.check()
      if let info = request.contentInformationRequest {
        info.contentType = UTType.mpeg4Movie.identifier
        info.contentLength = lease.descriptor.length
        info.isByteRangeAccessSupported = true
      }
      guard let data = request.dataRequest else { request.finishLoading(); return true }
      let window = try BrightonLoadingWindow(offset: data.requestedOffset, current: data.currentOffset,
        length: data.requestedLength, allToEnd: data.requestsAllDataToEndOfResource, total: lease.descriptor.length)
      let state = Request(request, window)
      pending[ObjectIdentifier(request)] = state
      lease.counters["loadingRequests", default: 0] += 1
      pump(state)
    } catch { request.finishLoading(with: error) }
    return true
  }
  private func pump(_ state: Request) {
    guard pending[ObjectIdentifier(state.loading)] === state, !closed, supplying, !state.loading.isCancelled else { return }
    if state.cursor == state.end { finish(state, error: nil); return }
    let revision = supplyRevision
    state.subscription = store.read(lease, offset: state.cursor, end: state.end, purpose: "playback", data: { [weak self, weak state] data in
      guard let self, let state, self.pending[ObjectIdentifier(state.loading)] === state,
        !self.closed, self.supplying, self.supplyRevision == revision, !state.loading.isCancelled else { return }
      do {
        try self.lease.access.check()
        guard let request = state.loading.dataRequest,
          max(request.requestedOffset, request.currentOffset) == state.cursor,
          Int64(data.count) <= state.end - state.cursor else { throw BrightonRangeError(reason: "loading_offset_mismatch") }
        request.respond(with: data)
        state.cursor += Int64(data.count)
        guard request.currentOffset == state.cursor else { throw BrightonRangeError(reason: "loading_offset_mismatch") }
        self.lease.counters["providedBytes", default: 0] += Int64(data.count)
      } catch { self.finish(state, error: error) }
    }, done: { [weak self, weak state] error in
      guard let self, let state, self.pending[ObjectIdentifier(state.loading)] === state,
        self.supplying, self.supplyRevision == revision else { return }
      state.subscription = nil
      if let error { self.finish(state, error: error) } else { self.pump(state) }
    })
  }
  private func record(_ state: Request, status: String, error: Error? = nil) {
    var row: [String: Any] = ["startOffset": state.start, "endOffset": state.end,
      "respondedBytes": state.cursor - state.start, "status": status]
    if let error { row["failureReason"] = (error as? BrightonRangeError)?.reason ?? "transport_failed" }
    lease.records.append(row)
    if lease.records.count > 64 { lease.records.removeFirst(); lease.droppedRecords += 1 }
  }
  private func finish(_ state: Request, error: Error?) {
    guard pending.removeValue(forKey: ObjectIdentifier(state.loading)) != nil else { return }
    if let id = state.subscription { store.cancel(id) }
    if state.loading.isCancelled {
      lease.counters["cancelledRequests", default: 0] += 1
      record(state, status: "cancelled")
      return
    }
    if let error { record(state, status: "failed", error: error); state.loading.finishLoading(with: error) }
    else if state.cursor == state.end { record(state, status: "completed"); state.loading.finishLoading() }
    else { record(state, status: "failed"); state.loading.finishLoading(with: BrightonRangeError(reason: "range_incomplete")) }
  }
  func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
    guard let state = pending.removeValue(forKey: ObjectIdentifier(loadingRequest)) else { return }
    if let id = state.subscription { store.cancel(id) }
    lease.counters["cancelledRequests", default: 0] += 1
    record(state, status: "cancelled")
  }
  func close() {
    store.queue.async {
      self.closed = true
      for state in Array(self.pending.values) { self.finish(state, error: BrightonRangeError(reason: "loader_disposed")) }
    }
  }
}

final class BrightonRangePrefetch: @unchecked Sendable {
  private let store = BrightonRangeStore.shared
  private let lease: BrightonRangeLease
  private var cursor: Int64
  private var end: Int64
  private let includeMetadata: Bool
  private var head = Data()
  private var metadataPlanned = false
  private var subscription: UUID?
  private var finished = false
  private let completion: (String) -> Void
  init(lease: BrightonRangeLease, offset: Int64, length: Int64, includeMetadata: Bool = false, completion: @escaping (String) -> Void) {
    self.lease = lease; cursor = offset; end = offset + length; self.includeMetadata = includeMetadata; self.completion = completion
  }
  func start() { store.queue.async { self.pump() } }
  private func pump() {
    guard !finished else { return }
    do { try lease.access.check() } catch { finish("source_revoked"); return }
    if cursor == end {
      if includeMetadata && !metadataPlanned {
        metadataPlanned = true
        if let window = brightonMP4MetadataWindow(head, total: lease.descriptor.length) {
          cursor = window.offset; end = window.offset + window.length
          pump(); return
        }
      }
      finish("completed"); return
    }
    subscription = store.read(lease, offset: cursor, end: end, purpose: "prefetch", data: { [weak self] data in
      guard let self, !self.finished else { return }
      if self.includeMetadata && !self.metadataPlanned { self.head.append(data) }
      self.cursor += Int64(data.count)
    }, done: { [weak self] error in
      guard let self, !self.finished else { return }
      self.subscription = nil
      if error != nil { self.finish("range_failed") } else { self.pump() }
    })
  }
  private func finish(_ outcome: String) {
    guard !finished else { return }
    finished = true
    if let id = subscription { store.cancel(id) }
    completion(outcome)
  }
  func cancel() { store.queue.async { self.finish("cancelled") } }
}
