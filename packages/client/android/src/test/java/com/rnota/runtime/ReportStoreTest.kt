package com.rnota.runtime

import com.rnota.store.ControllableFileIo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Mirrored by `ReportStoreTests.swift`. */
class ReportStoreTest {
  @get:Rule val tmp = TemporaryFolder()

  private val directory by lazy { File(tmp.root, "ota") }
  private val file by lazy { File(directory, "reports.json") }

  @Test
  fun keepsTheTextExactly_andDeletesIt() {
    val store = ReportStore(directory)
    assertNull(store.read())

    assertTrue(store.write("{\"q\":\"café 😀\"}"))
    assertEquals("{\"q\":\"café 😀\"}", ReportStore(directory).read())

    assertTrue(store.write(null))
    assertNull(store.read())
    assertFalse(file.exists())
  }

  @Test
  fun switchedOffInTheBuild_keepsNothing_andDeletesWhatAnEarlierBuildKept() {
    val off = ReportStore(directory, disabled = true)
    assertFalse(off.write("{}"))
    assertFalse(file.exists())

    ReportStore(directory).write("kept")
    assertThrows(IllegalStateException::class.java) { off.read() }
    assertFalse(file.exists())

    ReportStore(directory).write("kept")
    assertFalse(off.write("new"))
    assertFalse(file.exists())
    assertTrue(off.write(null))
  }

  @Test
  fun deletingWhenThereIsNothing_isNotAFailure() {
    assertTrue(ReportStore(directory).write(null))
  }

  @Test
  fun tooLargeAText_isRefused_andTheOldOneKept() {
    val store = ReportStore(directory)
    store.write("kept")

    assertFalse(store.write("x".repeat(ReportStore.MAX_BYTES + 1)))

    assertEquals("kept", store.read())
  }

  @Test
  fun aFileNobodyHereCouldHaveWritten_readsAsNothing() {
    directory.mkdirs()
    file.writeText("x".repeat(ReportStore.MAX_BYTES + 1))

    assertNull(ReportStore(directory).read())
  }

  @Test
  fun aFileThatCannotBeRead_isNotTakenForAnEmptyOne() {
    directory.mkdirs()
    file.mkdir()

    assertThrows(Exception::class.java) { ReportStore(directory).read() }
  }

  @Test
  fun aFailedWrite_leavesTheOldText() {
    ReportStore(directory).write("kept")
    val failing = ReportStore(directory, ControllableFileIo(failWriteWithDiskFull = true))

    assertThrows(Exception::class.java) { failing.write("new") }

    assertEquals("kept", failing.read())
  }
}
