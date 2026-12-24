import Foundation

/// Parsed JSON. Object keys are the key's UTF-8 bytes: Swift `String` equality is canonical
/// equivalence, which would merge precomposed and decomposed keys that Android keeps apart.
enum JsonValue: Equatable {
  case str(String)
  case num(String)
  case bool(Bool)
  case null
  case obj([[UInt8]: JsonValue])
  case arr([JsonValue])
}

extension Dictionary where Key == [UInt8], Value == JsonValue {
  func member(_ name: String) -> JsonValue? { self[Array(name.utf8)] }
}

/// Strict RFC 8259 parser for signed manifests.
///
/// Rejects everything a lenient parser would guess about: malformed UTF-8, a byte-order mark,
/// trailing commas, duplicate object keys, non-JSON whitespace, non-ASCII digits, exponent
/// notation, unpaired surrogates and nesting deeper than `maxDepth`.
/// The Android parser (`StrictJson.kt`) accepts exactly the same documents; both are tested
/// against `packages/protocol/fixtures/canonical-json/`.
enum StrictJson {
  /// Maximum number of nested objects / arrays, counting the root object.
  static let maxDepth = 64

  /// Returns the root object, or nil if `bytes` is not an acceptable document.
  static func parseObject(_ bytes: Data) -> JsonValue? {
    // Decoding replaces malformed sequences, so a lossless round trip proves valid UTF-8.
    let text = String(decoding: bytes, as: UTF8.self)
    guard text.utf8.elementsEqual(bytes) else { return nil }
    var parser = Parser(input: Array(text.unicodeScalars))
    return parser.parseDocument()
  }

  private struct Parser {
    /// Scalars, not Characters: a combining mark must not fuse with a quote or comma.
    let input: [Unicode.Scalar]
    var pos = 0

    mutating func parseDocument() -> JsonValue? {
      skipWhitespace()
      guard peek() == "{", let root = parseObjectValue(depth: 1) else { return nil }
      skipWhitespace()
      return pos == input.count ? root : nil
    }

    private mutating func parseValue(depth: Int) -> JsonValue? {
      switch peek() {
      case "\"": return parseString().map { .str($0) }
      case "{": return parseObjectValue(depth: depth + 1)
      case "[": return parseArrayValue(depth: depth + 1)
      case "t": return parseLiteral("true", .bool(true))
      case "f": return parseLiteral("false", .bool(false))
      case "n": return parseLiteral("null", .null)
      default: return parseNumber()
      }
    }

    private mutating func parseObjectValue(depth: Int) -> JsonValue? {
      if depth > StrictJson.maxDepth { return nil }
      pos += 1 // {
      var entries: [[UInt8]: JsonValue] = [:]
      skipWhitespace()
      if consume("}") { return .obj(entries) }
      while true {
        guard let name = parseString() else { return nil }
        let key = Array(name.utf8)
        if entries[key] != nil { return nil }
        skipWhitespace()
        guard consume(":") else { return nil }
        skipWhitespace()
        guard let value = parseValue(depth: depth) else { return nil }
        entries[key] = value
        skipWhitespace()
        if consume("}") { return .obj(entries) }
        guard consume(",") else { return nil }
        skipWhitespace()
      }
    }

    private mutating func parseArrayValue(depth: Int) -> JsonValue? {
      if depth > StrictJson.maxDepth { return nil }
      pos += 1 // [
      var items: [JsonValue] = []
      skipWhitespace()
      if consume("]") { return .arr(items) }
      while true {
        guard let value = parseValue(depth: depth) else { return nil }
        items.append(value)
        skipWhitespace()
        if consume("]") { return .arr(items) }
        guard consume(",") else { return nil }
        skipWhitespace()
      }
    }

    private mutating func parseLiteral(_ word: String, _ value: JsonValue) -> JsonValue? {
      for scalar in word.unicodeScalars {
        guard consume(scalar) else { return nil }
      }
      return value
    }

    /// `-? (0 | [1-9][0-9]*) (. [0-9]+)?` — the token is kept verbatim.
    private mutating func parseNumber() -> JsonValue? {
      let start = pos
      _ = consume("-")
      if !consume("0"), !consumeDigits() { return nil }
      if consume("."), !consumeDigits() { return nil }
      var token = String.UnicodeScalarView()
      token.append(contentsOf: input[start..<pos])
      return .num(String(token))
    }

    private mutating func consumeDigits() -> Bool {
      let start = pos
      while let scalar = peek(), ("0"..."9").contains(scalar) { pos += 1 }
      return pos > start
    }

    private mutating func parseString() -> String? {
      guard consume("\"") else { return nil }
      var out = String.UnicodeScalarView()
      while pos < input.count {
        let scalar = input[pos]
        pos += 1
        if scalar == "\"" { return String(out) }
        if scalar == "\\" {
          guard let escaped = parseEscape() else { return nil }
          out.append(escaped)
        } else if scalar.value < 0x20 {
          return nil
        } else {
          out.append(scalar)
        }
      }
      return nil
    }

    private mutating func parseEscape() -> Unicode.Scalar? {
      guard pos < input.count else { return nil }
      let scalar = input[pos]
      pos += 1
      switch scalar {
      case "\"", "\\", "/": return scalar
      case "b": return "\u{08}"
      case "f": return "\u{0C}"
      case "n": return "\n"
      case "r": return "\r"
      case "t": return "\t"
      case "u": return parseUnicodeEscape()
      default: return nil
      }
    }

    private mutating func parseUnicodeEscape() -> Unicode.Scalar? {
      guard let unit = readHexUnit() else { return nil }
      // A lone surrogate is not a scalar value, so the failable initializer rejects it.
      guard (0xD800...0xDBFF).contains(unit) else { return Unicode.Scalar(unit) }
      guard consume("\\"), consume("u"), let low = readHexUnit(),
            (0xDC00...0xDFFF).contains(low)
      else { return nil }
      return Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))
    }

    /// Exactly four ASCII hex digits.
    private mutating func readHexUnit() -> UInt32? {
      guard pos + 4 <= input.count else { return nil }
      var value: UInt32 = 0
      for scalar in input[pos..<(pos + 4)] {
        let digit: UInt32
        switch scalar {
        case "0"..."9": digit = scalar.value - 0x30
        case "a"..."f": digit = scalar.value - 0x61 + 10
        case "A"..."F": digit = scalar.value - 0x41 + 10
        default: return nil
        }
        value = value * 16 + digit
      }
      pos += 4
      return value
    }

    private mutating func skipWhitespace() {
      while let scalar = peek(), scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" {
        pos += 1
      }
    }

    private func peek() -> Unicode.Scalar? {
      pos < input.count ? input[pos] : nil
    }

    private mutating func consume(_ expected: Unicode.Scalar) -> Bool {
      guard peek() == expected else { return false }
      pos += 1
      return true
    }
  }
}
