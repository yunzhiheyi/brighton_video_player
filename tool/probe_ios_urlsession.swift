// Diagnostic for original-URL Range transport on the iOS Simulator.
// This executable does not load AVPlayer/the plugin or modify the demo app.
// Usage: probe inputs.json [--cancel-burst | --cancel-abba]
// Default: shared/fresh/fresh/shared sessions. Input/output examples and limits:
// docs/playback-engine-batch41-connection-diagnosis.md
import Foundation
import CryptoKit

final class RangeProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  struct Pending {
    let expected: String
    var row: [String: Any]
    var body = Data()
    let done: DispatchSemaphore
  }
  let queue = OperationQueue()
  var pending: [ObjectIdentifier: Pending] = [:]
  var sessionCount = 0
  override init() { super.init(); queue.maxConcurrentOperationCount = 1 }
  func session() -> (URLSession, Int) {
    sessionCount += 1
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil; config.httpShouldSetCookies = false
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 8; config.timeoutIntervalForResource = 15
    config.httpMaximumConnectionsPerHost = 2
    return (URLSession(configuration: config, delegate: self, delegateQueue: queue), sessionCount)
  }
  func start(_ session: URLSession, sessionID: Int, block: Int, mode: String, source: [String: Any], tail: Bool) -> (URLSessionTask, DispatchSemaphore) {
    let length = (source["contentLength"] as! NSNumber).intValue
    let start = tail ? source["tailStart"] as! Int : (source["headStart"] as? Int ?? 0)
    let end = tail ? length : start + 1048576
    var request = URLRequest(url: URL(string: source["url"] as! String)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
    request.setValue("bytes=\(start)-\(end-1)", forHTTPHeaderField: "Range")
    request.setValue((source["etag"] as! String), forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    let task = session.dataTask(with: request), done = DispatchSemaphore(value: 0)
    queue.addOperations([BlockOperation {
      self.pending[ObjectIdentifier(task)] = Pending(expected: source[tail ? "tailSHA256" : "prefixSHA256"] as! String,
        row: ["block": block, "mode": mode, "source": source["source"]!, "session": sessionID,
          "range": tail ? "tail" : "head", "expectedBytes": end-start, "status": 0,
          "expectedETag": source["etag"]!, "expectedContentRange": "bytes \(start)-\(end-1)/\(length)",
          "startedUptimeMs": ProcessInfo.processInfo.systemUptime * 1000,
          "startedEpochMs": Date().timeIntervalSince1970 * 1000], done: done)
      task.resume()
    }], waitUntilFinished: true)
    return (task, done)
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    let key = ObjectIdentifier(dataTask)
    if let http = response as? HTTPURLResponse, pending[key] != nil {
      pending[key]!.row["headersUptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000
      pending[key]!.row["status"] = http.statusCode
      for (header, name) in [("ETag", "etag"), ("Content-Range", "contentRange"), ("X-Qnm-Cache", "cache"), ("X-Reqid", "requestID"), ("X-M-Reqid", "middleRequestID"), ("Age", "age")] {
        pending[key]!.row[name] = http.value(forHTTPHeaderField: header)
      }
    }
    completionHandler(.allow)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let key = ObjectIdentifier(dataTask)
    guard pending[key] != nil else { return }
    if pending[key]!.body.isEmpty { pending[key]!.row["firstBodyUptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000 }
    if pending[key]!.body.count + data.count <= 1048576 { pending[key]!.body.append(data) }
    else { pending[key]!.row["oversized"] = true; dataTask.cancel() }
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    pending[ObjectIdentifier(task)]?.row["transactions"] = metrics.transactionMetrics.map { t -> [String: Any] in
      var x: [String: Any] = ["protocol": t.networkProtocolName ?? "unknown", "reused": t.isReusedConnection,
        "remoteAddress": t.remoteAddress ?? "unknown", "proxy": t.isProxyConnection]
      if let a=t.requestStartDate, let b=t.responseStartDate { x["requestToResponseMs"]=b.timeIntervalSince(a)*1000 }
      if let a=t.connectStartDate, let b=t.connectEndDate { x["connectMs"]=b.timeIntervalSince(a)*1000 }
      return x
    }
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard var p = pending.removeValue(forKey: ObjectIdentifier(task)) else { return }
    p.row["errorCode"] = (error as? URLError)?.code.rawValue ?? 0
    p.row["completedUptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000
    p.row["bytes"] = p.body.count
    p.row["sha256"] = SHA256.hash(data: p.body).map { String(format: "%02x", $0) }.joined()
    p.row["validated"] = error == nil && p.row["status"] as? Int == 206 && p.row["bytes"] as? Int == p.row["expectedBytes"] as? Int && p.row["sha256"] as? String == p.expected && p.row["etag"] as? String == p.row["expectedETag"] as? String && p.row["contentRange"] as? String == p.row["expectedContentRange"] as? String
    let data = try! JSONSerialization.data(withJSONObject: p.row, options: [.sortedKeys])
    FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10]))
    p.done.signal()
  }
}

@main struct ConnectionChecks {
  static func main() throws {
    let sources = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [[String: Any]]
    let probe = RangeProbe(), shared = probe.session()
    if CommandLine.arguments.contains("--cancel-abba") {
      let warm = [false, true].map { probe.start(shared.0, sessionID: shared.1, block: -1, mode: "warm", source: sources.last!, tail: $0) }
      for (_, done) in warm { precondition(done.wait(timeout: .now()+12) == .success) }
      for (block, mode) in ["shared", "fresh", "fresh", "shared", "shared", "fresh", "fresh", "shared"].enumerated() {
        for source in sources.prefix(3) {
          let tasks = [false, true].map { probe.start(shared.0, sessionID: shared.1, block: block, mode: "burst_cancel", source: source, tail: $0) }
          Thread.sleep(forTimeInterval: 0.1)
          for (task, _) in tasks { task.cancel() }
          for (_, done) in tasks { precondition(done.wait(timeout: .now()+3) == .success) }
        }
        let pair = mode == "shared" ? shared : probe.session()
        let tasks = [false, true].map { probe.start(pair.0, sessionID: pair.1, block: block, mode: "burst_stop_" + mode, source: sources.last!, tail: $0) }
        for (task, done) in tasks {
          if done.wait(timeout: .now()+12) != .success { task.cancel(); _=done.wait(timeout: .now()+2) }
        }
        if mode == "fresh" { pair.0.finishTasksAndInvalidate() }
      }
      shared.0.finishTasksAndInvalidate(); return
    }
    if CommandLine.arguments.contains("--cancel-burst") {
      for block in 0..<2 {
        for source in sources.prefix(3) {
          let tasks = [false, true].map { probe.start(shared.0, sessionID: shared.1, block: block, mode: "burst_cancel", source: source, tail: $0) }
          Thread.sleep(forTimeInterval: 0.1)
          for (task, _) in tasks { task.cancel() }
          for (_, done) in tasks { precondition(done.wait(timeout: .now()+3) == .success) }
        }
        let tasks = [false, true].map { probe.start(shared.0, sessionID: shared.1, block: block, mode: "burst_stop", source: sources.last!, tail: $0) }
        for (task, done) in tasks {
          if done.wait(timeout: .now()+12) != .success { task.cancel(); _=done.wait(timeout: .now()+2) }
        }
      }
      shared.0.finishTasksAndInvalidate(); return
    }
    for (block, mode) in ["shared", "fresh", "fresh", "shared"].enumerated() {
      for source in sources {
        let pair = mode == "shared" ? shared : probe.session()
        let variants = (source["headOnly"] as? Bool == true) ? [false] : [false, true]
        let tasks = variants.map { probe.start(pair.0, sessionID: pair.1, block: block, mode: mode, source: source, tail: $0) }
        for (task, done) in tasks {
          if done.wait(timeout: .now()+12) != .success { task.cancel(); _=done.wait(timeout: .now()+2) }
        }
        if mode == "fresh" { pair.0.finishTasksAndInvalidate() }
      }
    }
    shared.0.finishTasksAndInvalidate()
  }
}
