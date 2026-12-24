import Darwin
import Foundation
import XCTest

/// The server behind the download tests: once closed it must be finished, or one test is answered by
/// the script of another.
final class FaultServerTests: XCTestCase {
  func testAClosedServerNeverAnswersForTheNextOne() throws {
    // XCTest keeps finished test cases, so their servers stay alive.
    var closed: [FaultServer] = []
    var answers: [String: Int] = [:]
    for _ in 0..<500 {
      let first = FaultServer()
      first.respond({ _ in FaultServer.Reply(status: 599) })
      first.close()
      closed.append(first)

      // Most likely gets the descriptor number that was just freed.
      let second = FaultServer()
      second.respond({ _ in FaultServer.Reply(status: 200) })
      let client = try connect(to: second.url)
      let request = "GET /package.zip HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
      _ = request.withCString { send(client, $0, strlen($0), 0) }
      answers[readToEnd(client).status, default: 0] += 1
      Darwin.close(client)
      second.close()
    }

    XCTAssertEqual(answers, ["200": 500])
  }

  func testCloseDisconnectsAClientThatHasJustConnected() throws {
    for round in 0..<500 {
      let server = FaultServer()
      server.respond({ _ in FaultServer.Reply() })
      let client = try connect(to: server.url)
      server.close()
      let ended = readToEnd(client).ended
      Darwin.close(client)
      // Stopping at the first failure: each one costs the whole receive timeout.
      guard ended else { return XCTFail("still connected after close(), round \(round)") }
    }
  }

  private func connect(to url: String) throws -> Int32 {
    let port = try XCTUnwrap(URL(string: url)?.port)
    let client = socket(AF_INET, SOCK_STREAM, 0)
    var on: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(connected, 0, "connect failed: \(errno)")
    return client
  }

  /// The status of whatever arrives, and whether the connection ended before the receive timeout.
  private func readToEnd(_ client: Int32) -> (status: String, ended: Bool) {
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    var count = recv(client, &buffer, buffer.count, 0)
    while count > 0 {
      response.append(contentsOf: buffer[0..<count])
      count = recv(client, &buffer, buffer.count, 0)
    }
    let timedOut = count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
    let words = String(decoding: response.prefix(64), as: UTF8.self).split(separator: " ")
    return (words.count > 1 ? String(words[1]) : "nothing", !timedOut)
  }
}
