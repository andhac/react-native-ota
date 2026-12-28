package com.rnota

import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReadableMap
import com.rnota.installer.ReleaseOffer
import com.rnota.runtime.OtaBridge

/**
 * The TurboModule `RNOta`. It only converts between React Native and [OtaBridge]; it is not part of
 * the JVM tests.
 */
internal class RNOtaModule(
  context: ReactApplicationContext,
) : NativeRNOtaSpec(context) {
  private val bridge =
    OtaBridge(
      // The runtime the host's RNOta.bundleFile() uses: there is one per process.
      runtime = { RNOta.runtime(context) },
      emit = { emitOnInstallProgress(Arguments.makeNativeMap(it)) },
      reload = RNOta.reloader(),
    )

  override fun install(
    release: ReadableMap,
    requestId: String,
    promise: Promise,
  ) {
    val offer =
      ReleaseOffer(
        id = release.getString("releaseId").orEmpty(),
        manifest = release.getString("manifest").orEmpty(),
        signature = release.getString("signature").orEmpty(),
        packageUrl = release.getString("packageUrl").orEmpty(),
      )
    bridge.install(offer, requestId) { promise.resolve(Arguments.makeNativeMap(it)) }
  }

  override fun cancelInstall(requestId: String) {
    bridge.cancelInstall(requestId)
  }

  override fun notifyAppReady(promise: Promise) {
    bridge.notifyAppReady { settle(promise, it) }
  }

  override fun applyUpdate(promise: Promise) {
    bridge.applyUpdate { settle(promise, it) }
  }

  override fun rollbackToEmbedded(promise: Promise) {
    bridge.rollbackToEmbedded { settle(promise, it) }
  }

  override fun rollbackToPrevious(promise: Promise) {
    bridge.rollbackToPrevious { settle(promise, it) }
  }

  override fun getCurrentRelease(promise: Promise) {
    bridge.currentRelease { result ->
      result.fold(
        { current -> promise.resolve(current?.let { Arguments.makeNativeMap(it) }) },
        { promise.reject(ERROR, it.message, it) },
      )
    }
  }

  override fun readReports(promise: Promise) {
    bridge.readReports { result ->
      result.fold({ promise.resolve(it) }, { promise.reject(ERROR, it.message, it) })
    }
  }

  override fun writeReports(
    text: String?,
    promise: Promise,
  ) {
    bridge.writeReports(text) { settle(promise, it) }
  }

  override fun invalidate() {
    bridge.invalidate()
    super.invalidate()
  }

  private fun settle(
    promise: Promise,
    result: Result<Boolean>,
  ) {
    result.fold({ promise.resolve(it) }, { promise.reject(ERROR, it.message, it) })
  }

  private companion object {
    const val ERROR = "OTA_NATIVE"
  }
}
