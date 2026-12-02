import Foundation

@main struct IOSDiskCacheChecks {
  static func main() throws {
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let mode = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "checks"
    func source(_ digest: String = "a", etag: String = "v1", length: Int64 = 131072) -> BrightonRangeDescriptor {
      BrightonRangeDescriptor(digest: String(repeating: digest, count: 64), url: URL(string: "https://cdn.example/a?private=secret")!,
        etag: "\"\(etag)\"", length: length, headers: ["authorization": "secret"], requestExpiry: nil, accessExpiry: nil)
    }
    let prefix = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(repeating: 0, count: 4) + Data("isommp42".utf8)
    let bytes = prefix + Data(repeating: 37, count: 65536 - prefix.count)
    func read(_ cache: BrightonRangeDiskCache, _ descriptor: BrightonRangeDescriptor? = nil, _ offset: Int64 = 0) -> Data? {
      let sem = DispatchSemaphore(value: 0); var result: Data?
      cache.read(descriptor ?? source(), offset: offset) { result = $0; sem.signal() }
      precondition(sem.wait(timeout: .now() + 10) == .success); return result
    }
    func flush(_ cache: BrightonRangeDiskCache) -> Int {
      let sem = DispatchSemaphore(value: 0); var bytes = 0
      cache.snapshot(source()) { _, total in bytes = total; sem.signal() }
      precondition(sem.wait(timeout: .now() + 10) == .success); return bytes
    }
    if mode == "seed" {
      let cache = BrightonRangeDiskCache(directory: directory)
      cache.store(bytes, source: source(), offset: 0, metadata: true)
      precondition(flush(cache) > 65536)
      print("PASS disk: first process persisted a complete fragment"); return
    }
    if mode == "restore" {
      precondition(read(BrightonRangeDiskCache(directory: directory)) == bytes)
      print("PASS disk: second process restored identical bytes"); return
    }
    let cache = BrightonRangeDiskCache(directory: directory)
    precondition(read(cache) == bytes)
    precondition(read(cache, source("b")) == nil && read(cache, source(etag: "v2")) == nil && read(cache, source(length: 196608)) == nil)
    print("PASS disk: tenant/scope digest, validator and length isolate content")
    // No URL, credential or capability is serialized into the cache envelope.
    let dir = directory.appendingPathComponent("startup")
    let file = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first!
    let original = try Data(contentsOf: file)
    precondition(original.range(of: Data("secret".utf8)) == nil && original.range(of: Data("cdn.example".utf8)) == nil)
    var corrupt = original; corrupt[corrupt.count - 1] ^= 0xff; try corrupt.write(to: file)
    precondition(read(cache) == nil)
    cache.store(bytes, source: source(), offset: 0, metadata: true); _ = flush(cache)
    precondition(read(cache) == bytes)
    print("PASS disk: checksum corruption becomes a miss and can be repaired")
    cache.store(Data(bytes.prefix(100)), source: source("c"), offset: 0, metadata: true); _ = flush(cache)
    precondition(read(cache, source("c")) == nil)
    let invalidOffset = dir.appendingPathComponent(file.lastPathComponent.replacingOccurrences(of: ".0.block", with: ".131072.block"))
    try FileManager.default.copyItem(at: file, to: invalidOffset)
    let reopened = BrightonRangeDiskCache(directory: directory)
    let indexed = DispatchSemaphore(value: 0); var outside = false
    reopened.snapshot(source()) { offsets, _ in outside = offsets.contains(131072); indexed.signal() }
    precondition(indexed.wait(timeout: .now() + 10) == .success && !outside)
    print("PASS disk: partial fragments are never published")
    let bounded = BrightonRangeDiskCache(directory: directory.appendingPathComponent("bounded"), metadataLimit: 70000, bodyLimit: 70000)
    bounded.store(bytes, source: source(), offset: 0, metadata: true); _ = flush(bounded)
    bounded.store(bytes, source: source("b"), offset: 0, metadata: true); _ = flush(bounded)
    bounded.store(Data(repeating: 11, count: 65536), source: source(), offset: 65536, metadata: false); _ = flush(bounded)
    precondition(read(bounded) == nil && read(bounded, source("b")) == bytes && read(bounded, source(), 65536) != nil)
    precondition(flush(bounded) <= 140000)
    print("PASS disk: independent metadata/body budgets evict old entries")
    let purgeURL = directory.appendingPathComponent("purged")
    let purged = BrightonRangeDiskCache(directory: purgeURL)
    purged.store(bytes, source: source(), offset: 0, metadata: true); _ = flush(purged)
    try FileManager.default.removeItem(at: purgeURL)
    precondition(read(purged) == nil)
    purged.store(bytes, source: source(), offset: 0, metadata: true); _ = flush(purged)
    precondition(read(purged) == bytes)
    print("PASS disk: a live process resumes caching after its directory is purged")
    let io = DispatchQueue(label: "test.disk.priority")
    io.suspend()
    let priority = BrightonRangeDiskCache(directory: directory.appendingPathComponent("priority"), ioQueue: io)
    let large = source("f", length: 3 * 1024 * 1024)
    for index in 1...32 { priority.store(bytes, source: large, offset: Int64(index * 65536), metadata: false) }
    let readDone = DispatchSemaphore(value: 0); var early: Data?
    priority.read(large, offset: 32 * 65536) { early = $0; readDone.signal() }
    io.resume()
    precondition(readDone.wait(timeout: .now() + 10) == .success && early == nil)
    _ = flush(priority)
    precondition(read(priority, large, 32 * 65536) == bytes)
    print("PASS disk: selected reads overtake pending optional writes; diagnostics still flush")
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    for url in files { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: url.path) }
    precondition(read(BrightonRangeDiskCache(directory: directory, maxAge: 10)) == nil)
    let unusable = directory.appendingPathComponent("not-a-directory")
    try Data([1]).write(to: unusable)
    let unavailable = BrightonRangeDiskCache(directory: unusable)
    unavailable.store(bytes, source: source(), offset: 0, metadata: true)
    precondition(flush(unavailable) == 0 && read(unavailable) == nil)
    print("PASS disk: expired or unavailable storage falls back to a miss")

    func configureSync(_ cache: BrightonRangeDiskCache, _ maxStorageBytes: Int) -> String? {
      let sem = DispatchSemaphore(value: 0); var result: String?
      cache.configure(maxStorageBytes: maxStorageBytes) { result = $0; sem.signal() }
      precondition(sem.wait(timeout: .now() + 5) == .success)
      return result
    }
    let cfgCache = BrightonRangeDiskCache(directory: directory.appendingPathComponent("configured"))
    for bad in [0, 1024 * 1024 - 1, 2 * 1024 * 1024 * 1024 + 1] {
      precondition(configureSync(cfgCache, bad) == "invalid_budget")
    }
    precondition(configureSync(cfgCache, 1 * 1024 * 1024) == nil)
    for i in 1...5 {
      cfgCache.store(bytes, source: source("\(i)"), offset: 0, metadata: true)
    }
    let configuredBytes = flush(cfgCache)
    precondition(configuredBytes <= 256 * 1024)
    precondition(read(cfgCache, source("1")) == nil && read(cfgCache, source("5")) == bytes)
    precondition(configureSync(cfgCache, 1 * 1024 * 1024) == nil)
    precondition(configureSync(cfgCache, 2 * 1024 * 1024) == "cache_already_initialized")
    print("PASS disk: budget configuration validates bounds, enforces resized limit, and freezes after load")

    var policy = BrightonFeedBufferPolicy()
    precondition(!policy.update(aheadMs: 2500, remainingMs: 30000, permitted: true))
    precondition(policy.update(aheadMs: 5000, remainingMs: 30000, permitted: true))
    precondition(policy.update(aheadMs: 2500, remainingMs: 30000, permitted: true))
    precondition(!policy.update(aheadMs: 1499, remainingMs: 30000, permitted: true))
    precondition(!policy.update(aheadMs: 2500, remainingMs: 30000, permitted: true))
    precondition(policy.update(aheadMs: 5000, remainingMs: 30000, permitted: true))
    precondition(!policy.update(aheadMs: 8000, remainingMs: 30000, permitted: false))
    precondition(policy.update(aheadMs: 750, remainingMs: 800, permitted: true))
    precondition(!policy.update(aheadMs: .nan, remainingMs: 800, permitted: true))
    precondition(brightonCanSkipInitialSeek(firstPreparation: true, currentMs: 0, target: 0))
    precondition(!brightonCanSkipInitialSeek(firstPreparation: false, currentMs: 0, target: 0))
    precondition(!brightonCanSkipInitialSeek(firstPreparation: true, currentMs: .nan, target: 0))
    precondition(!brightonCanSkipInitialSeek(firstPreparation: true, currentMs: 20, target: 0))
    precondition(!brightonCanSkipInitialSeek(firstPreparation: true, currentMs: 0, target: 250))
    print("PASS buffer: high/low hysteresis, revocation and short-clip EOF")
  }
}
