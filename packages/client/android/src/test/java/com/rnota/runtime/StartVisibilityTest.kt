package com.rnota.runtime

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StartVisibilityTest {
  private val visibility = StartVisibility()

  @Test
  fun serviceAndCachedProcesses_areInTheBackground() {
    for (importance in listOf(300, 325, 350, 400)) {
      assertTrue("$importance", visibility.isBackground(importance))
    }
  }

  @Test
  fun aForegroundServiceWithNoScreen_isInTheBackground() {
    assertTrue(visibility.isBackground(125))

    visibility.activityStarted()

    assertFalse(visibility.isBackground(125))
  }

  @Test
  fun anythingElse_isNot() {
    for (importance in listOf(0, 100, 124, 126, 200, 230, 299, 1000)) {
      assertFalse("$importance", visibility.isBackground(importance))
    }
  }

  @Test
  fun aStartedActivity_outweighsTheImportance() {
    visibility.activityStarted()
    visibility.activityStarted()
    visibility.activityStopped()
    assertFalse(visibility.isBackground(400))

    visibility.activityStopped()

    assertTrue(visibility.isBackground(400))
  }

  @Test
  fun aStopThatWasNotStarted_doesNotHideTheNextActivity() {
    visibility.activityStopped()
    visibility.activityStarted()

    assertFalse(visibility.isBackground(400))
  }
}
