package com.rnota.example

import android.app.Service
import android.content.Intent
import android.os.IBinder

/**
 * A test hook: starts JavaScript with nothing on screen, as a foreground service does. It never
 * shows its notification, so end it within ten seconds or Android ends it as a crash:
 * `adb shell am start-foreground-service -n com.rnota.example/.BackgroundStartService`
 */
class BackgroundStartService : Service() {
  override fun onBind(intent: Intent?): IBinder? = null

  override fun onStartCommand(
    intent: Intent?,
    flags: Int,
    startId: Int,
  ): Int {
    (application as MainApplication).reactHost.start()
    return START_NOT_STICKY
  }
}
