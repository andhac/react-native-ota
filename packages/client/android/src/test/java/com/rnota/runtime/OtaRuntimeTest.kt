package com.rnota.runtime

import com.rnota.installer.InstallerConfig
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import com.rnota.watchdog.BootWatchdog
import com.rnota.watchdog.BootWatchdogConfig
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class OtaRuntimeTest {
  @get:Rule val tmp = TemporaryFolder()

  private lateinit var otaDir: File
  private val log = mutableListOf<String>()

  @Before
  fun setUp() {
    otaDir = File(tmp.root, "ota")
  }

  // region settings

  @Test
  fun settings_takeDefaultsForWhatIsNotSet() {
    val config = parse(settings())

    assertArrayEquals(ByteArray(32) { 0xab.toByte() }, config.trustedPublicKeys.single())
    assertEquals("1.0.0", config.runtimeVersion)
    val defaults = InstallerConfig(config.trustedPublicKeys, "1.0.0")
    assertEquals(defaults.maxPackageSize, config.maxPackageSize)
    assertEquals(defaults.maxExtractedSize, config.maxExtractedSize)
    assertEquals(defaults.freeSpaceReserve, config.freeSpaceReserve)
    assertNull(config.minimumSequence)
    assertFalse(config.allowInsecureHttp)
    assertTrue(config.insecureHttpLoopbackOnly)
  }

  @Test
  fun settings_readEveryValue() {
    val config =
      parse(
        settings(
          OtaSettings.PUBLIC_KEYS to "${"AB".repeat(32)} , ${"01".repeat(32)}",
          OtaSettings.MAX_PACKAGE_SIZE_MIB to 10,
          OtaSettings.MAX_EXTRACTED_SIZE_MIB to "20",
          OtaSettings.FREE_SPACE_RESERVE_MIB to 0,
          OtaSettings.MINIMUM_SEQUENCE to "9007199254740991",
          OtaSettings.ALLOW_INSECURE_HTTP to "true",
        ),
        isDebugBuild = true,
      )

    assertEquals(2, config.trustedPublicKeys.size)
    assertArrayEquals(ByteArray(32) { 1 }, config.trustedPublicKeys[1])
    assertEquals(10L * 1024 * 1024, config.maxPackageSize)
    assertEquals(20L * 1024 * 1024, config.maxExtractedSize)
    assertEquals(0L, config.freeSpaceReserve)
    assertEquals(9007199254740991L, config.minimumSequence)
    assertTrue(config.allowInsecureHttp)
    assertFalse(config.insecureHttpLoopbackOnly)
  }

  @Test
  fun settings_anyWrongValueRejectsThemAll() {
    val wrong: List<Pair<String, Any?>> =
      listOf(
        OtaSettings.PUBLIC_KEYS to null,
        OtaSettings.PUBLIC_KEYS to "",
        OtaSettings.PUBLIC_KEYS to "ab".repeat(31),
        OtaSettings.PUBLIC_KEYS to "zz".repeat(32),
        OtaSettings.PUBLIC_KEYS to "${"ab".repeat(32)},",
        OtaSettings.RUNTIME_VERSION to null,
        OtaSettings.RUNTIME_VERSION to " ",
        // What the Android manifest makes of the literal "1.0".
        OtaSettings.RUNTIME_VERSION to 1.0f,
        OtaSettings.MAX_PACKAGE_SIZE_MIB to 0,
        OtaSettings.MAX_PACKAGE_SIZE_MIB to -1,
        OtaSettings.MAX_PACKAGE_SIZE_MIB to 1.5f,
        OtaSettings.MAX_PACKAGE_SIZE_MIB to "1e3",
        OtaSettings.MAX_EXTRACTED_SIZE_MIB to 2_000_000,
        OtaSettings.FREE_SPACE_RESERVE_MIB to true,
        OtaSettings.MINIMUM_SEQUENCE to 0,
        OtaSettings.MINIMUM_SEQUENCE to "9007199254740992",
        OtaSettings.ALLOW_INSECURE_HTTP to "yes",
        OtaSettings.ALLOW_INSECURE_HTTP to 1,
      )

    for ((key, value) in wrong) {
      val values = settings(key to value)
      val result = runCatching { parse(values) }
      assertTrue("$key = $value", result.exceptionOrNull() is IllegalArgumentException)
      assertNull("$key = $value", runtime(values = values))
    }
  }

  // endregion
  // region launch

  @Test
  fun launch_withNothingDownloaded_usesTheAppBundle() {
    assertNull(runtime()!!.launchBundlePath())
    assertEquals(emptyList<String>(), log)
  }

  @Test
  fun launch_returnsAStagedReleaseAndCountsTheAttempt() {
    stage("rel-a", 1)
    val runtime = runtime()!!

    val path = runtime.launchBundlePath()

    assertEquals(File(otaDir, "slots/rel-a/bundle.hbc").absolutePath, path)
    assertEquals("rel-a", runtime.coordinator.launchedSlotId)
    assertTrue(runtime.coordinator.notifyAppReady())
    assertEquals(path, runtime().let { it!!.launchBundlePath() })
  }

  @Test
  fun launch_oncePerProcess_countsOneAttempt() {
    stage("rel-a", 1)
    val first = runtime()!!
    repeat(5) { assertNotNull(first.processBundlePath) }
    // Five attempts would have rolled it back.
    assertNotNull(runtime()!!.processBundlePath)
  }

  @Test
  fun launch_givesUpOnAReleaseThatNeverBecomesReady() {
    stage("rel-a", 1)

    assertNotNull(runtime()!!.launchBundlePath())
    assertNotNull(runtime()!!.launchBundlePath())
    assertNull(runtime()!!.launchBundlePath())
  }

  @Test
  fun launch_afterANewStoreBinary_usesTheAppBundle() {
    stage("rel-a", 1)
    assertNotNull(runtime()!!.launchBundlePath())

    val updated = runtime(binaryVersion = "1.0+2")!!

    assertNull(updated.launchBundlePath())
    assertNull(updated.coordinator.launchedSlotId)
  }

  @Test
  fun launch_afterTheRuntimeVersionAloneChanges_usesTheAppBundle() {
    stage("rel-a", 1)
    assertNotNull(runtime()!!.launchBundlePath())

    val rebuilt = runtime(values = settings(OtaSettings.RUNTIME_VERSION to "2.0.0"))!!

    assertNull(rebuilt.launchBundlePath())
  }

  @Test
  fun reportsDisabled_isOffUnlessTheBuildSaysSo() {
    assertFalse(OtaSettings.reportsDisabled(settings()))
    assertFalse(OtaSettings.reportsDisabled(settings(OtaSettings.DISABLE_REPORTS to "false")))
    assertTrue(OtaSettings.reportsDisabled(settings(OtaSettings.DISABLE_REPORTS to true)))
    assertTrue(OtaSettings.reportsDisabled(settings(OtaSettings.DISABLE_REPORTS to "true")))
    assertThrows(IllegalArgumentException::class.java) {
      OtaSettings.reportsDisabled(settings(OtaSettings.DISABLE_REPORTS to "yes"))
    }
  }

  @Test
  fun create_withReportsDisabled_deletesAnEarlierBuildsReports_andStillUpdates() {
    stage("rel-a", 1)
    val kept = File(otaDir, "reports.json").apply { writeText("{}") }

    val runtime = runtime(values = settings(OtaSettings.DISABLE_REPORTS to "true"))!!

    assertFalse(kept.exists())
    assertThrows(IllegalStateException::class.java) { runtime.reports.read() }
    assertTrue(runtime.launchBundlePath()!!.endsWith("bundle.hbc"))
  }

  @Test
  fun create_withAWrongReportsSetting_leavesOtaOff() {
    assertNull(runtime(values = settings(OtaSettings.DISABLE_REPORTS to "no")))
  }

  @Test
  fun storedVersion_keepsItsTwoPartsApart() {
    assertEquals("5:1.0+1/1.0.0", OtaRuntime.storedVersion("1.0+1", "1.0.0"))
    // Bytes, so that both platforms write the same text.
    assertEquals("3:é1/2", OtaRuntime.storedVersion("é1", "2"))
    val alike =
      listOf("a/b" to "c", "a" to "b/c", "1:a" to "b", "1" to ":a/b", "12" to "3", "1" to "23")
    assertEquals(alike.size, alike.map { OtaRuntime.storedVersion(it.first, it.second) }.toSet().size)
  }

  @Test
  fun launch_inADebugBuild_touchesNothing() {
    stage("rel-a", 1)
    val state = File(otaDir, "state.json").readText()
    val boot = File(otaDir, "boot.json").readText()

    val runtime = runtime(isDebugBuild = true)!!

    assertNull(runtime.launchBundlePath())
    assertNull(runtime.processBundlePath)
    assertFalse(runtime.coordinator.notifyAppReady())
    assertEquals(state, File(otaDir, "state.json").readText())
    assertEquals(boot, File(otaDir, "boot.json").readText())
  }

  @Test
  fun otherProcesses_getTheAppBundleAndTouchNothing() {
    for (name in listOf("com.example:push", "com.example.other", "", null)) {
      assertNull(name, OtaRuntime.create({ environment(processName = name) }) { log.add(it) })
      assertFalse(name, otaDir.exists())
    }
  }

  @Test
  fun aRenamedMainProcess_runsOta() {
    stage("rel-a", 1)

    val runtime =
      OtaRuntime.create({ environment(processName = "com.example:ui", mainProcessName = "com.example:ui") }) {}

    assertNotNull(runtime!!.launchBundlePath())
  }

  @Test
  fun create_neverThrows() {
    val failures =
      listOf<() -> OtaEnvironment>(
        { throw IllegalStateException("no package info") },
        { throw NoSuchMethodError("not on this Android version") },
        { environment(binaryVersion = " ") },
      )

    for (failure in failures) {
      assertNull(OtaRuntime.create(failure) { log.add(it) })
    }
    assertEquals(failures.size, log.size)
  }

  @Test
  fun launch_withAnUnusableDirectory_usesTheAppBundle() {
    otaDir.writeText("a file where the directory should be")

    assertNull(runtime()!!.launchBundlePath())
    assertTrue(log.isNotEmpty())
  }

  // endregion
  // region helpers

  private fun settings(vararg changes: Pair<String, Any?>): Map<String, Any?> =
    mapOf<String, Any?>(
      OtaSettings.PUBLIC_KEYS to "ab".repeat(32),
      OtaSettings.RUNTIME_VERSION to "1.0.0",
    ) + changes

  private fun parse(
    values: Map<String, Any?>,
    isDebugBuild: Boolean = false,
  ) = OtaSettings.parse(values, isDebugBuild)

  @Test
  fun aBackgroundStart_opensNoAttemptUntilTheAppIsSeen() {
    stage("rel-a", 1)
    val runtime = OtaRuntime.create({ environment(isBackground = { true }) }) { log.add(it) }!!
    val watchdog = BootWatchdog(BootWatchdogConfig(otaDir))

    assertTrue(runtime.launchBundlePath() != null)
    assertEquals(0, watchdog.currentState().bootAttempt)
    runtime.becameVisible()

    assertEquals(1, watchdog.currentState().bootAttempt)
  }

  @Test
  fun startsNotInTheBackground_dropAReleaseThatNeverBecomesReady() {
    stage("rel-a", 1)

    // Each start is a process of its own that ends with nothing shown or confirmed.
    assertTrue(runtime()!!.launchBundlePath() != null)
    assertTrue(runtime()!!.launchBundlePath() != null)

    assertTrue(runtime()!!.launchBundlePath() == null)
  }

  private fun environment(
    binaryVersion: String = "1.0+1",
    isDebugBuild: Boolean = false,
    values: Map<String, Any?> = settings(),
    processName: String? = "com.example",
    mainProcessName: String = "com.example",
    isBackground: () -> Boolean = { false },
  ) = OtaEnvironment(otaDir, binaryVersion, isDebugBuild, values, processName, mainProcessName, isBackground)

  private fun runtime(
    binaryVersion: String = "1.0+1",
    isDebugBuild: Boolean = false,
    values: Map<String, Any?> = settings(),
  ) = OtaRuntime.create({ environment(binaryVersion, isDebugBuild, values) }) { log.add(it) }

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
}
