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
  /// Writing to this pipe tells the accept thread to end.
  private var wake: (read: Int32, write: Int32) = (-1, -1)
  private let acceptEnded = DispatchSemaphore(value: 0)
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

    var pipeEnds: [Int32] = [-1, -1]
    precondition(pipe(&pipeEnds) == 0, "pipe failed")
    wake = (pipeEnds[0], pipeEnds[1])
    // So that accept cannot block after poll, for a connection that has gone again.
    precondition(fcntl(listener, F_SETFL, O_NONBLOCK) == 0, "fcntl failed")

    let descriptor = listener
    let wakeUp = wake.read
    let ended = acceptEnded
    Thread.detachNewThread { [weak self] in
      defer { ended.signal() }
      var watched = [
        pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
        pollfd(fd: wakeUp, events: Int16(POLLIN), revents: 0),
      ]
      while true {
        if poll(&watched, nfds_t(watched.count), -1) < 0 {
          if errno == EINTR { continue }
          return
        }
        if watched[1].revents != 0 { return }
        let client = accept(descriptor, nil, nil)
        if client < 0 {
          if errno == EAGAIN || errno == ECONNABORTED || errno == EINTR { continue }
          return
        }
        guard let self else {
          Darwin.close(client)
          return
        }
        // It inherits O_NONBLOCK from the listener, and serve() expects to block.
        _ = fcntl(client, F_SETFL, 0)
        // Before close() can shut the socket down: after that it can no longer be set, and writing
        // to it would kill the test process.
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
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

  /// A descriptor number is reused as soon as it is closed, so the listener is closed only once the
  /// accept thread has ended: it would otherwise accept the next server's clients. A second call
  /// does nothing.
  func close() {
    let owned: (listener: Int32, wake: (read: Int32, write: Int32))? = locked {
      guard listener >= 0 else { return nil }
      defer { listener = -1 }
      return (listener, wake)
    }
    guard let owned else { return }
    var byte: UInt8 = 0
    _ = Darwin.write(owned.wake.write, &byte, 1)
    // Outside the lock, which the accept thread takes to record a client.
    acceptEnded.wait()
    Darwin.close(owned.listener)
    Darwin.close(owned.wake.read)
    Darwin.close(owned.wake.write)
    // Every accepted client is in the list by now. Each serve thread closes its own.
    locked {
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
