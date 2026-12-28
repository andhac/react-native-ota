package com.rnota.runtime

import com.rnota.store.FileIo
import java.io.File

/**
 * One small file in which JavaScript keeps its usage reports, next to the OTA state and, like it,
 * left out of backups. Native does not look inside. Mirrors `ReportStore.swift`.
 *
 * In a build with reports [disabled], nothing is kept and [read] fails, which is what tells
 * JavaScript to collect and send nothing. An update cannot change that: the setting is in the app.
 */
internal class ReportStore(
  directory: File,
  private val io: FileIo = FileIo.DEFAULT,
  private val disabled: Boolean = false,
) {
  private val file = File(directory, "reports.json")
  private val temporary = File(directory, "reports.json.tmp")

  /** Null when nothing is stored, or more than could have been written here. Throws if unreadable. */
  fun read(): String? {
    if (disabled) {
      write(null)
      throw IllegalStateException("usage reports are switched off in this build")
    }
    if (!io.exists(file) || file.length() > MAX_BYTES) return null
    return String(io.readBytes(file), Charsets.UTF_8)
  }

  /** Null deletes it. False, and nothing changes, when [text] is too large. */
  fun write(text: String?): Boolean {
    if (text == null) {
      io.deleteRecursively(temporary)
      return io.deleteRecursively(file)
    }
    if (disabled) {
      write(null)
      return false
    }
    val bytes = text.toByteArray(Charsets.UTF_8)
    if (bytes.size > MAX_BYTES) return false
    io.writeAtomic(file, temporary, bytes)
    return true
  }

  companion object {
    const val MAX_BYTES = 256 * 1024
  }
}
