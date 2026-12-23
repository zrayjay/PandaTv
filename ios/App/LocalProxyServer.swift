import Compression
import Darwin
import Foundation
import Network
import Security

private struct AirPlayMedia {
  let id: String
  let path: String
  let playlists: [String: Data]
  let resources: [String: [String: String]]
}

private final class AirPlayRelay {
  let media: AirPlayMedia
  let listener: NWListener
  private let lock = NSLock()
  private var connections: [ObjectIdentifier: NWConnection] = [:]
  private var closed = false

  init(media: AirPlayMedia, listener: NWListener) {
    self.media = media
    self.listener = listener
  }

  func accept(_ connection: NWConnection) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !closed, connections.count < 16 else { return false }
    let key = ObjectIdentifier(connection)
    connections[key] = connection
    connection.stateUpdateHandler = { [weak self] state in
      switch state {
      case .cancelled, .failed:
        self?.release(key)
      default:
        break
      }
    }
    return true
  }

  private func release(_ key: ObjectIdentifier) {
    lock.lock()
    connections[key] = nil
    lock.unlock()
  }

  func stop() {
    lock.lock()
    closed = true
    let remaining = Array(connections.values)
    connections.removeAll()
    lock.unlock()
    listener.cancel()
    remaining.forEach { $0.cancel() }
  }
}

struct NativeActionEvent {
  let name: String
  let payload: [String: Any]
}

/// Pulls an upstream media response in URLSession data callbacks, not one byte at a time.
final class SessionChunkReader: NSObject, @unchecked Sendable {
  private let lock = NSLock()
  private var pending: [Data] = []
  private var pendingBytes = 0
  private var response: HTTPURLResponse?
  private var finished = false
  private var failure: Error?
  private var responseWaiter: CheckedContinuation<HTTPURLResponse, Error>?
  private var chunkWaiter: CheckedContinuation<Data?, Error>?
  private weak var task: URLSessionDataTask?
  private var paused = false
  private let highWater = 512 * 1024
  var onFinish: (() -> Void)?
  var retainedDelegate: AnyObject?

  func attach(_ task: URLSessionDataTask) {
    self.task = task
  }

  func waitForResponse() async throws -> HTTPURLResponse {
    try await withCheckedThrowingContinuation { continuation in
      lock.lock()
      if let response {
        lock.unlock()
        continuation.resume(returning: response)
        return
      }
      if let failure {
        lock.unlock()
        continuation.resume(throwing: failure)
        return
      }
      if finished {
        lock.unlock()
        continuation.resume(throwing: URLError(.badServerResponse))
        return
      }
      responseWaiter = continuation
      lock.unlock()
    }
  }

  func nextChunk() async throws -> Data? {
    try await withCheckedThrowingContinuation { continuation in
      lock.lock()
      if !pending.isEmpty {
        let chunk = pending.removeFirst()
        pendingBytes -= chunk.count
        let resume = paused && pendingBytes < highWater / 2
        if resume { paused = false }
        lock.unlock()
        if resume { task?.resume() }
        continuation.resume(returning: chunk)
        return
      }
      if let failure {
        lock.unlock()
        continuation.resume(throwing: failure)
        return
      }
      if finished {
        lock.unlock()
        continuation.resume(returning: nil)
        return
      }
      chunkWaiter = continuation
      lock.unlock()
    }
  }

  func cancel() {
    lock.lock()
    let resume = paused
    paused = false
    lock.unlock()
    if resume { task?.resume() }
    task?.cancel()
    finish(URLError(.cancelled))
  }

  func accept(response: URLResponse) -> Bool {
    guard let http = response as? HTTPURLResponse else {
      finish(URLError(.badServerResponse))
      return false
    }
    lock.lock()
    self.response = http
    let waiter = responseWaiter
    responseWaiter = nil
    lock.unlock()
    waiter?.resume(returning: http)
    return true
  }

  func accept(data: Data) {
    lock.lock()
    if let waiter = chunkWaiter {
      chunkWaiter = nil
      lock.unlock()
      waiter.resume(returning: data)
      return
    }
    pending.append(data)
    pendingBytes += data.count
    let pause = !paused && pendingBytes >= highWater
    if pause { paused = true }
    lock.unlock()
    if pause { task?.suspend() }
  }

  func complete(_ error: Error?) {
    finish(error)
  }

  private func finish(_ error: Error?) {
    lock.lock()
    guard !finished else {
      lock.unlock()
      return
    }
    finished = true
    if let error { failure = error }
    let responseWaiter = self.responseWaiter
    let chunkWaiter = self.chunkWaiter
    self.responseWaiter = nil
    self.chunkWaiter = nil
    let hasResponse = response != nil
    lock.unlock()
    if let error {
      responseWaiter?.resume(throwing: error)
      chunkWaiter?.resume(throwing: error)
    } else {
      if !hasResponse { responseWaiter?.resume(throwing: URLError(.badServerResponse)) }
      chunkWaiter?.resume(returning: nil)
    }
    onFinish?()
  }
}

private final class SessionChunkDelegate: NSObject, URLSessionDataDelegate {
  let reader: SessionChunkReader

  init(reader: SessionChunkReader) {
    self.reader = reader
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    completionHandler(reader.accept(response: response) ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    reader.accept(data: data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    reader.complete(error)
  }
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

final class LocalProxyServer {
  let sessionSecret: String
  let platformName: String
  let appVersion: String
  let webRoot: URL
  let storageRoot: URL

  var onNativeAction: ((NativeActionEvent) -> Void)?
  /// Called on the main queue with the number of offline copies the page still has queued or running.
  var onOfflineActive: ((Int) -> Void)?

  private var offline: OfflineDownloads?
  private var listener: NWListener?
  private var dropConnections = false
  private let queue = DispatchQueue(label: "app.panda.ios.proxy", qos: .userInitiated, attributes: .concurrent)
  private let probeSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 1.2
    config.timeoutIntervalForResource = 1.5
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()
  private let stateLock = NSLock()
  private let airPlayLock = NSLock()
  private var airPlay: AirPlayRelay?
  private var playlists: [String: String] = [:]
  private var playlistOrder: [String] = []
  private let maxPlaylists = 32
  private let noRedirectDelegate = NoRedirectSessionDelegate()
  private let publicRoutes: PublicRouteProxy
  private var publicTextSession: URLSession?
  private var publicMediaSession: URLSession?
  private let airPlayMediaSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 3600
    config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
    return URLSession(configuration: config)
  }()
  private lazy var redirectSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.urlCache = nil
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 45
    return URLSession(configuration: config)
  }()
  private lazy var noRedirectSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.urlCache = nil
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 45
    return URLSession(configuration: config, delegate: noRedirectDelegate, delegateQueue: nil)
  }()

  private(set) var port: UInt16 = 0

  var origin: String {
    "http://127.0.0.1:\(port)"
  }

  var publicProxyPort: UInt16 {
    publicRoutes.port
  }

  init(
    webRoot: URL,
    storageRoot: URL,
    platformName: String,
    appVersion: String,
    sessionSecret: String = LocalProxyServer.generateSecret(),
    publicRoutes: PublicRouteProxy = PublicRouteProxy(),
    offlineRoot: URL? = nil
  ) {
    self.webRoot = webRoot.standardizedFileURL
    self.storageRoot = storageRoot.standardizedFileURL
    self.platformName = platformName
    self.appVersion = appVersion
    self.sessionSecret = sessionSecret
    self.publicRoutes = publicRoutes
    try? FileManager.default.createDirectory(at: self.storageRoot, withIntermediateDirectories: true)
    offline = offlineRoot.map { root in
      OfflineDownloads(root: root) { [weak self] url in self?.isOwnOfflineSource(url) ?? false }
    }
  }

  deinit {
    stop()
  }

  var isServing: Bool {
    guard port != 0, let listener, publicRoutes.isReady else { return false }
    if case .ready = listener.state { return true }
    return false
  }

  /// Confirms the loopback listener still answers. iOS can leave NWListener in
  /// `.ready` after suspend even though new connections are dropped.
  func probeServing(timeout: TimeInterval = 1.2) -> Bool {
    guard isServing, let url = URL(string: "\(origin)/__panda/config.json") else { return false }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.httpMethod = "GET"
    let finished = DispatchSemaphore(value: 0)
    var ok = false
    let task = probeSession.dataTask(with: request) { data, response, _ in
      if let http = response as? HTTPURLResponse, http.statusCode == 200, let data, !data.isEmpty {
        ok = true
      }
      finished.signal()
    }
    task.resume()
    if finished.wait(timeout: .now() + timeout + 0.3) == .timedOut {
      task.cancel()
      return false
    }
    return ok
  }

  @discardableResult
  func start() throws -> UInt16 {
    try start(preferredPort: 0)
  }

  /// Rebuild loopback listeners after iOS suspends the app and drops sockets.
  /// Offline copies stay open so a background download is not discarded.
  @discardableResult
  func recoverIfNeeded() throws -> UInt16 {
    if isServing && probeServing() { return port }
    let preferred = port
    haltServing()
    return try start(preferredPort: preferred)
  }

  @discardableResult
  private func start(preferredPort: UInt16) throws -> UInt16 {
    if isServing { return port }
    if listener != nil || port != 0 { haltServing() }
    try publicRoutes.recoverIfNeeded()
    publicTextSession = publicRoutes.makeSession(resourceTimeout: 15)
    publicMediaSession = publicRoutes.makeSession(resourceTimeout: 3600)
    if try bindListener(preferredPort: preferredPort) { return port }
    if preferredPort != 0, try bindListener(preferredPort: 0) { return port }
    haltServing()
    throw NSError(domain: "LocalProxyServer", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to bind loopback port"])
  }

  private func bindListener(preferredPort: UInt16) throws -> Bool {
    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    if preferredPort != 0, let endpointPort = NWEndpoint.Port(rawValue: preferredPort) {
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: endpointPort)
    } else {
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
    }

    let nwListener = try NWListener(using: params)
    let readySem = DispatchSemaphore(value: 0)
    var startError: Error?

    nwListener.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready:
        if let actualPort = nwListener.port?.rawValue {
          self?.port = actualPort
        }
        readySem.signal()
      case .failed(let error):
        startError = error
        readySem.signal()
      default:
        break
      }
    }

    nwListener.newConnectionHandler = { [weak self] connection in
      guard let self else {
        connection.cancel()
        return
      }
      if self.dropConnections {
        connection.cancel()
        return
      }
      self.handleConnection(connection)
    }

    self.listener = nwListener
    nwListener.start(queue: queue)

    if readySem.wait(timeout: .now() + 15) == .timedOut {
      nwListener.cancel()
      self.listener = nil
      port = 0
      throw NSError(domain: "LocalProxyServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Timed out starting loopback proxy"])
    }
    if startError != nil || port == 0 {
      nwListener.cancel()
      self.listener = nil
      port = 0
      return false
    }
    return true
  }

  private func haltServing() {
    listener?.cancel()
    listener = nil
    port = 0
    dropConnections = false
    publicTextSession?.invalidateAndCancel()
    publicMediaSession?.invalidateAndCancel()
    publicTextSession = nil
    publicMediaSession = nil
    publicRoutes.stop()
    stopAirPlay()
  }

#if DEBUG || PANDA_CORE_TESTS
  func interruptServingForTests() {
    listener?.cancel()
    publicRoutes.stop()
  }

  func dropConnectionsForTests() {
    dropConnections = true
  }
#endif

  func stop() {
    offline?.close()
    offline = nil
    haltServing()
  }

  // MARK: - Connection & HTTP Parsing

  private func handleConnection(_ connection: NWConnection) {
    connection.start(queue: queue)
    readRequest(on: connection, buffer: Data(), expectedTotal: nil)
  }

  private func readRequest(on connection: NWConnection, buffer: Data, expectedTotal: Int?, airPlay: AirPlayMedia? = nil) {
    let maxBodyBytes = airPlay == nil ? 8 * 1024 * 1024 : 16 * 1024
    let headerAllowance = airPlay == nil ? 64 * 1024 : 16 * 1024
    let maxRequestBytes = maxBodyBytes + headerAllowance
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
      guard let self else {
        connection.cancel()
        return
      }
      if error != nil {
        connection.cancel()
        return
      }
      var next = buffer
      if let chunk = data, !chunk.isEmpty {
        next.append(chunk)
      }
      let separator = expectedTotal == nil ? next.range(of: Data("\r\n\r\n".utf8)) : nil
      if next.count > maxRequestBytes || (expectedTotal == nil && separator == nil && next.count > headerAllowance) {
        self.sendResponse(connection, status: 413, headers: ["Content-Type": "text/plain"], body: Data("Payload Too Large".utf8))
        return
      }

      var total = expectedTotal
      if total == nil, let sepRange = separator {
        guard sepRange.upperBound <= headerAllowance else {
          self.sendResponse(connection, status: 413, headers: ["Content-Type": "text/plain"], body: Data("Payload Too Large".utf8))
          return
        }
        let headerData = next.subdata(in: 0..<sepRange.lowerBound)
        guard let contentLength = self.parseContentLength(headerData), contentLength >= 0 else {
          self.sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Bad Request".utf8))
          return
        }
        guard contentLength <= maxBodyBytes else {
          self.sendResponse(connection, status: 413, headers: [:], body: Data())
          return
        }
        total = sepRange.upperBound + contentLength
      }

      if let required = total, next.count >= required {
        let fullData = next.prefix(required)
        self.dispatchRawHTTP(Data(fullData), on: connection, airPlay: airPlay)
        return
      }

      if isComplete {
        if let required = total, next.count < required {
          self.sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Bad Request".utf8))
          return
        }
        if !next.isEmpty {
          self.dispatchRawHTTP(next, on: connection, airPlay: airPlay)
        } else {
          connection.cancel()
        }
        return
      }

      self.readRequest(on: connection, buffer: next, expectedTotal: total, airPlay: airPlay)
    }
  }

  private func parseContentLength(_ headerData: Data) -> Int? {
    guard let text = String(data: headerData, encoding: .utf8) else { return nil }
    for line in text.split(separator: "\r\n").dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      if name == "content-length" {
        let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let value = Int(raw) else { return nil }
        return value
      }
    }
    return 0
  }

  private struct ParsedHTTPRequest {
    let method: String
    let target: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data
  }

  private func dispatchRawHTTP(_ raw: Data, on connection: NWConnection, airPlay: AirPlayMedia?) {
    guard let req = parseHTTPRequest(raw) else {
      sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Bad Request".utf8))
      return
    }
    if let airPlay {
      serveAirPlay(req, media: airPlay, on: connection)
      return
    }

    if req.method == "OPTIONS" {
      sendResponse(connection, status: 204, headers: corsHeaders(), body: Data())
      return
    }

    if req.path == "/__panda/config.json" && req.method == "GET" {
      handleConfig(on: connection)
      return
    }
    if req.path == "/__panda/fetch" && req.method == "POST" {
      guard isAuthorizedHeader(req) else {
        sendResponse(connection, status: 401, headers: ["Content-Type": "text/plain"], body: Data("Unauthorized".utf8))
        return
      }
      handleProxyFetch(req, on: connection)
      return
    }
#if os(iOS)
    if ["/__panda/spider/sniff", "/__panda/spider/cancel"].contains(req.path) && req.method == "POST" {
      guard isAuthorizedHeader(req) else {
        sendResponse(connection, status: 401, headers: [:], body: Data())
        return
      }
      if req.path == "/__panda/spider/cancel" { handleWebParserCancellation(req, on: connection) }
      else { handleWebParser(req, on: connection) }
      return
    }
#endif
    if req.path.hasPrefix("/__panda/img/") && req.method == "GET" {
      let tokenPart = String(req.path.dropFirst("/__panda/img/".count))
      guard tokenPart == sessionSecret else {
        sendResponse(connection, status: 401, headers: ["Content-Type": "text/plain"], body: Data("Unauthorized".utf8))
        return
      }
      handleImageProxy(req, on: connection)
      return
    }
    if req.path == "/__panda/playlist" && req.method == "POST" {
      guard isAuthorizedHeader(req) else {
        sendResponse(connection, status: 401, headers: ["Content-Type": "text/plain"], body: Data("Unauthorized".utf8))
        return
      }
      handleRegisterPlaylist(req, on: connection)
      return
    }
    if req.path.hasPrefix("/__panda/playlist/") && req.method == "GET" {
      handleGetPlaylist(req, on: connection)
      return
    }
    if req.path.hasPrefix("/__panda/seg/"), req.method == "GET" || req.method == "HEAD" {
      let tokenPart = String(req.path.dropFirst("/__panda/seg/".count))
      guard tokenPart == sessionSecret else {
        sendResponse(connection, status: 401, headers: ["Content-Type": "text/plain"], body: Data("Unauthorized".utf8), headOnly: req.method == "HEAD")
        return
      }
      let isMP4 = req.queryItems["format"] == "mp4"
      handleSegmentProxy(req, on: connection, streaming: isMP4 || req.method == "HEAD", mediaType: isMP4 ? "video/mp4" : nil)
      return
    }
    if req.path.hasPrefix("/__panda/storage/") {
      guard isAuthorizedHeader(req) else {
        sendResponse(connection, status: 401, headers: ["Content-Type": "text/plain"], body: Data("Unauthorized".utf8))
        return
      }
      handleStorage(req, on: connection)
      return
    }
    if req.path.hasPrefix("/__panda/native/") && req.method == "POST" {
      guard isAuthorizedHeader(req) else {
        sendResponse(connection, status: 401, headers: ["Content-Type": "text/plain"], body: Data("Unauthorized".utf8))
        return
      }
      handleNativeAction(req, on: connection)
      return
    }
    if req.path.hasPrefix("/__panda/cast/") && req.method == "POST" {
      guard isAuthorizedHeader(req) else {
        sendResponse(connection, status: 401, headers: [:], body: Data())
        return
      }
      handleAirPlay(req, on: connection)
      return
    }
    if req.path.hasPrefix("/__panda/offline/") {
      handleOffline(req, on: connection)
      return
    }

    if req.method == "GET" || req.method == "HEAD" {
      handleStatic(req, on: connection)
      return
    }

    sendResponse(connection, status: 404, headers: ["Content-Type": "text/plain"], body: Data("Not Found".utf8))
  }

  private func parseHTTPRequest(_ raw: Data) -> ParsedHTTPRequest? {
    guard let sep = raw.range(of: Data("\r\n\r\n".utf8)),
          let headerText = String(data: raw.subdata(in: 0..<sep.lowerBound), encoding: .utf8)
    else { return nil }
    let lines = headerText.components(separatedBy: "\r\n")
    guard let first = lines.first else { return nil }
    let parts = first.split(separator: " ")
    guard parts.count >= 2 else { return nil }
    let method = String(parts[0]).uppercased()
    let target = String(parts[1])

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      headers[name] = value
    }

    let components = URLComponents(string: "http://127.0.0.1" + target)
    let path = components?.path ?? target
    var queryItems: [String: String] = [:]
    for item in components?.queryItems ?? [] {
      queryItems[item.name] = item.value ?? ""
    }

    let body = raw.subdata(in: sep.upperBound..<raw.endIndex)
    return ParsedHTTPRequest(method: method, target: target, path: path, queryItems: queryItems, headers: headers, body: body)
  }

  private func isAuthorizedHeader(_ req: ParsedHTTPRequest) -> Bool {
    req.headers["x-panda-token"] == sessionSecret
  }

  // MARK: - Route Handlers

  private func handleConfig(on connection: NWConnection) {
    let obj: [String: Any] = [
      "token": sessionSecret,
      "platform": platformName,
      "version": appVersion,
      "arch": "arm64",
      "origin": origin,
    ]
    let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    sendResponse(connection, status: 200, headers: [
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    ], body: data)
  }

  private func handleProxyFetch(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    guard let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
          let urlString = json["url"] as? String,
          let url = URL(string: urlString),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https"
    else {
      sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Invalid URL".utf8))
      return
    }

    let method = (json["method"] as? String ?? "GET").uppercased()
    let customHeaders = json["headers"] as? [String: String] ?? [:]
    let bodyString = json["body"] as? String
    let timeoutMs = (json["timeoutMs"] as? Double) ?? Double(json["timeoutMs"] as? Int ?? 8500)
    let followRedirects = (json["followRedirects"] as? Bool) ?? true
    let decompress = (json["decompress"] as? String) ?? "auto"
    let publicOnly = json["publicOnly"] as? Bool == true

    var upstreamReq = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: max(1.0, timeoutMs / 1000.0))
    upstreamReq.httpMethod = method
    for (k, v) in customHeaders {
      if publicOnly && !Self.isPlaybackHeader(k, v) { continue }
      upstreamReq.setValue(v, forHTTPHeaderField: k)
    }
    if publicOnly && !customHeaders.keys.contains(where: { $0.caseInsensitiveCompare("Sec-Fetch-Mode") == .orderedSame }) {
      upstreamReq.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
    }
    if let bodyString, !bodyString.isEmpty {
      upstreamReq.httpBody = Data(bodyString.utf8)
    }
    if publicOnly {
      guard method == "GET" || (method == "POST" && (upstreamReq.httpBody?.count ?? 0) <= 2 * 1024 * 1024) else {
        sendResponse(connection, status: 400, headers: [:], body: Data())
        return
      }
      handlePublicFetch(upstreamReq, followRedirects: followRedirects, on: connection)
      return
    }

    let session = followRedirects ? redirectSession : noRedirectSession
    let task = session.dataTask(with: upstreamReq) { [weak self] data, response, error in
      guard let self else {
        connection.cancel()
        return
      }
      if let error {
        self.sendResponse(connection, status: 200, headers: [
          "Content-Type": "text/plain; charset=utf-8",
          "X-Upstream-Status": "0",
          "X-Upstream-Url": urlString,
          "Cache-Control": "no-store",
        ], body: Data(error.localizedDescription.utf8))
        return
      }

      let httpResp = response as? HTTPURLResponse
      let status = httpResp?.statusCode ?? 200
      let finalUrl = httpResp?.url?.absoluteString ?? urlString

      var payload = data ?? Data()
      if decompress == "br", !payload.isEmpty {
        if let decoded = Self.decompressBrotli(payload), !decoded.isEmpty {
          payload = decoded
        }
      }

      self.sendResponse(connection, status: 200, headers: [
        "Content-Type": "application/octet-stream",
        "X-Upstream-Status": String(status),
        "X-Upstream-Url": finalUrl,
        "X-Upstream-Headers": Self.upstreamHeaders(httpResp),
        "Cache-Control": "no-store",
      ], body: payload)
    }
    task.resume()
  }

  private func handlePublicFetch(_ request: URLRequest, followRedirects: Bool, on connection: NWConnection) {
    Task {
      do {
        let (bytes, response) = try await publicResponse(request, session: publicTextSession, followRedirects: followRedirects)
        defer { bytes.task.cancel() }
        let limit = 2 * 1024 * 1024
        guard response.expectedContentLength <= Int64(limit) else { throw URLError(.dataLengthExceedsMaximum) }
        var body = Data()
        for try await byte in bytes {
          guard body.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
          body.append(byte)
        }
        sendResponse(connection, status: 200, headers: [
          "Content-Type": "application/octet-stream",
          "X-Upstream-Status": String(response.statusCode),
          "X-Upstream-Url": response.url?.absoluteString ?? request.url?.absoluteString ?? "",
          "X-Upstream-Headers": Self.upstreamHeaders(response),
          "Cache-Control": "no-store",
        ], body: body)
      } catch {
        sendResponse(connection, status: 200, headers: ["X-Upstream-Status": "0", "Cache-Control": "no-store"],
          body: Data("Upstream request failed".utf8))
      }
    }
  }

#if os(iOS)
  private func handleWebParser(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    guard #available(iOS 17.0, *), let proxy = publicRoutes.webKitProxy() else {
      let body = Data("{\"error\":\"动态 TVBox 网页解析需要 iOS 17 或更高版本\"}".utf8)
      sendResponse(connection, status: 400, headers: ["Content-Type": "application/json"], body: body)
      return
    }
    guard req.body.count <= 128 * 1024,
          let payload = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
          let raw = payload["url"] as? String, let url = URL(string: raw), PublicRouteProxy.isAllowedURL(url) else {
      sendResponse(connection, status: 400, headers: [:], body: Data())
      return
    }
    let headers = payload["headers"] as? [String: String] ?? [:]
    let requestID = payload["requestId"] as? String
    if let requestID, requestID.isEmpty || requestID.utf8.count > 64 {
      sendResponse(connection, status: 400, headers: [:], body: Data())
      return
    }
    Task { @MainActor in
      let result = await TvBoxPageSniffer.sniff(url, headers: headers, proxy: proxy,
        authenticate: self.publicRoutes.authenticationResponse, requestID: requestID)
      let reply = result.map { ["text": $0] } ?? ["error": "TVBox 网页没有返回可播放的媒体"]
      let body = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
      sendResponse(connection, status: result == nil ? 502 : 200,
        headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"], body: body)
    }
  }

  private func handleWebParserCancellation(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    guard #available(iOS 17.0, *), req.body.count <= 1024,
          let payload = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
          let requestID = payload["requestId"] as? String, !requestID.isEmpty, requestID.utf8.count <= 64 else {
      sendResponse(connection, status: 400, headers: [:], body: Data())
      return
    }
    Task { @MainActor in
      TvBoxPageSniffer.cancel(requestID)
      sendResponse(connection, status: 204, headers: [:], body: Data())
    }
  }
#endif

  static func upstreamHeaders(_ response: HTTPURLResponse?) -> String {
    var fields: [String: String] = [:]
    for (name, value) in response?.allHeaderFields ?? [:] {
      fields[String(describing: name).lowercased()] = String(describing: value)
    }
    guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }

  private func publicResponse(
    _ request: URLRequest, session: URLSession?, followRedirects: Bool
  ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
    guard let session else { throw URLError(.networkConnectionLost) }
    return try await publicRoutes.response(request, session: session, followRedirects: followRedirects)
  }

  private func handleImageProxy(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    guard let encoded = req.queryItems["u"],
          let rawUrl = Self.decodeBase64Url(encoded),
          let url = URL(string: rawUrl),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https"
    else {
      sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Invalid image URL".utf8))
      return
    }

    var upstream = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
    upstream.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
    upstream.setValue(
      "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1",
      forHTTPHeaderField: "User-Agent"
    )
    upstream.setValue("image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")

    redirectSession.dataTask(with: upstream) { [weak self] data, response, error in
      guard let self else {
        connection.cancel()
        return
      }
      guard error == nil, let httpResp = response as? HTTPURLResponse, let data else {
        self.sendResponse(connection, status: 502, headers: ["Content-Type": "text/plain"], body: Data("Bad Gateway".utf8))
        return
      }
      let contentType = httpResp.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg"
      var headers = self.corsHeaders()
      headers["Content-Type"] = contentType
      headers["Cache-Control"] = "public, max-age=86400"
      self.sendResponse(connection, status: httpResp.statusCode, headers: headers, body: data)
    }.resume()
  }

  private func handleRegisterPlaylist(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    guard let text = String(data: req.body, encoding: .utf8), !text.isEmpty else {
      sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Empty playlist".utf8))
      return
    }
    let id = UUID().uuidString.lowercased()
    stateLock.lock()
    playlists[id] = text
    playlistOrder.append(id)
    while playlistOrder.count > maxPlaylists {
      let oldest = playlistOrder.removeFirst()
      playlists.removeValue(forKey: oldest)
    }
    stateLock.unlock()

    let body = Data("{\"id\":\"\(id)\"}".utf8)
    sendResponse(connection, status: 200, headers: [
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    ], body: body)
  }

  private func handleGetPlaylist(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    let tail = String(req.path.dropFirst("/__panda/playlist/".count))
    let parts = tail.split(separator: "/", maxSplits: 1)
    guard parts.count == 2, String(parts[0]) == sessionSecret else {
      sendResponse(connection, status: 401, headers: ["Content-Type": "text/plain"], body: Data("Unauthorized".utf8))
      return
    }
    var id = String(parts[1])
    if id.hasSuffix(".m3u8") { id = String(id.dropLast(5)) }

    stateLock.lock()
    let m3u8 = playlists[id]
    stateLock.unlock()

    guard let m3u8 else {
      sendResponse(connection, status: 404, headers: ["Content-Type": "text/plain"], body: Data("Not Found".utf8))
      return
    }
    var headers = corsHeaders()
    headers["Content-Type"] = "application/vnd.apple.mpegurl; charset=utf-8"
    headers["Cache-Control"] = "no-store"
    sendResponse(connection, status: 200, headers: headers, body: Data(m3u8.utf8))
  }

  private func handleAirPlay(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    guard req.body.count <= 16384,
          let payload = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
      sendResponse(connection, status: 400, headers: [:], body: Data())
      return
    }
    if req.path == "/__panda/cast/stop", let id = payload["id"] as? String {
      stopAirPlay(id: id)
      sendResponse(connection, status: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
      return
    }
    guard req.path == "/__panda/cast/prepare", let url = payload["url"] as? String,
          let format = payload["format"] as? String else {
      sendResponse(connection, status: 400, headers: [:], body: Data())
      return
    }
    do {
      let address = try prepareAirPlay(url: url, format: format)
      let data = try JSONSerialization.data(withJSONObject: ["id": address.id, "url": address.url])
      sendResponse(connection, status: 200, headers: ["Content-Type": "application/json"], body: data)
    } catch {
      sendResponse(connection, status: 502, headers: [:], body: Data())
    }
  }

  func prepareAirPlay(url: String, format: String, localAddress: IPv4Address? = nil) throws -> (id: String, url: String) {
    let media = try airPlayMedia(url: url, format: format)
    guard let address = localAddress ?? Self.lanAddress() else { throw URLError(.notConnectedToInternet) }
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: .any)
    let listener = try NWListener(using: params)
    let relay = AirPlayRelay(media: media, listener: listener)
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { state in
      switch state {
      case .ready, .failed, .cancelled: ready.signal()
      default: break
      }
    }
    listener.newConnectionHandler = { [weak self, weak relay] connection in
      guard let self, let relay, relay.accept(connection) else { connection.cancel(); return }
      connection.start(queue: self.queue)
      self.readRequest(on: connection, buffer: Data(), expectedTotal: nil, airPlay: relay.media)
    }

    airPlayLock.lock()
    defer { airPlayLock.unlock() }
    guard port != 0 else { throw URLError(.cancelled) }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + 15) == .success, let port = listener.port else {
      relay.stop()
      throw URLError(.cannotConnectToHost)
    }
    airPlay?.stop()
    airPlay = relay
    return (media.id, "http://\(address):\(port.rawValue)\(media.path)")
  }

  private func stopAirPlay(id: String? = nil) {
    airPlayLock.lock()
    defer { airPlayLock.unlock() }
    if id == nil || airPlay?.media.id == id {
      airPlay?.stop()
      airPlay = nil
    }
  }

  private static func lanAddress() -> IPv4Address? {
    var interfaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&interfaces) == 0 else { return nil }
    defer { freeifaddrs(interfaces) }
    var current = interfaces
    var fallback: IPv4Address?
    while let info = current {
      current = info.pointee.ifa_next
      let item = info.pointee
      let name = String(cString: item.ifa_name)
      guard name.hasPrefix("en"), (item.ifa_flags & UInt32(IFF_UP)) != 0,
            let socket = item.ifa_addr, Int32(socket.pointee.sa_family) == AF_INET else { continue }
      let bytes = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
        withUnsafeBytes(of: pointer.pointee.sin_addr) { Data($0) }
      }
      guard let address = IPv4Address(bytes) else { continue }
      if name == "en0" { return address }
      fallback = fallback ?? address
    }
    return fallback
  }

  private func airPlayMedia(url: String, format: String) throws -> AirPlayMedia {
    let id = UUID().uuidString.lowercased()
    let prefix = "/play/\(id)"
    if format == "mp4", let query = airPlaySegment(url) {
      let path = prefix + "/video.mp4"
      return AirPlayMedia(id: id, path: path, playlists: [:], resources: [path: query])
    }
    guard format == "hls", let source = ownMediaURL(url) else {
      throw URLError(.badURL)
    }
    stateLock.lock()
    let registered = playlists
    stateLock.unlock()

    func registeredPlaylist(_ url: URLComponents) -> String? {
      let localPrefix = "/__panda/playlist/\(sessionSecret)/"
      guard url.query == nil, url.path.hasPrefix(localPrefix), url.path.hasSuffix(".m3u8") else { return nil }
      return registered[String(url.path.dropFirst(localPrefix.count).dropLast(5))]
    }
    guard let text = registeredPlaylist(source) else { throw URLError(.badServerResponse) }

    var resources: [String: [String: String]] = [:]
    var paths: [String: String] = [:]
    var manifests: [String: Data] = [:]
    var nextPath = 0
    let uri = try NSRegularExpression(pattern: #"([:,]\s*)URI="([^"]+)""#)
    func rewrite(_ manifest: String, depth: Int) throws -> Data {
      guard depth < 4, manifest.hasPrefix("#EXTM3U") else { throw URLError(.badServerResponse) }
      func map(_ reference: String, fallback: String, allowPlaylist: Bool = false) throws -> String {
        if let path = paths[reference] { return path }
        let index = nextPath
        nextPath += 1
        if allowPlaylist, let child = ownMediaURL(reference), let body = registeredPlaylist(child) {
          let path = "\(prefix)/\(index).m3u8"
          let rewritten = try rewrite(body, depth: depth + 1)
          manifests[path] = rewritten
          paths[reference] = path
          return path
        }
        guard let query = airPlaySegment(reference) else { throw URLError(.badURL) }
        let extensions = ["ts", "mp4", "m4s", "m4a", "aac", "ac3", "ec3", "vtt", "webvtt", "key", "bin", "jpg", "png"]
        let original = query["u"].flatMap(Self.decodeBase64Url).flatMap(URL.init(string:))
        let ext = original?.pathExtension.lowercased() ?? ""
        let path = "\(prefix)/\(index).\(extensions.contains(ext) ? ext : fallback)"
        paths[reference] = path
        resources[path] = query
        return path
      }
      let lines = try manifest.components(separatedBy: "\n").map { raw in
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return line }
        if !line.hasPrefix("#") { return try map(line, fallback: "ts", allowPlaylist: true) }
        let matches = uri.matches(in: line, range: NSRange(line.startIndex..., in: line))
        let value = NSMutableString(string: line)
        for match in matches.reversed() {
          guard let range = Range(match.range(at: 2), in: line) else { continue }
          let rendition = line.hasPrefix("#EXT-X-MEDIA:")
          let fallback = line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") ? "key" : "mp4"
          value.replaceCharacters(in: match.range(at: 2),
            with: try map(String(line[range]), fallback: rendition ? "m3u8" : fallback, allowPlaylist: rendition))
        }
        return value as String
      }
      return Data(lines.joined(separator: "\n").utf8)
    }
    let path = prefix + "/video.m3u8"
    let body = try rewrite(text, depth: 0)
    manifests[path] = body
    return AirPlayMedia(id: id, path: path, playlists: manifests, resources: resources)
  }

  private func ownMediaURL(_ reference: String) -> URLComponents? {
    guard let url = URLComponents(string: reference), url.scheme == "http", url.host == "127.0.0.1", url.port == Int(port),
          url.user == nil, url.password == nil, url.fragment == nil else { return nil }
    return url
  }

  private func airPlaySegment(_ reference: String) -> [String: String]? {
    guard let url = ownMediaURL(reference), url.path == "/__panda/seg/\(sessionSecret)" else { return nil }
    var query: [String: String] = [:]
    for item in url.queryItems ?? [] { query[item.name] = item.value }
    guard let encoded = query["u"], let value = Self.decodeBase64Url(encoded), let upstream = URL(string: value),
          upstream.scheme == "http" || upstream.scheme == "https" else { return nil }
    return query
  }

  private func serveAirPlay(_ req: ParsedHTTPRequest, media: AirPlayMedia, on connection: NWConnection) {
    let resource = media.resources[req.path]
    let playlist = media.playlists[req.path]
    guard (playlist != nil || resource != nil), req.queryItems.isEmpty, req.body.isEmpty else {
      sendResponse(connection, status: 404, headers: [:], body: Data())
      return
    }
    if req.method == "OPTIONS" {
      var headers = corsHeaders()
      headers["Access-Control-Allow-Methods"] = "GET, HEAD, OPTIONS"
      sendResponse(connection, status: 204, headers: headers, body: Data())
      return
    }
    guard req.method == "GET" || req.method == "HEAD" else {
      sendResponse(connection, status: 405, headers: [:], body: Data())
      return
    }
    if let playlist {
      var headers = corsHeaders()
      headers["Content-Type"] = "application/vnd.apple.mpegurl"
      headers["Cache-Control"] = "no-store"
      sendResponse(connection, status: 200, headers: headers, body: playlist, headOnly: req.method == "HEAD")
    } else if let query = resource {
      let segment = ParsedHTTPRequest(method: req.method, target: req.target, path: req.path,
        queryItems: query, headers: req.headers, body: Data())
      handleSegmentProxy(segment, on: connection, streaming: true, mediaType: media.playlists.isEmpty ? "video/mp4" : nil)
    } else {
      sendResponse(connection, status: 404, headers: [:], body: Data())
    }
  }

  private func handleSegmentProxy(_ req: ParsedHTTPRequest, on connection: NWConnection, streaming: Bool, mediaType: String?) {
    guard let encoded = req.queryItems["u"],
          let rawUrl = Self.decodeBase64Url(encoded),
          let url = URL(string: rawUrl),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https"
    else {
      sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Invalid segment URL".utf8), headOnly: req.method == "HEAD")
      return
    }

    var upstream = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    upstream.setValue(
      "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1",
      forHTTPHeaderField: "User-Agent"
    )
    if let r = req.queryItems["r"], let ref = Self.decodeBase64Url(r), !ref.isEmpty {
      upstream.setValue(ref, forHTTPHeaderField: "Referer")
    }
    if let rangeHeader = req.headers["range"] {
      upstream.setValue(rangeHeader, forHTTPHeaderField: "Range")
    }
    if let encoded = req.queryItems["h"], let text = Self.decodeBase64Url(encoded),
       let data = text.data(using: .utf8), let headers = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
      for (key, value) in headers.sorted(by: { $0.key < $1.key }).prefix(64) where Self.isPlaybackHeader(key, value) {
        upstream.setValue(value, forHTTPHeaderField: key)
      }
      if let rangeHeader = req.headers["range"] { upstream.setValue(rangeHeader, forHTTPHeaderField: "Range") }
    }
    upstream.httpMethod = req.method
    if req.queryItems["public"] == "1" {
      if let encoded = req.queryItems["a"], let agent = Self.decodeBase64Url(encoded),
         (1...1024).contains(agent.utf8.count), agent.utf8.allSatisfy({ (32...126).contains($0) }) {
        upstream.setValue(agent, forHTTPHeaderField: "User-Agent")
      }
      if let encoded = req.queryItems["accept"], let accept = Self.decodeBase64Url(encoded),
         (1...1024).contains(accept.utf8.count), accept.utf8.allSatisfy({ (32...126).contains($0) }) {
        upstream.setValue(accept, forHTTPHeaderField: "Accept")
      }
      streamSegment(upstream, publicOnly: true, mediaType: mediaType, on: connection)
      return
    }
    if streaming || req.headers["range"] != nil || req.queryItems["h"] != nil {
      streamSegment(upstream, publicOnly: false, mediaType: mediaType, on: connection)
      return
    }

    redirectSession.dataTask(with: upstream) { [weak self] data, response, error in
      guard let self else {
        connection.cancel()
        return
      }
      guard error == nil, let httpResp = response as? HTTPURLResponse, let data else {
        self.sendResponse(connection, status: 502, headers: self.corsHeaders(), body: Data("Upstream segment error".utf8))
        return
      }
      var headers = self.corsHeaders()
      headers["Content-Type"] = httpResp.value(forHTTPHeaderField: "Content-Type") ?? "video/mp2t"
      headers["Accept-Ranges"] = "bytes"
      if let cr = httpResp.value(forHTTPHeaderField: "Content-Range") {
        headers["Content-Range"] = cr
      }
      headers["Cache-Control"] = "no-store"
      self.sendResponse(connection, status: httpResp.statusCode, headers: headers, body: data)
    }.resume()
  }

  static func isPlaybackHeader(_ key: String, _ value: String) -> Bool {
    let name = key.lowercased()
    let limit = name == "cookie" || name == "authorization" ? 16384 : 1024
    return name.range(of: "^[!#$%&'*+.^_`|~a-z0-9-]+$", options: .regularExpression) != nil &&
      name.range(of: "^(host$|connection$|content-length$|transfer-encoding$|proxy-|x-panda-|x-forwarded-|x-real-ip$|forwarded$|keep-alive$|te$|trailer$|upgrade$)", options: .regularExpression) == nil &&
      (1...limit).contains(value.utf8.count) && value.utf8.allSatisfy { (32...126).contains($0) }
  }

  private func streamSegment(_ request: URLRequest, publicOnly: Bool, mediaType: String?, on connection: NWConnection) {
    Task {
      var started = false
      var reader: SessionChunkReader?
      do {
        let response: HTTPURLResponse
        if publicOnly {
          guard let session = publicMediaSession else { throw URLError(.networkConnectionLost) }
          (reader, response) = try await publicRoutes.stream(request, session: session, followRedirects: true)
        } else {
          let local = SessionChunkReader()
          let delegate = SessionChunkDelegate(reader: local)
          local.retainedDelegate = delegate
          let task = airPlayMediaSession.dataTask(with: request)
          task.delegate = delegate
          local.attach(task)
          task.resume()
          reader = local
          response = try await local.waitForResponse()
        }
        guard let reader else { throw URLError(.badServerResponse) }
        defer { reader.cancel() }
        connection.stateUpdateHandler = { state in
          switch state {
          case .failed, .cancelled:
            reader.cancel()
          default:
            break
          }
        }
        let type = response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        guard !publicOnly || (!type.lowercased().contains("mpegurl") && !(300...399).contains(response.statusCode)) else {
          throw URLError(.badServerResponse)
        }
        var headers = corsHeaders()
        // A signed MP4 URL can lack both an extension and a useful MIME type.
        // Only fill in a missing/generic type on a successful media response.
        let mime = type.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased()
        let generic = mime == "application/octet-stream" || mime == "binary/octet-stream"
        let success = response.statusCode == 200 || response.statusCode == 206
        headers["Content-Type"] = success && generic ? (mediaType ?? type) : type
        headers["Content-Range"] = response.value(forHTTPHeaderField: "Content-Range")
        headers["Accept-Ranges"] = response.value(forHTTPHeaderField: "Accept-Ranges")
        headers["Cache-Control"] = "no-store"
        let length = request.httpMethod == "HEAD"
          ? response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? -1
          : response.expectedContentLength
        let identity = response.value(forHTTPHeaderField: "Content-Encoding") == nil
        let range = response.statusCode == 200 && identity
          ? Self.boundedRange(request.value(forHTTPHeaderField: "Range"), total: length) : nil
        var skip = range?.lowerBound ?? 0
        var remaining = range.map { $0.upperBound - $0.lowerBound + 1 } ?? -1
        if let range {
          let total = length >= 0 ? String(length) : "*"
          headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(total)"
          headers["Content-Length"] = String(remaining)
        } else if length >= 0 && identity {
          headers["Content-Length"] = String(length)
        }
        if range != nil || (response.statusCode == 206 && headers["Content-Range"] != nil) {
          headers["Accept-Ranges"] = "bytes"
        }
        started = true
        try await sendChunk(Self.responseHeader(status: range == nil ? response.statusCode : 206, headers: headers), on: connection)
        if request.httpMethod == "HEAD" {
          finishStream(on: connection)
          return
        }
        while var chunk = try await reader.nextChunk() {
          if skip > 0 {
            if skip >= Int64(chunk.count) {
              skip -= Int64(chunk.count)
              continue
            }
            chunk = chunk.dropFirst(Int(skip))
            skip = 0
          }
          if remaining > 0, Int64(chunk.count) > remaining {
            chunk = chunk.prefix(Int(remaining))
          }
          if remaining > 0 { remaining -= Int64(chunk.count) }
          if !chunk.isEmpty { try await sendChunk(Data(chunk), on: connection) }
          if remaining == 0 { break }
        }
        finishStream(on: connection)
      } catch {
        reader?.cancel()
        if started {
          connection.cancel()
        } else {
          sendResponse(connection, status: 502, headers: corsHeaders(),
            body: Data("Upstream segment error".utf8), headOnly: request.httpMethod == "HEAD")
        }
      }
    }
  }

  private func sendChunk(_ data: Data, on connection: NWConnection) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      connection.send(content: data, completion: .contentProcessed { error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      })
    }
  }

  // MARK: - Offline copies

  private func isOwnOfflineSource(_ url: URL) -> Bool {
    guard let components = ownMediaURL(url.absoluteString) else { return false }
    return components.path.hasPrefix("/__panda/seg/\(sessionSecret)") || components.path.hasPrefix("/__panda/playlist/\(sessionSecret)/")
  }

  private func handleOffline(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    guard let offline else {
      sendResponse(connection, status: 404, headers: corsHeaders(), body: Data())
      return
    }
    let action = String(req.path.dropFirst("/__panda/offline/".count))
    if action.hasPrefix(sessionSecret + "/"), req.method == "GET" || req.method == "HEAD" {
      serveOfflineFile(req, downloads: offline, file: offline.file(String(action.dropFirst(sessionSecret.count + 1))), on: connection)
      return
    }
    guard isAuthorizedHeader(req) else {
      sendResponse(connection, status: 401, headers: corsHeaders(), body: Data())
      return
    }
    let body = ((try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]) ?? [:]
    switch (action, req.method) {
    case ("status", "GET"):
      let data = (try? JSONSerialization.data(withJSONObject: offline.status())) ?? Data("{}".utf8)
      sendResponse(connection, status: 200, headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"], body: data)
    case ("start", "POST"):
      guard let id = body["id"] as? String, let url = body["url"] as? String, let format = body["format"] as? String,
            (try? offline.start(id: id, url: url, format: format)) != nil else {
        sendResponse(connection, status: 400, headers: corsHeaders(), body: Data())
        return
      }
      sendResponse(connection, status: 204, headers: corsHeaders(), body: Data())
    case ("stop", "POST"):
      if let id = body["id"] as? String { offline.stop(id: id) }
      sendResponse(connection, status: 204, headers: corsHeaders(), body: Data())
    case ("remove", "POST"):
      offline.remove(ids: ((body["ids"] as? [Any]) ?? []).prefix(500).compactMap { $0 as? String })
      sendResponse(connection, status: 204, headers: corsHeaders(), body: Data())
    case ("keepalive", "POST"):
      let active = max(0, (body["active"] as? NSNumber)?.intValue ?? 0)
      DispatchQueue.main.async { [weak self] in
        self?.onOfflineActive?(active)
      }
      sendResponse(connection, status: 204, headers: corsHeaders(), body: Data())
    default:
      sendResponse(connection, status: 404, headers: corsHeaders(), body: Data())
    }
  }

  private func serveOfflineFile(_ req: ParsedHTTPRequest, downloads: OfflineDownloads, file: URL?, on connection: NWConnection) {
    let headOnly = req.method == "HEAD"
    guard let file, var handle = try? FileHandle(forReadingFrom: file),
          var available = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value else {
      sendResponse(connection, status: 404, headers: corsHeaders(), body: Data(), headOnly: headOnly)
      return
    }
    let total = downloads.servedTotal(file)
    var headers = corsHeaders()
    headers["Content-Type"] = OfflineDownloads.contentType(file.pathExtension == "part" ? "media.mp4" : file.lastPathComponent)
    headers["Accept-Ranges"] = "bytes"
    headers["Cache-Control"] = "no-store"
    let start: Int64
    var end: Int64
    let status: Int
    switch OfflineDownloads.byteRange(req.headers["range"], total: total) {
    case .invalid:
      try? handle.close()
      headers["Content-Range"] = "bytes */\(total)"
      sendResponse(connection, status: 416, headers: headers, body: Data(), headOnly: headOnly)
      return
    case .none:
      start = 0
      end = total - 1
      status = 200
    case let .bytes(first, last):
      start = first
      end = last
      status = 206
    }
    if end >= available {
      try? handle.close()
      _ = downloads.awaitBytes(file, needed: end + 1, timeout: 8)
      available = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
      guard available > start, let next = try? FileHandle(forReadingFrom: file) else {
        headers["Content-Range"] = "bytes */\(total)"
        sendResponse(connection, status: 416, headers: headers, body: Data(), headOnly: headOnly)
        return
      }
      handle = next
      end = min(end, available - 1)
    }
    let length = end - start + 1
    if status == 206 { headers["Content-Range"] = "bytes \(start)-\(end)/\(total)" }
    headers["Content-Length"] = String(length)
    let head = Self.responseHeader(status: status, headers: headers)
    let reader = handle
    Task {
      defer { try? reader.close() }
      do {
        try await sendChunk(head, on: connection)
        if !headOnly {
          try reader.seek(toOffset: UInt64(start))
          var remaining = length
          while remaining > 0 {
            guard let data = try reader.read(upToCount: Int(min(remaining, 256 * 1024))), !data.isEmpty else { break }
            try await sendChunk(data, on: connection)
            remaining -= Int64(data.count)
          }
        }
        finishStream(on: connection)
      } catch {
        connection.cancel()
      }
    }
  }

  private func handleStorage(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    let rawKey = String(req.path.dropFirst("/__panda/storage/".count))
    let decodedKey = rawKey.removingPercentEncoding ?? rawKey
    guard Self.isValidStorageKey(decodedKey) else {
      sendResponse(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("Invalid key".utf8))
      return
    }
    let fileURL = storageRoot.appendingPathComponent("\(decodedKey).json")

    if req.method == "GET" {
      do {
        let data = try Data(contentsOf: fileURL)
        sendResponse(connection, status: 200, headers: [
          "Content-Type": "application/json; charset=utf-8",
          "Cache-Control": "no-store",
        ], body: data)
      } catch let error as NSError {
        let missing = error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
        sendResponse(connection, status: missing ? 404 : 500, headers: ["Content-Type": "text/plain"], body: Data())
      }
      return
    }

    if req.method == "PUT" {
      do {
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        try req.body.write(to: fileURL, options: .atomic)
        sendResponse(connection, status: 204, headers: [:], body: Data())
      } catch {
        sendResponse(connection, status: 500, headers: ["Content-Type": "text/plain"], body: Data(error.localizedDescription.utf8))
      }
      return
    }

    sendResponse(connection, status: 405, headers: ["Content-Type": "text/plain"], body: Data("Method Not Allowed".utf8))
  }

  private func handleNativeAction(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    let actionName = String(req.path.dropFirst("/__panda/native/".count))
    let payload = ((try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]) ?? [:]
    let event = NativeActionEvent(name: actionName, payload: payload)
    DispatchQueue.main.async { [weak self] in
      self?.onNativeAction?(event)
    }
    sendResponse(connection, status: 204, headers: [:], body: Data())
  }

  private func handleStatic(_ req: ParsedHTTPRequest, on connection: NWConnection) {
    var relPath = req.path
    if relPath == "/" || relPath.isEmpty {
      relPath = "/index.html"
    }
    let cleaned = relPath.removingPercentEncoding ?? relPath
    if cleaned.contains("..") {
      sendResponse(connection, status: 403, headers: ["Content-Type": "text/plain"], body: Data("Forbidden".utf8))
      return
    }
    let trimmed = cleaned.hasPrefix("/") ? String(cleaned.dropFirst()) : cleaned
    let candidate = webRoot.appendingPathComponent(trimmed).standardizedFileURL
    let rootPath = webRoot.path.hasSuffix("/") ? webRoot.path : webRoot.path + "/"
    guard candidate.path.hasPrefix(rootPath),
          let data = try? Data(contentsOf: candidate)
    else {
      sendResponse(connection, status: 404, headers: ["Content-Type": "text/plain"], body: Data("Not Found".utf8))
      return
    }
    let mime = Self.mimeType(for: candidate.pathExtension.lowercased())
    let cache = trimmed.hasPrefix("assets/") ? "public, max-age=31536000, immutable" : "no-cache"
    var headers: [String: String] = [
      "Content-Type": mime,
      "Cache-Control": cache,
      "Accept-Ranges": "bytes",
    ]
    if !data.isEmpty, let range = Self.staticRange(req.headers["range"], total: data.count) {
      headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(data.count)"
      let slice = data.subdata(in: range.lowerBound..<(range.upperBound + 1))
      sendResponse(connection, status: 206, headers: headers, body: slice, headOnly: req.method == "HEAD")
      return
    }
    sendResponse(connection, status: 200, headers: headers, body: data, headOnly: req.method == "HEAD")
  }

  // MARK: - HTTP Response Writer

  private func corsHeaders() -> [String: String] {
    [
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "GET, HEAD, POST, PUT, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, X-Panda-Token, Range",
    ]
  }

  private static func responseHeader(status: Int, headers: [String: String]) -> Data {
    var response = "HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))\r\n"
    for (k, v) in headers {
      let safeValue = v.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
      response += "\(k): \(safeValue)\r\n"
    }
    return Data((response + "Connection: close\r\n\r\n").utf8)
  }

  private func sendResponse(_ connection: NWConnection, status: Int, headers: [String: String], body: Data, headOnly: Bool = false) {
    var headers = headers
    if status != 204 { headers["Content-Length"] = String(body.count) }
    var packet = Self.responseHeader(status: status, headers: headers)
    if status != 204 && !headOnly {
      packet.append(body)
    }

    let closeQueue = queue
    connection.send(content: packet, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
      if error != nil {
        connection.cancel()
        return
      }
      Self.closeGracefully(connection, on: closeQueue)
    })
  }

  private func finishStream(on connection: NWConnection) {
    let closeQueue = queue
    connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
      if error != nil {
        connection.cancel()
        return
      }
      Self.closeGracefully(connection, on: closeQueue)
    })
  }

  private static func closeGracefully(_ connection: NWConnection, on queue: DispatchQueue) {
    let lock = NSLock()
    var closed = false
    var timer: DispatchWorkItem?
    let finish: () -> Void = {
      lock.lock()
      let shouldClose = !closed
      closed = true
      let work = timer
      timer = nil
      lock.unlock()
      work?.cancel()
      if shouldClose { connection.cancel() }
    }
    let fallback = DispatchWorkItem(block: finish)
    lock.lock()
    timer = fallback
    lock.unlock()
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
      finish()
    }
    queue.asyncAfter(deadline: .now() + 2, execute: fallback)
  }

  private static func staticRange(_ header: String?, total: Int) -> ClosedRange<Int>? {
    guard total > 0, let header, header.hasPrefix("bytes=") else { return nil }
    let spec = header.dropFirst(6).split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
    let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2, let start = Int(parts[0]), start >= 0, start < total else { return nil }
    let end: Int
    if parts[1].isEmpty {
      end = total - 1
    } else if let parsedEnd = Int(parts[1]), parsedEnd >= start {
      end = min(parsedEnd, total - 1)
    } else {
      return nil
    }
    return start...end
  }

  // MARK: - Utilities

  static func isPublicRouteURL(_ url: URL) -> Bool {
    guard PublicRouteProxy.isAllowedURL(url), let host = url.host else { return false }
    return (try? PublicRouteProxy.resolveHost(host)) != nil
  }

  static func generateSecret() -> String {
    var bytes = [UInt8](repeating: 0, count: 24)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  static func decodeBase64Url(_ input: String) -> String? {
    var base64 = input.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let rem = base64.count % 4
    if rem != 0 {
      base64 += String(repeating: "=", count: 4 - rem)
    }
    guard let data = Data(base64Encoded: base64) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func boundedRange(_ header: String?, total: Int64) -> ClosedRange<Int64>? {
    guard let header, header.hasPrefix("bytes=") else { return nil }
    let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2, let start = Int64(parts[0]), let end = Int64(parts[1]),
          start >= 0, end >= start, end - start < Int64.max, total < 0 || end < total else { return nil }
    return start...end
  }

  static func isValidStorageKey(_ key: String) -> Bool {
    guard !key.isEmpty, key.count <= 64, key != ".", !key.contains("..") else { return false }
    return key.unicodeScalars.allSatisfy { scalar in
      (scalar >= "a" && scalar <= "z")
        || (scalar >= "A" && scalar <= "Z")
        || (scalar >= "0" && scalar <= "9")
        || scalar == "-" || scalar == "_" || scalar == "."
    }
  }

  static func decompressBrotli(_ input: Data) -> Data? {
    if input.isEmpty { return Data() }
    let chunkSize = 65536
    let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
    defer { dstBuffer.deallocate() }

    var output = Data()
    return input.withUnsafeBytes { rawBuf -> Data? in
      guard let srcBase = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
      var stream = compression_stream(
        dst_ptr: dstBuffer,
        dst_size: chunkSize,
        src_ptr: srcBase,
        src_size: input.count,
        state: nil
      )
      guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) != COMPRESSION_STATUS_ERROR else {
        return nil
      }
      defer { compression_stream_destroy(&stream) }
      stream.src_ptr = srcBase
      stream.src_size = input.count

      while true {
        stream.dst_ptr = dstBuffer
        stream.dst_size = chunkSize
        let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
        let produced = chunkSize - stream.dst_size
        if produced > 0 {
          output.append(dstBuffer, count: produced)
        }
        switch status {
        case COMPRESSION_STATUS_OK:
          if produced == 0 && stream.src_size == 0 {
            return output
          }
        case COMPRESSION_STATUS_END:
          return output
        default:
          return nil
        }
      }
    }
  }

  static func mimeType(for ext: String) -> String {
    switch ext {
    case "html": return "text/html; charset=utf-8"
    case "js", "mjs": return "application/javascript; charset=utf-8"
    case "css": return "text/css; charset=utf-8"
    case "json": return "application/json; charset=utf-8"
    case "svg": return "image/svg+xml"
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "webp": return "image/webp"
    case "woff2": return "font/woff2"
    case "wasm": return "application/wasm"
    case "tsv": return "text/tab-separated-values; charset=utf-8"
    case "m3u8": return "application/vnd.apple.mpegurl; charset=utf-8"
    default: return "application/octet-stream"
    }
  }

  static func reasonPhrase(for status: Int) -> String {
    switch status {
    case 200: return "OK"
    case 204: return "No Content"
    case 206: return "Partial Content"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 413: return "Payload Too Large"
    case 416: return "Range Not Satisfiable"
    case 500: return "Internal Server Error"
    case 502: return "Bad Gateway"
    default: return "OK"
    }
  }
}
