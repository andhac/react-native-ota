import UIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    BackgroundStart.shared.listen()
    return true
  }

  func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }
}

/// A test hook that makes iOS start the app in the background. It downloads the URL written in
/// `Documents/background-url` with a background session; when the process is ended during the
/// download, iOS starts the app again, unseen, once it is done. Needs a signed build.
/// `xcrun simctl spawn booted notifyutil -p com.rnota.example.download`
final class BackgroundStart: NSObject, URLSessionDownloadDelegate {
  static let shared = BackgroundStart()

  private lazy var session = URLSession(
    configuration: .background(withIdentifier: "com.rnota.example.download"),
    delegate: self,
    delegateQueue: nil
  )

  func listen() {
    // Made at every start, so that iOS can hand over a download that ended without the app.
    _ = session
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(),
      nil,
      { _, _, _, _, _ in BackgroundStart.shared.download() },
      "com.rnota.example.download" as CFString,
      nil,
      .deliverImmediately
    )
  }

  private func download() {
    let file = NSHomeDirectory() + "/Documents/background-url"
    let text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
    guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
    session.downloadTask(with: url).resume()
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
