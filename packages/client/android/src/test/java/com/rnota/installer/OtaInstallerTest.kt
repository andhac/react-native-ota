package com.rnota.installer

import com.rnota.boot.BootCoordinator
import com.rnota.downloader.DownloadCancellation
import com.rnota.downloader.FaultServer
import com.rnota.downloader.FaultServer.Reply
import com.rnota.downloader.FaultServer.Seen
import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import com.rnota.store.BundleStoreException
import com.rnota.store.FileIo
import com.rnota.verifier.CanonicalJson
import com.rnota.verifier.HexUtils
import com.rnota.verifier.ManifestCodec
import com.rnota.verifier.ManifestParseResult
import com.rnota.verifier.StrictJson
import com.rnota.watchdog.BootWatchdog
import com.rnota.watchdog.BootWatchdogConfig
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.Signature
import java.util.Base64
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.concurrent.thread
import kotlin.random.Random

/** Mirrored by `OtaInstallerTests.swift`. */
class OtaInstallerTest {
  @get:Rule
  val tmp = TemporaryFolder()

  private val keys = KeyPairGenerator.getInstance("Ed25519").generateKeyPair()
  private val publicKey = keys.public.encoded.takeLast(32).toByteArray()
  private lateinit var server: FaultServer
  private lateinit var otaDir: File
  private var folders = 0

  @Before
  fun setUp() {
    server = FaultServer()
    reset()
  }

  @After
  fun tearDown() {
    server.close()
  }

  // region success

  @Test
  fun install_stagesTheReleaseForTheNextLaunch() {
    val release = release("rel-a", 7)
    val progress = mutableListOf<InstallProgress>()
    serve(release)

    val result = World().installer().install(release.offer, onProgress = { progress.add(it) })

    assertEquals(InstallCode.STAGED, result.code)
    val state = state()
    assertEquals("rel-a", state.pendingSlot)
    assertNull(state.activeSlot)
    assertEquals(7L, state.highestStagedSequence)
    assertEquals(mapOf("rel-a" to release.payloadHash), state.slotReleases)
    assertSlotHolds(release)
    assertNothingLeftOver()

    assertEquals(
      listOf(InstallPhase.DOWNLOADING, InstallPhase.VERIFYING, InstallPhase.STAGING),
      progress.map { it.phase }.distinct(),
    )
    val downloading = progress.filter { it.phase == InstallPhase.DOWNLOADING }
    assertEquals(release.zip.size.toLong(), downloading.last().receivedBytes)
    assertEquals(downloading.map { it.receivedBytes!! }.sorted(), downloading.map { it.receivedBytes!! })
    assertTrue(progress.filter { it.phase != InstallPhase.DOWNLOADING }.all { it.receivedBytes == null })

    val launched = World().also { it.coordinator.prepareLaunch() }
    assertEquals("rel-a", state().activeSlot)
    assertTrue(launched.coordinator.notifyAppReady())
  }

  @Test
  fun offeringTheSameReleaseAgain_isANoOp() {
    val release = release("rel-a", 1)
    install(release)
    server.requests.clear()

    assertEquals(InstallCode.ALREADY_PENDING, World().installer().install(release.offer).code)
    launch()
    assertEquals(InstallCode.ALREADY_ACTIVE, World().installer().install(release.offer).code)

    assertEquals(0, server.requests.size)
  }

  // endregion

  // region refusals

  @Test
  fun earlyRefusals_makeNoRequest() {
    confirm(release("rel-a", 5))
    val next = release("rel-b", 6)
    val wrongKey = KeyPairGenerator.getInstance("Ed25519").generateKeyPair().public.encoded.takeLast(32).toByteArray()
    val extracted = next.files.sumOf { it.second.size }.toLong()
    val reserved = config().copy(freeSpaceReserve = 1000)
    val needed = next.zip.size + extracted + 1000
    val stateBefore = File(otaDir, "state.json").readBytes()

    val refusals =
      listOf(
        Refusal("no keys", InstallCode.NOT_CONFIGURED, config = config().copy(trustedPublicKeys = emptyList())),
        Refusal("short key", InstallCode.NOT_CONFIGURED, config = config().copy(trustedPublicKeys = listOf(ByteArray(5)))),
        Refusal("no runtime", InstallCode.NOT_CONFIGURED, config = config().copy(runtimeVersion = " ")),
        Refusal("bad minimum", InstallCode.NOT_CONFIGURED, config = config().copy(minimumSequence = 0)),
        Refusal("path as id", InstallCode.INVALID_RELEASE, offer = next.offer.copy(id = "../x")),
        Refusal("not a manifest", InstallCode.INVALID_RELEASE, offer = next.offer.copy(manifest = "{}")),
        Refusal("another release", InstallCode.INVALID_RELEASE, offer = next.offer.copy(id = "rel-z")),
        Refusal("garbage signature", InstallCode.SIGNATURE_INVALID, offer = next.offer.copy(signature = "nope")),
        Refusal("untrusted key", InstallCode.SIGNATURE_INVALID, config = config().copy(trustedPublicKeys = listOf(wrongKey))),
        Refusal("runtime", InstallCode.INCOMPATIBLE_RUNTIME, config = config().copy(runtimeVersion = "2.0.0")),
        Refusal("old sequence", InstallCode.STALE_RELEASE, offer = release("rel-b", 4).offer),
        Refusal("equal sequence", InstallCode.STALE_RELEASE, offer = release("rel-b", 5).offer),
        Refusal("below minimum", InstallCode.STALE_RELEASE, config = config().copy(minimumSequence = 7)),
        Refusal("id in use", InstallCode.RELEASE_IN_USE, offer = release("rel-a", 9).offer),
        Refusal("package cap", InstallCode.TOO_LARGE, config = config().copy(maxPackageSize = next.zip.size - 1L)),
        Refusal("extracted cap", InstallCode.TOO_LARGE, config = config().copy(maxExtractedSize = extracted - 1)),
        Refusal("plain http", InstallCode.INSECURE_URL, config = config().copy(allowInsecureHttp = false)),
        Refusal("no space", InstallCode.INSUFFICIENT_SPACE, config = reserved, freeSpace = needed - 1),
      )
    server.requests.clear()

    for (refusal in refusals) {
      val installer = World().installer(config = refusal.config, freeSpace = { refusal.freeSpace })
      assertEquals(refusal.label, refusal.code, installer.install(refusal.offer ?: next.offer).code)
      assertEquals(refusal.label, 0, server.requests.size)
      assertArrayEquals(refusal.label, stateBefore, File(otaDir, "state.json").readBytes())
      assertNothingLeftOver()
    }

    // Exactly enough space, and exactly the minimum sequence, are accepted.
    serve(next)
    val installer = World().installer(config = reserved.copy(minimumSequence = 6), freeSpace = { needed })
    assertEquals(InstallCode.STAGED, installer.install(next.offer).code)
  }

  @Test
  fun rejectedRelease_isRefused() {
    val release = release("rel-a", 3)
    store().saveState(BundleState(rejectedReleases = listOf(release.payloadHash)))

    assertEquals(InstallCode.ROLLED_BACK_RELEASE, World().installer().install(release.offer).code)
    assertEquals(0, server.requests.size)
  }

  @Test
  fun dueRollback_isRefusedBeforeAndDuringAnInstall() {
    confirm(release("rel-a", 1))
    condemn(release("rel-bad", 2))
    server.requests.clear()

    assertEquals(InstallCode.ROLLBACK_PENDING, World().installer().install(release("rel-c", 3).offer).code)
    assertEquals(0, server.requests.size)

    // And when it becomes due while the install is running.
    reset()
    confirm(release("rel-a", 1))
    install(release("rel-bad", 2))
    launch()
    val next = release("rel-c", 3)
    serve(next)
    val world = World()
    val installer =
      world.installer(checkpoint = { step ->
        if (step == InstallStep.SLOT_VERIFIED) repeat(2) { world.watchdog.beginBoot("rel-bad") }
      })

    assertEquals(InstallCode.ROLLBACK_PENDING, installer.install(next.offer).code)
    assertNull(state().pendingSlot)
    assertEquals(2L, state().highestStagedSequence)
  }

  @Test
  fun serverFailures_haveTheirOwnCodes() {
    val release = release("rel-a", 1)

    server.respond({ Reply(status = 404) })
    val missing = World().installer().install(release.offer)
    assertEquals(InstallCode.NETWORK, missing.code)
    assertEquals(404, missing.httpStatus)

    server.respond({ Reply(headers = mapOf("Content-Type" to "text/html"), body = "<html>".toByteArray()) })
    assertEquals(InstallCode.NETWORK, World().installer().install(release.offer).code)

    for (body in listOf(ByteArray(release.zip.size), release.zip + 0)) {
      server.respond({ Reply(body = body) })
      assertEquals(InstallCode.PACKAGE_MISMATCH, World().installer().install(release.offer).code)
      assertNothingLeftOver()
    }
    assertNull(state().pendingSlot)
  }

  @Test
  fun packageThatDoesNotMatchItsManifest_isDiscarded() {
    val extra = release("rel-a", 1, extraInZip = listOf("assets/extra.bin" to byteArrayOf(1)))
    // Right names and sizes, wrong contents: only verifySlot can tell.
    val wrongHash = release("rel-b", 2, signedBundle = ByteArray(BUNDLE_SIZE))

    for (release in listOf(extra, wrongHash)) {
      serve(release)
      assertEquals(release.offer.id, InstallCode.PACKAGE_INVALID, World().installer().install(release.offer).code)
      assertNothingLeftOver()
      assertFalse(slot(release.offer.id).exists())
    }
    assertNull(state().pendingSlot)
  }

  @Test
  fun storageFailures_leaveNoSlot() {
    val release = release("rel-a", 1)
    serve(release)

    val unreadable =
      object : FileIo by FileIo.DEFAULT {
        override fun readBytes(file: File): ByteArray =
          if (file.name == "state.json") throw IOException("unreadable") else file.readBytes()
      }
    assertEquals(InstallCode.STORAGE_ERROR, World(unreadable).installer().install(release.offer).code)
    assertEquals(0, server.requests.size)

    for (name in listOf("manifest.json", "state.json")) {
      reset()
      serve(release)
      val world = World(diskFullOn(name))

      assertEquals(name, InstallCode.INSUFFICIENT_SPACE, world.installer().install(release.offer).code)

      assertNull(state().pendingSlot)
      assertFalse(slot("rel-a").exists())
      assertEquals(emptyList<String>(), names("staging"))
    }
  }

  // endregion

  // region cancel, kill, concurrency

  @Test
  fun cancel_worksUntilTheReleaseIsBeingStaged() {
    val release = release("rel-a", 1)
    for (at in InstallStep.values()) {
      reset()
      serve(release)
      val cancellation = DownloadCancellation()
      val installer = World().installer(checkpoint = { if (it == at) cancellation.cancel() })

      val result = installer.install(release.offer, cancellation)

      if (at < InstallStep.COMMITTING) {
        assertEquals(at.name, InstallCode.CANCELLED, result.code)
        assertNull(at.name, state().pendingSlot)
        assertFalse(at.name, slot("rel-a").exists())
        assertEquals(at.name, emptyList<String>(), names("staging"))
      } else {
        assertEquals(at.name, InstallCode.STAGED, result.code)
        assertEquals("rel-a", state().pendingSlot)
      }
    }
  }

  @Test
  fun cancelDuringTheDownload_keepsThePartialForNextTime() {
    val release = release("rel-a", 1)
    serve(release)
    val cancellation = DownloadCancellation()

    val result =
      World().installer().install(release.offer, cancellation) {
        if (it.phase == InstallPhase.DOWNLOADING) cancellation.cancel()
      }

    assertEquals(InstallCode.CANCELLED, result.code)
    assertEquals(listOf("rel-a"), names("downloads"))
    assertEquals(InstallCode.STAGED, World().installer().install(release.offer).code)
  }

  @Test
  fun killAtEveryStep_thenTheNextInstallSucceeds() {
    val release = release("rel-a", 1)
    for (at in InstallStep.values()) {
      reset()
      serve(release)
      var snapshot: File? = null
      World().installer(checkpoint = { if (it == at) snapshot = copyOfOtaDirectory() }).install(release.offer)

      restartFrom(snapshot!!, release, at.name)

      // The package is complete from DOWNLOADED on, so it is not fetched again.
      if (at >= InstallStep.DOWNLOADED) assertEquals(at.name, 0, server.requests.size)
    }
  }

  @Test
  fun killDuringTheDownload_resumes() {
    val release = release("rel-a", 1)
    serve(release)
    var snapshot: File? = null
    World().installer().install(release.offer) {
      val received = it.receivedBytes
      if (snapshot == null && received != null && received > 0 && received < release.zip.size) {
        snapshot = copyOfOtaDirectory()
      }
    }

    restartFrom(snapshot!!, release, "mid-download")

    assertTrue(server.requests.single().headers.getValue("range").startsWith("bytes="))
  }

  @Test
  fun secondRequest_isRefusedWhileOneRuns() {
    val release = release("rel-a", 1)
    serve(release)
    val world = World()
    lateinit var installer: OtaInstaller
    var second: InstallResult? = null
    installer =
      world.installer(checkpoint = { step ->
        if (step == InstallStep.DOWNLOADED) {
          finishes("second request") { second = installer.install(release.offer) }
        }
      })

    assertEquals(InstallCode.STAGED, installer.install(release.offer).code)
    assertEquals(InstallCode.INSTALL_IN_PROGRESS, second?.code)
  }

  @Test
  fun retreatDuringExtraction_doesNotWaitAndNothingIsStaged() {
    for (toEmbedded in listOf(true, false)) {
      reset()
      confirm(release("rel-a", 1))
      confirm(release("rel-b", 2))
      val next = release("rel-c", 3)
      serve(next)
      val world = World()
      var retreated = false
      val installer =
        world.installer(checkpoint = { step ->
          if (step == InstallStep.EXTRACTING && !retreated) {
            retreated = true
            finishes("retreat") {
              if (toEmbedded) world.coordinator.rollbackToEmbedded() else world.coordinator.rollbackToPrevious()
            }
          }
        })

      assertEquals(InstallCode.CANCELLED, installer.install(next.offer).code)
      assertEquals(if (toEmbedded) null else "rel-a", state().activeSlot)
      assertNull(state().pendingSlot)
      assertEquals(2L, state().highestStagedSequence)

      // The retreat cancelled that install only.
      assertEquals(InstallCode.STAGED, installer.install(next.offer).code)
    }
  }

  @Test
  fun launchDuringAnInstall_doesNotWaitForIt() {
    val release = release("rel-a", 1)
    serve(release)
    val world = World()
    val installer =
      world.installer(checkpoint = { step ->
        if (step == InstallStep.EXTRACTING) finishes("launch") { world.coordinator.prepareLaunch() }
      })

    assertEquals(InstallCode.STAGED, installer.install(release.offer).code)
  }

  @Test
  fun launchDoesNotWaitForSlotsBeingDeleted() {
    val release = release("rel-a", 1)
    serve(release)
    File(otaDir, "slots/leftover/assets").mkdirs()
    var launches = 0
    lateinit var world: World
    val io =
      object : FileIo by FileIo.DEFAULT {
        override fun deleteRecursively(file: File): Boolean {
          if (file.name.startsWith(".trash-")) {
            finishes("launch") { world.coordinator.prepareLaunch() }
            launches++
          }
          return file.deleteRecursively()
        }
      }
    world = World(io)

    assertEquals(InstallCode.STAGED, world.installer().install(release.offer).code)
    assertTrue(launches > 0)
  }

  /** A launch reads the state, then saves the promotion. Staging must not fit in between. */
  @Test
  fun stagingDuringAPromotion_isNotLost() {
    confirm(release("rel-a", 1))
    install(release("rel-b", 2))
    val next = release("rel-c", 3)
    serve(next)
    val world = World()
    val atCommit = java.util.concurrent.CountDownLatch(1)
    val proceed = java.util.concurrent.CountDownLatch(1)
    var result: InstallResult? = null
    val installer =
      world.installer(checkpoint = { step ->
        if (step == InstallStep.SLOT_VERIFIED) {
          atCommit.countDown()
          proceed.await()
        }
      })
    val installing = thread { result = installer.install(next.offer) }
    assertTrue(atCommit.await(10, java.util.concurrent.TimeUnit.SECONDS))
    world.coordinator.beforePromotionSave = {
      proceed.countDown()
      // Long enough for the install to stage, were nothing holding it back.
      installing.join(1000)
    }

    world.coordinator.prepareLaunch()
    installing.join(10_000)

    assertEquals(InstallCode.STAGED, result?.code)
    assertEquals("rel-b", state().activeSlot)
    assertEquals("rel-c", state().pendingSlot)
    assertEquals(3L, state().highestStagedSequence)
  }

  // endregion

  // region cleanup

  @Test
  fun unreferencedSlotWithTheSameId_isReplaced() {
    val release = release("rel-a", 1)
    slot("rel-a").mkdirs()
    File(slot("rel-a"), "bundle.hbc").writeText("half written")
    File(slot("rel-a"), "junk").writeText("junk")

    install(release)

    assertSlotHolds(release)
    assertFalse(File(slot("rel-a"), "junk").exists())
  }

  @Test
  fun cleanup_keepsEverySlotInUse() {
    confirm(release("rel-p", 1))
    confirm(release("rel-a", 2))
    install(release("rel-q", 3))
    slot("rel-junk").mkdirs()
    File(slot("..odd"), "x").mkdirs()
    val next = release("rel-r", 4)
    serve(next)
    var duringDownload = emptyList<String>()

    World().installer(checkpoint = { if (it == InstallStep.DOWNLOADED) duringDownload = names("slots") })
      .install(next.offer)

    assertEquals(listOf("rel-a", "rel-p", "rel-q"), duringDownload)
    // rel-q was replaced as the pending release.
    assertEquals(listOf("rel-a", "rel-p", "rel-r"), names("slots"))
  }

  @Test
  fun cleanup_keepsASlotLaunchedInThisProcess() {
    confirm(release("rel-a", 1))
    val world = World()
    world.coordinator.prepareLaunch()
    world.coordinator.rollbackToEmbedded()
    val next = release("rel-b", 2)
    serve(next)

    assertEquals(InstallCode.STAGED, world.installer().install(next.offer).code)
    assertTrue("still in use", slot("rel-a").exists())
    val same = release("rel-a", 3)
    assertEquals(InstallCode.RELEASE_IN_USE, world.installer().install(same.offer).code)

    // A new process is not reading it.
    install(release("rel-c", 4))
    assertFalse(slot("rel-a").exists())
  }

  @Test
  fun startUpCleanup_removesLeftovers() {
    install(release("rel-a", 1))
    File(otaDir, "staging/rel-x/assets").mkdirs()
    File(otaDir, "staging/.trash-1").mkdirs()
    for (id in listOf("rel-a", "rel-other")) {
      File(otaDir, "downloads/$id").mkdirs()
      File(otaDir, "downloads/$id/package.zip").writeText("x")
    }
    var cleanup: (() -> Unit)? = null

    World().installer(background = { cleanup = it })
    assertEquals(listOf(".trash-1", "rel-x"), names("staging"))
    cleanup!!()

    assertEquals(emptyList<String>(), names("staging"))
    assertEquals(listOf("rel-other"), names("downloads"))
  }

  @Test
  fun startUpCleanup_survivesAMissingPlatformClass() {
    var calls = 0
    val missing =
      object : FileIo by FileIo.DEFAULT {
        override fun listNames(dir: File): List<String> {
          calls++
          throw NoSuchMethodError("not on this Android version")
        }
      }
    val installer = World(missing).installer()

    installer.cleanUp()
    // Another thread, because the install lock would let this one in again.
    thread { installer.cleanUp() }.join()

    assertEquals("the install lock was released", 2, calls)
  }

  @Test
  fun startUpCleanup_leavesARunningInstallAlone() {
    val release = release("rel-a", 1)
    serve(release)
    val world = World()
    lateinit var installer: OtaInstaller
    installer =
      world.installer(checkpoint = { step ->
        if (step == InstallStep.METADATA_WRITTEN) finishes("cleanup") { installer.cleanUp() }
      })

    assertEquals(InstallCode.STAGED, installer.install(release.offer).code)
  }

  // endregion

  // region helpers

  private class Release(
    val offer: ReleaseOffer,
    val zip: ByteArray,
    val files: List<Pair<String, ByteArray>>,
    val payloadHash: String,
  )

  private inner class Refusal(
    val label: String,
    val code: InstallCode,
    val offer: ReleaseOffer? = null,
    val config: InstallerConfig = config(),
    val freeSpace: Long? = null,
  )

  /** One process: its own store, watchdog and coordinator over [otaDir]. */
  private inner class World(
    private val io: FileIo = FileIo.DEFAULT,
  ) {
    val store = BundleStore(BundleStoreConfig(otaDirectory = otaDir, installedBinaryVersion = "1.0.0", fileIo = io))
    val watchdog = BootWatchdog(BootWatchdogConfig(otaDirectory = otaDir, maxFailedAttempts = 2, fileIo = io))
    val coordinator = BootCoordinator(store, watchdog)

    fun installer(
      config: InstallerConfig = config(),
      freeSpace: (File) -> Long? = { null },
      background: (() -> Unit) -> Unit = {},
      checkpoint: (InstallStep) -> Unit = {},
    ) = OtaInstaller(
      coordinator = coordinator,
      config = config,
      freeSpace = freeSpace,
      tune = { it.copy(maxAttempts = 2, idleTimeoutMillis = 5_000, pause = { _, _ -> }) },
      background = background,
      checkpoint = checkpoint,
    )
  }

  private fun reset() {
    otaDir = tmp.newFolder("ota-${folders++}")
    store().initialize()
  }

  private fun store() = BundleStore(BundleStoreConfig(otaDirectory = otaDir, installedBinaryVersion = "1.0.0"))

  private fun state() = store().peekState()

  private fun slot(id: String) = File(otaDir, "slots/$id")

  private fun names(directory: String) = File(otaDir, directory).list().orEmpty().sorted()

  private fun config() =
    InstallerConfig(trustedPublicKeys = listOf(publicKey), runtimeVersion = "1.0.0", allowInsecureHttp = true)

  /** A complete release whose manifest is signed with this test's key. */
  private fun release(
    id: String,
    sequence: Long,
    extraInZip: List<Pair<String, ByteArray>> = emptyList(),
    signedBundle: ByteArray? = null,
  ): Release {
    val random = Random(id.hashCode() * 31 + sequence.toInt())
    val assetPaths = listOf("assets/img/icon.png", "drawable-mdpi/src_icon.png", "raw/keep.xml")
    val files =
      listOf("bundle.hbc" to random.nextBytes(BUNDLE_SIZE)) + assetPaths.map { it to random.nextBytes(100) }
    val assets =
      files.drop(1).joinToString(",") { (path, bytes) -> """{"path":"$path","sha256":"${sha256(bytes)}","size":100}""" }
    val zip = zip(files + extraInZip)
    val manifest =
      """{"schemaVersion":1,"releaseId":"$id","sequence":$sequence,"runtimeVersion":"1.0.0",""" +
        """"package":{"size":${zip.size},"sha256":"${sha256(zip)}"},""" +
        """"bundle":{"file":"bundle.hbc","sha256":"${sha256(signedBundle ?: files[0].second)}","size":$BUNDLE_SIZE},""" +
        """"assets":[$assets]}"""
    val payload = CanonicalJson.encode(checkNotNull(StrictJson.parseObject(manifest.toByteArray())))
    val signer = Signature.getInstance("Ed25519")
    signer.initSign(keys.private)
    signer.update(payload)
    val signature = Base64.getEncoder().encodeToString(signer.sign())
    val parsed = ManifestCodec.parse(manifest.toByteArray()) as ManifestParseResult.Ok
    return Release(
      ReleaseOffer(id, manifest, signature, server.url),
      zip,
      files,
      parsed.manifest.payloadSha256Hex,
    )
  }

  private fun sha256(bytes: ByteArray) = HexUtils.bytesToHex(MessageDigest.getInstance("SHA-256").digest(bytes))

  /** Stored entries with sizes up front, as the package format requires. */
  private fun zip(files: List<Pair<String, ByteArray>>): ByteArray {
    val out = ByteArrayOutputStream()
    ZipOutputStream(out).use { zip ->
      for ((name, bytes) in files) {
        val entry = ZipEntry(name)
        entry.method = ZipEntry.STORED
        entry.size = bytes.size.toLong()
        entry.compressedSize = bytes.size.toLong()
        entry.crc = CRC32().apply { update(bytes) }.value
        zip.putNextEntry(entry)
        zip.write(bytes)
        zip.closeEntry()
      }
    }
    return out.toByteArray()
  }

  /** Serves the package, honouring `Range`, and forgets earlier requests. */
  private fun serve(release: Release) {
    server.respond({ seen: Seen ->
      val etag = mapOf("ETag" to "\"${release.offer.id}\"")
      val range = seen.headers["range"]
      if (range == null) {
        Reply(headers = etag, body = release.zip)
      } else {
        val from = range.removePrefix("bytes=").removeSuffix("-").toInt()
        Reply(
          status = 206,
          headers = etag + ("Content-Range" to "bytes $from-${release.zip.size - 1}/${release.zip.size}"),
          body = release.zip.copyOfRange(from, release.zip.size),
        )
      }
    })
  }

  private fun install(release: Release) {
    serve(release)
    assertEquals(InstallCode.STAGED, World().installer().install(release.offer).code)
  }

  private fun launch(): BootCoordinator = World().coordinator.also { it.prepareLaunch() }

  private fun confirm(release: Release) {
    install(release)
    assertTrue(launch().notifyAppReady())
  }

  /** Stages [release], launches it and lets it fail until a rollback is due. */
  private fun condemn(release: Release) {
    install(release)
    val world = World()
    world.coordinator.prepareLaunch()
    repeat(2) { world.watchdog.beginBoot(release.offer.id) }
  }

  private fun copyOfOtaDirectory(): File {
    val copy = tmp.newFolder("snapshot-${folders++}")
    otaDir.copyRecursively(copy, overwrite = true)
    return copy
  }

  /** A new process over what was on disk at the kill: launch, clean up, install again. */
  private fun restartFrom(
    snapshot: File,
    release: Release,
    label: String,
  ) {
    otaDir = snapshot
    server.requests.clear()
    launch()
    val world = World()
    val installer = world.installer()
    installer.cleanUp()
    assertEquals(label, emptyList<String>(), names("staging"))

    val result = installer.install(release.offer)

    assertTrue("$label: ${result.code} ${result.detail}", result.isSuccess)
    assertSlotHolds(release)
    assertNothingLeftOver()
    launch()
    assertEquals(label, release.offer.id, state().activeSlot)
  }

  private fun assertSlotHolds(release: Release) {
    val directory = slot(release.offer.id)
    for ((path, bytes) in release.files) {
      assertArrayEquals(path, bytes, File(directory, path).readBytes())
    }
    assertArrayEquals(release.offer.manifest.toByteArray(), File(directory, "manifest.json").readBytes())
    assertEquals(release.offer.signature, File(directory, "manifest.json.sig").readText())
  }

  private fun assertNothingLeftOver() {
    assertEquals(emptyList<String>(), names("staging"))
    assertEquals(emptyList<String>(), names("downloads"))
  }

  /** Runs [block] on another thread; it must not be waiting for anything the caller holds. */
  private fun finishes(
    what: String,
    block: () -> Unit,
  ) {
    var failure: Throwable? = null
    val worker = thread { runCatching(block).onFailure { failure = it } }
    worker.join(5_000)
    assertFalse("$what is blocked", worker.isAlive)
    failure?.let { throw AssertionError("$what failed", it) }
  }

  private fun diskFullOn(name: String) =
    object : FileIo by FileIo.DEFAULT {
      override fun writeAtomic(
        target: File,
        temporary: File,
        bytes: ByteArray,
      ) {
        // state.json is also written when nothing is being staged.
        val staging = name != "state.json" || String(bytes).contains("\"pendingSlot\":\"")
        if (target.name == name && staging) throw BundleStoreException.DiskFull()
        FileIo.DEFAULT.writeAtomic(target, temporary, bytes)
      }
    }

  // endregion

  private companion object {
    const val BUNDLE_SIZE = 200_000
  }
}
