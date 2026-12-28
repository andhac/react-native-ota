package com.rnota.runtime

/**
 * Whether an Android start is certainly in the background, where nobody can see it. Activities are
 * reported from the main thread; the question may come from any thread.
 */
internal class StartVisibility {
  @Volatile private var startedActivities = 0

  fun activityStarted() {
    startedActivities++
  }

  fun activityStopped() {
    // An activity that started before anyone watched can still report its stop.
    if (startedActivities > 0) startedActivities--
  }

  /**
   * True only with no started activity, in a process that Android keeps for a foreground service, a
   * service, a broadcast receiver or a job, or has cached. A foreground service shows a
   * notification, not the app's screen, so nothing there can say the release is ready.
   * [importance] is what `ActivityManager.getMyMemoryState` reports. Any other value, "gone" among
   * them, is not trusted.
   */
  fun isBackground(importance: Int): Boolean =
    startedActivities == 0 && (importance == FOREGROUND_SERVICE || importance in SERVICE until GONE)

  private companion object {
    // ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE, ..._SERVICE and ..._GONE.
    const val FOREGROUND_SERVICE = 125
    const val SERVICE = 300
    const val GONE = 1000
  }
}
