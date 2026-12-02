import Foundation

/// Complete validated fragments only. File I/O never runs on the transport or
/// main queue. Cache failure is a miss; the current lease still authorizes reads.
final class BrightonRangeDiskCache: @unchecked Sendable {
  static let shared = BrightonRangeDiskCache()
  private let queue: DispatchQueue
  private let root: URL?
  private var metadataLimit: Int, bodyLimit: Int
  private let maxAge: TimeInterval
  private let pendingLock = NSLock()
  private var pending = 0
  private var submitted: Int64 = 0, completed: Int64 = 0
  private var pumping = false
  private var writes: [() -> Void] = []
  private var loaded = false
  private struct Entry {
    let url: URL, identity: String, offset: Int64, bytes: Int, metadata: Bool
    var touched: TimeInterval
    var lastFileTouch: TimeInterval = 0
  }
  private struct Header: Codable {
    let version: Int, identity: String, offset: Int64, count: Int, checksum: String
  }
  private var entries: [String: Entry] = [:]

  init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
    .appendingPathComponent("BrightonRangeCache/v1", isDirectory: true),
    metadataLimit: Int = 64 * 1024 * 1024, bodyLimit: Int = 192 * 1024 * 1024,
    maxAge: TimeInterval = 7 * 24 * 3600,
    ioQueue: DispatchQueue = DispatchQueue(label: "brighton.ios.range.disk", qos: .userInitiated)) {
    queue = ioQueue; root = directory; self.metadataLimit = metadataLimit; self.bodyLimit = bodyLimit; self.maxAge = maxAge
  }
  func configure(maxStorageBytes: Int, completion: @escaping (String?) -> Void) {
    guard maxStorageBytes >= 1024 * 1024, maxStorageBytes <= 2 * 1024 * 1024 * 1024 else {
      completion("invalid_budget")
      return
    }
    let nextMetadata = max(65536, maxStorageBytes / 4)
    let nextBody = maxStorageBytes - nextMetadata
    queue.async {
      if self.loaded {
        completion(self.metadataLimit == nextMetadata && self.bodyLimit == nextBody ? nil : "cache_already_initialized")
        return
      }
      self.metadataLimit = nextMetadata
      self.bodyLimit = nextBody
      completion(nil)
    }
  }
  private func identity(_ source: BrightonRangeDescriptor) -> String {
    BrightonRangeDescriptor.hash(Data(source.cacheKey.utf8))
  }
  private func key(_ identity: String, _ offset: Int64) -> String { "\(identity).\(offset).block" }
  private func remove(_ name: String) {
    if let entry = entries.removeValue(forKey: name) { try? FileManager.default.removeItem(at: entry.url) }
  }
  private func load() {
    guard !loaded else { return }; loaded = true
    guard let root else { return }
    for metadata in [true, false] {
      let dir = root.appendingPathComponent(metadata ? "startup" : "body", isDirectory: true)
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      var directory = dir
      var values = URLResourceValues(); values.isExcludedFromBackup = true
      try? directory.setResourceValues(values)
      let files = (try? FileManager.default.contentsOfDirectory(at: dir,
        includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey], options: [])) ?? []
      for url in files {
        let parts = url.lastPathComponent.split(separator: ".")
        guard parts.count == 3, parts[2] == "block", parts[0].count == 64,
          parts[0].allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
          let offset = Int64(parts[1]), offset >= 0, offset % 65536 == 0,
          let value = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
          value.isRegularFile == true, let bytes = value.fileSize, bytes > 4, bytes <= 65536 + 1024,
          let date = value.contentModificationDate, Date().timeIntervalSince(date) < maxAge else {
          try? FileManager.default.removeItem(at: url); continue
        }
        entries[url.lastPathComponent] = Entry(url: url, identity: String(parts[0]), offset: offset,
          bytes: bytes, metadata: metadata, touched: date.timeIntervalSince1970)
      }
    }
    trim()
  }
  private func trim() {
    let now = Date().timeIntervalSince1970
    for (name, entry) in entries where now - entry.touched >= maxAge { remove(name) }
    for metadata in [true, false] {
      let tier = entries.filter { $0.value.metadata == metadata }.sorted { $0.value.touched < $1.value.touched }
      let limit = metadata ? metadataLimit : bodyLimit
      var bytes = tier.reduce(0) { $0 + $1.value.bytes }, count = tier.count
      let countLimit = max(metadata ? 1024 : 3072, (limit + 65535) / 65536)
      for (name, entry) in tier where bytes > limit || count > countLimit {
        remove(name); bytes -= entry.bytes; count -= 1
      }
    }
  }
  func read(_ source: BrightonRangeDescriptor, offset: Int64, completion: @escaping (Data?) -> Void) {
    queue.async {
      self.load()
      let identity = self.identity(source), name = self.key(self.identity(source), offset)
      guard var entry = self.entries[name] else { completion(nil); return }
      do {
        guard Date().timeIntervalSince1970 - entry.touched < self.maxAge else { throw BrightonRangeError(reason: "disk_expired") }
        let size = try entry.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size == entry.bytes, size <= 65536 + 1024 else { throw BrightonRangeError(reason: "disk_size") }
        let file = try Data(contentsOf: entry.url)
        let length = file.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= 1020, 4 + length < file.count else { throw BrightonRangeError(reason: "disk_header") }
        let header = try JSONDecoder().decode(Header.self, from: file.subdata(in: 4..<4 + length))
        let data = file.subdata(in: 4 + length..<file.count)
        guard header.version == 1, header.identity == identity, header.offset == offset,
          header.count == data.count, Int64(data.count) == min(65536, source.length - offset),
          header.checksum == BrightonRangeDescriptor.hash(data),
          offset != 0 || brightonMP4Prefix(data) == true else { throw BrightonRangeError(reason: "disk_integrity") }
        let now = Date().timeIntervalSince1970
        if now - entry.lastFileTouch > 30 {
          try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: entry.url.path)
          entry.lastFileTouch = now
        }
        entry.touched = now; self.entries[name] = entry
        completion(data)
      } catch { self.remove(name); completion(nil) }
    }
  }
  func store(_ data: Data, source: BrightonRangeDescriptor, offset: Int64, metadata: Bool) {
    guard offset >= 0, offset % 65536 == 0, offset < source.length,
      Int64(data.count) == min(65536, source.length - offset),
      offset != 0 || brightonMP4Prefix(data) == true else { return }
    // Bound captured write buffers even when storage is slow. Optional writes
    // may be skipped; playback never waits for disk capacity or a flush.
    let write = {
      self.load()
      guard let root = self.root else { return }
      do {
        if let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
          free < 64 * 1024 * 1024 { return }
        let identity = self.identity(source), name = self.key(self.identity(source), offset)
        let header = try JSONEncoder().encode(Header(version: 1, identity: identity, offset: offset,
          count: data.count, checksum: BrightonRangeDescriptor.hash(data)))
        guard header.count <= 1020 else { return }
        var length = UInt32(header.count).bigEndian
        var file = withUnsafeBytes(of: &length) { Data($0) }; file.append(header); file.append(data)
        let url = root.appendingPathComponent(metadata ? "startup" : "body").appendingPathComponent(name)
        // Caches can be purged while this process is alive. A later write must
        // recreate its own directory rather than disabling persistence forever.
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try file.write(to: url, options: .atomic)
        self.entries[name] = Entry(url: url, identity: identity, offset: offset, bytes: file.count,
          metadata: metadata, touched: Date().timeIntervalSince1970)
        self.trim()
      } catch { /* Cache writes cannot fail a media request. */ }
    }
    pendingLock.lock()
    guard pending < 32 else { pendingLock.unlock(); return }
    pending += 1; submitted += 1; writes.append(write)
    let start = !pumping; pumping = true
    pendingLock.unlock()
    if start { queue.async { self.writeNext() } }
  }
  private func writeNext() {
    pendingLock.lock(); let write = writes.removeFirst(); pendingLock.unlock()
    write()
    pendingLock.lock(); pending -= 1; completed += 1
    let more = !writes.isEmpty
    if !more { pumping = false }
    pendingLock.unlock()
    // Enqueue only one optional write at a time. A selected cache read can
    // overtake the remaining backlog instead of waiting for 32 old fragments.
    if more { queue.async { self.writeNext() } }
  }
  /// Also acts as a bounded write-queue barrier for diagnostics/restart checks.
  func snapshot(_ source: BrightonRangeDescriptor, completion: @escaping (Set<Int64>, Int) -> Void) {
    pendingLock.lock(); let through = submitted; pendingLock.unlock()
    queue.async { self.snapshotReady(source, through: through, completion: completion) }
  }
  private func snapshotReady(_ source: BrightonRangeDescriptor, through: Int64, completion: @escaping (Set<Int64>, Int) -> Void) {
    pendingLock.lock(); let busy = completed < through; pendingLock.unlock()
    if busy { queue.async { self.snapshotReady(source, through: through, completion: completion) }; return }
    load(); trim()
    let identity = identity(source)
    completion(Set(entries.values.filter { $0.identity == identity && $0.offset < source.length }.map { $0.offset }),
      entries.values.reduce(0) { $0 + $1.bytes })
  }
}
