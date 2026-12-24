import Foundation

/// Whether a URL can only reach the device itself. Judged from the text, without a lookup.
/// Mirrors `Loopback.kt`.
enum Loopback {
  static func matches(_ url: URL) -> Bool {
    // URL parsers disagree about user names and backslashes, so which host is meant is unclear.
    guard url.user == nil, url.password == nil, !url.absoluteString.contains("\\"),
          let host = url.host?.lowercased()
    else { return false }
    if host == "localhost" || host == "::1" { return true }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { part in
      // `UInt8` rejects anything above 255; the round trip rejects signs and leading zeros.
      UInt8(part).map { String($0) == part } ?? false
    }
  }
}
