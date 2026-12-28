package com.rnota.example

import android.app.Application
import com.facebook.react.PackageList
import com.facebook.react.ReactApplication
import com.facebook.react.ReactHost
import com.facebook.react.ReactNativeApplicationEntryPoint.loadReactNative
import com.rnota.RNOta

class MainApplication : Application(), ReactApplication {

  override val reactHost: ReactHost by lazy {
    // Chooses a downloaded release or the app's own bundle each time JavaScript loads, so that a
    // release can be applied without restarting. An app that does not need that keeps
    // getDefaultReactHost, with jsBundleFilePath = RNOta.bundleFile(applicationContext).
    RNOta.reactHost(
      applicationContext,
      PackageList(this).packages.apply {
        // Packages that cannot be autolinked yet can be added manually here, for example:
        // add(MyReactNativePackage())
      },
    )
  }

  override fun onCreate() {
    super.onCreate()
    loadReactNative(this)
  }
}
