package com.rnota.example

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * A test hook: starts JavaScript with nothing on screen, as a push message does.
 * `adb shell am broadcast --include-stopped-packages -n com.rnota.example/.BackgroundStartReceiver`
 */
class BackgroundStartReceiver : BroadcastReceiver() {
  override fun onReceive(
    context: Context,
    intent: Intent,
  ) {
    (context.applicationContext as MainApplication).reactHost.start()
  }
}
