import Foundation

/// `OtaBridge` for the Objective-C++ module, which cannot see Swift's internal types. Public only
/// for that: apps have no use for it.
@objc(RNOtaBridgeFacade)
public final class RNOtaBridgeFacade: NSObject {
  private let bridge: OtaBridge

  /// `reload` loads JavaScript again; React Native does that from Objective-C.
  @objc(initWithProgress:reload:)
  public init(progress: @escaping (NSDictionary) -> Void, reload: @escaping () -> Void) {
    // The runtime the host's bundleURL() uses: there is one per process.
    bridge = OtaBridge(runtime: { RNOta.runtime }, emit: { progress($0 as NSDictionary) }, reload: reload)
    super.init()
  }

  @objc(installReleaseId:manifest:signature:packageUrl:requestId:completion:)
  public func install(
    releaseId: String,
    manifest: String,
    signature: String,
    packageUrl: String,
    requestId: String,
    completion: @escaping (NSDictionary) -> Void
  ) {
    let offer = ReleaseOffer(id: releaseId, manifest: manifest, signature: signature, packageUrl: packageUrl)
    bridge.install(offer, requestId: requestId) { completion($0 as NSDictionary) }
  }

  @objc(cancelInstall:)
  public func cancelInstall(_ requestId: String) {
    bridge.cancelInstall(requestId)
  }

  @objc(notifyAppReady:)
  public func notifyAppReady(_ completion: @escaping (Bool, NSError?) -> Void) {
    bridge.notifyAppReady { Self.answer($0, completion) }
  }

  @objc(applyUpdate:)
  public func applyUpdate(_ completion: @escaping (Bool, NSError?) -> Void) {
    bridge.applyUpdate { Self.answer($0, completion) }
  }

  @objc(rollbackToEmbedded:)
  public func rollbackToEmbedded(_ completion: @escaping (Bool, NSError?) -> Void) {
    bridge.rollbackToEmbedded { Self.answer($0, completion) }
  }

  @objc(rollbackToPrevious:)
  public func rollbackToPrevious(_ completion: @escaping (Bool, NSError?) -> Void) {
    bridge.rollbackToPrevious { Self.answer($0, completion) }
  }

  @objc(currentRelease:)
  public func currentRelease(_ completion: @escaping (NSDictionary?) -> Void) {
    bridge.currentRelease { completion($0.map { $0 as NSDictionary }) }
  }

  @objc(readReports:)
  public func readReports(_ completion: @escaping (NSString?, NSError?) -> Void) {
    bridge.readReports { result in
      switch result {
      case .success(let text): completion(text.map { $0 as NSString }, nil)
      case .failure(let error): completion(nil, error as NSError)
      }
    }
  }

  @objc(writeReports:completion:)
  public func writeReports(_ text: String?, completion: @escaping (Bool, NSError?) -> Void) {
    bridge.writeReports(text) { Self.answer($0, completion) }
  }

  @objc(invalidate)
  public func invalidate() {
    bridge.invalidate()
  }

  private static func answer(_ result: Result<Bool, Error>, _ completion: (Bool, NSError?) -> Void) {
    switch result {
    case .success(let value): completion(value, nil)
    case .failure(let error): completion(false, error as NSError)
    }
  }
}
