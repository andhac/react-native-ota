import Foundation
import XCTest

@testable import RNOtaStore

/// Mirrors `Ed25519VerifierTest.kt`.
final class Ed25519VerifierTests: XCTestCase {
  private struct Vector {
    var name: String
    var publicKey: Data
    var message: Data
    var signature: Data
  }

  private let fixtures = URL(fileURLWithPath: #filePath)
    .resolvingSymlinksInPath()
    .deletingLastPathComponent() // RNOtaStoreTests
    .deletingLastPathComponent() // ios
    .deletingLastPathComponent() // client
    .deletingLastPathComponent() // packages
    .appendingPathComponent("protocol/fixtures", isDirectory: true)

  func testRfc8032VectorsVerify() throws {
    let all = try vectors()
    XCTAssertEqual(all.count, 5)
    for vector in all {
      XCTAssertTrue(verify(vector), vector.name)
    }
  }

  func testAnyFlippedSignatureBitIsRejected() throws {
    let vector = try shaVector()
    for bit in 0..<(vector.signature.count * 8) {
      var changed = vector
      changed.signature = flip(vector.signature, bit)
      XCTAssertFalse(verify(changed), "bit \(bit)")
    }
  }

  func testAnyFlippedMessageBitOrChangedLengthIsRejected() throws {
    let vector = try shaVector()
    var changed = vector
    for bit in 0..<(vector.message.count * 8) {
      changed.message = flip(vector.message, bit)
      XCTAssertFalse(verify(changed), "bit \(bit)")
    }
    changed.message = vector.message + Data([0])
    XCTAssertFalse(verify(changed))
    changed.message = Data(vector.message.dropLast())
    XCTAssertFalse(verify(changed))
  }

  func testAnyFlippedPublicKeyBitIsRejected() throws {
    let vector = try shaVector()
    for bit in 0..<(vector.publicKey.count * 8) {
      var changed = vector
      changed.publicKey = flip(vector.publicKey, bit)
      XCTAssertFalse(verify(changed), "bit \(bit)")
    }
  }

  func testSignatureWithANonCanonicalScalarIsRejected() throws {
    // S + L satisfies the curve equation just as S does; RFC 8032 requires S < L.
    // L, little-endian.
    let order: [UInt8] = [
      0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
      0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10,
    ]
    for vector in try vectors() {
      var bytes = [UInt8](vector.signature)
      var carry = 0
      for i in 0..<32 {
        let sum = Int(bytes[32 + i]) + Int(order[i]) + carry
        bytes[32 + i] = UInt8(sum & 0xff)
        carry = sum >> 8
      }
      var changed = vector
      changed.signature = Data(bytes)
      XCTAssertFalse(verify(changed), vector.name)
    }
  }

  func testWrongLengthsAreRejected() throws {
    let vector = try shaVector()
    var changed = vector
    changed.signature = Data(vector.signature.prefix(63))
    XCTAssertFalse(verify(changed))
    changed.signature = vector.signature + Data([0])
    XCTAssertFalse(verify(changed))
    changed = vector
    changed.publicKey = Data(vector.publicKey.prefix(31))
    XCTAssertFalse(verify(changed))
    changed.publicKey = vector.publicKey + Data([0])
    XCTAssertFalse(verify(changed))
    changed.publicKey = Data()
    XCTAssertFalse(verify(changed))
  }

  private func verify(_ vector: Vector) -> Bool {
    Ed25519Verifier.verify(message: vector.message, signature: vector.signature, rawPublicKey: vector.publicKey)
  }

  private func shaVector() throws -> Vector {
    try XCTUnwrap(vectors().first { $0.name == "SHA(abc)" })
  }

  private func vectors() throws -> [Vector] {
    let text = try String(contentsOf: fixtures.appendingPathComponent("ed25519/rfc8032.txt"), encoding: .utf8)
    return text.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { line in
      let fields = line.split(separator: " ").map(String.init)
      return Vector(
        name: fields[0],
        publicKey: hex(fields[1]),
        message: hex(fields[2] == "-" ? "" : fields[2]),
        signature: hex(fields[3])
      )
    }
  }

  private func flip(_ data: Data, _ bit: Int) -> Data {
    var bytes = [UInt8](data)
    bytes[bit / 8] ^= UInt8(1 << (bit % 8))
    return Data(bytes)
  }

  private func hex(_ text: String) -> Data {
    let characters = Array(text)
    return Data(stride(from: 0, to: characters.count, by: 2).map {
      UInt8(String(characters[$0...$0 + 1]), radix: 16)!
    })
  }
}
