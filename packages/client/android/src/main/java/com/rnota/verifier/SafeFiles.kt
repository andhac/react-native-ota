package com.rnota.verifier

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.LinkOption

/** Opens verification inputs without following a symlink in the last path component. */
internal object SafeFiles {
  fun isRegularFile(file: File): Boolean = Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS)

  /** Only regular files: opening a FIFO would block. */
  fun open(file: File): InputStream {
    if (!isRegularFile(file)) {
      throw IOException("Not a regular file: ${file.name}")
    }
    return Files.newInputStream(file.toPath(), LinkOption.NOFOLLOW_LINKS)
  }

  fun readBytes(file: File): ByteArray = open(file).use { it.readBytes() }
}
