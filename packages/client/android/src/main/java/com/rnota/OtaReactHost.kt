package com.rnota

import android.content.Context
import com.facebook.react.ReactHost
import com.facebook.react.ReactPackage
import com.facebook.react.bridge.JSBundleLoader
import com.facebook.react.bridge.JSBundleLoaderDelegate
import com.facebook.react.common.annotations.UnstableReactNativeAPI
import com.facebook.react.common.build.ReactBuildConfig
import com.facebook.react.defaults.DefaultComponentsRegistry
import com.facebook.react.defaults.DefaultReactHostDelegate
import com.facebook.react.defaults.DefaultTurboModuleManagerDelegate
import com.facebook.react.fabric.ComponentFactory
import com.facebook.react.runtime.ReactHostImpl

/**
 * A ReactHost that chooses the bundle each time JavaScript loads, so that a reload can run another
 * release. React Native's `getDefaultReactHost` takes one path for the life of the process, so
 * this builds the host as that function does, with a bundle loader of its own.
 *
 * Everything that depends on React Native APIs marked unstable is in this file. They were checked
 * with React Native 0.89.1 and may change in any release.
 */
@OptIn(UnstableReactNativeAPI::class)
internal object OtaReactHost {
  fun create(
    context: Context,
    packages: List<ReactPackage>,
    jsMainModulePath: String,
    launchPath: () -> String?,
  ): ReactHost {
    // React Native calls this once for each JavaScript instance, which is once per boot attempt.
    val loader =
      object : JSBundleLoader() {
        override fun loadScript(delegate: JSBundleLoaderDelegate): String {
          val path = launchPath()
          val bundle =
            if (path == null) {
              createAssetLoader(context, "assets://index.android.bundle", true)
            } else {
              createFileLoader(path)
            }
          return bundle.loadScript(delegate)
        }
      }
    val delegate =
      DefaultReactHostDelegate(
        jsMainModulePath = jsMainModulePath,
        jsBundleLoader = loader,
        reactPackages = packages,
        turboModuleManagerDelegateBuilder = DefaultTurboModuleManagerDelegate.Builder(),
      )
    val components = ComponentFactory()
    DefaultComponentsRegistry.register(components)
    return ReactHostImpl(context, delegate, components, true, ReactBuildConfig.DEBUG)
  }
}
