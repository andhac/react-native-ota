package com.rnota.verifier

import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream

/**
 * Opens verification inputs without following a symlink in the last path component.
 *
 * Android has no `java.nio.file` before API 26, so the link check and the open are two steps.
 */
internal object SafeFiles {
  fun isRegularFile(file: File): Boolean =
    try {
      !isSymbolicLink(file) && file.isFile
    } catch (_: IOException) {
      false
    }

  /** Only regular files: opening a FIFO would block. */
  fun open(file: File): InputStream {
    if (!isRegularFile(file)) {
      throw IOException("Not a regular file: ${file.name}")
    }
    return FileInputStream(file)
  }

  fun readBytes(file: File): ByteArray = open(file).use { it.readBytes() }

  /**
   * [File.getCanonicalFile] that is not answered from a cache. Android 7 and some Android 8
   * releases cache canonical paths for 30 seconds. `delete()` empties that cache first, and the
   * empty path names no file, so nothing is deleted.
   */
  fun canonicalFile(file: File): File {
    File("").delete()
    return file.canonicalFile
  }

  private fun isSymbolicLink(file: File): Boolean {
    val absolute = file.absoluteFile
    val parent = absolute.parentFile ?: return false
    // With the parents resolved, only a link in the last component can still change the path.
    val inRealParent = File(canonicalFile(parent), absolute.name)
    return canonicalFile(inRealParent) != inRealParent
  }
}
