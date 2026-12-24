import Foundation

/// What to download. `id` is the release id; it names `downloads/<id>/`.
/// `expectedSize` is the manifest's `packageSize`.
public struct DownloadRequest: Equatable, Sendable {
  public var id: String
  public var url: String
  public var expectedSize: Int64

  public init(id: String, url: String, expectedSize: Int64) {
    self.id = id
    self.url = url
    self.expectedSize = expectedSize
  }
}

public struct DownloadConfig: Sendable {
  public var otaDirectory: URL
  /// Requests made by one ``OtaDownloader/download(_:cancellation:onProgress:)`` call before it
  /// gives up.
  public var maxAttempts: Int
  public var initialBackoffMillis: Int
  public var maxBackoffMillis: Int
  /// Longest wait for the next bytes before the attempt is abandoned.
  public var idleTimeoutMillis: Int
  /// Permits `http://`. For local development and tests only.
  public var allowInsecureHttp: Bool
  public var fileIo: FileIo
  /// Waits between attempts; returns early when cancelled.
  public var pause: @Sendable (Int, DownloadCancellation) -> Void

  public init(
    otaDirectory: URL,
    maxAttempts: Int = 5,
    initialBackoffMillis: Int = 1_000,
    maxBackoffMillis: Int = 30_000,
    idleTimeoutMillis: Int = 30_000,
    allowInsecureHttp: Bool = false,
    fileIo: FileIo = RealFileIo(),
    pause: @escaping @Sendable (Int, DownloadCancellation) -> Void = { millis, cancellation in
      cancellation.wait(milliseconds: millis)
    }
  ) {
    precondition(maxAttempts >= 1, "maxAttempts must be >= 1")
    precondition(initialBackoffMillis >= 0 && maxBackoffMillis >= initialBackoffMillis, "invalid backoff")
    precondition(idleTimeoutMillis > 0, "timeouts must be positive")
    self.otaDirectory = otaDirectory
    self.maxAttempts = maxAttempts
    self.initialBackoffMillis = initialBackoffMillis
    self.maxBackoffMillis = maxBackoffMillis
    self.idleTimeoutMillis = idleTimeoutMillis
    self.allowInsecureHttp = allowInsecureHttp
    self.fileIo = fileIo
    self.pause = pause
  }
}

public enum DownloadFailureReason: String, Sendable, Equatable {
  case none
  /// Bad id, size or URL.
  case invalidRequest
  /// Plain HTTP, directly or through a redirect.
  case insecureUrl
  case alreadyInProgress
  case cancelled
  /// Connection failure, stall or truncated body.
  case network
  case httpStatus
  case unexpectedContentType
  /// The server's length or range does not match ``DownloadRequest/expectedSize``.
  case sizeMismatch
  /// More bytes than ``DownloadRequest/expectedSize``.
  case tooLarge
  case diskFull
  case ioFailure
}

/// Outcome of a download. `file` is set only on success. The bytes are **not** verified: hashes and
/// signatures are the Verifier's job.
public struct DownloadResult: Equatable, Sendable {
  public var reason: DownloadFailureReason
  public var file: URL?
  public var attempts: Int
  public var httpStatus: Int?

  public var isComplete: Bool { reason == .none }

  public init(reason: DownloadFailureReason, file: URL? = nil, attempts: Int, httpStatus: Int? = nil) {
    self.reason = reason
    self.file = file
    self.attempts = attempts
    self.httpStatus = httpStatus
  }
}

/// Cancels one download from any thread, without blocking it. The partial file is kept for a later
/// resume.
public final class DownloadCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private let signal = DispatchSemaphore(value: 0)
  private var cancelled = false
  private var abort: (() -> Void)?

  public init() {}

  public var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  public func cancel() {
    lock.lock()
    let first = !cancelled
    cancelled = true
    let block = abort
    lock.unlock()
    if first { signal.signal() }
    block?()
  }

  /// Waits up to `milliseconds`; true if cancelled.
  @discardableResult
  public func wait(milliseconds: Int) -> Bool {
    if isCancelled { return true }
    if signal.wait(timeout: .now() + .milliseconds(milliseconds)) == .success {
      signal.signal()
      return true
    }
    return isCancelled
  }

  func onCancel(_ block: (() -> Void)?) {
    lock.lock()
    abort = block
    let runNow = cancelled
    lock.unlock()
    if runNow { block?() }
  }
}
