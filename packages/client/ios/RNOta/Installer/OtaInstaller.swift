import CryptoKit
import Foundation

/// M3 — installs one offered release: verify the manifest, download, check the package, unpack,
/// verify the result and stage it for the next launch. See INSTALLER.md; `OtaInstaller.kt` does the
/// same steps in the same order.
///
/// Create one per ``BootCoordinator``, and call ``install(_:cancellation:onProgress:)`` off the main
/// thread.
public final class OtaInstaller: @unchecked Sendable {
  private let coordinator: BootCoordinator
  private let config: InstallerConfig
  private let freeSpace: @Sendable (URL) -> Int64?
  private let checkpoint: (InstallStep) -> Void
  private let store: BundleStore
  private let io: FileIo
  private let gate: InstallGate
  private let otaDir: URL
  private let stagingDir: URL
  private let slotsDir: URL
  private let verifier = BundleVerifier()
  /// Nil when the configuration is unusable.
  private let downloader: OtaDownloader?

  public convenience init(coordinator: BootCoordinator, config: InstallerConfig) {
    self.init(
      coordinator: coordinator,
      config: config,
      freeSpace: { FreeSpace.usableBytes(at: $0) },
      tune: { $0 },
      background: { task in DispatchQueue.global(qos: .utility).async(execute: task) },
      checkpoint: { _ in }
    )
  }

  init(
    coordinator: BootCoordinator,
    config: InstallerConfig,
    freeSpace: @escaping @Sendable (URL) -> Int64?,
    tune: (DownloadConfig) -> DownloadConfig,
    background: (@escaping @Sendable () -> Void) -> Void,
    checkpoint: @escaping (InstallStep) -> Void
  ) {
    self.coordinator = coordinator
    self.config = config
    self.freeSpace = freeSpace
    self.checkpoint = checkpoint
    store = coordinator.store
    io = store.fileIo
    gate = coordinator.installGate
    otaDir = store.directory
    stagingDir = otaDir.appendingPathComponent(OtaPaths.stagingDirName, isDirectory: true)
    slotsDir = otaDir.appendingPathComponent(OtaPaths.slotsDirName, isDirectory: true)
    if config.problem() != nil {
      downloader = nil
    } else {
      downloader = OtaDownloader(
        config: tune(
          DownloadConfig(
            otaDirectory: otaDir,
            allowInsecureHttp: config.allowInsecureHttp,
            insecureHttpLoopbackOnly: config.insecureHttpLoopbackOnly,
            maxPackageSize: config.maxPackageSize,
            freeSpaceReserve: config.freeSpaceReserve,
            freeSpace: freeSpace,
            fileIo: io
          )
        )
      )
    }
    background { self.cleanUp() }
  }

  private struct Failure: Error {
    let code: InstallCode
    var detail: String?
    var httpStatus: Int?

    init(_ code: InstallCode, _ detail: String? = nil, httpStatus: Int? = nil) {
      self.code = code
      self.detail = detail
      self.httpStatus = httpStatus
    }
  }

  /// Blocks until the release is staged or refused. Never throws. `onProgress` is called on a
  /// background thread. `cancellation` has no effect once the release is being staged.
  public func install(
    _ offer: ReleaseOffer,
    cancellation: DownloadCancellation = DownloadCancellation(),
    onProgress: ((InstallProgress) -> Void)? = nil
  ) -> InstallResult {
    guard gate.claim() else { return InstallResult(.installInProgress) }
    defer { gate.release() }
    // Registered first, so that a retreat also cancels an install that is still waiting.
    coordinator.registerInstall(cancellation)
    defer { coordinator.unregisterInstall(cancellation) }
    gate.files.lock()
    defer { gate.files.unlock() }
    do {
      return try run(offer, cancellation, onProgress)
    } catch let failure as Failure {
      return InstallResult(failure.code, detail: failure.detail, httpStatus: failure.httpStatus)
    } catch {
      return InstallResult(Self.code(for: error), detail: error.localizedDescription)
    }
  }

  /// Removes what an interrupted install left behind. Runs in the background when the installer is
  /// created; never part of a launch. Does nothing while an install runs.
  public func cleanUp() {
    guard gate.files.try() else { return }
    defer { gate.files.unlock() }
    excludeFromBackup()
    // Best effort throughout: the next cleanup tries again.
    for name in (try? io.listDirectoryNames(stagingDir)) ?? [] {
      try? io.removeItem(stagingDir.appendingPathComponent(name))
    }
    guard let state = try? coordinator.installSnapshot().state else { return }
    for id in [state.activeSlot, state.pendingSlot].compactMap({ $0 }) {
      discard(id)
    }
  }

  private func run(
    _ offer: ReleaseOffer,
    _ cancellation: DownloadCancellation,
    _ onProgress: ((InstallProgress) -> Void)?
  ) throws -> InstallResult {
    func step(_ at: InstallStep) throws {
      checkpoint(at)
      if cancellation.isCancelled { throw Failure(.cancelled) }
    }
    func report(_ phase: InstallPhase) {
      onProgress?(InstallProgress(releaseId: offer.id, phase: phase))
    }

    try step(.started)
    if let problem = config.problem() { throw Failure(.notConfigured, problem) }
    guard let downloader else { throw Failure(.notConfigured) }
    let id = offer.id
    guard OtaStateCodec.isValidSlotId(id) else { throw Failure(.invalidRelease, "bad release id") }

    let manifestBytes = Data(offer.manifest.utf8)
    let manifest = try verifyManifest(manifestBytes, offer)
    let hash = manifest.payloadSha256Hex
    let extractedSize = manifest.assets.reduce(manifest.bundleSizeBytes) { $0 + $1.sizeBytes }
    try step(.verified)

    if let noOp = try refusal(coordinator.installSnapshot(), manifest, hash, extractedSize) { return noOp }
    try step(.accepted)

    excludeFromBackup()
    removeUnusedSlots()
    _ = try? downloader.prune(keep: [id])

    let throttle = ProgressThrottle()
    let download = downloader.download(
      DownloadRequest(
        id: id,
        url: offer.packageUrl,
        expectedSize: manifest.packageSizeBytes,
        reservedBytes: extractedSize
      ),
      cancellation: cancellation,
      onProgress: { received, total in
        guard throttle.shouldReport(received, total) else { return }
        onProgress?(InstallProgress(releaseId: id, phase: .downloading, receivedBytes: received, totalBytes: total))
      }
    )
    if cancellation.isCancelled { throw Failure(.cancelled) }
    guard let archive = download.file else {
      throw downloadFailure(id, download.reason, download.httpStatus)
    }
    try step(.downloaded)

    report(.verifying)
    try checkPackage(id, archive, manifest)
    try step(.packageChecked)

    report(.staging)
    let work = stagingDir.appendingPathComponent(id, isDirectory: true)
    var staged = false
    defer {
      if !staged {
        try? io.removeItem(work)
        // The slot may have been renamed into place before staging failed.
        removeUnusedSlots()
      }
    }
    try io.createDirectory(stagingDir)
    try io.removeItem(work)
    try step(.extracting)
    try unpack(id, archive, manifest, work)
    try step(.extracted)

    try io.writeAtomic(
      target: work.appendingPathComponent(OtaPaths.manifestFileName),
      temporary: work.appendingPathComponent("manifest.tmp"),
      bytes: manifestBytes
    )
    try io.writeAtomic(
      target: work.appendingPathComponent("\(OtaPaths.manifestFileName).sig"),
      temporary: work.appendingPathComponent("signature.tmp"),
      bytes: Data(offer.signature.utf8)
    )
    syncTree(work)
    syncDirectory(stagingDir)
    try step(.metadataWritten)

    try checkSlot(id, work)
    try step(.slotVerified)

    try commit(id, manifest.sequence, hash, work, cancellation)
    staged = true

    checkpoint(.staged)
    discard(id)
    removeUnusedSlots()
    return InstallResult(.staged)
  }

  private func verifyManifest(_ bytes: Data, _ offer: ReleaseOffer) throws -> ParsedManifest {
    let result = verifier.verifyManifest(
      manifestBytes: bytes,
      signatureBase64: offer.signature,
      trustedPublicKeys: config.trustedPublicKeys,
      expectedReleaseId: offer.id,
      runtimeVersion: config.runtimeVersion
    )
    switch result {
    case let .verified(manifest):
      return manifest
    case let .rejected(reason, message):
      let code: InstallCode
      switch reason {
      case .signatureMissing, .malformedSignature, .signatureInvalid: code = .signatureInvalid
      case .runtimeMismatch: code = .incompatibleRuntime
      default: code = .invalidRelease
      }
      throw Failure(code, message ?? String(describing: reason))
    }
  }

  /// The answer when there is nothing to download, or nil to go ahead.
  private func refusal(
    _ snapshot: InstallSnapshot,
    _ manifest: ParsedManifest,
    _ hash: String,
    _ extractedSize: Int64
  ) throws -> InstallResult? {
    let state = snapshot.state
    let id = manifest.releaseId
    // First: the running or waiting release is not stale, although its sequence is not higher.
    if let active = state.activeSlot, state.slotReleases[active] == hash { return InstallResult(.alreadyActive) }
    if let pending = state.pendingSlot, state.slotReleases[pending] == hash { return InstallResult(.alreadyPending) }

    if state.rejectedReleases.contains(hash) { throw Failure(.rolledBackRelease) }
    if let highest = state.highestStagedSequence, manifest.sequence <= highest { throw Failure(.staleRelease) }
    if let minimum = config.minimumSequence, manifest.sequence < minimum { throw Failure(.staleRelease) }
    if state.referencedSlotIds().contains(id) || snapshot.launchedSlots.contains(id) {
      throw Failure(.releaseInUse)
    }
    if manifest.packageSizeBytes > config.maxPackageSize || extractedSize > config.maxExtractedSize {
      throw Failure(.tooLarge)
    }
    // The rollback would clear what gets staged, and it could never be staged again.
    if snapshot.rollbackDue { throw Failure(.rollbackPending) }
    return nil
  }

  private func downloadFailure(_ id: String, _ reason: DownloadFailureReason, _ httpStatus: Int?) -> Failure {
    let code: InstallCode
    switch reason {
    case .cancelled: code = .cancelled
    case .invalidRequest: code = .invalidRelease
    case .insecureUrl: code = .insecureUrl
    case .alreadyInProgress: code = .installInProgress
    case .network, .httpStatus, .unexpectedContentType: code = .network
    // The declared size was within the limit, so the server is sending something else.
    case .sizeMismatch, .tooLarge: code = .packageMismatch
    case .diskFull: code = .insufficientSpace
    case .ioFailure, .none: code = .storageError
    }
    if code == .packageMismatch { discard(id) }
    return Failure(code, reason.rawValue, httpStatus: httpStatus)
  }

  /// The whole package against the signed size and hash.
  private func checkPackage(_ id: String, _ archive: URL, _ manifest: ParsedManifest) throws {
    guard SafeFiles.isRegularFile(archive) else { throw Failure(.storageError, "package is not a file") }
    let input = try FileHandle(forReadingFrom: archive)
    defer { try? input.close() }
    var digest = SHA256()
    var size: Int64 = 0
    var more = true
    while more {
      try autoreleasepool {
        guard let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty else {
          more = false
          return
        }
        digest.update(data: chunk)
        size += Int64(chunk.count)
      }
    }
    let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
    if size != manifest.packageSizeBytes || actual != manifest.packageSha256Hex {
      discard(id)
      throw Failure(.packageMismatch, "package does not match the signed manifest")
    }
  }

  private func unpack(_ id: String, _ archive: URL, _ manifest: ParsedManifest, _ work: URL) throws {
    let result = ArchiveExtractor.extract(
      archive: archive,
      manifest: manifest,
      destination: work,
      config: ExtractionConfig(
        maxTotalSize: config.maxExtractedSize,
        freeSpaceReserve: config.freeSpaceReserve,
        freeSpace: freeSpace
      )
    )
    switch result {
    case .ok: return
    case .diskFull: throw Failure(.insufficientSpace, result.rawValue)
    case .ioFailure, .destinationExists: throw Failure(.storageError, result.rawValue)
    case .tooLarge: throw Failure(.tooLarge, result.rawValue)
    default:
      // The bytes match the signed hash, so downloading them again cannot help.
      discard(id)
      throw Failure(.packageInvalid, result.rawValue)
    }
  }

  private func checkSlot(_ id: String, _ work: URL) throws {
    let result = verifier.verifySlot(
      slotDirectory: work,
      trustedPublicKeys: config.trustedPublicKeys,
      allowedRoot: otaDir,
      runningRuntimeVersion: config.runtimeVersion
    )
    if result.isVerified { return }
    if result.reason == .bundleUnreadable || result.reason == .internalError {
      throw Failure(.storageError, String(describing: result.reason))
    }
    discard(id)
    throw Failure(.packageInvalid, String(describing: result.reason))
  }

  private func commit(
    _ id: String,
    _ sequence: Int64,
    _ hash: String,
    _ work: URL,
    _ cancellation: DownloadCancellation
  ) throws {
    let refused = try coordinator.commitInstall(cancellation) {
      checkpoint(.committing)
      try io.moveItem(from: work, to: slotsDir.appendingPathComponent(id))
      syncDirectory(slotsDir)
      syncDirectory(stagingDir)
      checkpoint(.renamed)
      try store.stagePendingRelease(id, sequence: sequence, manifestSha256Hex: hash)
    }
    switch refused {
    case .cancelled: throw Failure(.cancelled)
    case .rollbackPending: throw Failure(.rollbackPending)
    case nil: return
    }
  }

  /// Renames under the locks, deletes after them: a launch never waits for a delete.
  private func removeUnusedSlots() {
    for directory in (try? coordinator.detachUnusedSlots(into: stagingDir)) ?? [] {
      try? io.removeItem(directory)
    }
  }

  private func discard(_ id: String) {
    _ = try? downloader?.discard(id)
  }

  /// Children before parents.
  private func syncTree(_ directory: URL) {
    for name in (try? io.listDirectoryNames(directory)) ?? [] {
      let child = directory.appendingPathComponent(name)
      if io.isDirectory(child) { syncTree(child) }
    }
    syncDirectory(directory)
  }

  /// OTA slots belong to this installation; a backup restored elsewhere must not bring them.
  private func excludeFromBackup() {
    try? io.createDirectory(otaDir)
    var directory = otaDir
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? directory.setResourceValues(values)
  }

  private static func code(for error: Error) -> InstallCode {
    switch error as? BundleStoreException {
    case .diskFull: return .insufficientSpace
    case .releaseRejected: return .rolledBackRelease
    case .staleSequence: return .staleRelease
    case .slotInUse: return .releaseInUse
    default:
      let ns = error as NSError
      let full = ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)
      return full ? .insufficientSpace : .storageError
    }
  }
}

/// Reports the first chunk, each further percent, the end, and any step backwards.
private final class ProgressThrottle: @unchecked Sendable {
  private let lock = NSLock()
  private var reported: Int64 = -1

  func shouldReport(_ received: Int64, _ total: Int64) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    let due = reported < 0 || received < reported || received - reported >= total / 100 || received == total
    guard due, received != reported else { return false }
    reported = received
    return true
  }
}
