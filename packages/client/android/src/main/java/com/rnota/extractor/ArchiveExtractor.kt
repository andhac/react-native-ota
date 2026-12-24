package com.rnota.extractor

import com.rnota.store.OtaPaths
import com.rnota.verifier.ParsedManifest
import com.rnota.verifier.PathGuard
import com.rnota.verifier.SafeFiles
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.zip.CRC32
import java.util.zip.Inflater

/** Why a package was not unpacked. The iOS names are the same. */
enum class ExtractionResult {
  OK,
  DESTINATION_EXISTS,
  TOO_LARGE,
  DISK_FULL,
  IO_FAILURE,

  /** The archive is damaged, or holds bytes its directory does not account for. */
  CORRUPT,

  /** A local header disagrees with the central directory. */
  HEADER_MISMATCH,
  ENCRYPTED,
  ZIP64,

  /** A compression method or zip feature outside the supported set. */
  UNSUPPORTED,

  /** A symlink, directory or other special entry. */
  NOT_REGULAR,
  UNSAFE_PATH,
  EXTRA_ENTRY,
  MISSING_ENTRY,
  DUPLICATE_ENTRY,
  SIZE_MISMATCH,
}

internal data class ExtractionConfig(
  /** Limit on the unpacked size of the whole package. */
  val maxTotalSize: Long = 512L * 1024 * 1024,
  /** Space left free after unpacking. */
  val freeSpaceReserve: Long = 50L * 1024 * 1024,
  /** Null when the platform cannot say, which does not block unpacking. */
  val freeSpace: (File) -> Long? = ::usableBytes,
)

private fun usableBytes(directory: File): Long? {
  val existing = generateSequence(directory.absoluteFile) { it.parentFile }.firstOrNull { it.exists() } ?: return null
  return if (existing.totalSpace <= 0L) null else existing.usableSpace
}

/**
 * Unpacks a package into a new directory: exactly the files the signed manifest lists, or nothing.
 *
 * This is a strict reader of the zip format (stored and deflate only). `java.util.zip.ZipFile`
 * cannot report symlinks, does not check local headers and reads zip64 silently, so it is used
 * only to inflate. `ArchiveExtractor.swift` applies the same checks in the same order.
 */
internal object ArchiveExtractor {
  fun extract(
    archive: File,
    manifest: ParsedManifest,
    destination: File,
    config: ExtractionConfig = ExtractionConfig(),
  ): ExtractionResult {
    if (destination.exists()) return ExtractionResult.DESTINATION_EXISTS

    val expected = linkedMapOf(OtaPaths.BUNDLE_FILE_NAME to manifest.bundleSizeBytes)
    manifest.assets.forEach { expected[it.relativePath] = it.sizeBytes }
    // The manifest parser has already bounded the sum.
    val total = expected.values.sum()
    if (total > config.maxTotalSize) return ExtractionResult.TOO_LARGE
    val free = config.freeSpace(destination)
    if (free != null && free - config.freeSpaceReserve < total) return ExtractionResult.DISK_FULL

    var created = false
    var succeeded = false
    return try {
      if (!SafeFiles.isRegularFile(archive)) return ExtractionResult.IO_FAILURE
      RandomAccessFile(archive, "r").use { input ->
        // The whole archive is checked before anything is written.
        val entries = Reader(input, expected).entries()

        destination.absoluteFile.parentFile?.mkdirs()
        if (!destination.mkdir()) throw Rejected(ExtractionResult.IO_FAILURE)
        created = true
        for (entry in entries) {
          write(input, entry, File(destination, entry.path))
        }
      }
      succeeded = true
      ExtractionResult.OK
    } catch (e: Rejected) {
      e.result
    } catch (e: IOException) {
      if (isNoSpace(e)) ExtractionResult.DISK_FULL else ExtractionResult.IO_FAILURE
    } catch (_: Exception) {
      ExtractionResult.CORRUPT
    } finally {
      // Also on an Error: a partial result must never look complete.
      if (created && !succeeded) destination.deleteRecursively()
    }
  }

  private class Rejected(val result: ExtractionResult) : Exception()

  private fun reject(result: ExtractionResult): Nothing = throw Rejected(result)

  private class Entry(
    val path: String,
    val name: ByteArray,
    val flags: Int,
    val method: Int,
    val crc: Long,
    val compressedSize: Long,
    val size: Long,
    val headerOffset: Long,
  ) {
    var dataOffset = 0L
  }

  /** Little-endian fields of a header. */
  private class Header(private val bytes: ByteArray) {
    fun u16(at: Int): Int = (bytes[at].toInt() and 0xFF) or ((bytes[at + 1].toInt() and 0xFF) shl 8)

    fun u32(at: Int): Long = u16(at).toLong() or (u16(at + 2).toLong() shl 16)

    fun slice(
      from: Int,
      length: Int,
    ): ByteArray = bytes.copyOfRange(from, from + length)
  }

  private const val END_SIZE = 22
  private const val CENTRAL_SIZE = 46
  private const val LOCAL_SIZE = 30
  private const val ZIP64_LOCATOR_SIZE = 20
  private const val MAX_DIRECTORY_SIZE = 16L * 1024 * 1024
  private const val BUFFER_SIZE = 64 * 1024

  private class Reader(
    private val input: RandomAccessFile,
    private val expected: Map<String, Long>,
  ) {
    private val length = input.length()

    fun entries(): List<Entry> {
      if (length < END_SIZE) reject(ExtractionResult.CORRUPT)
      val endOffset = length - END_SIZE
      val end = Header(read(endOffset, END_SIZE))
      if (end.u32(0) != 0x06054B50L) reject(ExtractionResult.CORRUPT)

      val count = end.u16(10)
      val directorySize = end.u32(12)
      val directoryOffset = end.u32(16)
      val hasLocator =
        endOffset >= ZIP64_LOCATOR_SIZE && Header(read(endOffset - ZIP64_LOCATOR_SIZE, 4)).u32(0) == 0x07064B50L
      if (hasLocator || count == 0xFFFF || end.u16(8) == 0xFFFF ||
        directorySize == 0xFFFFFFFFL || directoryOffset == 0xFFFFFFFFL
      ) {
        reject(ExtractionResult.ZIP64)
      }
      if (end.u16(4) != 0 || end.u16(6) != 0 || end.u16(8) != count) reject(ExtractionResult.UNSUPPORTED)
      if (end.u16(20) != 0 || directoryOffset + directorySize != endOffset) reject(ExtractionResult.CORRUPT)
      if (directorySize > MAX_DIRECTORY_SIZE) reject(ExtractionResult.TOO_LARGE)

      val entries = directory(read(directoryOffset, directorySize.toInt()), count)
      locateData(entries, directoryOffset)
      return entries
    }

    private fun directory(
      bytes: ByteArray,
      count: Int,
    ): List<Entry> {
      val header = Header(bytes)
      val entries = mutableListOf<Entry>()
      val seen = hashSetOf<String>()
      var at = 0
      repeat(count) {
        if (bytes.size - at < CENTRAL_SIZE || header.u32(at) != 0x02014B50L) reject(ExtractionResult.CORRUPT)
        val flags = header.u16(at + 8)
        val method = header.u16(at + 10)
        val compressedSize = header.u32(at + 20)
        val size = header.u32(at + 24)
        val nameLength = header.u16(at + 28)
        val extraLength = header.u16(at + 30)
        val commentLength = header.u16(at + 32)
        val disk = header.u16(at + 34)
        val attributes = header.u32(at + 38)
        val offset = header.u32(at + 42)
        val recordLength = CENTRAL_SIZE + nameLength + extraLength + commentLength
        if (bytes.size - at < recordLength) reject(ExtractionResult.CORRUPT)
        val name = header.slice(at + CENTRAL_SIZE, nameLength)
        val extra = header.slice(at + CENTRAL_SIZE + nameLength, extraLength)

        if (flags and 0x2041 != 0 || method == 99) reject(ExtractionResult.ENCRYPTED)
        if (compressedSize == 0xFFFFFFFFL || size == 0xFFFFFFFFL || offset == 0xFFFFFFFFL ||
          disk == 0xFFFF || hasZip64Field(extra)
        ) {
          reject(ExtractionResult.ZIP64)
        }
        if (flags and 0x8 != 0) reject(ExtractionResult.UNSUPPORTED)
        if (method != 0 && method != 8) reject(ExtractionResult.UNSUPPORTED)
        if (disk != 0 || commentLength != 0) reject(ExtractionResult.UNSUPPORTED)
        // Unix file type in the high half, DOS directory bit in the low byte.
        val type = (attributes shr 16).toInt() and 0xF000
        if ((type != 0 && type != 0x8000) || attributes and 0x10L != 0L) reject(ExtractionResult.NOT_REGULAR)
        if (name.isNotEmpty() && name.last() == '/'.code.toByte()) reject(ExtractionResult.NOT_REGULAR)

        val path = decodeUtf8(name) ?: reject(ExtractionResult.UNSAFE_PATH)
        if (!PathGuard.isSafeRelativePath(path)) reject(ExtractionResult.UNSAFE_PATH)
        val expectedSize = expected[path] ?: reject(ExtractionResult.EXTRA_ENTRY)
        if (!seen.add(path)) reject(ExtractionResult.DUPLICATE_ENTRY)
        if (size != expectedSize || (method == 0 && compressedSize != size)) reject(ExtractionResult.SIZE_MISMATCH)

        entries.add(Entry(path, name, flags, method, header.u32(at + 16), compressedSize, size, offset))
        at += recordLength
      }
      if (at != bytes.size) reject(ExtractionResult.CORRUPT)
      if (seen.size != expected.size) reject(ExtractionResult.MISSING_ENTRY)
      return entries
    }

    /**
     * Checks each local header, and that the entries fill the archive up to the directory with no
     * gap or overlap, so there is nothing that another reader could see and this one does not.
     */
    private fun locateData(
      entries: List<Entry>,
      directoryOffset: Long,
    ) {
      var position = 0L
      for (entry in entries.sortedBy { it.headerOffset }) {
        if (entry.headerOffset != position || directoryOffset - position < LOCAL_SIZE) {
          reject(ExtractionResult.CORRUPT)
        }
        val header = Header(read(position, LOCAL_SIZE))
        if (header.u32(0) != 0x04034B50L) reject(ExtractionResult.CORRUPT)
        val nameLength = header.u16(26)
        val extraLength = header.u16(28)
        if (header.u16(6) != entry.flags || header.u16(8) != entry.method || header.u32(14) != entry.crc ||
          header.u32(18) != entry.compressedSize || header.u32(22) != entry.size || nameLength != entry.name.size
        ) {
          reject(ExtractionResult.HEADER_MISMATCH)
        }
        val dataOffset = position + LOCAL_SIZE + nameLength + extraLength
        if (dataOffset > directoryOffset) reject(ExtractionResult.CORRUPT)
        if (!read(position + LOCAL_SIZE, nameLength).contentEquals(entry.name)) {
          reject(ExtractionResult.HEADER_MISMATCH)
        }
        if (hasZip64Field(read(position + LOCAL_SIZE + nameLength, extraLength))) reject(ExtractionResult.ZIP64)
        entry.dataOffset = dataOffset
        position = dataOffset + entry.compressedSize
        if (position > directoryOffset) reject(ExtractionResult.CORRUPT)
      }
      if (position != directoryOffset) reject(ExtractionResult.CORRUPT)
    }

    private fun read(
      offset: Long,
      count: Int,
    ): ByteArray {
      val bytes = ByteArray(count)
      input.seek(offset)
      input.readFully(bytes)
      return bytes
    }

    private fun hasZip64Field(extra: ByteArray): Boolean {
      val header = Header(extra)
      var at = 0
      var found = false
      while (extra.size - at >= 4) {
        val size = header.u16(at + 2)
        if (extra.size - at - 4 < size) reject(ExtractionResult.CORRUPT)
        if (header.u16(at) == 0x0001) found = true
        at += 4 + size
      }
      return found
    }

    private fun decodeUtf8(bytes: ByteArray): String? =
      try {
        Charsets.UTF_8
          .newDecoder()
          .onMalformedInput(CodingErrorAction.REPORT)
          .onUnmappableCharacter(CodingErrorAction.REPORT)
          .decode(ByteBuffer.wrap(bytes))
          .toString()
      } catch (_: CharacterCodingException) {
        null
      }
  }

  /** Streams one entry to a new file, never writing more than its signed size. */
  private fun write(
    input: RandomAccessFile,
    entry: Entry,
    target: File,
  ) {
    target.parentFile?.mkdirs()
    if (!target.createNewFile()) reject(ExtractionResult.IO_FAILURE)
    val crc = CRC32()
    var written = 0L
    FileOutputStream(target).use { output ->
      val sink: (ByteArray, Int) -> Unit = { bytes, count ->
        if (count > entry.size - written) reject(ExtractionResult.SIZE_MISMATCH)
        output.write(bytes, 0, count)
        crc.update(bytes, 0, count)
        written += count
      }
      input.seek(entry.dataOffset)
      if (entry.method == 0) copy(input, entry.compressedSize, sink) else inflate(input, entry.compressedSize, sink)
      output.fd.sync()
    }
    if (written != entry.size) reject(ExtractionResult.SIZE_MISMATCH)
    if (crc.value != entry.crc) reject(ExtractionResult.CORRUPT)
  }

  private fun copy(
    input: RandomAccessFile,
    size: Long,
    sink: (ByteArray, Int) -> Unit,
  ) {
    val buffer = ByteArray(BUFFER_SIZE)
    var left = size
    while (left > 0) {
      val count = minOf(left, BUFFER_SIZE.toLong()).toInt()
      input.readFully(buffer, 0, count)
      sink(buffer, count)
      left -= count
    }
  }

  private fun inflate(
    input: RandomAccessFile,
    compressedSize: Long,
    sink: (ByteArray, Int) -> Unit,
  ) {
    val inflater = Inflater(true)
    try {
      val compressed = ByteArray(BUFFER_SIZE)
      val output = ByteArray(BUFFER_SIZE)
      var left = compressedSize
      while (!inflater.finished()) {
        if (inflater.needsInput() && left > 0) {
          val count = minOf(left, BUFFER_SIZE.toLong()).toInt()
          input.readFully(compressed, 0, count)
          inflater.setInput(compressed, 0, count)
          left -= count
        }
        val count = inflater.inflate(output)
        sink(output, count)
        // No output and nothing left to give it: truncated, or waiting for a dictionary.
        if (count == 0 && !inflater.finished() && (!inflater.needsInput() || left == 0L)) {
          reject(ExtractionResult.CORRUPT)
        }
      }
      // Bytes after the end of the compressed stream are not accounted for.
      if (inflater.remaining != 0 || left != 0L) reject(ExtractionResult.CORRUPT)
    } finally {
      inflater.end()
    }
  }

  private fun isNoSpace(e: IOException): Boolean {
    val message = e.message?.lowercase().orEmpty()
    return message.contains("no space") || message.contains("enospc")
  }
}
