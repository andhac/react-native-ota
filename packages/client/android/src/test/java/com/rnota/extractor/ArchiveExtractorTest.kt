package com.rnota.extractor

import com.rnota.verifier.ManifestCodec
import com.rnota.verifier.ManifestParseResult
import com.rnota.verifier.ParsedManifest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.security.MessageDigest
import java.util.zip.ZipFile

/** Mirrored by `ArchiveExtractorTests.swift`. */
class ArchiveExtractorTest {
  @get:Rule
  val temp = TemporaryFolder()

  private val fixtures =
    File(checkNotNull(System.getProperty("rnota.fixtures")) { "rnota.fixtures is not set" }, "zip")

  private class Case(val archive: String, val manifest: String, val expected: String)

  private fun cases(): List<Case> =
    File(fixtures, "cases.txt")
      .readLines()
      .filter { it.isNotBlank() && !it.startsWith("#") }
      .map { line ->
        val (archive, manifest, expected) = line.split(' ')
        Case(archive, manifest, expected)
      }

  /** Both platforms must give the same verdict for every file. */
  @Test
  fun sharedCorpus() {
    val cases = cases()
    assertTrue(cases.size >= 70)
    for ((index, case) in cases.withIndex()) {
      val parent = temp.newFolder("case$index")
      val destination = File(parent, "slot")
      val manifest = manifest(case.manifest)
      val result = ArchiveExtractor.extract(File(fixtures, case.archive), manifest, destination)
      assertEquals(case.archive, case.expected, result.name)
      if (result == ExtractionResult.OK) {
        assertMatches(case.archive, manifest, destination)
      } else {
        assertEquals("${case.archive} left output", emptyList<String>(), parent.list()?.toList())
      }
    }
  }

  /** What this reader accepts, the platform's zip reader reads the same way. */
  @Test
  fun acceptedArchives_readTheSameWithJavaUtilZip() {
    for (case in cases().filter { it.expected == "OK" }) {
      val manifest = manifest(case.manifest)
      ZipFile(File(fixtures, case.archive)).use { zip ->
        val hashes =
          zip.entries().asSequence().associate { it.name to sha256(zip.getInputStream(it).readBytes()) }
        assertEquals(case.archive, expectedHashes(manifest), hashes)
      }
    }
  }

  @Test
  fun existingDestination_isLeftAlone() {
    val destination = temp.newFolder("slot")
    val kept = File(destination, "kept").apply { writeText("kept") }
    assertEquals(ExtractionResult.DESTINATION_EXISTS, extract(destination))
    assertEquals("kept", kept.readText())
  }

  @Test
  fun tooLittleFreeSpace_writesNothing() {
    val destination = File(temp.root, "slot")
    val total = 1L
    val config = ExtractionConfig(freeSpaceReserve = 100, freeSpace = { 100 + total })
    assertEquals(ExtractionResult.DISK_FULL, extract(destination, config))
    assertFalse(destination.exists())
  }

  @Test
  fun unknownFreeSpace_doesNotBlock() {
    val config = ExtractionConfig(freeSpace = { null })
    assertEquals(ExtractionResult.OK, extract(File(temp.root, "slot"), config))
  }

  @Test
  fun totalSizeOverTheLimit_writesNothing() {
    val manifest = manifest("base.json")
    val total = manifest.bundleSizeBytes + manifest.assets.sumOf { it.sizeBytes }
    val destination = File(temp.root, "slot")
    assertEquals(
      ExtractionResult.TOO_LARGE,
      extract(destination, ExtractionConfig(maxTotalSize = total - 1)),
    )
    assertFalse(destination.exists())
    assertEquals(ExtractionResult.OK, extract(destination, ExtractionConfig(maxTotalSize = total)))
  }

  @Test
  fun missingOrLinkedArchive_isAnIoFailure() {
    val destination = File(temp.root, "slot")
    val manifest = manifest("base.json")
    assertEquals(
      ExtractionResult.IO_FAILURE,
      ArchiveExtractor.extract(File(temp.root, "missing.zip"), manifest, destination),
    )
    val link = File(temp.root, "link.zip")
    java.nio.file.Files.createSymbolicLink(link.toPath(), File(fixtures, "ok-mixed.zip").toPath())
    assertEquals(ExtractionResult.IO_FAILURE, ArchiveExtractor.extract(link, manifest, destination))
    assertFalse(destination.exists())
  }

  @Test
  fun destinationThatCannotBeCreated_isAnIoFailure() {
    val file = temp.newFile("file")
    assertEquals(ExtractionResult.IO_FAILURE, extract(File(file, "slot")))
    assertTrue(file.isFile)
  }

  private fun extract(
    destination: File,
    config: ExtractionConfig = ExtractionConfig(),
  ): ExtractionResult =
    ArchiveExtractor.extract(File(fixtures, "ok-mixed.zip"), manifest("base.json"), destination, config)

  private fun manifest(name: String): ParsedManifest =
    (ManifestCodec.parse(File(fixtures, name).readBytes()) as ManifestParseResult.Ok).manifest

  private fun expectedHashes(manifest: ParsedManifest): Map<String, String> =
    manifest.assets.associate { it.relativePath to it.sha256Hex } + ("bundle.hbc" to manifest.bundleSha256Hex)

  private fun assertMatches(
    label: String,
    manifest: ParsedManifest,
    destination: File,
  ) {
    val files =
      destination
        .walkTopDown()
        .filter { it.isFile }
        .associate { it.relativeTo(destination).invariantSeparatorsPath to sha256(it.readBytes()) }
    // Some file systems change the Unicode form of a name, so compare names in one form.
    val normalize = { map: Map<String, String> ->
      map.mapKeys { java.text.Normalizer.normalize(it.key, java.text.Normalizer.Form.NFC) }
    }
    assertEquals(label, normalize(expectedHashes(manifest)), normalize(files))
  }

  private fun sha256(bytes: ByteArray): String =
    MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
}
