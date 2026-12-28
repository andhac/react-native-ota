import Foundation

/// What the framework module does, without React types so that it can be tested. Answers are the
/// dictionaries and values JavaScript receives. Mirrors `OtaBridge.kt`.
///
/// No method blocks the caller, and every `done` is called exactly once, on another thread.
final class OtaBridge: @unchecked Sendable {
  typealias Answer = [String: Any]
  typealias Executor = (@escaping () -> Void) -> Void
  typealias RunInstall = (OtaRuntime, ReleaseOffer, DownloadCancellation, @escaping (InstallProgress) -> Void)
    -> InstallResult

  // Shared, so that reloading JavaScript does not add queues. An install is never queued behind
  // another: a second one is refused at once. Readiness and retreats have their own queue, so that
  // no install can delay them.
  private static let installQueue = DispatchQueue(label: "com.rnota.install", qos: .utility, attributes: .concurrent)
  private static let controlQueue = DispatchQueue(label: "com.rnota.control", qos: .userInitiated)

  private let runtime: () -> OtaRuntime?
  private let emit: (Answer) -> Void
  private let installs: Executor
  private let control: Executor
  private let reload: (() -> Void)?
  private let runInstall: RunInstall
  // JavaScript creates the module, so this is the launch that loaded the instance asking.
  private let launch: Int?

  private let cancellationLock = NSLock()
  private var cancellations: [String: DownloadCancellation] = [:]

  private let eventLock = NSLock()
  private var open = true

  init(
    runtime: @escaping () -> OtaRuntime?,
    emit: @escaping (Answer) -> Void,
    installs: Executor? = nil,
    control: Executor? = nil,
    reload: (() -> Void)? = nil,
    runInstall: RunInstall? = nil
  ) {
    self.runtime = runtime
    self.emit = emit
    self.installs = installs ?? { block in OtaBridge.installQueue.async(execute: block) }
    self.control = control ?? { block in OtaBridge.controlQueue.async(execute: block) }
    self.reload = reload
    launch = runtime()?.coordinator.launchCount
    self.runInstall = runInstall ?? { ota, offer, cancellation, onProgress in
      ota.installer.install(offer, cancellation: cancellation, onProgress: onProgress)
    }
    // Creating the installer cleans up after installs that an earlier process left unfinished.
    self.control { _ = runtime()?.installer }
  }

  func install(_ offer: ReleaseOffer, requestId: String, done: @escaping (Answer) -> Void) {
    // Registered before anything is handed over, so that a cancel which follows finds it.
    let cancellation = DownloadCancellation()
    withCancellations { $0[requestId] = cancellation }
    installs { [self] in
      let result = runtime().map { ota in
        runInstall(ota, offer, cancellation) { self.report(requestId, $0) }
      } ?? InstallResult(.notConfigured)
      withCancellations { $0[requestId] = nil }
      done([
        "code": result.code.rawValue,
        "detail": orNull(result.detail),
        "httpStatus": orNull(result.httpStatus.map(Double.init)),
      ])
    }
  }

  func cancelInstall(_ requestId: String) {
    withCancellations { $0[requestId] }?.cancel()
  }

  func notifyAppReady(_ done: @escaping (Result<Bool, Error>) -> Void) {
    control { [self] in done(Result { try runtime()?.coordinator.notifyAppReady(launch: launch) ?? false }) }
  }

  /// Reloads JavaScript if that would run something else, and answers whether it will. The answer
  /// is given before the reload, which ends the instance that asked.
  func applyUpdate(_ done: @escaping (Result<Bool, Error>) -> Void) {
    control { [self] in
      let reloading = Result { () throws -> Bool in
        guard reload != nil, let launch else { return false }
        return try runtime()?.coordinator.requestReload(launch: launch) ?? false
      }
      done(reloading)
      if case .success(true) = reloading { reload?() }
    }
  }

  /// Answers whether anything changed.
  func rollbackToEmbedded(_ done: @escaping (Result<Bool, Error>) -> Void) {
    control { [self] in done(Result { try runtime()?.coordinator.rollbackToEmbedded().performed ?? false }) }
  }

  func rollbackToPrevious(_ done: @escaping (Result<Bool, Error>) -> Void) {
    control { [self] in done(Result { try runtime()?.coordinator.rollbackToPrevious().performed ?? false }) }
  }

  /// Nil when OTA is off.
  func currentRelease(_ done: @escaping (Answer?) -> Void) {
    control { [self] in
      done(runtime().map { ota in
        [
          "running": orNull(ota.coordinator.launchedSlotId),
          "pending": orNull(ota.coordinator.store.peekState().pendingSlot),
          "runtimeVersion": ota.config.runtimeVersion,
          "binaryVersion": ota.binaryVersion,
        ]
      })
    }
  }

  /// Nil when nothing is stored, or OTA is off.
  func readReports(_ done: @escaping (Result<String?, Error>) -> Void) {
    control { [self] in done(Result { try runtime()?.reports.read() }) }
  }

  /// False when it was not stored. Nil deletes what is there.
  func writeReports(_ text: String?, done: @escaping (Result<Bool, Error>) -> Void) {
    control { [self] in done(Result { try runtime()?.reports.write(text) ?? false }) }
  }

  /// The JavaScript instance is going away: nothing is emitted after this returns. An install keeps
  /// running; the next instance's request is refused until it ends.
  func invalidate() {
    eventLock.lock()
    defer { eventLock.unlock() }
    open = false
  }

  private func report(_ requestId: String, _ progress: InstallProgress) {
    eventLock.lock()
    defer { eventLock.unlock() }
    guard open else { return }
    emit([
      "requestId": requestId,
      "releaseId": progress.releaseId,
      "phase": progress.phase.rawValue,
      "receivedBytes": orNull(progress.receivedBytes.map(Double.init)),
      "totalBytes": orNull(progress.totalBytes.map(Double.init)),
    ])
  }

  private func orNull<T>(_ value: T?) -> Any {
    value.map { $0 as Any } ?? NSNull()
  }

  private func withCancellations<T>(_ body: (inout [String: DownloadCancellation]) -> T) -> T {
    cancellationLock.lock()
    defer { cancellationLock.unlock() }
    return body(&cancellations)
  }
}
