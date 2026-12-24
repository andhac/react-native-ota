import Darwin
import Foundation

/// A raw-socket HTTP server, so tests can drop, stall and lie about lengths.
/// Mirrors `FaultServer.kt`.
final class FaultServer: @unchecked Sendable {
  struct Seen {
    var path: String
    /// Header names in lower case.
    var headers: [String: String]
  }

  struct Reply {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    /// False sends no Content-Length, so the body ends when the connection closes.
    var declaresLength = true
    /// Fewer than the body size cuts the response short.
    var sendBytes: Int?
    /// Keeps the connection open after sending, until the client gives up.
    var stall = false
  }

  typealias Handler = @Sendable (Seen) -> Reply

  private let lock = NSLock()
  private var seen: [Seen] = []
  private var script: [Handler] = []
  private var clients: [Int32] = []
  private var listener: Int32 = -1
  private(set) var url = ""

  var requests: [Seen] { locked { seen } }

  init() {
    listener = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
        precondition(bind(listener, generic, length) == 0, "bind failed")
        precondition(getsockname(listener, generic, &length) == 0, "getsockname failed")
      }
    }
    precondition(listen(listener, 16) == 0, "listen failed")
    url = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/package.zip"

    let descriptor = listener
    Thread.detachNewThread { [weak self] in
      while true {
        let client = accept(descriptor, nil, nil)
        if client < 0 { return }
        guard let self else {
          Darwin.close(client)
          return
        }
        self.locked { self.clients.append(client) }
        Thread.detachNewThread { self.serve(client) }
      }
    }
  }

  /// One handler per request, in order; the last one repeats.
  func respond(_ handlers: Handler...) {
    locked {
      seen = []
      script = handlers
    }
  }

  func close() {
    locked {
      if listener >= 0 {
        Darwin.close(listener)
        listener = -1
      }
      for client in clients { shutdown(client, SHUT_RDWR) }
      clients = []
    }
  }

  private func serve(_ client: Int32) {
    defer {
      locked {
        clients.removeAll { $0 == client }
        Darwin.close(client)
      }
    }
    var on: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

    var lines = readHead(client).components(separatedBy: "\r\n").filter { !$0.isEmpty }
    guard !lines.isEmpty else { return }
    let path = lines.removeFirst().components(separatedBy: " ")[1]
    var headers: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let request = Seen(path: path, headers: headers)
    let handler: Handler = locked {
      seen.append(request)
      return script[min(seen.count, script.count) - 1]
    }
    let reply = handler(request)

    var head = "HTTP/1.1 \(reply.status) Test\r\nConnection: close\r\n"
    if reply.declaresLength { head += "Content-Length: \(reply.body.count)\r\n" }
    for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
    head += "\r\n"
    write(client, Data(head.utf8))
    write(client, reply.body.prefix(reply.sendBytes ?? reply.body.count))
    if let sendBytes = reply.sendBytes, sendBytes < reply.body.count, !reply.stall {
      // Drop mid-transfer, not at once: URLSession discards bytes it has not yet delivered when
      // the connection fails, which would leave nothing to resume from.
      Thread.sleep(forTimeInterval: 0.5)
    }
    if reply.stall {
      var byte: UInt8 = 0
      // Nothing more is expected; this returns when the client closes.
      while recv(client, &byte, 1, 0) > 0 {}
    }
    shutdown(client, SHUT_WR)
  }

  private func readHead(_ client: Int32) -> String {
    var head = Data()
    var byte: UInt8 = 0
    while !head.suffix(4).elementsEqual("\r\n\r\n".utf8), recv(client, &byte, 1, 0) == 1 {
      head.append(byte)
    }
    return String(decoding: head, as: UTF8.self)
  }

  private func write(_ client: Int32, _ data: Data) {
    let bytes = [UInt8](data)
    var sent = 0
    while sent < bytes.count {
      let count = bytes.withUnsafeBytes { send(client, $0.baseAddress! + sent, bytes.count - sent, 0) }
      if count <= 0 { return }
      sent += count
    }
  }

  private func locked<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }
}
