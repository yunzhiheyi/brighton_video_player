import Foundation

@main struct IOSRangePolicyChecks {
  static func main() throws {
    var groups = 0
    func check(_ name: String, _ body: () throws -> Void) rethrows { try body(); groups += 1; print("PASS ios range: \(name)") }
    func rejected(_ body: () throws -> Void) { do { try body(); fatalError("expected rejection") } catch {} }
    func args() -> [String: Any] { ["resourceDigest": String(repeating: "a", count: 64),
      "url": "https://cdn.example/a.mp4?signature=secret", "etag": "\"v1\"", "length": 1000, "headers": ["authorization": "private"]] }
    let source = try BrightonRangeDescriptor.parse(args())
    try check("identity, version and signed-address separation") {
      var next = args(); next["url"] = "https://other.example/a.mp4?signature=renewed"
      let renewed = try BrightonRangeDescriptor.parse(next)
      precondition(source.cacheKey == renewed.cacheKey && source.fingerprint != renewed.fingerprint)
      next["etag"] = "\"v2\""
      let changedKey = try BrightonRangeDescriptor.parse(next).cacheKey
      precondition(source.cacheKey != changedKey)
      next = args(); next["resourceDigest"] = String(repeating: "b", count: 64)
      let scopeKey = try BrightonRangeDescriptor.parse(next).cacheKey
      precondition(source.cacheKey != scopeKey)
      precondition(!source.cacheKey.contains("secret") && !source.cacheKey.contains("private"))
    }
    check("invalid descriptor and controlled headers") {
      for (key, value) in [("length", 0 as Any), ("length", true), ("length", 1.2), ("etag", "W/\"v1\""),
        ("url", "file:///tmp/a"), ("url", "https://u:p@cdn.example/a"), ("headers", ["Range": "bytes=0-1"]),
        ("headers", ["x-a": "a\r\nb"]), ("headers", ["X-A": "a", "x-a": "b"])] {
        var bad = args(); bad[key] = value; rejected { _ = try BrightonRangeDescriptor.parse(bad) }
      }
    }
    try check("access, URL expiry and revocation") {
      var value = args(); value["requestExpiresAtMs"] = 100; value["accessExpiresAtMs"] = 200
      let access = BrightonRangeAccess(try BrightonRangeDescriptor.parse(value))
      try access.check(now: 150)
      rejected { try access.check(network: true, now: 100) }
      rejected { try access.check(now: 200) }
      access.revoke(); rejected { try access.check(now: 0) }
    }
    try check("current offset, bounded EOF and all-to-end") {
      let window = try BrightonLoadingWindow(offset: 100, current: 120, length: 100, allToEnd: false, total: 1000)
      precondition(window.start == 120 && window.end == 200)
      let tail = try BrightonLoadingWindow(offset: 900, current: 900, length: Int.max, allToEnd: true, total: 1000)
      precondition(tail.end == 1000)
      let finite = try BrightonLoadingWindow(offset: 900, current: 950, length: Int.max, allToEnd: false, total: 1000)
      precondition(finite.start == 950 && finite.end == 1000)
      rejected { _ = try BrightonLoadingWindow(offset: -1, current: 0, length: 2, allToEnd: false, total: 1000) }
      rejected { _ = try BrightonLoadingWindow(offset: 100, current: 300, length: 100, allToEnd: false, total: 1000) }
    }
    try check("validated 206 before consumption") {
      let fields = ["ETag": "\"v1\"", "Content-Length": "100", "Content-Range": "bytes 100-199/1000", "Content-Type": "video/mp4"]
      try brightonValidateResponse(HTTPURLResponse(url: source.url, statusCode: 206, httpVersion: nil, headerFields: fields)!, source: source, start: 100, length: 100)
      for (key, value) in [("ETag", "\"v2\""), ("Content-Range", "bytes 0-99/1000"), ("Content-Range", "bytes 100-199/1001"),
        ("Content-Length", "99"), ("Content-Encoding", "gzip"), ("Content-Type", "text/html")] {
        var invalid = fields; invalid[key] = value
        rejected { try brightonValidateResponse(HTTPURLResponse(url: source.url, statusCode: 206, httpVersion: nil, headerFields: invalid)!, source: source, start: 100, length: 100) }
      }
    }
    try check("complete 200 never placed at a nonzero offset") {
      let fields = ["ETag": "\"v1\"", "Content-Length": "1000", "Content-Type": "video/mp4"]
      let response = HTTPURLResponse(url: source.url, statusCode: 200, httpVersion: nil, headerFields: fields)!
      try brightonValidateResponse(response, source: source, start: 0, length: 1000)
      rejected { try brightonValidateResponse(response, source: source, start: 100, length: 100) }
    }
    try check("gateway text ranges require exact identity and observed MP4 prefix") {
      let fields = ["ETag": "\"v1\"", "Content-Length": "100", "Content-Range": "bytes 100-199/1000", "Content-Type": "text/plain; charset=utf-8"]
      let response = HTTPURLResponse(url: source.url, statusCode: 206, httpVersion: nil, headerFields: fields)!
      rejected { try brightonValidateResponse(response, source: source, start: 100, length: 100) }
      try brightonValidateResponse(response, source: source, start: 100, length: 100, validatedMP4Prefix: true)
      for (key, value) in [("ETag", "\"v2\""), ("Content-Range", "bytes 0-99/1000"), ("Content-Length", "99"), ("Content-Type", "text/html"), ("Content-Encoding", "gzip")] {
        var invalid = fields; invalid[key] = value
        rejected { try brightonValidateResponse(HTTPURLResponse(url: source.url, statusCode: 206, httpVersion: nil, headerFields: invalid)!, source: source, start: 100, length: 100, validatedMP4Prefix: true) }
      }
      var zero = fields; zero["Content-Range"] = "bytes 0-99/1000"
      rejected { try brightonValidateResponse(HTTPURLResponse(url: source.url, statusCode: 206, httpVersion: nil, headerFields: zero)!, source: source, start: 0, length: 100, validatedMP4Prefix: true) }
    }
    check("MP4 prefix proof waits for complete ftyp and rejects foreign bytes") {
      let prefix = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(repeating: 0, count: 4) + Data("isommp42".utf8)
      precondition(brightonMP4Prefix(prefix.prefix(7)) == nil)
      precondition(brightonMP4Prefix(prefix.prefix(16)) == nil)
      precondition(brightonMP4Prefix(prefix) == true)
      precondition(brightonMP4Prefix(Data("<html>not a video</html>".utf8)) == false)
      precondition(brightonMP4Prefix(Data([0, 0, 0, 12]) + Data("ftypisom".utf8)) == false)
    }
    check("preroll old completion and stale cancel fencing") {
      let fence = BrightonPrerollFence()
      let first = fence.begin(ticket: 1)!
      let second = fence.begin(ticket: 2)!
      precondition(!fence.accepts(ticket: 1, revision: first))
      precondition(!fence.invalidate(through: 1))
      precondition(fence.accepts(ticket: 2, revision: second))
      precondition(fence.begin(ticket: 1) == nil)
    }
    check("preroll seek/background/disposal invalidation") {
      let fence = BrightonPrerollFence()
      let revision = fence.begin(ticket: 1)!
      _ = fence.invalidate()
      precondition(!fence.accepts(ticket: 1, revision: revision))
      precondition(fence.begin(ticket: 1) == nil)
      let next = fence.begin(ticket: 3)!
      _ = fence.invalidate(through: 3)
      precondition(!fence.accepts(ticket: 3, revision: next))
    }
    check("bounded MP4 metadata discovery skips mdat and recognizes faststart") {
      let ftyp = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(repeating: 0, count: 4) + Data("isommp42".utf8)
      func box(_ size: UInt32, _ kind: String) -> Data {
        var size = size.bigEndian
        return withUnsafeBytes(of: &size) { Data($0) } + Data(kind.utf8)
      }
      let head = ftyp + box(1024 * 1024, "mdat") + Data(repeating: 0, count: 256 * 1024 - 32)
      let window = brightonMP4MetadataWindow(head, total: 2 * 1024 * 1024)!
      precondition(window.offset == 1024 * 1024 && window.length == 256 * 1024)
      let fast = ftyp + box(32, "moov") + Data(repeating: 0, count: 24)
      precondition(brightonMP4MetadataWindow(fast, total: 1024 * 1024) == nil)
      let truncated = ftyp + box(UInt32.max, "mdat")
      precondition(brightonMP4MetadataWindow(truncated, total: 1024 * 1024) == nil)
      let largeMoov = ftyp + box(512 * 1024, "moov") + Data(repeating: 0, count: 256 * 1024 - 32)
      precondition(brightonMP4MetadataWindow(largeMoov, total: 1024 * 1024)?.offset == 256 * 1024)
    }
    check("selected startup window stays within one aligned bounded read") {
      precondition(brightonStartupPlaybackWindowBytes(length: 9535538, durationMs: 2204) == 4 * 1024 * 1024)
      precondition(brightonStartupPlaybackWindowBytes(length: 16 * 1024 * 1024, durationMs: 160000) == 1024 * 1024)
      precondition(brightonStartupPlaybackWindowBytes(length: 9535538, durationMs: 0) == 1024 * 1024)
    }
    print("IOS_RANGE_POLICY_GROUPS=\(groups)")
  }
}
