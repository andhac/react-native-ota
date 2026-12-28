package com.rnota.runtime

import com.rnota.boot.BootCoordinator
import com.rnota.installer.InstallerConfig
import com.rnota.installer.OtaInstaller
import com.rnota.resolver.BundleSource
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import com.rnota.watchdog.BootWatchdog
import com.rnota.watchdog.BootWatchdogConfig
import java.io.File

/** What the platform knows about the app; gathered by the framework glue. */
internal class OtaEnvironment(
  val otaDirectory: File,
  /** Version name and build number: any new store binary must change it. */
  val binaryVersion: String,
  val isDebugBuild: Boolean,
  val settings: Map<String, Any?>,
  /** This process, or null when the platform would not say. */
  val processName: String?,
  /** The app's main process: the package name, unless the app renamed it. */
  val mainProcessName: String,
  /**
   * True only when this start is certainly in the background. Asked for each JavaScript instance;
   * a platform that cannot tell answers false, and the start is counted.
   */
  val isBackground: () -> Boolean = { false },
)

/**
 * The OTA objects of one process. The host's launch code and the native module share it;
 * a second coordinator over the same directory would not share its lock.
 */
internal class OtaRuntime private constructor(
  val config: InstallerConfig,
  val coordinator: BootCoordinator,
  /** As the platform reports it, without the runtime version the store remembers with it. */
  val binaryVersion: String,
  val reports: ReportStore,
  private val isDebugBuild: Boolean,
  private val isBackground: () -> Boolean,
  private val log: (String) -> Unit,
) {
  /** Created on first use, which also cleans up after interrupted installs. */
  val installer: OtaInstaller by lazy { OtaInstaller(coordinator, config) }

  /**
   * The downloaded bundle to load, or null for the one in the app. Records a boot attempt, so call
   * it once for each JavaScript instance that will load the answer. Never throws.
   */
  fun launchBundlePath(): String? {
    // Debug builds load from Metro, and a notifyAppReady from there must not confirm a slot.
    if (isDebugBuild) return null
    return guarded(log, "launch") {
      coordinator.prepareLaunch(isBackground).takeIf { it.source == BundleSource.OTA }?.bundlePath
    }
  }

  /** The app came on screen: see [BootCoordinator.becameVisible]. Never throws. */
  fun becameVisible() {
    if (isDebugBuild) return
    guarded(log, "visible") { coordinator.becameVisible() }
  }

  /** [launchBundlePath] for a host that reads the path once per process, as Android does. */
  val processBundlePath: String? by lazy { launchBundlePath() }

  companion object {
    /** Null when OTA cannot run safely; the app then uses its own bundle. Never throws. */
    fun create(
      environment: () -> OtaEnvironment,
      log: (String) -> Unit,
    ): OtaRuntime? =
      guarded(log, "set-up") {
        val app = environment()
        // Only one process may write: the locks do not reach another one, and a launch there counts
        // an attempt that nothing confirms. An unknown name counts as another process, because a
        // missed update can be installed later and a good release rolled back cannot.
        require(app.processName == app.mainProcessName) {
          "OTA runs only in the main process, not in ${app.processName ?: "one with no known name"}"
        }
        require(app.binaryVersion.isNotBlank()) { "the binary version is unknown" }
        val config = OtaSettings.parse(app.settings, app.isDebugBuild)
        val reportsDisabled = OtaSettings.reportsDisabled(app.settings)
        val reports = ReportStore(app.otaDirectory, disabled = reportsDisabled)
        val store = BundleStore(
            BundleStoreConfig(
              app.otaDirectory,
              installedBinaryVersion = storedVersion(app.binaryVersion, config.runtimeVersion),
            ),
          )
        // Prepares the directory. A failure here is met again, and handled, by whoever needs it.
        guarded(log, "store") { store.initialize() }
        // What an earlier build kept goes now, not only if JavaScript asks about reports.
        if (reportsDisabled) guarded(log, "reports") { reports.write(null) }
        val watchdog = BootWatchdog(BootWatchdogConfig(app.otaDirectory))
        OtaRuntime(
          config,
          BootCoordinator(store, watchdog),
          app.binaryVersion,
          reports,
          app.isDebugBuild,
          app.isBackground,
          log,
        )
      }

    /**
     * What the store remembers of the binary. A slot is bound to its runtime version, so either part
     * changing drops the slots. Both are free text; the length keeps them apart.
     */
    fun storedVersion(
      binaryVersion: String,
      runtimeVersion: String,
    ): String = "${binaryVersion.toByteArray(Charsets.UTF_8).size}:$binaryVersion/$runtimeVersion"

    private inline fun <T> guarded(
      log: (String) -> Unit,
      what: String,
      block: () -> T,
    ): T? =
      try {
        block()
      } catch (e: Exception) {
        log("OTA $what failed: ${e.message}")
        null
      } catch (e: LinkageError) {
        log("OTA $what failed: $e")
        null
      }
  }
}
