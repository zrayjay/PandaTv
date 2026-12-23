import CryptoKit
import Foundation
import Network

/// Offline copies of episodes, one directory per copy. The page hands over a loopback playback
/// address; everything is fetched back through the proxy, so source headers and filters still apply.
final class OfflineDownloads {
  enum ByteRange: Equatable {
    case none
    case invalid
    case bytes(Int64, Int64)
  }

  private struct Failure: Error {
    let code: String
  }

  private final class Entry {
    var state: String
    var error: String?
    var done: Int64 = 0
    var total: Int64 = 0
    var bytes: Int64 = 0
    var playable = false
    var expectedBytes: Int64 = 0

    init(state: String) {
      self.state = state
    }
  }

  private final class Job {
    let id: String
    let entry: Entry
    var task: Task<Void, Never>?
    var removed = false

    init(id: String, entry: Entry) {
      self.id = id
      self.entry = entry
    }
  }

  private struct Resource {
    let name: String
    let url: URL
  }

  private static let index = "index.m3u8"
  private static let manifest = "task.json"
  private static let network = "network"
  private static let storage = "storage"
  private static let unsupported = "unsupported"
  private static let parallel = 3
  private static let attempts = 3
  private static let chunk: Int64 = 8 * 1024 * 1024
  private static let maxPlaylistBytes = 8 * 1024 * 1024
  private static let minFreeToStart: Int64 = 300 * 1024 * 1024
  private static let minFreeToContinue: Int64 = 100 * 1024 * 1024
  private static let extensions: Set<String> = ["ts", "m4s", "mp4", "m4v", "m4a", "aac", "mp3", "vtt", "key", "cmfv", "cmfa"]

  private let root: URL
  private let isOwnAddress: (URL) -> Bool
  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  private var jobs: [String: Job] = [:]
  private var scanned = false
  private let monitor = NWPathMonitor()
  private var path: NWPath?
  // Every request goes to 127.0.0.1; a system proxy must never see it.
  private let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.httpShouldSetCookies = false
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.urlCache = nil
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = 3600
    config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
    return URLSession(configuration: config)
  }()

  init(root: URL, isOwnAddress: @escaping (URL) -> Bool) {
    self.root = root.standardizedFileURL
    self.isOwnAddress = isOwnAddress
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      self.lock.lock()
      self.path = path
      self.lock.unlock()
    }
    monitor.start(queue: DispatchQueue(label: "app.panda.ios.offline.network"))
  }

  deinit {
    monitor.cancel()
  }

  func close() {
    lock.lock()
    let running = Array(jobs.values)
    lock.unlock()
    running.forEach { $0.task?.cancel() }
    monitor.cancel()
    session.invalidateAndCancel()
  }

  func status() -> [String: Any] {
    scan()
    lock.lock()
    var tasks: [String: Any] = [:]
    var used: Int64 = 0
    for (id, entry) in entries {
      used += entry.bytes
      var value: [String: Any] = ["state": entry.state, "done": entry.done, "total": entry.total, "bytes": entry.bytes, "playable": entry.playable || entry.state == "done"]
      if let error = entry.error { value["error"] = error }
      tasks[id] = value
    }
    let network = Self.kind(path)
    lock.unlock()
    return ["tasks": tasks, "used": used, "free": freeSpace(), "network": network]
  }

  func start(id: String, url: String, format: String) throws {
    guard Self.isValidId(id), format == "hls" || format == "mp4",
          let source = URL(string: url), isOwnAddress(source) else { throw Failure(code: "invalid") }
    scan()
    lock.lock()
    let previous = jobs[id]
    let previousEntry = entries[id]
    lock.unlock()
    if previousEntry?.state == "done" { return }
    previous?.task?.cancel()

    // A fresh entry, so a stopped run that is still unwinding can't overwrite this one.
    let entry = Entry(state: "running")
    if let previousEntry {
      entry.done = previousEntry.done
      entry.total = previousEntry.total
      entry.bytes = previousEntry.bytes
      entry.playable = previousEntry.playable
      entry.expectedBytes = previousEntry.expectedBytes
    }
    let job = Job(id: id, entry: entry)
    let waitFor = previous?.task
    lock.lock()
    entries[id] = entry
    jobs[id] = job
    job.task = Task.detached(priority: .utility) { [weak self] in
      _ = await waitFor?.value
      await self?.run(job, source: source, format: format)
    }
    lock.unlock()
  }

  func stop(id: String) {
    lock.lock()
    let task = jobs[id]?.task
    lock.unlock()
    task?.cancel()
  }

  func remove(ids: [String]) {
    scan()
    for id in ids where Self.isValidId(id) {
      lock.lock()
      entries[id] = nil
      let job = jobs[id]
      job?.removed = true
      lock.unlock()
      if let job {
        job.task?.cancel()
      } else {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
      }
    }
  }

  /// The file to serve for `<id>/<name>`. Finished copies are complete; a running copy exposes the playable prefix.
  func file(_ path: String) -> URL? {
    guard let slash = path.firstIndex(of: "/") else { return nil }
    let id = String(path[..<slash])
    let name = String(path[path.index(after: slash)...])
    guard Self.isValidId(id), Self.isValidFileName(name) else { return nil }
    scan()
    lock.lock()
    let entry = entries[id]
    lock.unlock()
    guard let entry else { return nil }
    let dir = root.appendingPathComponent(id, isDirectory: true)
    let url = dir.appendingPathComponent(name)
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
      if entry.state == "done" { return url }
      if name.hasSuffix(".m3u8") || name.hasPrefix("r/") || name == "media.mp4" { return url }
      return nil
    }
    if name == "media.mp4", entry.playable {
      let part = dir.appendingPathComponent("media.mp4.part")
      if FileManager.default.fileExists(atPath: part.path) { return part }
    }
    return nil
  }

  func servedTotal(_ file: URL) -> Int64 {
    let current = Self.fileSize(file) ?? 0
    let parent = file.deletingLastPathComponent()
    let id = parent.lastPathComponent == "r" ? parent.deletingLastPathComponent().lastPathComponent : parent.lastPathComponent
    lock.lock()
    let expected = entries[id]?.expectedBytes ?? 0
    lock.unlock()
    return file.lastPathComponent.hasPrefix("media.mp4") && expected > 0 ? expected : current
  }

  func awaitBytes(_ file: URL, needed: Int64, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while (Self.fileSize(file) ?? 0) < needed {
      let id = file.deletingLastPathComponent().lastPathComponent
      lock.lock()
      let state = entries[id]?.state
      lock.unlock()
      if state != "running" { return (Self.fileSize(file) ?? 0) >= needed }
      if Date() >= deadline { return (Self.fileSize(file) ?? 0) >= needed }
      Thread.sleep(forTimeInterval: 0.04)
    }
    return true
  }

  // MARK: - Jobs

  private func scan() {
    lock.lock()
    defer { lock.unlock() }
    guard !scanned else { return }
    scanned = true
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var rootURL = root
    try? rootURL.setResourceValues(excluded)
    let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
    for dir in dirs where Self.isValidId(dir.lastPathComponent) {
      guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
      let manifest = (try? Data(contentsOf: dir.appendingPathComponent(Self.manifest)))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      let complete = manifest?["complete"] as? Bool == true
      let entry = Entry(state: complete ? "done" : "partial")
      entry.bytes = complete ? ((manifest?["bytes"] as? NSNumber)?.int64Value ?? Self.size(of: dir)) : Self.size(of: dir)
      if complete {
        entry.done = 1
        entry.total = 1
        entry.playable = true
      } else {
        entry.playable = Self.playableCopy(dir, format: manifest?["format"] as? String)
        let savedExpected = (manifest?["expectedBytes"] as? NSNumber)?.int64Value ?? 0
        if savedExpected > 0 {
          entry.expectedBytes = savedExpected
          entry.total = savedExpected
          entry.done = Self.fileSize(dir.appendingPathComponent("media.mp4.part")) ?? entry.bytes
        }
      }
      entries[dir.lastPathComponent] = entry
    }
  }

  private func run(_ job: Job, source: URL, format: String) async {
    let dir = root.appendingPathComponent(job.id, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try ensureSpace(Self.minFreeToStart)
      try writeManifest(dir, format: format, complete: false, bytes: job.entry.bytes, expectedBytes: job.entry.expectedBytes)
      if format == "mp4" {
        try await fetchMP4(job, source: source, target: dir.appendingPathComponent("media.mp4"))
      } else {
        try await fetchHLS(job, source: source, dir: dir)
      }
      let bytes = Self.size(of: dir)
      try writeManifest(dir, format: format, complete: true, bytes: bytes, expectedBytes: bytes)
      update(job) { entry in
        entry.bytes = bytes
        entry.total = max(entry.total, 1)
        entry.done = entry.total
        entry.playable = true
        entry.expectedBytes = bytes
        entry.state = "done"
      }
    } catch {
      let bytes = Self.size(of: dir)
      let cancelled = Task.isCancelled
      update(job) { entry in
        entry.bytes = bytes
        entry.playable = Self.playableCopy(dir, format: format)
        if cancelled {
          entry.state = "partial"
        } else {
          entry.state = "failed"
          entry.error = Self.code(for: error)
        }
      }
    }
    if finish(job) { try? FileManager.default.removeItem(at: dir) }
  }

  /// Forgets a finished job; true when its copy was removed meanwhile.
  private func finish(_ job: Job) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if jobs[job.id] === job { jobs[job.id] = nil }
    return job.removed
  }

  private func update(_ job: Job, _ change: (Entry) -> Void) {
    lock.lock()
    change(job.entry)
    lock.unlock()
  }

  private func fetchHLS(_ job: Job, source: URL, dir: URL) async throws {
    var resources: [String: Resource] = [:]
    var order: [String] = []
    var playlists: [(String, String)] = []
    let register: (URL, String) -> String = { url, fallback in
      let name = Self.resourceName(url, fallback: fallback)
      if resources[name] == nil {
        resources[name] = Resource(name: name, url: url)
        order.append(name)
      }
      return name
    }

    let top = try await fetchText(source)
    let lines = top.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
      var best: (tag: String, url: URL, bandwidth: Int64)?
      for (index, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") {
        guard let uri = lines[(index + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else { continue }
        let bandwidth = Self.attribute(line, "BANDWIDTH").flatMap { Int64($0) } ?? 0
        if best == nil || bandwidth > best!.bandwidth {
          let url = try resolve(source, uri)
          best = (line, url, bandwidth)
        }
      }
      guard let best else { throw Failure(code: Self.unsupported) }
      var master = "#EXTM3U\n"
      var renditions = 0
      for line in lines {
        if line.hasPrefix("#EXT-X-VERSION:") || line == "#EXT-X-INDEPENDENT-SEGMENTS" {
          master += line + "\n"
        } else if line.hasPrefix("#EXT-X-MEDIA:") {
          if let uri = Self.attribute(line, "URI") {
            let name = "m\(renditions).m3u8"
            renditions += 1
            let url = try resolve(source, uri)
            let text = try await fetchText(url)
            let rewritten = try mediaPlaylist(text, base: url, register: register)
            playlists.append((name, rewritten))
            master += Self.replaceURI(line, with: name) + "\n"
          } else {
            master += line + "\n"
          }
        }
      }
      let variant = try await fetchText(best.url)
      let rewritten = try mediaPlaylist(variant, base: best.url, register: register)
      playlists.append(("v0.m3u8", rewritten))
      master += best.tag + "\nv0.m3u8\n"
      playlists.append((Self.index, master))
    } else {
      let rewritten = try mediaPlaylist(top, base: source, register: register)
      playlists.append((Self.index, rewritten))
    }
    guard !order.isEmpty else { throw Failure(code: Self.unsupported) }

    let folder = dir.appendingPathComponent("r", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var pending: [Resource] = []
    var present: Int64 = 0
    var bytes: Int64 = 0
    for name in order {
      let target = folder.appendingPathComponent(name)
      if let size = Self.fileSize(target) {
        present += 1
        bytes += size
      } else if let resource = resources[name] {
        pending.append(resource)
      }
    }
    update(job) { entry in
      entry.total = Int64(order.count)
      entry.done = present
      entry.bytes = bytes
    }
    try publishPlaylists(dir, playlists: playlists, complete: false)
    update(job) { entry in entry.playable = Self.playableCopy(dir, format: "hls") }
    try await withThrowingTaskGroup(of: Int64.self) { group in
      var queue = pending.makeIterator()
      for _ in 0..<min(Self.parallel, pending.count) {
        if let resource = queue.next() {
          group.addTask { try await self.fetchResource(resource.url, to: folder.appendingPathComponent(resource.name)) }
        }
      }
      while let size = try await group.next() {
        update(job) { entry in
          entry.done += 1
          entry.bytes += size
        }
        try publishPlaylists(dir, playlists: playlists, complete: false)
        update(job) { entry in entry.playable = Self.playableCopy(dir, format: "hls") }
        if let resource = queue.next() {
          group.addTask { try await self.fetchResource(resource.url, to: folder.appendingPathComponent(resource.name)) }
        }
      }
    }
    try Task.checkCancellation()
    try publishPlaylists(dir, playlists: playlists, complete: true)
    update(job) { entry in entry.playable = true }
  }

  private func publishPlaylists(_ dir: URL, playlists: [(String, String)], complete: Bool) throws {
    let ordered = playlists.sorted { left, right in
      (left.0 == Self.index ? 1 : 0) < (right.0 == Self.index ? 1 : 0)
    }
    for (name, text) in ordered {
      let body = complete ? text : Self.prefixPlaylist(text, dir: dir)
      guard let body else { continue }
      try Data(body.utf8).write(to: dir.appendingPathComponent(name), options: .atomic)
    }
  }

  private func mediaPlaylist(_ text: String, base: URL, register: (URL, String) -> String) throws -> String {
    let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    guard !lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) else { throw Failure(code: Self.unsupported) }
    var out = ""
    var ended = false
    for line in lines where !line.isEmpty {
      if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:") {
        guard let uri = Self.attribute(line, "URI"), !uri.hasPrefix("data:") else {
          out += line + "\n"
          continue
        }
        let name = register(try resolve(base, uri), line.hasPrefix("#EXT-X-KEY:") ? "key" : "mp4")
        out += Self.replaceURI(line, with: "r/" + name) + "\n"
      } else if line.hasPrefix("#") {
        // Low-latency parts, preload hints and similar point at more remote files.
        if line.contains("URI=\"") { continue }
        if line == "#EXT-X-ENDLIST" { ended = true }
        out += line + "\n"
      } else {
        out += "r/" + register(try resolve(base, line), "ts") + "\n"
      }
    }
    if !ended { out += "#EXT-X-ENDLIST\n" }
    return out
  }

  private func resolve(_ base: URL, _ reference: String) throws -> URL {
    guard let url = URL(string: reference, relativeTo: base)?.absoluteURL, isOwnAddress(url) else {
      throw Failure(code: Self.unsupported)
    }
    return url
  }

  private func fetchText(_ url: URL) async throws -> String {
    var lastError: Error = Failure(code: Self.network)
    for attempt in 0..<Self.attempts {
      try Task.checkCancellation()
      do {
        let (data, response) = try await session.data(for: URLRequest(url: url))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
          throw Failure(code: Self.network)
        }
        guard data.count <= Self.maxPlaylistBytes, let text = String(data: data, encoding: .utf8),
              text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
          throw Failure(code: Self.unsupported)
        }
        return text
      } catch let failure as Failure where failure.code == Self.unsupported {
        throw failure
      } catch {
        try Task.checkCancellation()
        lastError = error
        try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_500_000_000)
      }
    }
    throw lastError
  }

  private func fetchResource(_ url: URL, to target: URL) async throws -> Int64 {
    var lastError: Error = Failure(code: Self.network)
    for attempt in 0..<Self.attempts {
      try Task.checkCancellation()
      do {
        try ensureSpace(Self.minFreeToContinue)
        let (temporary, response) = try await session.download(for: URLRequest(url: url))
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let size = Self.fileSize(temporary), size > 0 else { throw Failure(code: Self.network) }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temporary, to: target)
        return size
      } catch let failure as Failure where failure.code == Self.storage {
        throw failure
      } catch {
        try Task.checkCancellation()
        if Self.isNoSpace(error) { throw Failure(code: Self.storage) }
        lastError = error
        try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_500_000_000)
      }
    }
    throw lastError
  }

  /// Fetches the file in Range chunks appended to `<name>.part`, so a stopped copy resumes.
  private func fetchMP4(_ job: Job, source: URL, target: URL) async throws {
    let part = target.appendingPathExtension("part")
    if !FileManager.default.fileExists(atPath: part.path) {
      FileManager.default.createFile(atPath: part.path, contents: nil)
    }
    var offset = Self.fileSize(part) ?? 0
    var total: Int64 = -1
    var failures = 0
    while total < 0 || offset < total {
      try Task.checkCancellation()
      do {
        try ensureSpace(Self.minFreeToContinue)
        var request = URLRequest(url: source)
        request.setValue("bytes=\(offset)-\(offset + Self.chunk - 1)", forHTTPHeaderField: "Range")
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw Failure(code: Self.network) }
        if http.statusCode == 416, offset > 0 { break }
        if http.statusCode == 200 {
          try? FileManager.default.removeItem(at: part)
          try FileManager.default.moveItem(at: temporary, to: part)
          offset = Self.fileSize(part) ?? 0
          total = offset
          break
        }
        guard http.statusCode == 206, let size = Self.fileSize(temporary), size > 0 else { throw Failure(code: Self.network) }
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let value = range.split(separator: "/").last.flatMap({ Int64($0) }) {
          total = value
        }
        try Self.append(temporary, to: part)
        offset += size
        failures = 0
        let done = offset
        let known = total
        let playable = done >= 256 * 1024 && Self.mp4FastStart(part)
        update(job) { entry in
          entry.done = done
          entry.bytes = done
          if known > 0 {
            entry.total = known
            entry.expectedBytes = known
          }
          if playable { entry.playable = true }
        }
        if known > 0 {
          try? writeManifest(part.deletingLastPathComponent(), format: "mp4", complete: false, bytes: done, expectedBytes: known)
        }
        if total < 0 && size < Self.chunk { break }
      } catch let failure as Failure where failure.code == Self.storage {
        throw failure
      } catch {
        try Task.checkCancellation()
        if Self.isNoSpace(error) { throw Failure(code: Self.storage) }
        failures += 1
        if failures >= Self.attempts { throw error }
        try await Task.sleep(nanoseconds: UInt64(failures) * 1_500_000_000)
      }
    }
    guard offset > 0 else { throw Failure(code: Self.network) }
    try? FileManager.default.removeItem(at: target)
    try FileManager.default.moveItem(at: part, to: target)
    update(job) { entry in entry.playable = true }
  }

  private func ensureSpace(_ minimum: Int64) throws {
    let free = freeSpace()
    if free > 0 && free < minimum { throw Failure(code: Self.storage) }
  }

  private func freeSpace() -> Int64 {
    let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
    return Int64(values?.volumeAvailableCapacity ?? 0)
  }

  private func writeManifest(_ dir: URL, format: String, complete: Bool, bytes: Int64, expectedBytes: Int64 = 0) throws {
    var value: [String: Any] = ["format": format, "complete": complete, "bytes": bytes]
    if expectedBytes > 0 { value["expectedBytes"] = expectedBytes }
    let data = try JSONSerialization.data(withJSONObject: value)
    try data.write(to: dir.appendingPathComponent(Self.manifest), options: .atomic)
  }

  // MARK: - Helpers

  static func isValidId(_ id: String) -> Bool {
    !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy { scalar in
      (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z") || (scalar >= "0" && scalar <= "9")
        || scalar == "-" || scalar == "_"
    }
  }

  static func isValidFileName(_ name: String) -> Bool {
    name.range(of: #"^(index\.m3u8|[mv][0-9]{1,3}\.m3u8|media\.mp4|r/[0-9a-f]{24}\.[a-z0-9]{1,5})$"#, options: .regularExpression) != nil
  }

  static func playableCopy(_ dir: URL, format: String?) -> Bool {
    if format == "mp4" {
      if fileSize(dir.appendingPathComponent("media.mp4")) != nil { return true }
      let part = dir.appendingPathComponent("media.mp4.part")
      return (fileSize(part) ?? 0) >= 256 * 1024 && mp4FastStart(part)
    }
    let index = dir.appendingPathComponent(Self.index)
    guard let text = try? String(contentsOf: index, encoding: .utf8) else { return false }
    return prefixPlaylist(text, dir: dir) != nil || text.contains("#EXT-X-ENDLIST")
  }

  static func prefixPlaylist(_ text: String, dir: URL) -> String? {
    func ready(_ uri: String) -> Bool {
      (fileSize(dir.appendingPathComponent(uri)) ?? 0) > 0
    }
    let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
      let refs = lines.filter { !$0.isEmpty && !$0.hasPrefix("#") } + lines.compactMap { attribute($0, "URI") }
      return !refs.isEmpty && refs.allSatisfy(ready) ? lines.filter { $0 != "#EXT-X-ENDLIST" }.joined(separator: "\n") + "\n" : nil
    }
    var header: [String] = []
    var kept: [String] = []
    var pending: [String] = []
    var media = 0
    func refsReady(_ lines: [String]) -> Bool {
      lines.allSatisfy { line in
        guard line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:") else { return true }
        guard let uri = attribute(line, "URI") else { return true }
        return ready(uri)
      }
    }
    for line in lines {
      if line.isEmpty || line == "#EXT-X-ENDLIST" || line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") || line.hasPrefix("#EXT-X-START:") { continue }
      let mediaUri = !line.hasPrefix("#")
      let segmentTag = line.hasPrefix("#EXTINF:") || line.hasPrefix("#EXT-X-BYTERANGE:") ||
        line.hasPrefix("#EXT-X-DISCONTINUITY") || line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") ||
        line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:")
      if mediaUri || segmentTag {
        pending.append(line)
        if !mediaUri { continue }
        if !refsReady(pending) || !ready(line) { break }
        kept.append(contentsOf: pending)
        pending.removeAll()
        media += 1
        continue
      }
      if media == 0 && pending.isEmpty { header.append(line) } else { pending.append(line) }
    }
    guard media > 0 else { return nil }
    var out = ""
    var inserted = false
    for line in header {
      out += line + "\n"
      if !inserted && line == "#EXTM3U" {
        out += "#EXT-X-PLAYLIST-TYPE:EVENT\n#EXT-X-START:TIME-OFFSET=0\n"
        inserted = true
      }
    }
    if !inserted { out += "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:EVENT\n#EXT-X-START:TIME-OFFSET=0\n" }
    for line in kept { out += line + "\n" }
    return out
  }

  static func mp4FastStart(_ file: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: file), let total = fileSize(file), total >= 16 else { return false }
    defer { try? handle.close() }
    var offset: Int64 = 0
    let limit = min(total, 8 * 1024 * 1024)
    while offset + 8 <= limit {
      try? handle.seek(toOffset: UInt64(offset))
      guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return false }
      let size32 = header.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
      let type = String(bytes: header.suffix(4), encoding: .ascii) ?? ""
      let box: Int64
      if size32 == 1 {
        guard let wide = try? handle.read(upToCount: 8), wide.count == 8 else { return false }
        box = wide.reduce(Int64(0)) { ($0 << 8) | Int64($1) }
      } else if size32 == 0 {
        box = total - offset
      } else {
        box = Int64(size32)
      }
      if box < 8 { return false }
      if type == "moov" { return true }
      if type == "mdat" { return false }
      offset += box
    }
    return false
  }

  static func contentType(_ name: String) -> String {
    switch (name as NSString).pathExtension.lowercased() {
    case "m3u8": return "application/vnd.apple.mpegurl; charset=utf-8"
    case "mp4", "m4v", "m4s", "cmfv": return "video/mp4"
    case "m4a", "cmfa": return "audio/mp4"
    case "aac": return "audio/aac"
    case "mp3": return "audio/mpeg"
    case "vtt": return "text/vtt; charset=utf-8"
    case "key": return "application/octet-stream"
    default: return "video/mp2t"
    }
  }

  static func byteRange(_ header: String?, total: Int64) -> ByteRange {
    guard let header else { return .none }
    let value = header.trimmingCharacters(in: .whitespaces)
    guard total > 0, value.hasPrefix("bytes="), !value.contains(",") else { return .invalid }
    let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return .invalid }
    if parts[0].isEmpty {
      guard let suffix = Int64(parts[1]), suffix > 0 else { return .invalid }
      return .bytes(max(0, total - suffix), total - 1)
    }
    guard let start = Int64(parts[0]), start < total else { return .invalid }
    let end = parts[1].isEmpty ? total - 1 : (Int64(parts[1]).map { min($0, total - 1) } ?? -1)
    return end >= start ? .bytes(start, end) : .invalid
  }

  static func attribute(_ tag: String, _ name: String) -> String? {
    guard let match = tag.range(of: "(?:^|[:,])\(name)=(\"[^\"]*\"|[^,]*)", options: .regularExpression) else { return nil }
    let pair = tag[match].drop { $0 == ":" || $0 == "," }
    return String(pair.dropFirst(name.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
  }

  private static func replaceURI(_ tag: String, with uri: String) -> String {
    tag.replacingOccurrences(of: #"URI="[^"]*""#, with: "URI=\"\(uri)\"", options: .regularExpression)
  }

  private static func resourceName(_ url: URL, fallback: String) -> String {
    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let identity = components?.queryItems?.first(where: { $0.name == "u" })?.value.flatMap(LocalProxyServer.decodeBase64Url)
      ?? (url.path + "?" + (url.query ?? ""))
    let path = identity.split(separator: "?", maxSplits: 1).first.map(String.init) ?? identity
    let last = path.split(separator: "/").last.map(String.init) ?? ""
    let ext = (last as NSString).pathExtension.lowercased()
    let digest = Insecure.SHA1.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    return String(digest.prefix(24)) + "." + (extensions.contains(ext) ? ext : fallback)
  }

  private static func kind(_ path: NWPath?) -> String {
    guard let path else { return "unknown" }
    guard path.status == .satisfied else { return "none" }
    if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) { return "wifi" }
    if path.usesInterfaceType(.cellular) || path.isExpensive { return "cellular" }
    return "wifi"
  }

  private static func code(for error: Error) -> String {
    if let failure = error as? Failure { return failure.code == "invalid" ? unsupported : failure.code }
    return isNoSpace(error) ? storage : network
  }

  private static func isNoSpace(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError { return true }
    if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC) { return true }
    return (nsError.userInfo[NSUnderlyingErrorKey] as? Error).map(isNoSpace) ?? false
  }

  private static func fileSize(_ url: URL) -> Int64? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          (attributes[.type] as? FileAttributeType) == .typeRegular else { return nil }
    return (attributes[.size] as? NSNumber)?.int64Value
  }

  private static func size(of dir: URL) -> Int64 {
    guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
    var total: Int64 = 0
    for case let file as URL in walker {
      let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
    }
    return total
  }

  private static func append(_ source: URL, to target: URL) throws {
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: target)
    defer { try? output.close() }
    try output.seekToEnd()
    while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
      try output.write(contentsOf: data)
    }
  }
}
