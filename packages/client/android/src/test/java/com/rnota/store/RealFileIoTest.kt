package com.rnota.store

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException

/** Android only: the replace is `File.renameTo`, which reports failure by returning false. */
class RealFileIoTest {
  @get:Rule
  val temp = TemporaryFolder()

  private val io = FileIo.DEFAULT

  @Test
  fun writeAtomic_replacesAnExistingTarget() {
    val target = temp.newFile("state.json").apply { writeText("old") }
    val temporary = File(temp.root, "state.json.tmp")
    io.writeAtomic(target, temporary, "new".toByteArray())
    assertEquals("new", target.readText())
    assertFalse(temporary.exists())
  }

  @Test
  fun writeAtomic_thatCannotRename_throwsAndLeavesTheTarget() {
    val target = temp.newFolder("state.json")
    val inside = File(target, "keep").apply { writeText("keep") }
    assertThrows(BundleStoreException.IoFailure::class.java) {
      io.writeAtomic(target, File(temp.root, "state.json.tmp"), "new".toByteArray())
    }
    assertEquals("keep", inside.readText())
  }

  @Test
  fun rename_ofAMissingSource_throwsAndKeepsTheTarget() {
    val target = temp.newFile("target").apply { writeText("old") }
    assertThrows(IOException::class.java) { io.rename(File(temp.root, "missing"), target) }
    assertTrue(target.exists())
    assertEquals("old", target.readText())
  }
}
