package com.rnota

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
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
 * Only gathers what [OtaRuntime] needs from the platform; it is not part of the JVM tests.
 */
object RNOta {
  private const val TAG = "RNOta"

  @Volatile private var instance: Lazy<OtaRuntime?>? = null

  /**
   * The downloaded bundle to load, or null for the one in the app. The answer is decided once per
   * process. Never throws.
   */
  @JvmStatic
  fun bundleFile(context: Context): String? = runtime(context)?.processBundlePath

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
    )
  }
}
