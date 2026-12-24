package com.rnota.verifier

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.nio.file.Files

/** Android only: the Swift verifier opens files with `O_NOFOLLOW`. */
class SafeFilesTest {
  @get:Rule
  val temp = TemporaryFolder()

  private lateinit var dir: File

  @Before
  fun setUp() {
    dir = temp.newFolder("dir")
  }

  @Test
  fun regularFile_isRead() {
    val file = File(dir, "file").apply { writeText("content") }
    assertTrue(SafeFiles.isRegularFile(file))
    assertEquals("content", String(SafeFiles.readBytes(file)))
  }

  @Test
  fun symlinkAsLastComponent_isRejected() {
    val target = File(dir, "target").apply { writeText("content") }
    val link = File(dir, "link")
    symlink(link, target)
    assertRejected(link)
  }

  @Test
  fun danglingSymlink_directory_andMissingFile_areRejected() {
    val dangling = File(dir, "dangling")
    symlink(dangling, File(dir, "nowhere"))
    assertRejected(dangling)
    assertRejected(dir)
    assertRejected(File(dir, "missing"))
  }

  @Test
  fun symlinkAboveTheLastComponent_isFollowed() {
    File(dir, "file").writeText("content")
    val linkedDir = File(temp.root, "linked")
    symlink(linkedDir, dir)
    assertTrue(SafeFiles.isRegularFile(File(linkedDir, "file")))
  }

  /**
   * Android 7 and some Android 8 releases cache canonical paths for 30 seconds. The test JVM
   * runs with the same cache turned on.
   */
  @Test
  fun symlinkSwappedInAfterAnEarlierCheck_isRejected() {
    assertEquals("true", System.getProperty("sun.io.useCanonCaches"))
    val outside = temp.newFile("outside").apply { writeText("content") }
    val file = File(dir, "file").apply { writeText("content") }
    assertTrue(SafeFiles.isRegularFile(file))

    // java.nio.file, unlike java.io.File, leaves the cache alone.
    Files.delete(file.toPath())
    symlink(file, outside)

    assertRejected(file)
    assertNull(PathGuard.resolveUnderRoot(file, dir))
  }

  @Test
  fun pathGuard_comparesWholeComponents() {
    val sibling = File(temp.root, "dir-other").apply { mkdirs() }
    assertNull(PathGuard.resolveUnderRoot(File(sibling, "file"), dir))
    assertNull(PathGuard.resolveUnderRoot(File(dir, "../dir-other/file"), dir))
    assertEquals(dir.canonicalFile, PathGuard.resolveUnderRoot(dir, dir))
    assertEquals(
      File(dir.canonicalFile, "a/b"),
      PathGuard.resolveUnderRoot(File(dir, "a/./c/../b"), dir),
    )
  }

  private fun assertRejected(file: File) {
    assertFalse(file.name, SafeFiles.isRegularFile(file))
    assertThrows(file.name, IOException::class.java) { SafeFiles.open(file) }
  }

  private fun symlink(
    link: File,
    target: File,
  ) {
    Files.createSymbolicLink(link.toPath(), target.toPath())
  }
}
