package com.rnota.store

import java.io.File
import java.io.FileDescriptor

/**
 * Makes renames and new entries in [directory] durable. Java cannot open a directory as a file, so
 * this goes through `android.system.Os`, by reflection because the JVM tests have no Android SDK.
 * Best effort: it does nothing where that class is missing or the call fails.
 */
internal fun syncDirectory(directory: File) {
  try {
    val os = Class.forName("android.system.Os")
    val integer = Int::class.javaPrimitiveType
    // 0 is O_RDONLY.
    val descriptor =
      os.getMethod("open", String::class.java, integer, integer)
        .invoke(null, directory.absolutePath, 0, 0) as FileDescriptor
    try {
      os.getMethod("fsync", FileDescriptor::class.java).invoke(null, descriptor)
    } finally {
      os.getMethod("close", FileDescriptor::class.java).invoke(null, descriptor)
    }
  } catch (_: Exception) {
    // The new content is already in place, so this must not be reported as a failed write.
  }
}
