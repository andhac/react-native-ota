import Foundation
import XCTest

@testable import RNOtaStore

private let releaseId = "rel-1"
private let firstEtag = "\"v1\""
private let payloadSize = 300_000
private let half = 150_000

/// Mirrors `OtaDownloaderTest.kt`.
final class OtaDownloaderTests: XCTestCase {
  private var otaDir: URL!
  private var server: FaultServer!
  private let pauses = Recording<Int>()
  private let content = payload(seed: 7)

  override func setUpWithError() throws {
    otaDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-download-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: otaDir, withIntermediateDirectories: true)
    server = FaultServer()
  }

  override func tearDownWithError() throws {
    server.close()
    try? FileManager.default.removeItem(at: otaDir)
  }

  func testDownloadWritesThePackageAndNothingElse() throws {
    let store = BundleStore(config: BundleStoreConfig(otaDirectory: otaDir))
    try store.initialize()
    let stateFile = otaDir.appendingPathComponent("state.json")
    let before = try Data(contentsOf: stateFile)
    let progress = Recording<Int64>()
    server.respond(serve(content))

    let result = downloader().download(request(), onProgress: { received, _ in progress.add(received) })

    assertComplete(content, result)
    XCTAssertEqual(result.attempts, 1)
    XCTAssertEqual(progress.values.last, Int64(content.count))
    XCTAssertEqual(progress.values, progress.values.sorted())
    XCTAssertEqual(server.requests[0].headers["accept-encoding"], "identity")
    XCTAssertEqual(try Data(contentsOf: stateFile), before)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: otaDir.appendingPathComponent("slots").path), [])
    XCTAssertEqual(files(releaseId), ["package.zip"])
  }

  func testDroppedConnectionResumesFromTheOffset() {
    server.respond(serve(content, sendBytes: half), serve(content))

    assertComplete(content, downloader().download(request()))

    assertResumed(server.requests[1], upTo: half)
    XCTAssertEqual(server.requests[1].headers["if-range"], firstEtag)
  }

  func testStalledConnectionTimesOutAndResumes() {
    server.respond(serve(content, sendBytes: half, stall: true), serve(content))

    assertComplete(content, downloader(idleTimeoutMillis: 1_000).download(request()))

    assertResumed(server.requests[1], upTo: half)
  }

  func testServerIgnoringTheRangeRestartsCleanly() {
    server.respond(serve(content, sendBytes: half), full(content))
    assertComplete(content, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 2)
  }

  func testChangedFileRestartsCleanly() {
    let replacement = payload(seed: 99)
    server.respond(serve(content, sendBytes: half), serve(replacement, etag: "\"v2\""))
    assertComplete(replacement, downloader().download(request()))
  }

  func testRangeServedForAChangedFileIsDiscarded() {
    let replacement = payload(seed: 99)
    // This server honours Range but ignores If-Range.
    server.respond(
      serve(content, sendBytes: half),
      partial(replacement, etag: "\"v2\""),
      serve(replacement, etag: "\"v2\"")
    )
    assertComplete(replacement, downloader().download(request()))
    XCTAssertNil(server.requests[2].headers["range"])
  }

  func testWithoutAUsableValidatorTheDownloadRestarts() throws {
    for etag in [nil, "W/\"weak\""] as [String?] {
      try downloader().discard(releaseId)
      server.respond(serve(content, etag: etag, sendBytes: half), serve(content, etag: etag))
      assertComplete(content, downloader().download(request()))
      XCTAssertNil(server.requests[1].headers["range"])
    }
  }

  func testLastModifiedIsUsedWhenThereIsNoEtag() {
    let date = "Wed, 01 Jan 2025 00:00:00 GMT"
    let headers = ["Last-Modified": date]
    let body = content
    server.respond(
      { _ in FaultServer.Reply(headers: headers, body: body, sendBytes: half) },
      { seen in rangeReply(seen, body, headers) }
    )
    assertComplete(content, downloader().download(request()))
    XCTAssertEqual(server.requests[1].headers["if-range"], date)
  }

  func testWrongContentRangeRestarts() {
    let body = content
    server.respond(
      serve(content, sendBytes: half),
      { _ in
        FaultServer.Reply(
          status: 206,
          headers: ["ETag": firstEtag, "Content-Range": "bytes 0-\(body.count - 1)/\(body.count)"],
          body: body
        )
      },
      serve(content)
    )
    assertComplete(content, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 3)
  }

  func testUnsatisfiableRangeRestarts() {
    server.respond(serve(content, sendBytes: half), { _ in FaultServer.Reply(status: 416) }, serve(content))
    assertComplete(content, downloader().download(request()))
    XCTAssertNil(server.requests[2].headers["range"])
  }

  func testDeclaredOversizeIsRejectedBeforeTheBody() {
    server.respond(full(content + Data(count: 1)))
    assertFailure(.tooLarge, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 1)
    XCTAssertEqual(files(releaseId), [])
  }

  func testUndeclaredOversizeIsCappedWhileStreaming() {
    let body = content + Data(count: 100_000)
    server.respond({ _ in FaultServer.Reply(body: body, declaresLength: false) })
    assertFailure(.tooLarge, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 1)
    XCTAssertEqual(files(releaseId), [])
  }

  func testDeclaredShortLengthIsRejected() {
    server.respond(full(content.prefix(half)))
    assertFailure(.sizeMismatch, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 1)
  }

  func testTruncatedBodyWithoutALengthIsResumed() {
    let body = content.prefix(half)
    server.respond(
      { _ in FaultServer.Reply(headers: ["ETag": firstEtag], body: body, declaresLength: false) },
      serve(content)
    )
    assertComplete(content, downloader().download(request()))
    assertResumed(server.requests[1], upTo: half)
  }

  func testErrorPageIsRejectedAndKeepsThePartial() {
    server.respond(serve(content, sendBytes: half))
    _ = downloader(maxAttempts: 1).download(request())
    let kept = partSize()

    let body = content
    server.respond({ _ in FaultServer.Reply(headers: ["Content-Type": "text/html; charset=utf-8"], body: body) })

    assertFailure(.unexpectedContentType, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 1)
    XCTAssertEqual(partSize(), kept)
  }

  func testTransientStatusIsRetriedWithCappedBackoff() {
    server.respond({ _ in FaultServer.Reply(status: 503) })

    let result = downloader().download(request())

    assertFailure(.httpStatus, result)
    XCTAssertEqual(result.httpStatus, 503)
    XCTAssertEqual(result.attempts, 5)
    XCTAssertEqual(pauses.values, [10, 20, 40, 40])
  }

  func testPermanentStatusIsNotRetried() {
    server.respond({ _ in FaultServer.Reply(status: 403) })
    let result = downloader().download(request())
    assertFailure(.httpStatus, result)
    XCTAssertEqual(result.httpStatus, 403)
    XCTAssertEqual(server.requests.count, 1)
  }

  func testRefusedConnectionIsANetworkFailure() {
    server.close()
    let result = downloader(maxAttempts: 2).download(request())
    assertFailure(.network, result)
    XCTAssertEqual(result.attempts, 2)
  }

  func testCancellationMidStreamKeepsThePartialForLater() {
    server.respond(serve(content, sendBytes: half, stall: true))
    let cancellation = DownloadCancellation()

    let result = downloader().download(request(), cancellation: cancellation) { received, _ in
      if received >= Int64(half) { cancellation.cancel() }
    }

    assertFailure(.cancelled, result)
    XCTAssertEqual(partSize(), half)
    server.respond(serve(content))
    assertComplete(content, downloader().download(request()))
    XCTAssertEqual(server.requests[0].headers["range"], "bytes=\(half)-")
  }

  func testCancellationFromAnotherThreadDoesNotBlockTheCaller() {
    server.respond(serve(content, sendBytes: half, stall: true))
    let cancellation = DownloadCancellation()
    let receiving = DispatchSemaphore(value: 0)
    let cancelSeconds = Recording<Double>()
    Thread.detachNewThread {
      _ = receiving.wait(timeout: .now() + 5)
      Thread.sleep(forTimeInterval: 0.1)
      let before = Date()
      cancellation.cancel()
      cancelSeconds.add(Date().timeIntervalSince(before))
    }
    let started = Date()

    let result = downloader(idleTimeoutMillis: 20_000).download(request(), cancellation: cancellation) { _, _ in
      receiving.signal()
    }

    assertFailure(.cancelled, result)
    XCTAssertTrue(Date().timeIntervalSince(started) < 10, "did not stop promptly")
    Thread.sleep(forTimeInterval: 0.1)
    XCTAssertTrue((cancelSeconds.values.first ?? 99) < 1, "cancel() blocked")
    XCTAssertEqual(server.requests.count, 1)
  }

  func testCancellationDuringBackoffStopsRetrying() {
    server.respond({ _ in FaultServer.Reply(status: 503) })
    let cancellation = DownloadCancellation()
    var settings = config()
    settings.pause = { _, token in token.cancel() }

    assertFailure(.cancelled, OtaDownloader(config: settings).download(request(), cancellation: cancellation))
    XCTAssertEqual(server.requests.count, 1)
  }

  func testRedirectIsFollowedWithTheRange() {
    let redirect: FaultServer.Handler = { _ in FaultServer.Reply(status: 302, headers: ["Location": "/moved"]) }
    server.respond(redirect, serve(content, sendBytes: half), redirect, serve(content))

    assertComplete(content, downloader().download(request()))

    XCTAssertEqual(server.requests[3].path, "/moved")
    assertResumed(server.requests[3], upTo: half)
  }

  func testRedirectLoopAndNonHttpTargetsAreRejected() {
    server.respond({ _ in FaultServer.Reply(status: 302, headers: ["Location": "/again"]) })
    assertFailure(.httpStatus, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 6)

    server.respond({ _ in FaultServer.Reply(status: 302, headers: ["Location": "ftp://127.0.0.1/x"]) })
    assertFailure(.invalidRequest, downloader().download(request()))
  }

  func testPlainHttpIsRejectedByDefault() {
    server.respond(serve(content))
    let downloader = OtaDownloader(config: DownloadConfig(otaDirectory: otaDir))
    assertFailure(.insecureUrl, downloader.download(request()))
    XCTAssertEqual(server.requests.count, 0)
  }

  func testLoopbackOnlyRefusesPlainHttpElsewhere() {
    var narrow = config()
    narrow.insecureHttpLoopbackOnly = true
    let downloader = OtaDownloader(config: narrow)
    server.respond(serve(content))
    let elsewhere = DownloadRequest(
      id: releaseId, url: "http://192.0.2.1/package.zip", expectedSize: Int64(content.count)
    )
    assertFailure(.insecureUrl, downloader.download(elsewhere))
    XCTAssertEqual(server.requests.count, 0)

    server.respond({ _ in FaultServer.Reply(status: 302, headers: ["Location": "http://192.0.2.1/x"]) })
    assertFailure(.insecureUrl, downloader.download(request()))
    XCTAssertEqual(server.requests.count, 1)

    server.respond(serve(content))
    assertComplete(content, downloader.download(request()))
  }

  func testLoopbackIsJudgedFromTheAddressAlone() {
    let yes = ["127.0.0.1:8080", "127.255.0.9", "localhost", "LocalHost:1", "[::1]:8080"]
    let no = [
      "192.0.2.1", "10.0.2.2", "0.0.0.0", "128.0.0.1", "127.0.0.256", "127.1", "1270.0.0.1",
      "127.0.0.1.example.com", "localhost.example.com", "example.com", "[::2]",
      "user@127.0.0.1", "example.com\\@127.0.0.1",
    ]

    for host in yes {
      XCTAssertTrue(URL(string: "http://\(host)/p").map(Loopback.matches) ?? false, host)
    }
    for host in no {
      XCTAssertFalse(URL(string: "http://\(host)/p").map(Loopback.matches) ?? false, host)
    }
  }

  func testBadRequestsAreRejected() {
    let good = request()
    let bad = [
      DownloadRequest(id: "../escape", url: good.url, expectedSize: good.expectedSize),
      DownloadRequest(id: "", url: good.url, expectedSize: good.expectedSize),
      DownloadRequest(id: releaseId, url: good.url, expectedSize: 0),
      DownloadRequest(id: releaseId, url: "file:///etc/hosts", expectedSize: good.expectedSize),
      DownloadRequest(id: releaseId, url: "not a url", expectedSize: good.expectedSize),
    ]
    for request in bad {
      assertFailure(.invalidRequest, downloader().download(request))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: otaDir.appendingPathComponent("downloads").path))
  }

  func testCompletedDownloadIsReusedWithoutARequest() {
    server.respond(serve(content))
    _ = downloader().download(request())
    server.respond({ _ in FaultServer.Reply(status: 500) })

    let result = downloader().download(request())

    assertComplete(content, result)
    XCTAssertEqual(result.attempts, 0)
    XCTAssertEqual(server.requests.count, 0)
  }

  func testFullPartialLeftByACrashIsFinishedWithoutARequest() throws {
    let directory = otaDir.appendingPathComponent("downloads/\(releaseId)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try content.write(to: part())
    try Data("\(content.count)\n\(firstEtag)\n\n".utf8).write(to: directory.appendingPathComponent("resume"))
    server.respond({ _ in FaultServer.Reply(status: 500) })

    assertComplete(content, downloader().download(request()))
    XCTAssertEqual(server.requests.count, 0)
  }

  func testPartialForAnotherSizeIsNotResumed() {
    server.respond(serve(content, sendBytes: half))
    _ = downloader(maxAttempts: 1).download(request())
    let shorter = content.prefix(content.count - 1)
    server.respond(serve(shorter))

    var smaller = request()
    smaller.expectedSize = Int64(shorter.count)
    assertComplete(shorter, downloader().download(smaller))
    XCTAssertNil(server.requests[0].headers["range"])
  }

  func testRunningDownloadCannotBeStartedTwiceOrRemoved() {
    server.respond(serve(content, sendBytes: half, stall: true))
    let cancellation = DownloadCancellation()
    let second = Recording<DownloadFailureReason>()
    let discarded = Recording<Bool>()
    let pruned = Recording<[String]>()
    let other = downloader()
    let again = request()

    _ = downloader().download(request(), cancellation: cancellation) { _, _ in
      if second.values.isEmpty {
        second.add(other.download(again).reason)
        discarded.add((try? other.discard(releaseId)) ?? true)
        pruned.add((try? other.prune(keep: [])) ?? ["threw"])
        cancellation.cancel()
      }
    }

    XCTAssertEqual(second.values, [.alreadyInProgress])
    XCTAssertEqual(discarded.values, [false])
    XCTAssertEqual(pruned.values, [[]])
    XCTAssertTrue(FileManager.default.fileExists(atPath: part().path))
  }

  func testDiscardAndPruneRemoveOnlyWhatTheyAreTold() throws {
    let store = BundleStore(config: BundleStoreConfig(otaDirectory: otaDir))
    server.respond(serve(content))
    for id in ["rel-a", "rel-b", "rel-c"] {
      var one = request()
      one.id = id
      XCTAssertTrue(downloader().download(one).isComplete)
    }

    try store.garbageCollect()
    XCTAssertEqual(downloads(), ["rel-a", "rel-b", "rel-c"])
    XCTAssertTrue(try downloader().discard("rel-a"))
    XCTAssertEqual(try downloader().prune(keep: ["rel-b"]), ["rel-c"])
    XCTAssertEqual(downloads(), ["rel-b"])
    XCTAssertThrowsError(try downloader().discard("../slots"))
    XCTAssertNil(store.peekState().activeSlot)
  }

  func testFullDiskIsReportedAndNotRetried() {
    server.respond(serve(content))
    let io = ControllableFileIo()
    io.failWriteWithDiskFull = true
    var settings = config()
    settings.fileIo = io

    let result = OtaDownloader(config: settings).download(request())

    assertFailure(.diskFull, result)
    XCTAssertEqual(result.attempts, 1)
  }

  func testExpectedSizeAboveTheMaximumIsRejectedWithoutARequest() {
    server.respond(serve(content))
    var settings = config()
    settings.maxPackageSize = Int64(content.count) - 1

    let result = OtaDownloader(config: settings).download(request())

    assertFailure(.tooLarge, result)
    XCTAssertEqual(result.attempts, 0)
    XCTAssertEqual(server.requests.count, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: otaDir.appendingPathComponent("downloads").path))
    settings.maxPackageSize = Int64(content.count)
    assertComplete(content, OtaDownloader(config: settings).download(request()))
  }

  func testDefaultMaximumIs200Megabytes() {
    server.respond(serve(content))
    var tooBig = request()
    tooBig.expectedSize = 200 * 1024 * 1024 + 1
    assertFailure(.tooLarge, downloader().download(tooBig))
    XCTAssertEqual(server.requests.count, 0)
  }

  func testNotEnoughFreeSpaceFailsBeforeTheRequestAndKeepsThePartial() {
    server.respond(serve(content, sendBytes: half))
    _ = downloader(maxAttempts: 1).download(request())
    let kept = partSize()
    let needed = Int64(content.count - kept + 1_000)
    server.respond(serve(content))
    var settings = config()
    settings.freeSpaceReserve = 1_000
    settings.freeSpace = { _ in needed - 1 }

    let result = OtaDownloader(config: settings).download(request())

    assertFailure(.diskFull, result)
    XCTAssertEqual(result.attempts, 0)
    XCTAssertEqual(server.requests.count, 0)
    XCTAssertEqual(partSize(), kept)
    settings.freeSpace = { _ in needed }
    assertComplete(content, OtaDownloader(config: settings).download(request()))
    XCTAssertEqual(server.requests[0].headers["range"], "bytes=\(kept)-")
  }

  func testFreeSpaceIsCheckedAgainBeforeARetry() {
    server.respond(serve(content, sendBytes: half))
    let asked = Recording<Int>()
    var settings = config()
    settings.freeSpace = { _ in
      asked.add(1)
      return asked.values.count == 1 ? Int64.max : 0
    }

    let result = OtaDownloader(config: settings).download(request())

    assertFailure(.diskFull, result)
    XCTAssertEqual(result.attempts, 1)
    XCTAssertEqual(server.requests.count, 1)
    XCTAssertTrue(partSize() > 0)
  }

  func testUnknownFreeSpaceDoesNotBlockTheDownload() {
    server.respond(serve(content))
    var settings = config()
    settings.freeSpace = { _ in nil }
    assertComplete(content, OtaDownloader(config: settings).download(request()))
  }

  func testDefaultFreeSpaceLookupAnswersForADirectoryThatDoesNotExistYet() {
    let lookup = DownloadConfig(otaDirectory: otaDir).freeSpace
    XCTAssertTrue((lookup(otaDir.appendingPathComponent("downloads/\(releaseId)")) ?? 0) > 0)
  }

  // MARK: - Helpers

  private func config(maxAttempts: Int = 5, idleTimeoutMillis: Int = 5_000) -> DownloadConfig {
    let pauses = self.pauses
    return DownloadConfig(
      otaDirectory: otaDir,
      maxAttempts: maxAttempts,
      initialBackoffMillis: 10,
      maxBackoffMillis: 40,
      idleTimeoutMillis: idleTimeoutMillis,
      allowInsecureHttp: true,
      pause: { millis, _ in pauses.add(millis) }
    )
  }

  private func downloader(maxAttempts: Int = 5, idleTimeoutMillis: Int = 5_000) -> OtaDownloader {
    OtaDownloader(config: config(maxAttempts: maxAttempts, idleTimeoutMillis: idleTimeoutMillis))
  }

  private func request() -> DownloadRequest {
    DownloadRequest(id: releaseId, url: server.url, expectedSize: Int64(content.count))
  }

  private func part() -> URL { otaDir.appendingPathComponent("downloads/\(releaseId)/package.zip.part") }

  private func partSize() -> Int { (try? Data(contentsOf: part()).count) ?? 0 }

  private func files(_ id: String) -> [String] {
    let path = otaDir.appendingPathComponent("downloads/\(id)").path
    return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
  }

  private func downloads() -> [String] {
    let path = otaDir.appendingPathComponent("downloads").path
    return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
  }

  private func assertResumed(_ seen: FaultServer.Seen, upTo: Int) {
    let range = seen.headers["range"] ?? ""
    let offset = Int(range.dropFirst("bytes=".count).dropLast()) ?? 0
    XCTAssertTrue(offset >= 1 && offset <= upTo, "unexpected \(range)")
  }

  private func assertComplete(_ expected: Data, _ result: DownloadResult) {
    XCTAssertEqual(result.reason, .none)
    XCTAssertTrue(result.file.flatMap { try? Data(contentsOf: $0) } == expected, "content differs")
  }

  private func assertFailure(_ reason: DownloadFailureReason, _ result: DownloadResult) {
    XCTAssertEqual(result.reason, reason)
    XCTAssertNil(result.file)
  }
}

private final class Recording<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [Value] = []

  var values: [Value] {
    lock.lock()
    defer { lock.unlock() }
    return stored
  }

  func add(_ value: Value) {
    lock.lock()
    defer { lock.unlock() }
    stored.append(value)
  }
}

private func payload(seed: Int) -> Data {
  Data((0..<payloadSize).map { UInt8(truncatingIfNeeded: $0 * 31 + $0 / 251 + seed) })
}

/// A well-behaved server that honours Range and If-Range.
private func serve(
  _ body: Data,
  etag: String? = firstEtag,
  sendBytes: Int? = nil,
  stall: Bool = false
) -> FaultServer.Handler {
  { seen in
    var reply = rangeReply(seen, body, etag.map { ["ETag": $0] } ?? [:])
    reply.sendBytes = sendBytes
    reply.stall = stall
    return reply
  }
}

private func rangeReply(_ seen: FaultServer.Seen, _ body: Data, _ headers: [String: String]) -> FaultServer.Reply {
  let from = seen.headers["range"].flatMap { Int($0.dropFirst("bytes=".count).dropLast()) }
  let condition = seen.headers["if-range"]
  var reply = FaultServer.Reply(headers: headers)
  if let from, condition == nil || headers.values.contains(condition!) {
    reply.status = 206
    reply.headers["Content-Range"] = "bytes \(from)-\(body.count - 1)/\(body.count)"
    reply.body = Data(body.dropFirst(from))
  } else {
    reply.headers["Content-Type"] = "application/zip"
    reply.body = Data(body)
  }
  return reply
}

/// Always the whole file, whatever was asked.
private func full(_ body: Data) -> FaultServer.Handler {
  { _ in FaultServer.Reply(headers: ["ETag": firstEtag, "Content-Type": "application/zip"], body: Data(body)) }
}

/// Honours Range without looking at If-Range.
private func partial(_ body: Data, etag: String) -> FaultServer.Handler {
  { seen in
    let from = seen.headers["range"].flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0
    return FaultServer.Reply(
      status: 206,
      headers: ["ETag": etag, "Content-Range": "bytes \(from)-\(body.count - 1)/\(body.count)"],
      body: Data(body.dropFirst(from))
    )
  }
}
