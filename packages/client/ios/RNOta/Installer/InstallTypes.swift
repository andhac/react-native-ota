import Foundation

/// The release to install, as the server offered it. Nothing here is trusted until verified.
public struct ReleaseOffer: Equatable, Sendable {
  public var id: String
  /// The exact text of manifest.json.
  public var manifest: String
  /// Base64 Ed25519 signature.
  public var signature: String
  public var packageUrl: String

  public init(id: String, manifest: String, signature: String, packageUrl: String) {
    self.id = id
    self.manifest = manifest
    self.signature = signature
    self.packageUrl = packageUrl
  }
}

/// Comes from the app's native build configuration, never from JavaScript.
public struct InstallerConfig: Sendable {
  /// Raw 32-byte Ed25519 public keys.
  public var trustedPublicKeys: [Data]
  public var runtimeVersion: String
  public var maxPackageSize: Int64
  public var maxExtractedSize: Int64
  /// Bytes that must stay free beyond what an install writes.
  public var freeSpaceReserve: Int64
  public var allowInsecureHttp: Bool
  /// Lowest release sequence this binary accepts; nil for any.
  public var minimumSequence: Int64?
  /// With ``allowInsecureHttp``, still refuse plain HTTP to anything but the device itself.
  public var insecureHttpLoopbackOnly: Bool

  public init(
    trustedPublicKeys: [Data],
    runtimeVersion: String,
    maxPackageSize: Int64 = 200 * 1024 * 1024,
    maxExtractedSize: Int64 = 512 * 1024 * 1024,
    freeSpaceReserve: Int64 = 50 * 1024 * 1024,
    allowInsecureHttp: Bool = false,
    minimumSequence: Int64? = nil,
    insecureHttpLoopbackOnly: Bool = true
  ) {
    self.trustedPublicKeys = trustedPublicKeys
    self.runtimeVersion = runtimeVersion
    self.maxPackageSize = maxPackageSize
    self.maxExtractedSize = maxExtractedSize
    self.freeSpaceReserve = freeSpaceReserve
    self.allowInsecureHttp = allowInsecureHttp
    self.minimumSequence = minimumSequence
    self.insecureHttpLoopbackOnly = insecureHttpLoopbackOnly
  }

  func problem() -> String? {
    if trustedPublicKeys.isEmpty || trustedPublicKeys.contains(where: { $0.count != 32 }) {
      return "no usable trusted public key"
    }
    if runtimeVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "runtimeVersion is not set" }
    if maxPackageSize <= 0 || maxExtractedSize <= 0 || freeSpaceReserve < 0 { return "invalid size limits" }
    if let minimumSequence, OtaStateCodec.sanitizeSequence(minimumSequence) == nil {
      return "minimumSequence is out of range"
    }
    return nil
  }
}

/// The same names as on Android; JavaScript sees the raw values.
public enum InstallCode: String, Sendable, Equatable {
  /// Verified and waiting for the next launch.
  case staged = "STAGED"
  case alreadyPending = "ALREADY_PENDING"
  case alreadyActive = "ALREADY_ACTIVE"
  case installInProgress = "INSTALL_IN_PROGRESS"
  case cancelled = "CANCELLED"
  case notConfigured = "NOT_CONFIGURED"
  case invalidRelease = "INVALID_RELEASE"
  case signatureInvalid = "SIGNATURE_INVALID"
  case incompatibleRuntime = "INCOMPATIBLE_RUNTIME"
  case staleRelease = "STALE_RELEASE"
  case rolledBackRelease = "ROLLED_BACK_RELEASE"
  case releaseInUse = "RELEASE_IN_USE"
  case rollbackPending = "ROLLBACK_PENDING"
  case tooLarge = "TOO_LARGE"
  case insufficientSpace = "INSUFFICIENT_SPACE"
  case insecureUrl = "INSECURE_URL"
  case network = "NETWORK"
  case packageMismatch = "PACKAGE_MISMATCH"
  case packageInvalid = "PACKAGE_INVALID"
  case storageError = "STORAGE_ERROR"
}

public struct InstallResult: Equatable, Sendable {
  public var code: InstallCode
  /// For logs; not stable.
  public var detail: String?
  public var httpStatus: Int?

  public var isSuccess: Bool { code == .staged || code == .alreadyPending || code == .alreadyActive }

  public init(_ code: InstallCode, detail: String? = nil, httpStatus: Int? = nil) {
    self.code = code
    self.detail = detail
    self.httpStatus = httpStatus
  }
}

public enum InstallPhase: String, Sendable, Equatable {
  case downloading = "DOWNLOADING"
  case verifying = "VERIFYING"
  case staging = "STAGING"
}

/// Byte counts are set only while downloading. They can start above zero and can go back.
public struct InstallProgress: Equatable, Sendable {
  public var releaseId: String
  public var phase: InstallPhase
  public var receivedBytes: Int64?
  public var totalBytes: Int64?
}

/// Points between which an install can be cancelled or killed, in order. For tests.
enum InstallStep: Int, CaseIterable, Comparable {
  case started
  case verified
  case accepted
  case downloaded
  case packageChecked
  case extracting
  case extracted
  case metadataWritten
  case slotVerified
  /// From here on, under the coordinator's lock or done: cancelling has no effect.
  case committing
  case renamed
  case staged

  static func < (lhs: InstallStep, rhs: InstallStep) -> Bool { lhs.rawValue < rhs.rawValue }
}
