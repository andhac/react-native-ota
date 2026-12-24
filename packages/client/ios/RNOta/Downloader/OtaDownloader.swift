import Foundation

/// M4 — Downloader core (iOS).
///
/// Fetches one package into `<ota>/downloads/<id>/`, resuming with HTTP Range where it is safe.
/// It never touches `state.json` or `slots/`, and does not verify what it fetched.
///
/// ``download(_:cancellation:onProgress:)`` blocks; call it from a background queue. A background
/// `URLSession` is not part of this class.
public final class OtaDownloader: @unchecked Sendable {
  private static let packageName = "package.zip"
  private static let partName = "package.zip.part"
  private static let resumeName = "resume"

  private let config: DownloadConfig
  private let io: FileIo
  private let downloadsDir: URL

  public init(config: DownloadConfig) {
    self.config = config
    self.io = config.fileIo
    self.downloadsDir = config.otaDirectory.appendingPathComponent(OtaPaths.downloadsDirName, isDirectory: true)
  }

  /// Where a completed package is left.
  public func packageFile(_ id: String) -> URL {
    directory(id).appendingPathComponent(Self.packageName)
  }

  /// Never throws. `onProgress` receives (received, expected) on a background queue.
  public func download(
    _ request: DownloadRequest,
    cancellation: DownloadCancellation = DownloadCancellation(),
    onProgress: ((Int64, Int64) -> Void)? = nil
  ) -> DownloadResult {
    if let reason = invalidReason(request) {
      return DownloadResult(reason: reason, attempts: 0)
    }
    let key = directory(request.id).path
    guard ActiveDownloads.shared.claim(key) else {
      return DownloadResult(reason: .alreadyInProgress, attempts: 0)
    }
    defer { ActiveDownloads.shared.release(key) }
    return run(request, cancellation: cancellation, onProgress: onProgress)
  }

  /// Removes the partial or completed package for `id`. Returns false, and removes nothing, while
  /// a download of it is running.
  @discardableResult
  public func discard(_ id: String) throws -> Bool {
    guard OtaStateCodec.isValidSlotId(id) else { throw BundleStoreException.invalidSlotId(id) }
    return try ActiveDownloads.shared.whileLocked { active in
      let directory = directory(id)
      if active.contains(directory.path) { return false }
      try io.removeItem(directory)
      return true
    }
  }

  /// Removes every download whose id is not in `keep`, except running ones. Returns their names.
  @discardableResult
  public func prune(keep: Set<String>) throws -> [String] {
    try ActiveDownloads.shared.whileLocked { active in
      let stale = try io.listDirectoryNames(downloadsDir)
        .filter { !keep.contains($0) && !active.contains(directory($0).path) }
        .sorted()
      for name in stale {
        try io.removeItem(downloadsDir.appendingPathComponent(name))
      }
      return stale
    }
  }

  // MARK: - Transfer

  private func run(
    _ request: DownloadRequest,
    cancellation: DownloadCancellation,
    onProgress: ((Int64, Int64) -> Void)?
  ) -> DownloadResult {
    var attempts = 0
    while true {
      do {
        if cancellation.isCancelled { throw Failure(.cancelled) }
        if let file = try completed(request) {
          onProgress?(request.expectedSize, request.expectedSize)
          return DownloadResult(reason: .none, file: file, attempts: attempts)
        }
        let resume = try onDisk(request.id) { try usableResume(request) }
        try requireSpace(request, resume)
        attempts += 1
        try attempt(request, resume: resume, cancellation: cancellation, onProgress: onProgress)
      } catch let failure as Failure {
        if !failure.retryable || attempts >= config.maxAttempts {
          return DownloadResult(reason: failure.reason, attempts: attempts, httpStatus: failure.httpStatus)
        }
        config.pause(backoffMillis(attempts), cancellation)
      } catch {
        return DownloadResult(reason: .ioFailure, attempts: attempts)
      }
    }
  }

  /// The finished package, promoting a partial that already has every byte.
  private func completed(_ request: DownloadRequest) throws -> URL? {
    try onDisk(request.id) {
      let done = packageFile(request.id)
      if io.isFile(done), size(done) == request.expectedSize { return done }
      if size(partFile(request.id)) == request.expectedSize, try readResume(request) != nil {
        return try finish(request.id)
      }
      if io.fileExists(done) { try io.removeItem(done) }
      return nil
    }
  }

  /// Fails before a request when what is left to write would not fit. The partial is kept, so the
  /// download resumes once space has been freed.
  private func requireSpace(_ request: DownloadRequest, _ resume: Resume?) throws {
    guard let free = config.freeSpace(directory(request.id)) else { return }
    let remaining = request.expectedSize - (resume?.offset ?? 0)
    if free - config.freeSpaceReserve - request.reservedBytes < remaining {
      throw Failure(.diskFull)
    }
  }

  /// One request. Returns once the package is complete.
  private func attempt(
    _ request: DownloadRequest,
    resume: Resume?,
    cancellation: DownloadCancellation,
    onProgress: ((Int64, Int64) -> Void)?
  ) throws {
    guard let url = URL(string: request.url) else { throw Failure(.invalidRequest) }

    var urlRequest = URLRequest(url: url)
    setHeaders(&urlRequest, resume)

    let transfer = Transfer(
      owner: self,
      request: request,
      resume: resume,
      onProgress: onProgress
    )
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = Double(config.idleTimeoutMillis) / 1_000
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: queue)
    defer { session.finishTasksAndInvalidate() }

    let task = session.dataTask(with: urlRequest)
    cancellation.onCancel { task.cancel() }
    defer { cancellation.onCancel(nil) }
    task.resume()
    transfer.finished.wait()

    if cancellation.isCancelled { throw Failure(.cancelled) }
    if let failure = transfer.failure { throw failure }
    try onDisk(request.id) { _ = try finish(request.id) }
  }

  fileprivate func setHeaders(_ urlRequest: inout URLRequest, _ resume: Resume?) {
    // Transparent compression would hide the real length and break byte ranges.
    urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if let resume {
      urlRequest.setValue("bytes=\(resume.offset)-", forHTTPHeaderField: "Range")
      urlRequest.setValue(resume.validator, forHTTPHeaderField: "If-Range")
    }
  }

  /// Decides what to do with a response. Returns the offset to write from.
  fileprivate func accept(_ response: HTTPURLResponse, _ request: DownloadRequest, _ resume: Resume?) throws -> Int64 {
    let status = response.statusCode
    if status == 416 {
      try onDisk(request.id) { try deletePartial(request.id) }
      throw Failure(.httpStatus, retryable: true, httpStatus: status)
    }
    guard status == 200 || status == 206 else {
      throw Failure(.httpStatus, retryable: Self.transientStatuses.contains(status), httpStatus: status)
    }
    // Checked before anything is written, so a captive portal page cannot damage a partial.
    if Self.isErrorPage(response.value(forHTTPHeaderField: "Content-Type")) {
      throw Failure(.unexpectedContentType, httpStatus: status)
    }

    // 200 means a new download, or the server ignored the range or the file changed.
    var offset: Int64 = 0
    if status == 206 {
      guard let resume, continues(response, request, resume) else {
        try onDisk(request.id) { try deletePartial(request.id) }
        throw Failure(.sizeMismatch, retryable: true, httpStatus: status)
      }
      offset = resume.offset
    }

    if let declared = response.value(forHTTPHeaderField: "Content-Length").flatMap({ Int64($0) }) {
      let remaining = request.expectedSize - offset
      if declared > remaining { throw Failure(.tooLarge, httpStatus: status) }
      if declared < remaining { throw Failure(.sizeMismatch, httpStatus: status) }
    }

    if offset == 0 {
      try onDisk(request.id) {
        try deletePartial(request.id)
        try writeResume(
          request,
          etag: response.value(forHTTPHeaderField: "ETag") ?? "",
          lastModified: response.value(forHTTPHeaderField: "Last-Modified") ?? ""
        )
      }
    }
    return offset
  }

  /// A 206 must be exactly the missing tail of the same file.
  private func continues(_ response: HTTPURLResponse, _ request: DownloadRequest, _ resume: Resume) -> Bool {
    let expected = "bytes \(resume.offset)-\(request.expectedSize - 1)/\(request.expectedSize)"
    guard response.value(forHTTPHeaderField: "Content-Range") == expected else { return false }
    // Some servers honour Range but ignore If-Range.
    let header = resume.validator == resume.etag ? "ETag" : "Last-Modified"
    guard let current = response.value(forHTTPHeaderField: header) else { return true }
    return current == resume.validator
  }

  // MARK: - Disk

  private func directory(_ id: String) -> URL {
    downloadsDir.appendingPathComponent(id, isDirectory: true)
  }

  fileprivate func partFile(_ id: String) -> URL {
    directory(id).appendingPathComponent(Self.partName)
  }

  private func resumeFile(_ id: String) -> URL {
    directory(id).appendingPathComponent(Self.resumeName)
  }

  private func size(_ file: URL) -> Int64 {
    let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
    return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
  }

  /// The partial to continue, or nil after removing one that cannot be continued safely.
  private func usableResume(_ request: DownloadRequest) throws -> Resume? {
    if let resume = try readResume(request), resume.offset > 0, resume.offset < request.expectedSize,
       !resume.validator.isEmpty {
      return resume
    }
    try deletePartial(request.id)
    return nil
  }

  private func readResume(_ request: DownloadRequest) throws -> Resume? {
    let part = partFile(request.id)
    let meta = resumeFile(request.id)
    guard io.isFile(part), io.isFile(meta) else { return nil }
    let lines = String(decoding: try io.readData(from: meta), as: UTF8.self)
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)
    guard lines.count >= 3, Int64(lines[0]) == request.expectedSize else { return nil }
    return Resume(offset: size(part), etag: lines[1], lastModified: lines[2])
  }

  private func writeResume(_ request: DownloadRequest, etag: String, lastModified: String) throws {
    let directory = directory(request.id)
    try io.createDirectory(directory)
    try io.writeAtomic(
      target: resumeFile(request.id),
      temporary: directory.appendingPathComponent("\(Self.resumeName).tmp"),
      bytes: Data("\(request.expectedSize)\n\(etag)\n\(lastModified)\n".utf8)
    )
  }

  private func finish(_ id: String) throws -> URL {
    let done = packageFile(id)
    try io.moveItem(from: partFile(id), to: done)
    try io.removeItem(resumeFile(id))
    return done
  }

  fileprivate func deletePartial(_ id: String) throws {
    try io.removeItem(partFile(id))
    try io.removeItem(resumeFile(id))
  }

  /// Turns a filesystem error into a failure, so it is not mistaken for a network error.
  @discardableResult
  fileprivate func onDisk<T>(_ id: String, _ body: () throws -> T) throws -> T {
    do {
      return try body()
    } catch let failure as Failure {
      throw failure
    } catch {
      if Self.isNoSpace(error) {
        // Give the space back to the host app.
        try? deletePartial(id)
        throw Failure(.diskFull)
      }
      throw Failure(.ioFailure)
    }
  }

  private static func isNoSpace(_ error: Error) -> Bool {
    if let store = error as? BundleStoreException { return store == .diskFull }
    let ns = error as NSError
    if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) { return true }
    if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return true }
    let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
    return underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOSPC)
  }

  // MARK: - Rules

  private static let transientStatuses: Set<Int> = [408, 429, 500, 502, 503, 504]
  private static let errorPageTypes: Set<String> = [
    "application/json", "application/xml", "application/xhtml+xml",
  ]

  private func invalidReason(_ request: DownloadRequest) -> DownloadFailureReason? {
    guard OtaStateCodec.isValidSlotId(request.id), request.expectedSize > 0, request.reservedBytes >= 0,
          let url = URL(string: request.url)
    else { return .invalidRequest }
    if request.expectedSize > config.maxPackageSize { return .tooLarge }
    return urlProblem(url)
  }

  fileprivate func urlProblem(_ url: URL) -> DownloadFailureReason? {
    guard let host = url.host, !host.isEmpty else { return .invalidRequest }
    switch url.scheme?.lowercased() {
    case "https": return nil
    case "http":
      let allowed = config.allowInsecureHttp && (!config.insecureHttpLoopbackOnly || Loopback.matches(url))
      return allowed ? nil : .insecureUrl
    default: return .invalidRequest
    }
  }

  /// Error pages and captive portals answer with text or an API body, never a package.
  private static func isErrorPage(_ contentType: String?) -> Bool {
    guard let contentType else { return false }
    let type = contentType.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
    return type.hasPrefix("text/") || errorPageTypes.contains(type)
  }

  private func backoffMillis(_ attempts: Int) -> Int {
    var delay = config.initialBackoffMillis
    for _ in 1..<max(attempts, 1) {
      delay = min(delay * 2, config.maxBackoffMillis)
    }
    return delay
  }
}

// MARK: - Internals

private struct Failure: Error {
  let reason: DownloadFailureReason
  let retryable: Bool
  let httpStatus: Int?

  init(_ reason: DownloadFailureReason, retryable: Bool = false, httpStatus: Int? = nil) {
    self.reason = reason
    self.retryable = retryable
    self.httpStatus = httpStatus
  }
}

private struct Resume {
  let offset: Int64
  let etag: String
  let lastModified: String

  /// A weak ETag cannot be used with If-Range.
  var validator: String {
    let strong = etag.hasPrefix("W/") ? "" : etag
    return strong.isEmpty ? lastModified : strong
  }
}

/// One request. All callbacks arrive on the session's serial delegate queue.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private static let maxRedirects = 5

  let finished = DispatchSemaphore(value: 0)
  private(set) var failure: Failure?

  private let owner: OtaDownloader
  private let request: DownloadRequest
  private let resume: Resume?
  private let onProgress: ((Int64, Int64) -> Void)?
  private var handle: FileHandle?
  private var received: Int64 = 0
  private var redirects = 0

  init(
    owner: OtaDownloader,
    request: DownloadRequest,
    resume: Resume?,
    onProgress: ((Int64, Int64) -> Void)?
  ) {
    self.owner = owner
    self.request = request
    self.resume = resume
    self.onProgress = onProgress
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    redirects += 1
    if redirects > Self.maxRedirects {
      failure = Failure(.httpStatus, httpStatus: response.statusCode)
    } else if let url = newRequest.url, let problem = owner.urlProblem(url) {
      failure = Failure(problem)
    }
    if failure != nil {
      completionHandler(nil)
      return
    }
    var next = newRequest
    owner.setHeaders(&next, resume)
    completionHandler(next)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard failure == nil, let http = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      return
    }
    do {
      let offset = try owner.accept(http, request, resume)
      handle = try owner.onDisk(request.id) { try open(at: offset) }
      received = offset
      completionHandler(.allow)
    } catch {
      failure = error as? Failure ?? Failure(.ioFailure)
      completionHandler(.cancel)
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard failure == nil, let handle else { return }
    do {
      if received + Int64(data.count) > request.expectedSize {
        try owner.onDisk(request.id) { try owner.deletePartial(request.id) }
        throw Failure(.tooLarge)
      }
      try owner.onDisk(request.id) { try handle.write(contentsOf: data) }
      received += Int64(data.count)
      onProgress?(received, request.expectedSize)
    } catch {
      failure = error as? Failure ?? Failure(.ioFailure)
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    do {
      try owner.onDisk(request.id) {
        try handle?.synchronize()
        try handle?.close()
      }
    } catch {
      failure = failure ?? (error as? Failure)
    }
    handle = nil
    if failure == nil, error != nil || received < request.expectedSize {
      failure = Failure(.network, retryable: true)
    }
    finished.signal()
  }

  /// Opens the partial for writing from `offset`, which is 0 or its current length.
  private func open(at offset: Int64) throws -> FileHandle {
    let part = owner.partFile(request.id)
    if offset == 0 {
      try Data().write(to: part)
    }
    let handle = try FileHandle(forWritingTo: part)
    try handle.seekToEnd()
    return handle
  }
}

/// Downloads running in this process, so two callers cannot write the same files.
private final class ActiveDownloads: @unchecked Sendable {
  static let shared = ActiveDownloads()

  private let lock = NSLock()
  private var keys: Set<String> = []

  func claim(_ key: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return keys.insert(key).inserted
  }

  func release(_ key: String) {
    lock.lock()
    defer { lock.unlock() }
    keys.remove(key)
  }

  func whileLocked<T>(_ body: (Set<String>) throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body(keys)
  }
}
