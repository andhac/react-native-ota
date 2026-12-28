package com.rnota.runtime

import com.rnota.installer.InstallerConfig
import com.rnota.store.OtaStateCodec

/**
 * Reads the app's native OTA settings: `com.rnota.*` manifest meta-data on Android, `RNOta*`
 * Info.plist keys on iOS. JavaScript cannot set any of them. See RUNTIME.md.
 *
 * Any wrong value rejects the whole configuration; nothing falls back to a default.
 */
internal object OtaSettings {
  const val PUBLIC_KEYS = "com.rnota.publicKeys"
  const val RUNTIME_VERSION = "com.rnota.runtimeVersion"
  const val MAX_PACKAGE_SIZE_MIB = "com.rnota.maxPackageSizeMiB"
  const val MAX_EXTRACTED_SIZE_MIB = "com.rnota.maxExtractedSizeMiB"
  const val FREE_SPACE_RESERVE_MIB = "com.rnota.freeSpaceReserveMiB"
  const val MINIMUM_SEQUENCE = "com.rnota.minimumSequence"
  const val ALLOW_INSECURE_HTTP = "com.rnota.allowInsecureHttp"
  const val DISABLE_REPORTS = "com.rnota.disableReports"

  private const val MIB = 1024L * 1024
  private const val LARGEST_MIB = 1024L * 1024
  private val PUBLIC_KEY = Regex("[0-9a-fA-F]{64}")
  private val DIGITS = Regex("0|[1-9][0-9]{0,15}")

  /** Throws [IllegalArgumentException] with the reason. */
  fun parse(
    values: Map<String, Any?>,
    isDebugBuild: Boolean,
  ): InstallerConfig {
    val keys =
      string(values, PUBLIC_KEYS).split(',').map { it.trim() }.map { key ->
        require(PUBLIC_KEY.matches(key)) { "$PUBLIC_KEYS must be 64-digit hex keys, comma separated" }
        ByteArray(32) { key.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
      }
    val defaults = InstallerConfig(keys, string(values, RUNTIME_VERSION))
    val config =
      defaults.copy(
        maxPackageSize = mebibytes(values, MAX_PACKAGE_SIZE_MIB, 1) ?: defaults.maxPackageSize,
        maxExtractedSize = mebibytes(values, MAX_EXTRACTED_SIZE_MIB, 1) ?: defaults.maxExtractedSize,
        freeSpaceReserve = mebibytes(values, FREE_SPACE_RESERVE_MIB, 0) ?: defaults.freeSpaceReserve,
        minimumSequence = integer(values, MINIMUM_SEQUENCE),
        allowInsecureHttp = boolean(values, ALLOW_INSECURE_HTTP) ?: false,
        // A release build may use plain HTTP only to the device itself.
        insecureHttpLoopbackOnly = !isDebugBuild,
      )
    config.problem()?.let { throw IllegalArgumentException(it) }
    return config
  }

  /** A build of the app that never sends usage reports, whatever its JavaScript says. */
  fun reportsDisabled(values: Map<String, Any?>): Boolean = boolean(values, DISABLE_REPORTS) ?: false

  private fun string(
    values: Map<String, Any?>,
    key: String,
  ): String {
    // A literal such as "1.0" arrives from the Android manifest as a number, no longer exact.
    val value = requireNotNull(values[key]) { "$key is not set" }
    require(value is String && value.isNotBlank()) { "$key must be a non-empty string" }
    return value
  }

  private fun integer(
    values: Map<String, Any?>,
    key: String,
  ): Long? {
    val value = values[key] ?: return null
    val number =
      when (value) {
        is Int -> value.toLong()
        is Long -> value
        is String -> value.takeIf(DIGITS::matches)?.toLong()
        else -> null
      }
    require(number != null && number >= 0 && number <= MAX_EXACT) { "$key must be a whole number" }
    return number
  }

  private fun mebibytes(
    values: Map<String, Any?>,
    key: String,
    smallest: Long,
  ): Long? {
    val number = integer(values, key) ?: return null
    require(number in smallest..LARGEST_MIB) { "$key must be from $smallest to $LARGEST_MIB" }
    return number * MIB
  }

  private fun boolean(
    values: Map<String, Any?>,
    key: String,
  ): Boolean? =
    when (val value = values[key]) {
      null -> null
      true, "true" -> true
      false, "false" -> false
      else -> throw IllegalArgumentException("$key must be true or false, not $value")
    }

  private val MAX_EXACT = checkNotNull(OtaStateCodec.sanitizeSequence((1L shl 53) - 1))
}
