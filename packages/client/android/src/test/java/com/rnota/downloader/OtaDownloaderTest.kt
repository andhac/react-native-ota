package com.rnota.downloader

import com.rnota.downloader.FaultServer.Reply
import com.rnota.downloader.FaultServer.Seen
import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import com.rnota.store.BundleStoreException
import com.rnota.store.ControllableFileIo
import java.io.File
import java.net.URL
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Mirrored by `OtaDownloaderTests.swift`. */
class OtaDownloaderTest {
  @get:Rule
  val tmp = TemporaryFolder()

  private lateinit var otaDir: File
  private lateinit var server: FaultServer
  private val pauses = mutableListOf<Long>()

  private val content = payload(seed = 7)

  @Before
  fun setUp() {
    otaDir = tmp.newFolder("ota")
    server = FaultServer()
  }

  @After
  fun tearDown() {
    server.close()
  }

  @Test
  fun download_writesThePackageAndNothingElse() {
    val store = BundleStore(BundleStoreConfig(otaDirectory = otaDir))
    store.initialize()
    val stateFile = File(otaDir, "state.json")
    val before = stateFile.readBytes()
    val progress = mutableListOf<Long>()
    server.respond(serve(content))

    val result = downloader().download(request(), onProgress = { received, _ -> progress.add(received) })

    assertComplete(content, result)
    assertEquals(1, result.attempts)
    assertEquals(content.size.toLong(), progress.last())
    assertEquals(progress.sorted(), progress)
    assertEquals("identity", server.requests.single().headers["accept-encoding"])
    assertArrayEquals(before, stateFile.readBytes())
    assertEquals(emptyList<String>(), File(otaDir, "slots").list()!!.toList())
    assertEquals(listOf("package.zip"), filesFor(ID))
  }

  @Test
  fun droppedConnection_resumesFromTheOffset() {
    server.respond(serve(content, sendBytes = HALF), serve(content))

    assertComplete(content, downloader().download(request()))

    assertResumed(server.requests[1], upTo = HALF)
    assertEquals(ETAG, server.requests[1].headers["if-range"])
  }

  @Test
  fun stalledConnection_timesOutAndResumes() {
    server.respond(serve(content, sendBytes = HALF, stall = true), serve(content))

    assertComplete(content, downloader(idleTimeoutMillis = 300).download(request()))

    assertResumed(server.requests[1], upTo = HALF)
  }

  @Test
  fun serverIgnoringTheRange_restartsCleanly() {
    server.respond(serve(content, sendBytes = HALF), full(content))
    assertComplete(content, downloader().download(request()))
    assertEquals(2, server.requests.size)
  }

  @Test
  fun changedFile_restartsCleanly() {
    val replacement = payload(seed = 99)
    server.respond(serve(content, sendBytes = HALF), serve(replacement, etag = "\"v2\""))
    assertComplete(replacement, downloader().download(request()))
  }

  @Test
  fun rangeServedForAChangedFile_isDiscarded() {
    val replacement = payload(seed = 99)
    // This server honours Range but ignores If-Range.
    server.respond(
      serve(content, sendBytes = HALF),
      partial(replacement, etag = "\"v2\""),
      serve(replacement, etag = "\"v2\""),
    )
    assertComplete(replacement, downloader().download(request()))
    assertEquals(null, server.requests[2].headers["range"])
  }

  @Test
  fun withoutAUsableValidator_theDownloadRestarts() {
    for (etag in listOf(null, "W/\"weak\"")) {
      downloader().discard(ID)
      server.respond(serve(content, etag = etag, sendBytes = HALF), serve(content, etag = etag))
      assertComplete(content, downloader().download(request()))
      assertEquals(null, server.requests[1].headers["range"])
    }
  }

  @Test
  fun lastModified_isUsedWhenThereIsNoEtag() {
    val date = "Wed, 01 Jan 2025 00:00:00 GMT"
    val headers = mapOf("Last-Modified" to date)
    server.respond(
      { Reply(headers = headers, body = content, sendBytes = HALF) },
      { seen -> rangeReply(seen, content, headers) },
    )
    assertComplete(content, downloader().download(request()))
    assertEquals(date, server.requests[1].headers["if-range"])
  }

  @Test
  fun wrongContentRange_restarts() {
    server.respond(
      serve(content, sendBytes = HALF),
      {
        Reply(
          status = 206,
          headers = mapOf("ETag" to ETAG, "Content-Range" to "bytes 0-${content.size - 1}/${content.size}"),
          body = content,
        )
      },
      serve(content),
    )
    assertComplete(content, downloader().download(request()))
    assertEquals(3, server.requests.size)
  }

  @Test
  fun unsatisfiableRange_restarts() {
    server.respond(serve(content, sendBytes = HALF), { Reply(status = 416) }, serve(content))
    assertComplete(content, downloader().download(request()))
    assertEquals(null, server.requests[2].headers["range"])
  }

  @Test
  fun declaredOversize_isRejectedBeforeTheBody() {
    server.respond(full(content + ByteArray(1)))
    assertFailure(DownloadFailureReason.TOO_LARGE, downloader().download(request()))
    assertEquals(1, server.requests.size)
    assertEquals(emptyList<String>(), filesFor(ID))
  }

  @Test
  fun undeclaredOversize_isCappedWhileStreaming() {
    server.respond({ Reply(body = content + ByteArray(100_000), declaredLength = null) })
    assertFailure(DownloadFailureReason.TOO_LARGE, downloader().download(request()))
    assertEquals(1, server.requests.size)
    assertEquals(emptyList<String>(), filesFor(ID))
  }

  @Test
  fun declaredShortLength_isRejected() {
    server.respond(full(content.copyOf(HALF)))
    assertFailure(DownloadFailureReason.SIZE_MISMATCH, downloader().download(request()))
    assertEquals(1, server.requests.size)
  }

  @Test
  fun truncatedBodyWithoutALength_isResumed() {
    server.respond(
      { Reply(headers = mapOf("ETag" to ETAG), body = content.copyOf(HALF), declaredLength = null) },
      serve(content),
    )
    assertComplete(content, downloader().download(request()))
    assertResumed(server.requests[1], upTo = HALF)
  }

  @Test
  fun errorPage_isRejectedAndKeepsThePartial() {
    server.respond(serve(content, sendBytes = HALF))
    downloader(maxAttempts = 1).download(request())
    val kept = part().length()

    server.respond({ Reply(headers = mapOf("Content-Type" to "text/html; charset=utf-8"), body = content) })

    assertFailure(DownloadFailureReason.UNEXPECTED_CONTENT_TYPE, downloader().download(request()))
    assertEquals(1, server.requests.size)
    assertEquals(kept, part().length())
  }

  @Test
  fun transientStatus_isRetriedWithCappedBackoff() {
    server.respond({ Reply(status = 503) })

    val result = downloader().download(request())

    assertFailure(DownloadFailureReason.HTTP_STATUS, result)
    assertEquals(503, result.httpStatus)
    assertEquals(5, result.attempts)
    assertEquals(listOf(10L, 20L, 40L, 40L), pauses)
  }

  @Test
  fun permanentStatus_isNotRetried() {
    server.respond({ Reply(status = 403) })
    val result = downloader().download(request())
    assertFailure(DownloadFailureReason.HTTP_STATUS, result)
    assertEquals(403, result.httpStatus)
    assertEquals(1, server.requests.size)
  }

  @Test
  fun refusedConnection_isANetworkFailure() {
    server.close()
    val result = downloader(maxAttempts = 2).download(request())
    assertFailure(DownloadFailureReason.NETWORK, result)
    assertEquals(2, result.attempts)
  }

  @Test
  fun cancellationMidStream_keepsThePartialForLater() {
    server.respond(serve(content, sendBytes = HALF, stall = true))
    val cancellation = DownloadCancellation()

    val result =
      downloader().download(request(), cancellation) { received, _ ->
        if (received >= HALF) cancellation.cancel()
      }

    assertFailure(DownloadFailureReason.CANCELLED, result)
    assertEquals(HALF.toLong(), part().length())
    server.respond(serve(content))
    assertComplete(content, downloader().download(request()))
    assertEquals("bytes=$HALF-", server.requests.single().headers["range"])
  }

  @Test
  fun cancellationFromAnotherThread_doesNotBlockTheCaller() {
    server.respond(serve(content, sendBytes = HALF, stall = true))
    val cancellation = DownloadCancellation()
    val receiving = CountDownLatch(1)
    val cancelNanos = AtomicLong(-1)
    thread {
      receiving.await(5, TimeUnit.SECONDS)
      Thread.sleep(100)
      val before = System.nanoTime()
      cancellation.cancel()
      cancelNanos.set(System.nanoTime() - before)
    }

    val result = downloader(idleTimeoutMillis = 2_000).download(request(), cancellation) { _, _ -> receiving.countDown() }

    assertFailure(DownloadFailureReason.CANCELLED, result)
    assertTrue("cancel() blocked", cancelNanos.get() in 0 until TimeUnit.SECONDS.toNanos(1))
    assertEquals(1, server.requests.size)
  }

  @Test
  fun cancellationDuringBackoff_stopsRetrying() {
    server.respond({ Reply(status = 503) })
    val cancellation = DownloadCancellation()
    val downloader = OtaDownloader(config().copy(pause = { _, token -> token.cancel() }))

    assertFailure(DownloadFailureReason.CANCELLED, downloader.download(request(), cancellation))
    assertEquals(1, server.requests.size)
  }

  @Test
  fun redirect_isFollowedWithTheRange() {
    val redirect = { _: Seen -> Reply(status = 302, headers = mapOf("Location" to "/moved")) }
    server.respond(redirect, serve(content, sendBytes = HALF), redirect, serve(content))

    assertComplete(content, downloader().download(request()))

    assertEquals("/moved", server.requests[3].path)
    assertResumed(server.requests[3], upTo = HALF)
  }

  @Test
  fun redirectLoop_andNonHttpTargets_areRejected() {
    server.respond({ Reply(status = 302, headers = mapOf("Location" to "/again")) })
    assertFailure(DownloadFailureReason.HTTP_STATUS, downloader().download(request()))
    assertEquals(6, server.requests.size)

    server.respond({ Reply(status = 302, headers = mapOf("Location" to "ftp://127.0.0.1/x")) })
    assertFailure(DownloadFailureReason.INVALID_REQUEST, downloader().download(request()))
  }

  @Test
  fun plainHttp_isRejectedByDefault() {
    server.respond(serve(content))
    val downloader = OtaDownloader(DownloadConfig(otaDirectory = otaDir))
    assertFailure(DownloadFailureReason.INSECURE_URL, downloader.download(request()))
    assertTrue(server.requests.isEmpty())
  }

  @Test
  fun loopbackOnly_refusesPlainHttpElsewhere() {
    val downloader = OtaDownloader(config().copy(insecureHttpLoopbackOnly = true))
    server.respond(serve(content))
    val elsewhere = DownloadRequest(ID, "http://192.0.2.1/package.zip", content.size.toLong())
    assertFailure(DownloadFailureReason.INSECURE_URL, downloader.download(elsewhere))
    assertTrue(server.requests.isEmpty())

    server.respond({ Reply(status = 302, headers = mapOf("Location" to "http://192.0.2.1/x")) })
    assertFailure(DownloadFailureReason.INSECURE_URL, downloader.download(request()))
    assertEquals(1, server.requests.size)

    server.respond(serve(content))
    assertComplete(content, downloader.download(request()))
  }

  @Test
  fun loopback_isJudgedFromTheAddressAlone() {
    val yes = listOf("127.0.0.1:8080", "127.255.0.9", "localhost", "LocalHost:1", "[::1]:8080")
    val no =
      listOf(
        "192.0.2.1", "10.0.2.2", "0.0.0.0", "128.0.0.1", "127.0.0.256", "127.1", "1270.0.0.1",
        "127.0.0.1.example.com", "localhost.example.com", "example.com", "[::2]",
        "user@127.0.0.1", "example.com\\@127.0.0.1",
      )

    yes.forEach { assertTrue(it, Loopback.matches(URL("http://$it/p"))) }
    no.forEach { assertFalse(it, Loopback.matches(URL("http://$it/p"))) }
  }

  @Test
  fun badRequests_areRejected() {
    val bad =
      listOf(
        request().copy(id = "../escape"),
        request().copy(id = ""),
        request().copy(expectedSize = 0),
        request().copy(url = "file:///etc/hosts"),
        request().copy(url = "not a url"),
      )
    for (request in bad) {
      assertFailure(DownloadFailureReason.INVALID_REQUEST, downloader().download(request))
    }
    assertFalse(File(otaDir, "downloads").exists())
  }

  @Test
  fun completedDownload_isReusedWithoutARequest() {
    server.respond(serve(content))
    downloader().download(request())
    server.respond({ Reply(status = 500) })

    val result = downloader().download(request())

    assertComplete(content, result)
    assertEquals(0, result.attempts)
    assertTrue(server.requests.isEmpty())
  }

  @Test
  fun fullPartialLeftByACrash_isFinishedWithoutARequest() {
    File(otaDir, "downloads/$ID").mkdirs()
    part().writeBytes(content)
    File(otaDir, "downloads/$ID/resume").writeText("${content.size}\n$ETAG\n\n")
    server.respond({ Reply(status = 500) })

    assertComplete(content, downloader().download(request()))
    assertTrue(server.requests.isEmpty())
  }

  @Test
  fun partialForAnotherSize_isNotResumed() {
    server.respond(serve(content, sendBytes = HALF))
    downloader(maxAttempts = 1).download(request())
    val shorter = content.copyOf(content.size - 1)
    server.respond(serve(shorter))

    assertComplete(shorter, downloader().download(request().copy(expectedSize = shorter.size.toLong())))
    assertEquals(null, server.requests.single().headers["range"])
  }

  @Test
  fun runningDownload_cannotBeStartedTwiceOrRemoved() {
    server.respond(serve(content, sendBytes = HALF, stall = true))
    val cancellation = DownloadCancellation()
    var second: DownloadResult? = null
    var discarded: Boolean? = null
    var pruned: List<String>? = null

    downloader().download(request(), cancellation) { _, _ ->
      if (second == null) {
        second = downloader().download(request())
        discarded = downloader().discard(ID)
        pruned = downloader().prune(emptySet())
        cancellation.cancel()
      }
    }

    assertEquals(DownloadFailureReason.ALREADY_IN_PROGRESS, second?.reason)
    assertEquals(false, discarded)
    assertEquals(emptyList<String>(), pruned)
    assertTrue(part().exists())
  }

  @Test
  fun discardAndPrune_removeOnlyWhatTheyAreTold() {
    val store = BundleStore(BundleStoreConfig(otaDirectory = otaDir))
    server.respond(serve(content))
    for (id in listOf("rel-a", "rel-b", "rel-c")) {
      assertTrue(downloader().download(request().copy(id = id)).isComplete)
    }

    store.garbageCollect()
    assertEquals(listOf("rel-a", "rel-b", "rel-c"), downloads())
    assertTrue(downloader().discard("rel-a"))
    assertEquals(listOf("rel-c"), downloader().prune(setOf("rel-b")))
    assertEquals(listOf("rel-b"), downloads())
    assertThrows(BundleStoreException.InvalidSlotId::class.java) { downloader().discard("../slots") }
    assertEquals(BundleState.EMPTY.activeSlot, store.peekState().activeSlot)
  }

  @Test
  fun fullDisk_isReportedAndNotRetried() {
    server.respond(serve(content))
    val io = ControllableFileIo().apply { failWriteWithDiskFull = true }

    val result = OtaDownloader(config().copy(fileIo = io)).download(request())

    assertFailure(DownloadFailureReason.DISK_FULL, result)
    assertEquals(1, result.attempts)
  }

  @Test
  fun expectedSizeAboveTheMaximum_isRejectedWithoutARequest() {
    server.respond(serve(content))
    val limited = OtaDownloader(config().copy(maxPackageSize = content.size - 1L))

    val result = limited.download(request())

    assertFailure(DownloadFailureReason.TOO_LARGE, result)
    assertEquals(0, result.attempts)
    assertTrue(server.requests.isEmpty())
    assertFalse(File(otaDir, "downloads").exists())
    assertComplete(content, OtaDownloader(config().copy(maxPackageSize = content.size.toLong())).download(request()))
  }

  @Test
  fun defaultMaximum_is200Megabytes() {
    server.respond(serve(content))
    val tooBig = request().copy(expectedSize = 200L * 1024 * 1024 + 1)
    assertFailure(DownloadFailureReason.TOO_LARGE, downloader().download(tooBig))
    assertTrue(server.requests.isEmpty())
  }

  @Test
  fun notEnoughFreeSpace_failsBeforeTheRequestAndKeepsThePartial() {
    server.respond(serve(content, sendBytes = HALF))
    downloader(maxAttempts = 1).download(request())
    val kept = part().length()
    val needed = content.size - kept + 1_000
    server.respond(serve(content))
    val tight = OtaDownloader(config().copy(freeSpaceReserve = 1_000, freeSpace = { needed - 1 }))

    val result = tight.download(request())

    assertFailure(DownloadFailureReason.DISK_FULL, result)
    assertEquals(0, result.attempts)
    assertTrue(server.requests.isEmpty())
    assertEquals(kept, part().length())
    val enough = OtaDownloader(config().copy(freeSpaceReserve = 1_000, freeSpace = { needed }))
    assertComplete(content, enough.download(request()))
    assertEquals("bytes=$kept-", server.requests.single().headers["range"])
  }

  @Test
  fun freeSpace_isCheckedAgainBeforeARetry() {
    server.respond(serve(content, sendBytes = HALF))
    val answers = ArrayDeque(listOf(Long.MAX_VALUE, 0L))
    val downloader = OtaDownloader(config().copy(freeSpace = { answers.removeFirst() }))

    val result = downloader.download(request())

    assertFailure(DownloadFailureReason.DISK_FULL, result)
    assertEquals(1, result.attempts)
    assertEquals(1, server.requests.size)
    assertTrue(part().length() > 0)
  }

  @Test
  fun unknownFreeSpace_doesNotBlockTheDownload() {
    server.respond(serve(content))
    val unknown = OtaDownloader(config().copy(freeSpace = { null }))
    assertComplete(content, unknown.download(request()))
    downloader().discard(ID)
    val failing = OtaDownloader(config().copy(freeSpace = { throw SecurityException("no access") }))
    assertComplete(content, failing.download(request()))
  }

  @Test
  fun defaultFreeSpaceLookup_answersForADirectoryThatDoesNotExistYet() {
    val lookup = DownloadConfig(otaDirectory = otaDir).freeSpace
    assertTrue(lookup(File(otaDir, "downloads/$ID"))!! > 0)
  }

  private fun config(
    maxAttempts: Int = 5,
    idleTimeoutMillis: Int = 5_000,
  ): DownloadConfig =
    DownloadConfig(
      otaDirectory = otaDir,
      maxAttempts = maxAttempts,
      initialBackoffMillis = 10,
      maxBackoffMillis = 40,
      idleTimeoutMillis = idleTimeoutMillis,
      allowInsecureHttp = true,
      pause = { millis, _ -> pauses.add(millis) },
    )

  private fun downloader(
    maxAttempts: Int = 5,
    idleTimeoutMillis: Int = 5_000,
  ): OtaDownloader = OtaDownloader(config(maxAttempts, idleTimeoutMillis))

  private fun request(): DownloadRequest = DownloadRequest(ID, server.url, content.size.toLong())

  /** A well-behaved server that honours Range and If-Range. */
  private fun serve(
    body: ByteArray,
    etag: String? = ETAG,
    sendBytes: Int? = null,
    stall: Boolean = false,
  ): (Seen) -> Reply =
    { seen ->
      val headers = if (etag == null) emptyMap() else mapOf("ETag" to etag)
      val reply = rangeReply(seen, body, headers)
      Reply(
        status = reply.status,
        headers = reply.headers,
        body = reply.body,
        sendBytes = sendBytes ?: reply.body.size,
        stall = stall,
      )
    }

  private fun rangeReply(
    seen: Seen,
    body: ByteArray,
    headers: Map<String, String>,
  ): Reply {
    val from = seen.headers["range"]?.removePrefix("bytes=")?.removeSuffix("-")?.toInt()
    val condition = seen.headers["if-range"]
    return if (from != null && (condition == null || condition in headers.values)) {
      Reply(
        status = 206,
        headers = headers + ("Content-Range" to "bytes $from-${body.size - 1}/${body.size}"),
        body = body.copyOfRange(from, body.size),
      )
    } else {
      Reply(headers = headers + ("Content-Type" to "application/zip"), body = body)
    }
  }

  /** Always the whole file, whatever was asked. */
  private fun full(body: ByteArray): (Seen) -> Reply = { Reply(headers = mapOf("ETag" to ETAG), body = body) }

  /** Honours Range without looking at If-Range. */
  private fun partial(
    body: ByteArray,
    etag: String,
  ): (Seen) -> Reply =
    { seen ->
      val from = seen.headers.getValue("range").removePrefix("bytes=").removeSuffix("-").toInt()
      Reply(
        status = 206,
        headers = mapOf("ETag" to etag, "Content-Range" to "bytes $from-${body.size - 1}/${body.size}"),
        body = body.copyOfRange(from, body.size),
      )
    }

  private fun part(): File = File(otaDir, "downloads/$ID/package.zip.part")

  private fun filesFor(id: String): List<String> = File(otaDir, "downloads/$id").list()?.sorted().orEmpty()

  private fun downloads(): List<String> = File(otaDir, "downloads").list()?.sorted().orEmpty()

  private fun assertResumed(
    seen: Seen,
    upTo: Int,
  ) {
    val range = seen.headers.getValue("range")
    val offset = range.removePrefix("bytes=").removeSuffix("-").toInt()
    assertTrue("unexpected $range", offset in 1..upTo)
  }

  private fun assertComplete(
    expected: ByteArray,
    result: DownloadResult,
  ) {
    assertEquals(DownloadFailureReason.NONE, result.reason)
    assertArrayEquals(expected, result.file!!.readBytes())
  }

  private fun assertFailure(
    reason: DownloadFailureReason,
    result: DownloadResult,
  ) {
    assertEquals(reason, result.reason)
    assertEquals(null, result.file)
  }

  private fun payload(seed: Int): ByteArray = ByteArray(SIZE) { (it * 31 + it / 251 + seed).toByte() }

  private companion object {
    const val ID = "rel-1"
    const val ETAG = "\"v1\""
    const val SIZE = 300_000
    const val HALF = 150_000
  }
}
