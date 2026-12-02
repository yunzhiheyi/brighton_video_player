import Foundation
import CoreFoundation
import CryptoKit

struct BrightonRangeError: Error, CustomNSError {
  let reason: String
  static var errorDomain: String { "BrightonRange" }
  var errorCode: Int { 1 }
  var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: reason] }
}

struct BrightonRangeDescriptor {
  let digest: String
  let url: URL
  let etag: String
  let length: Int64
  let headers: [String: String]
  let requestExpiry: Int64?
  let accessExpiry: Int64?
  var cacheKey: String { digest + "." + Self.hash(Data("\(etag)\n\(length)".utf8)) }
  var fingerprint: String {
    Self.hash(try! JSONSerialization.data(withJSONObject: [url.absoluteString,
      headers.keys.sorted().map { [$0, headers[$0]!] }]))
  }
  static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
  static func integer(_ value: Any?) -> Int64? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
      ["i", "q", "s", "l", "Q"].contains(String(cString: n.objCType)),
      n.doubleValue >= 0, n.doubleValue <= 9e12 else { return nil }
    return n.int64Value
  }
  static func parse(_ args: [String: Any]) throws -> Self {
    guard let digest = args["resourceDigest"] as? String,
      digest.utf8.count == 64, digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
      let rawURL = args["url"] as? String, rawURL.count <= 8192, let url = URL(string: rawURL),
      ["http", "https"].contains(url.scheme), url.host?.isEmpty == false,
      url.user == nil, url.password == nil, url.fragment == nil,
      let etag = args["etag"] as? String, etag.count <= 512, etag.hasPrefix("\""), etag.hasSuffix("\""),
      etag.range(of: "^\"[\\x21\\x23-\\x7e\\x80-\\xff]*\"$", options: .regularExpression) != nil,
      let length = integer(args["length"]), length > 0, length <= 512 * 1024 * 1024,
      let rawHeaders = args["headers"] as? [String: String], rawHeaders.count <= 32 else {
      throw BrightonRangeError(reason: "invalid_descriptor")
    }
    var headers: [String: String] = [:]
    for (rawName, value) in rawHeaders {
      let name = rawName.lowercased()
      guard name.range(of: "^[!#$%&'*+.^_`|~0-9a-z-]+$", options: .regularExpression) != nil,
        headers[name] == nil, name.utf8.count <= 128, !name.utf8.contains(13), !name.utf8.contains(10),
        value.utf8.count <= 8192, !value.utf8.contains(13), !value.utf8.contains(10),
        !["range", "if-range", "if-match", "accept-encoding", "host", "content-length", "connection", "transfer-encoding"].contains(name) else {
        throw BrightonRangeError(reason: "invalid_headers")
      }
      headers[name] = value
    }
    func expiry(_ key: String) throws -> Int64? {
      guard let value = args[key] else { return nil }
      guard let time = integer(value) else { throw BrightonRangeError(reason: "invalid_expiry") }
      return time
    }
    return Self(digest: digest, url: url, etag: etag, length: length, headers: headers,
      requestExpiry: try expiry("requestExpiresAtMs"), accessExpiry: try expiry("accessExpiresAtMs"))
  }
}

final class BrightonRangeAccess {
  let descriptor: BrightonRangeDescriptor
  private let lock = NSLock()
  private var revoked = false
  init(_ descriptor: BrightonRangeDescriptor) { self.descriptor = descriptor }
  func revoke() { lock.lock(); revoked = true; lock.unlock() }
  func check(network: Bool = false, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws {
    lock.lock(); let closed = revoked; lock.unlock()
    if closed { throw BrightonRangeError(reason: "source_revoked") }
    if let expiry = descriptor.accessExpiry, now >= expiry { throw BrightonRangeError(reason: "access_expired") }
    if network, let expiry = descriptor.requestExpiry, now >= expiry { throw BrightonRangeError(reason: "request_expired") }
  }
}

struct BrightonLoadingWindow {
  let start: Int64
  let end: Int64
  init(offset: Int64, current: Int64, length: Int, allToEnd: Bool, total: Int64) throws {
    guard offset >= 0, current >= 0, length >= 0, offset <= total else {
      throw BrightonRangeError(reason: "invalid_loading_range")
    }
    start = max(offset, current)
    guard start <= total else { throw BrightonRangeError(reason: "invalid_loading_range") }
    end = allToEnd ? total : offset + min(Int64(length), total - offset)
    guard start <= end else { throw BrightonRangeError(reason: "invalid_loading_range") }
  }
}

/// A nonzero byte range can be mis-sniffed as text/plain by an IPFS gateway.
/// Only a previously observed MP4 prefix for this exact cache identity permits it.
func brightonValidateResponse(_ response: HTTPURLResponse, source: BrightonRangeDescriptor,
  start: Int64, length: Int64, validatedMP4Prefix: Bool = false) throws {
  func header(_ key: String) -> String? { response.value(forHTTPHeaderField: key) }
  guard header("ETag") == source.etag else { throw BrightonRangeError(reason: "representation_changed") }
  guard header("Content-Encoding") == nil || header("Content-Encoding")?.lowercased() == "identity" else {
    throw BrightonRangeError(reason: "encoded_response")
  }
  let mime = header("Content-Type")?.components(separatedBy: ";")[0]
    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
  guard ["video/mp4", "application/mp4", "application/octet-stream"].contains(mime) ||
    (response.statusCode == 206 && start > 0 && validatedMP4Prefix && mime == "text/plain") else {
    throw BrightonRangeError(reason: "invalid_content_type")
  }
  guard let rawLength = header("Content-Length") else { throw BrightonRangeError(reason: "content_length_missing") }
  guard Int64(rawLength) == length else { throw BrightonRangeError(reason: "content_length_mismatch") }
  if response.statusCode == 206 {
    guard header("Content-Range") == "bytes \(start)-\(start + length - 1)/\(source.length)" else {
      throw BrightonRangeError(reason: "invalid_content_range")
    }
  } else if response.statusCode != 200 || start != 0 || length != source.length {
    throw BrightonRangeError(reason: "range_not_supported")
  }
}

/// nil means more header bytes are needed; false is a malformed/foreign prefix.
func brightonMP4Prefix(_ data: Data) -> Bool? {
  guard data.count >= 8 else { return nil }
  let bytes = [UInt8](data.prefix(8))
  let length = bytes[0..<4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
  guard bytes[4..<8].elementsEqual(Array("ftyp".utf8)), length >= 16, length <= 65536 else { return false }
  guard data.count >= Int(length) else { return nil }
  let brands: Set<Data> = Set(["isom", "iso2", "iso3", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ", "MSNV"].map { Data($0.utf8) })
  if brands.contains(data.subdata(in: 8..<12)) { return true }
  for index in stride(from: 16, to: Int(length) - 3, by: 4) {
    if brands.contains(data.subdata(in: index..<index + 4)) { return true }
  }
  return false
}

/// Find one missing MP4 metadata window without scanning/downloading mdat.
/// This is a bounded byte hint, never evidence that the asset is playable.
func brightonMP4MetadataWindow(_ prefix: Data, total: Int64) -> (offset: Int64, length: Int64)? {
  guard brightonMP4Prefix(prefix) == true, prefix.count <= 256 * 1024, total > Int64(prefix.count) else { return nil }
  let bytes = [UInt8](prefix)
  var offset: Int64 = 0
  func window(_ location: Int64) -> (Int64, Int64)? {
    guard location >= 0, location < total else { return nil }
    let aligned = location / 65536 * 65536
    guard aligned >= Int64(prefix.count) else { return nil }
    return (aligned, min(256 * 1024, total - aligned))
  }
  while offset <= Int64(bytes.count) - 8 {
    let start = Int(offset)
    var size = bytes[start..<start + 4].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    let kind = String(bytes: bytes[start + 4..<start + 8], encoding: .ascii)
    var header: UInt64 = 8
    if size == 1 {
      guard offset + 16 <= Int64(bytes.count) else { return nil }
      size = bytes[start + 8..<start + 16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }; header = 16
    }
    guard size >= header, size <= UInt64(total - offset) else { return nil }
    let end = offset + Int64(size)
    if kind == "moov" {
      return end <= Int64(bytes.count) ? nil : window(Int64(bytes.count))
    }
    if end > Int64(bytes.count) {
      return kind == "mdat" && end <= total - 8 ? window(end) : nil
    }
    offset = end
  }
  return nil
}

/// A receipt is valid only for the exact active revision/ticket, never a display receipt.
final class BrightonPrerollFence {
  private(set) var revision: Int64 = 0
  private(set) var lastTicket: Int64 = 0
  private(set) var active = false
  func begin(ticket: Int64) -> Int64? {
    guard ticket > lastTicket else { return nil }
    lastTicket = ticket; revision += 1; active = true
    return revision
  }
  func invalidate(through: Int64? = nil) -> Bool {
    if let through, through < lastTicket { return false }
    if let through { lastTicket = through }
    revision += 1; active = false
    return true
  }
  func accepts(ticket: Int64, revision: Int64) -> Bool {
    active && ticket == lastTicket && revision == self.revision
  }
}

/// One bounded sequential window after metadata for a selected cold source.
/// The initial head, ordinary reads and all following windows remain 1 MiB.
func brightonStartupPlaybackWindowBytes(length: Int64, durationMs: Int64) -> Int64 {
  guard length > 0, durationMs > 0 else { return 1024 * 1024 }
  let desired = min(Double(4 * 1024 * 1024), max(Double(1024 * 1024), Double(length) * 1000 / Double(durationMs)))
  return Int64(ceil(desired / 65536)) * 65536
}
