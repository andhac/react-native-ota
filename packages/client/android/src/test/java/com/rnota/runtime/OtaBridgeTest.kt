package com.rnota.runtime

import com.rnota.downloader.DownloadCancellation
import com.rnota.installer.InstallCode
import com.rnota.installer.InstallPhase
import com.rnota.installer.InstallProgress
import com.rnota.installer.InstallResult
import com.rnota.installer.ReleaseOffer
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Mirrored by `OtaBridgeTests.swift`. */
class OtaBridgeTest {
  @get:Rule val tmp = TemporaryFolder()

  private lateinit var otaDir: File
  private val events = CopyOnWriteArrayList<Map<String, Any?>>()
  private val offer = ReleaseOffer("rel-a", "{\"name\":\"café \\u00e9 😀\"}\r\n", "c2ln", "https://cdn.example.com/a.zip")

  @Before
  fun setUp() {
    otaDir = File(tmp.root, "ota")
  }

  @Test
  fun otaOff_everythingAnswersAndDoesNothing() {
    val bridge = OtaBridge({ null }, { events.add(it) })

    assertEquals(result("NOT_CONFIGURED"), answer<Map<String, Any?>> { bridge.install(offer, "1", it) })
    assertEquals(false, answer<Result<Boolean>> { bridge.notifyAppReady(it) }.getOrThrow())
    assertEquals(false, answer<Result<Boolean>> { bridge.rollbackToEmbedded(it) }.getOrThrow())
    assertEquals(false, answer<Result<Boolean>> { bridge.rollbackToPrevious(it) }.getOrThrow())
    assertNull(answer<Result<Map<String, Any?>?>> { bridge.currentRelease(it) }.getOrThrow())
    assertNull(answer<Result<String?>> { bridge.readReports(it) }.getOrThrow())
    assertEquals(false, answer<Result<Boolean>> { bridge.writeReports("{}", it) }.getOrThrow())
  }

  @Test
  fun reports_areStoredInTheRuntimesDirectory() {
    val runtime = runtime()
    val bridge = OtaBridge({ runtime }, {})

    assertEquals(true, answer<Result<Boolean>> { bridge.writeReports("{}", it) }.getOrThrow())

    assertEquals("{}", answer<Result<String?>> { bridge.readReports(it) }.getOrThrow())
    assertTrue(File(otaDir, "reports.json").isFile)
  }

  @Test
  fun reportsDisabledInTheBuild_cannotBeReadOrStored_andUpdatesStillAnswer() {
    val runtime = runtime(OtaSettings.DISABLE_REPORTS to "true")
    val bridge = OtaBridge({ runtime }, {})

    assertEquals(false, answer<Result<Boolean>> { bridge.writeReports("{}", it) }.getOrThrow())
    assertTrue(answer<Result<String?>> { bridge.readReports(it) }.isFailure)

    assertFalse(File(otaDir, "reports.json").exists())
    assertTrue(answer<Result<Map<String, Any?>?>> { bridge.currentRelease(it) }.getOrThrow() != null)
    assertTrue(answer<Result<Boolean>> { bridge.rollbackToEmbedded(it) }.isSuccess)
  }

  @Test
  fun install_passesTheOfferOnUnchanged_andReportsTheResult() {
    val offers = CopyOnWriteArrayList<ReleaseOffer>()
    val bridge =
      bridge { _, received, _, _ ->
        offers.add(received)
        InstallResult(InstallCode.NETWORK, "unavailable", 503)
      }

    val answered = answer<Map<String, Any?>> { bridge.install(offer, "1", it) }

    assertEquals(listOf(offer), offers.toList())
    assertEquals(mapOf("code" to "NETWORK", "detail" to "unavailable", "httpStatus" to 503.0), answered)
  }

  @Test
  fun install_usesTheRuntimesInstaller() {
    val runtime = runtime()
    val bridge = OtaBridge({ runtime }, {})

    val answered = answer<Map<String, Any?>> { bridge.install(offer.copy(id = "../escape"), "1", it) }

    assertEquals("INVALID_RELEASE", answered["code"])
  }

  @Test
  fun install_thatThrows_stillAnswers() {
    val bridge = bridge { _, _, _, _ -> throw IllegalStateException("broken") }

    assertEquals("STORAGE_ERROR", answer<Map<String, Any?>> { bridge.install(offer, "1", it) }["code"])
  }

  @Test
  fun progress_carriesTheRequestIdAndNullsForUnknownByteCounts() {
    val bridge =
      bridge { _, _, _, onProgress ->
        onProgress(InstallProgress("rel-a", InstallPhase.DOWNLOADING, 5, 10))
        onProgress(InstallProgress("rel-a", InstallPhase.VERIFYING))
        InstallResult(InstallCode.STAGED)
      }

    answer<Map<String, Any?>> { bridge.install(offer, "request-7", it) }

    assertEquals(
      listOf(
        mapOf(
          "requestId" to "request-7",
          "releaseId" to "rel-a",
          "phase" to "DOWNLOADING",
          "receivedBytes" to 5.0,
          "totalBytes" to 10.0,
        ),
        mapOf(
          "requestId" to "request-7",
          "releaseId" to "rel-a",
          "phase" to "VERIFYING",
          "receivedBytes" to null,
          "totalBytes" to null,
        ),
      ),
      events.toList(),
    )
  }

  @Test
  fun cancel_beforeTheInstallRuns_isAlreadyCancelledWhenItStarts() {
    val queued = mutableListOf<Runnable>()
    val seen = CopyOnWriteArrayList<Boolean>()
    val bridge =
      bridge(installs = { queued.add(it) }) { _, _, cancellation, _ ->
        seen.add(cancellation.isCancelled)
        InstallResult(InstallCode.CANCELLED)
      }
    val answers = LinkedBlockingQueue<Map<String, Any?>>()

    bridge.install(offer, "1") { answers.add(it) }
    bridge.cancelInstall("1")
    queued.single().run()

    assertEquals(listOf(true), seen.toList())
    assertEquals("CANCELLED", answers.single()["code"])
  }

  @Test
  fun cancel_duringAnInstall_reachesThatInstallOnly() {
    val running = CountDownLatch(2)
    val cancellations = mutableMapOf<String, DownloadCancellation>()
    val bridge =
      bridge { _, received, cancellation, _ ->
        synchronized(cancellations) { cancellations[received.id] = cancellation }
        running.countDown()
        val cancelled = cancellation.await(WAIT_MILLIS)
        InstallResult(if (cancelled) InstallCode.CANCELLED else InstallCode.STAGED)
      }
    val first = LinkedBlockingQueue<Map<String, Any?>>()
    val second = LinkedBlockingQueue<Map<String, Any?>>()
    bridge.install(offer, "1") { first.add(it) }
    bridge.install(offer.copy(id = "rel-b"), "2") { second.add(it) }
    // Both are running at once: nothing queued the second behind the first.
    assertTrue(running.await(WAIT_MILLIS, TimeUnit.MILLISECONDS))

    bridge.cancelInstall("unknown")
    bridge.cancelInstall("1")

    assertEquals("CANCELLED", first.poll(WAIT_MILLIS, TimeUnit.MILLISECONDS)?.get("code"))
    assertEquals(false, synchronized(cancellations) { cancellations.getValue("rel-b").isCancelled })
    bridge.cancelInstall("2")
    assertEquals("CANCELLED", second.poll(WAIT_MILLIS, TimeUnit.MILLISECONDS)?.get("code"))
  }

  @Test
  fun readinessAndRetreats_doNotWaitForAnInstall() {
    stage("rel-a", 1)
    val runtime = runtime()
    runtime.launchBundlePath()
    val running = CountDownLatch(1)
    val finish = CountDownLatch(1)
    val bridge =
      OtaBridge({ runtime }, {}, runInstall = { _, _, _, _ ->
        running.countDown()
        finish.await()
        InstallResult(InstallCode.STAGED)
      })
    val installed = LinkedBlockingQueue<Map<String, Any?>>()
    bridge.install(offer, "1") { installed.add(it) }
    assertTrue(running.await(WAIT_MILLIS, TimeUnit.MILLISECONDS))

    assertEquals(true, answer<Result<Boolean>> { bridge.notifyAppReady(it) }.getOrThrow())
    assertEquals("rel-a", answer<Result<Map<String, Any?>?>> { bridge.currentRelease(it) }.getOrThrow()?.get("running"))
    assertEquals(true, answer<Result<Boolean>> { bridge.rollbackToPrevious(it) }.getOrThrow())
    assertEquals(false, answer<Result<Boolean>> { bridge.rollbackToEmbedded(it) }.getOrThrow())

    assertTrue(installed.isEmpty())
    finish.countDown()
    assertEquals("STAGED", installed.poll(WAIT_MILLIS, TimeUnit.MILLISECONDS)?.get("code"))
  }

  @Test
  fun currentRelease_saysWhatRunsAndWhatWaits() {
    stage("rel-a", 1)
    val runtime = runtime()
    val bridge = OtaBridge({ runtime }, {})
    runtime.launchBundlePath()
    stage("rel-b", 2)

    assertEquals(
      mapOf("running" to "rel-a", "pending" to "rel-b", "runtimeVersion" to "1.0.0", "binaryVersion" to "1.0+1"),
      answer<Result<Map<String, Any?>?>> { bridge.currentRelease(it) }.getOrThrow(),
    )
  }

  @Test
  fun aConfirmationThatCannotBeSaved_fails() {
    stage("rel-a", 1)
    val runtime = runtime()
    runtime.launchBundlePath()
    // Nothing can be written beside the old boot history.
    assertTrue(otaDir.setWritable(false))
    try {
      assertTrue(answer<Result<Boolean>> { OtaBridge({ runtime }, {}).notifyAppReady(it) }.isFailure)
    } finally {
      otaDir.setWritable(true)
    }
  }

  @Test
  fun invalidate_stopsEventsButNotTheInstall() {
    val running = CountDownLatch(1)
    val invalidated = CountDownLatch(1)
    val bridge =
      bridge { _, _, _, onProgress ->
        running.countDown()
        invalidated.await()
        onProgress(InstallProgress("rel-a", InstallPhase.STAGING))
        InstallResult(InstallCode.STAGED)
      }
    val answers = LinkedBlockingQueue<Map<String, Any?>>()
    bridge.install(offer, "1") { answers.add(it) }
    assertTrue(running.await(WAIT_MILLIS, TimeUnit.MILLISECONDS))

    bridge.invalidate()
    invalidated.countDown()

    assertEquals("STAGED", answers.poll(WAIT_MILLIS, TimeUnit.MILLISECONDS)?.get("code"))
    assertEquals(emptyList<Map<String, Any?>>(), events.toList())
  }

  @Test
  fun creatingABridge_cleansUpAfterAnInterruptedInstall() {
    val runtime = runtime()
    val leftover = File(otaDir, "staging/rel-old")
    assertTrue(leftover.mkdirs())

    OtaBridge({ runtime }, {})

    val deadline = System.currentTimeMillis() + WAIT_MILLIS
    while (leftover.exists() && System.currentTimeMillis() < deadline) Thread.sleep(10)
    assertEquals(false, leftover.exists())
  }

  // region helpers

  @Test
  fun applyUpdate_answersBeforeItReloads() {
    val runtime = runtime()
    runtime.launchBundlePath()
    val order = CopyOnWriteArrayList<String>()
    val reloaded = CountDownLatch(1)
    val bridge =
      OtaBridge({ runtime }, {}, reload = {
        order.add("reload")
        reloaded.countDown()
      })
    stage("rel-a", 1)

    bridge.applyUpdate { order.add("answer ${it.getOrThrow()}") }

    assertTrue(reloaded.await(WAIT_MILLIS, TimeUnit.MILLISECONDS))
    assertEquals(listOf("answer true", "reload"), order.toList())
  }

  @Test
  fun applyUpdate_doesNothingWithoutSomethingToApplyOrAWayToReload() {
    val runtime = runtime()
    runtime.launchBundlePath()
    var reloads = 0
    val now = Executor { it.run() }
    val able = OtaBridge({ runtime }, {}, control = now, reload = { reloads++ })
    val unable = OtaBridge({ runtime }, {}, control = now)

    assertEquals(false, answer<Result<Boolean>> { able.applyUpdate(it) }.getOrThrow())
    stage("rel-a", 1)
    assertEquals(false, answer<Result<Boolean>> { unable.applyUpdate(it) }.getOrThrow())
    assertEquals(0, reloads)
  }

  @Test
  fun afterAReload_theEarlierBridgeNeitherConfirmsNorReloads() {
    val runtime = runtime()
    stage("rel-a", 1)
    runtime.launchBundlePath()
    var reloads = 0
    val earlier = OtaBridge({ runtime }, {}, reload = { reloads++ })
    runtime.launchBundlePath()
    val later = OtaBridge({ runtime }, {})
    stage("rel-b", 2)

    assertEquals(false, answer<Result<Boolean>> { earlier.notifyAppReady(it) }.getOrThrow())
    assertEquals(false, answer<Result<Boolean>> { earlier.applyUpdate(it) }.getOrThrow())
    assertEquals(true, answer<Result<Boolean>> { later.notifyAppReady(it) }.getOrThrow())
    assertEquals(0, reloads)
  }

  private fun bridge(
    installs: Executor? = null,
    run: (OtaRuntime, ReleaseOffer, DownloadCancellation, (InstallProgress) -> Unit) -> InstallResult,
  ): OtaBridge {
    val runtime = runtime()
    return if (installs == null) {
      OtaBridge({ runtime }, { events.add(it) }, runInstall = run)
    } else {
      OtaBridge({ runtime }, { events.add(it) }, installs = installs, runInstall = run)
    }
  }

  private fun result(code: String) = mapOf<String, Any?>("code" to code, "detail" to null, "httpStatus" to null)

  private fun <T : Any> answer(call: ((T) -> Unit) -> Unit): T {
    val answers = LinkedBlockingQueue<Box<T>>()
    call { answers.add(Box(it)) }
    return checkNotNull(answers.poll(WAIT_MILLIS, TimeUnit.MILLISECONDS)) { "no answer" }.value
  }

  private class Box<T>(
    val value: T,
  )

  private fun runtime(vararg more: Pair<String, Any?>): OtaRuntime {
    val environment =
      OtaEnvironment(
        otaDir,
        "1.0+1",
        false,
        mapOf<String, Any?>(OtaSettings.PUBLIC_KEYS to "ab".repeat(32), OtaSettings.RUNTIME_VERSION to "1.0.0") + more,
        "com.example",
        "com.example",
      )
    return checkNotNull(OtaRuntime.create({ environment }) {})
  }

  private fun stage(
    id: String,
    sequence: Long,
  ) {
    val store = BundleStore(BundleStoreConfig(otaDirectory = otaDir, installedBinaryVersion = OtaRuntime.storedVersion("1.0+1", "1.0.0")))
    store.initialize()
    File(store.createSlot(id).directory, "bundle.hbc").writeText("bundle $id")
    store.stagePendingRelease(id, sequence, "0".repeat(64))
  }

  // endregion

  private companion object {
    const val WAIT_MILLIS = 10_000L
  }
}
