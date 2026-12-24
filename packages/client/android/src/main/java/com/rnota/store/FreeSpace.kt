package com.rnota.store

import java.io.File

/** Usable bytes on the volume holding [directory], which may not exist yet. Null when unknown. */
internal fun usableBytes(directory: File): Long? {
  val existing = generateSequence(directory.absoluteFile) { it.parentFile }.firstOrNull { it.exists() } ?: return null
  // Both getters answer 0 on error; a zero total tells that apart from a full disk.
  return if (existing.totalSpace > 0) existing.usableSpace else null
}
