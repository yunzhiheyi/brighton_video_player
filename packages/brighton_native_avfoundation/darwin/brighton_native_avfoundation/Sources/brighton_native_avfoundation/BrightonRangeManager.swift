import AVFoundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

@MainActor
final class BrightonRangeManager {
  private let store = BrightonRangeStore.shared
  private var leases: [String: BrightonRangeLease] = [:]
  private var prefetches: [String: BrightonRangePrefetch] = [:]
  private var closed = false
  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    do {
      guard !closed, let args = call.arguments as? [String: Any] else { throw BrightonRangeError(reason: "manager_closed") }
      switch call.method {
      case "configure":
        guard let maxStorageBytes = BrightonRangeDescriptor.integer(args["maxStorageBytes"]),
          maxStorageBytes >= 1024 * 1024, maxStorageBytes <= 2 * 1024 * 1024 * 1024 else {
          throw BrightonRangeError(reason: "invalid_budget")
        }
        BrightonRangeDiskCache.shared.configure(maxStorageBytes: Int(maxStorageBytes)) { code in
          DispatchQueue.main.async {
            if let code {
              result(FlutterError(code: code, message: "Cache configuration rejected", details: nil))
            } else {
              result(nil)
            }
          }
        }
      case "register":
        guard leases.count < 32 else { throw BrightonRangeError(reason: "lease_budget") }
        let descriptor = try BrightonRangeDescriptor.parse(args)
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() +
          UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
        let lease = BrightonRangeLease(token: token, source: descriptor, selectedStartup: args["selectedStartup"] as? Bool == true)
        try lease.access.check()
        leases[token] = lease
        result("brighton-ios-range://\(token)/media.mp4")
      case "release":
        let token = try token(args)
        if let lease = leases.removeValue(forKey: token) { store.cancelLease(lease) }
        for (key, task) in prefetches where key.hasPrefix(token + ":") { task.cancel() }
        result(nil)
      case "stats":
        let lease = try lease(args)
        store.snapshot(lease) { value in DispatchQueue.main.async {
          if let value { result(value) } else { result(FlutterError(code: "source_unavailable", message: "Source unavailable", details: nil)) }
        } }
      case "prefetch":
        let lease = try lease(args)
        guard prefetches.count < 3, let jobID = args["jobId"] as? String,
          jobID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
          let offset = BrightonRangeDescriptor.integer(args["offset"]),
          let length = BrightonRangeDescriptor.integer(args["length"]), length > 0, length <= 256 * 1024,
          offset <= lease.descriptor.length - length, offset % 65536 == 0,
          length % 65536 == 0 || offset + length == lease.descriptor.length else { throw BrightonRangeError(reason: "prefetch_budget") }
        let key = lease.token + ":" + jobID
        let metadata = args["includeMetadata"] as? Bool == true
        guard !metadata || (offset == 0 && length == min(256 * 1024, lease.descriptor.length)) else { throw BrightonRangeError(reason: "prefetch_budget") }
        guard prefetches[key] == nil else { throw BrightonRangeError(reason: "duplicate_job") }
        let task = BrightonRangePrefetch(lease: lease, offset: offset, length: length, includeMetadata: metadata) { [weak self] outcome in
          DispatchQueue.main.async {
            self?.prefetches.removeValue(forKey: key)
            result(["outcome": outcome])
          }
        }
        prefetches[key] = task; task.start()
      case "cancel":
        let key = try token(args) + ":" + (args["jobId"] as? String ?? "")
        prefetches[key]?.cancel(); result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    } catch { result(FlutterError(code: (error as? BrightonRangeError)?.reason ?? "range_unavailable", message: "Range request rejected", details: nil)) }
  }
  private func token(_ args: [String: Any]) throws -> String {
    guard let token = args["token"] as? String, token.range(of: "^[0-9a-f]{48}$", options: .regularExpression) != nil else {
      throw BrightonRangeError(reason: "invalid_source")
    }
    return token
  }
  private func lease(_ args: [String: Any]) throws -> BrightonRangeLease {
    guard let lease = leases[try token(args)] else { throw BrightonRangeError(reason: "source_revoked") }
    try lease.access.check(); return lease
  }
  func asset(uri: String) throws -> (AVURLAsset, BrightonAssetLoader) {
    guard let url = URL(string: uri), let token = url.host,
      uri == "brighton-ios-range://\(token)/media.mp4", let lease = leases[token] else {
      throw BrightonRangeError(reason: "source_revoked")
    }
    // Existing expired sources report through the loading request, allowing
    // the creation ID to be returned and video_player disposal to finish.
    let loader = BrightonAssetLoader(lease: lease)
    let asset = AVURLAsset(url: url)
    asset.resourceLoader.setDelegate(loader, queue: store.queue)
    return (asset, loader)
  }
  func close() {
    closed = true
    for lease in leases.values { store.cancelLease(lease) }
    leases.removeAll()
    for task in prefetches.values { task.cancel() }
  }
}
