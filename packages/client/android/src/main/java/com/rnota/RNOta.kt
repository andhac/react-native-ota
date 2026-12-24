package com.rnota

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import android.os.Process
import android.util.Log
import com.facebook.react.ReactHost
import com.facebook.react.ReactPackage
import com.rnota.runtime.OtaEnvironment
import com.rnota.runtime.OtaRuntime
import java.io.File

/**
 * The host app's entry point:
 *
 * ```
 * getDefaultReactHost(context, packageList, jsBundleFilePath = RNOta.bundleFile(applicationContext))
 * ```
 *
 * or, to be able to apply a release without restarting the app, [reactHost] in its place.
 *
 * OTA runs only in the app's main process; every other process gets the app's own bundle.
 *
 * Only gathers what [OtaRuntime] needs from the platform; it is not part of the JVM tests.
 */
object RNOta {
  private const val TAG = "RNOta"

  @Volatile private var instance: Lazy<OtaRuntime?>? = null

  @Volatile private var host: ReactHost? = null

  /**
   * The downloaded bundle to load, or null for the one in the app. The answer is decided once per
   * process. Never throws.
   */
  @JvmStatic
  fun bundleFile(context: Context): String? = runtime(context)?.processBundlePath

  /**
   * The app's ReactHost, for applying a release by reloading JavaScript. Use it instead of
   * `getDefaultReactHost` and [bundleFile], not with them: the bundle is chosen each time
   * JavaScript loads, so any reload runs a staged release. See [OtaReactHost].
   */
  @JvmStatic
  @JvmOverloads
  fun reactHost(
    context: Context,
    packages: List<ReactPackage>,
    jsMainModulePath: String = "index",
  ): ReactHost {
    val app = context.applicationContext ?: context
    return host ?: synchronized(this) {
      host ?: OtaReactHost.create(app, packages, jsMainModulePath) { runtime(app)?.launchBundlePath() }
        .also { host = it }
    }
  }

  /** Loads JavaScript again, or null when the app did not use [reactHost]. */
  internal fun reloader(): (() -> Unit)? =
    host?.let { created ->
      { created.reload("react-native-ota: apply update") }
    }

  internal fun runtime(context: Context): OtaRuntime? {
    val app = context.applicationContext ?: context
    val holder =
      instance ?: synchronized(this) {
        instance ?: lazy { OtaRuntime.create({ environment(app) }) { Log.w(TAG, it) } }.also { instance = it }
      }
    return holder.value
  }

  private fun environment(context: Context): OtaEnvironment {
    val manager = context.packageManager
    val name = context.packageName
    @Suppress("DEPRECATION")
    val info = manager.getPackageInfo(name, 0)
    @Suppress("DEPRECATION")
    val build = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode else info.versionCode.toLong()
    @Suppress("DEPRECATION")
    val metaData = manager.getApplicationInfo(name, PackageManager.GET_META_DATA).metaData
    @Suppress("DEPRECATION")
    val settings = metaData?.keySet().orEmpty().filter { it.startsWith("com.rnota.") }.associateWith { metaData?.get(it) }
    return OtaEnvironment(
      // Never restored from a backup onto another device.
      otaDirectory = File(context.noBackupFilesDir, "ota"),
      binaryVersion = "${info.versionName.orEmpty()}+$build",
      isDebugBuild = context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0,
      settings = settings,
      processName = processName(context),
      mainProcessName = context.applicationInfo.processName ?: name,
    )
  }

  private fun processName(context: Context): String? {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) return Application.getProcessName()
    val activities = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
    val pid = Process.myPid()
    return activities?.runningAppProcesses?.firstOrNull { it.pid == pid }?.processName
      // The list can be empty or unavailable; the kernel's copy ends at the first NUL.
      ?: runCatching { File("/proc/self/cmdline").readText().substringBefore('\u0000') }
        .getOrNull()
        ?.takeIf { it.isNotEmpty() }
  }
}
