import Foundation

/// Encode / decode `state.json` with stable key order.
public enum OtaStateCodec {
  /// Bound on ``BundleState/rejectedReleases``; the oldest is dropped first.
  public static let maxRejectedReleases = 20

  /// The largest integer that is exact in Kotlin, Swift and JavaScript.
  public static let maxSequence: Int64 = (1 << 53) - 1

  public static func encode(_ state: BundleState) -> Data {
    var parts: [String] = []
    parts.append("\"schemaVersion\":\(state.schemaVersion)")
    parts.append("\"installedBinaryVersion\":\(jsonStringOrNull(state.installedBinaryVersion))")
    parts.append("\"activeSlot\":\(jsonStringOrNull(state.activeSlot))")
    parts.append("\"pendingSlot\":\(jsonStringOrNull(state.pendingSlot))")
    parts.append("\"previousSlot\":\(jsonStringOrNull(state.previousSlot))")
    parts.append("\"highestStagedSequence\":\(state.highestStagedSequence.map(String.init) ?? "null")")
    let rejected = state.rejectedReleases.joined(separator: ",")
    parts.append("\"rejectedReleases\":\(jsonStringOrNull(rejected.isEmpty ? nil : rejected))")
    // Sorted, so both platforms write the same bytes.
    let releases = state.slotReleases.sorted { $0.key < $1.key }
      .map { "\($0.key)=\($0.value)" }
      .joined(separator: ",")
    parts.append("\"slotReleases\":\(jsonStringOrNull(releases.isEmpty ? nil : releases))")
    let body = "{" + parts.joined(separator: ",") + "}\n"
    return Data(body.utf8)
  }

  public static func decode(bytes: Data, supportedSchemaVersion: Int) -> BundleState? {
    guard !bytes.isEmpty, let text = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
      return nil
    }
    guard let root = try? parseObject(text) else { return nil }
    guard let schemaRaw = root["schemaVersion"], let schemaVersion = Int(schemaRaw ?? "") else {
      return nil
    }
    if schemaVersion > supportedSchemaVersion {
      return nil
    }
    return BundleState(
      schemaVersion: max(schemaVersion, 1),
      installedBinaryVersion: nullableString(root, "installedBinaryVersion"),
      activeSlot: sanitizeSlotId(nullableString(root, "activeSlot")),
      pendingSlot: sanitizeSlotId(nullableString(root, "pendingSlot")),
      previousSlot: sanitizeSlotId(nullableString(root, "previousSlot")),
      highestStagedSequence: sanitizeSequence(nullableString(root, "highestStagedSequence").flatMap { Int64($0) }),
      rejectedReleases: sanitizeRejected(listItems(nullableString(root, "rejectedReleases"))),
      slotReleases: sanitizeSlotReleases(pairs(listItems(nullableString(root, "slotReleases"))))
    )
  }

  /// A SHA-256 in the only form stored: 64 lowercase hex characters.
  public static func isReleaseHash(_ hash: String) -> Bool {
    hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  public static func sanitizeSequence(_ sequence: Int64?) -> Int64? {
    guard let sequence, (1...maxSequence).contains(sequence) else { return nil }
    return sequence
  }

  public static func sanitizeRejected(_ hashes: [String]) -> [String] {
    var seen = Set<String>()
    let valid = hashes.filter { isReleaseHash($0) && seen.insert($0).inserted }
    return Array(valid.suffix(maxRejectedReleases))
  }

  public static func sanitizeSlotReleases(_ releases: [String: String]) -> [String: String] {
    releases.filter { isValidSlotId($0.key) && isReleaseHash($0.value) }
  }

  private static func listItems(_ joined: String?) -> [String] {
    joined?.split(separator: ",").map(String.init) ?? []
  }

  private static func pairs(_ items: [String]) -> [String: String] {
    var result: [String: String] = [:]
    for item in items {
      let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      if parts.count == 2 { result[String(parts[0])] = String(parts[1]) }
    }
    return result
  }

  public static func isValidSlotId(_ slotId: String) -> Bool {
    // The whole string: `$` alone would also match before a trailing newline.
    slotId.range(of: OtaPaths.slotIdPattern, options: .regularExpression)
      == slotId.startIndex..<slotId.endIndex
  }

  public static func sanitizeSlotId(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    return isValidSlotId(raw) ? raw : nil
  }

  private static func jsonStringOrNull(_ value: String?) -> String {
    guard let value else { return "null" }
    return "\"\(escape(value))\""
  }

  private static func escape(_ value: String) -> String {
    var out = ""
    for ch in value {
      switch ch {
      case "\\": out += "\\\\"
      case "\"": out += "\\\""
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default: out.append(ch)
      }
    }
    return out
  }

  private static func nullableString(_ root: [String: String?], _ key: String) -> String? {
    guard root.keys.contains(key) else { return nil }
    return root[key] ?? nil
  }

  private static func parseObject(_ input: String) throws -> [String: String?] {
    guard input.hasPrefix("{"), input.hasSuffix("}") else {
      throw BundleStoreException.ioFailure("not an object")
    }
    let inner = String(input.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    if inner.isEmpty { return [:] }
    var result: [String: String?] = [:]
    var i = inner.startIndex
    while i < inner.endIndex {
      while i < inner.endIndex, inner[i].isWhitespace { i = inner.index(after: i) }
      guard inner[i] == "\"" else { throw BundleStoreException.ioFailure("expected key") }
      let keyStart = inner.index(after: i)
      let keyEnd = try findStringEnd(inner, from: keyStart)
      let key = unescape(String(inner[keyStart..<keyEnd]))
      i = inner.index(after: keyEnd)
      while i < inner.endIndex, inner[i].isWhitespace { i = inner.index(after: i) }
      guard inner[i] == ":" else { throw BundleStoreException.ioFailure("expected colon") }
      i = inner.index(after: i)
      while i < inner.endIndex, inner[i].isWhitespace { i = inner.index(after: i) }
      let (value, next) = try parseValue(inner, from: i)
      result[key] = value
      i = next
      while i < inner.endIndex, inner[i].isWhitespace { i = inner.index(after: i) }
      if i < inner.endIndex, inner[i] == "," {
        i = inner.index(after: i)
      }
    }
    return result
  }

  private static func parseValue(_ input: String, from start: String.Index) throws -> (String?, String.Index) {
    guard start < input.endIndex else {
      throw BundleStoreException.ioFailure("unexpected end of input")
    }
    if input[start...].hasPrefix("null") {
      return (nil, input.index(start, offsetBy: 4))
    }

    if input[start] == "\"" {
      let end = try findStringEnd(input, from: input.index(after: start))
      let value = unescape(String(input[input.index(after: start)..<end]))
      return (value, input.index(after: end))
    }
    if input[start].isNumber || input[start] == "-" {
      var j = start
      while j < input.endIndex, input[j].isNumber || input[j] == "-" {
        j = input.index(after: j)
      }
      return (String(input[start..<j]), j)
    }
    throw BundleStoreException.ioFailure("unsupported value")
  }

  private static func findStringEnd(_ input: String, from: String.Index) throws -> String.Index {
    var i = from
    while i < input.endIndex {
      let ch = input[i]
      if ch == "\\" {
        i = input.index(i, offsetBy: 2, limitedBy: input.endIndex) ?? input.endIndex
        continue
      }
      if ch == "\"" { return i }
      i = input.index(after: i)
    }
    throw BundleStoreException.ioFailure("unterminated string")
  }

  private static func unescape(_ value: String) -> String {
    var out = ""
    var i = value.startIndex
    while i < value.endIndex {
      let ch = value[i]
      if ch == "\\", value.index(after: i) < value.endIndex {
        let next = value[value.index(after: i)]
        switch next {
        case "\\", "\"": out.append(next)
        case "n": out.append("\n")
        case "r": out.append("\r")
        case "t": out.append("\t")
        default: out.append(next)
        }
        i = value.index(i, offsetBy: 2)
      } else {
        out.append(ch)
        i = value.index(after: i)
      }
    }
    return out
  }
}
