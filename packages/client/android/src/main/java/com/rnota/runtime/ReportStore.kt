package com.rnota.runtime

import com.rnota.store.FileIo
import java.io.File

/**
 * One small file in which JavaScript keeps its usage reports, next to the OTA state and, like it,
 * left out of backups. Native does not look inside. Mirrors `ReportStore.swift`.
 */
internal class ReportStore(
  directory: File,
  private val io: FileIo = FileIo.DEFAULT,
) {
  private val file = File(directory, "reports.json")
  private val temporary = File(directory, "reports.json.tmp")

  /** Null when nothing is stored, or more than could have been written here. Throws if unreadable. */
  fun read(): String? {
    if (!io.exists(file) || file.length() > MAX_BYTES) return null
    return String(io.readBytes(file), Charsets.UTF_8)
  }

  /** Null deletes it. False, and nothing changes, when [text] is too large. */
  fun write(text: String?): Boolean {
    if (text == null) {
      io.deleteRecursively(temporary)
      return io.deleteRecursively(file)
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
