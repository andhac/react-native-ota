plugins {
  id("org.jetbrains.kotlin.jvm") version "2.0.21"
  id("ru.vyarus.animalsniffer") version "2.0.1"
}

repositories {
  mavenCentral()
}

kotlin {
  jvmToolchain(17)
}

sourceSets {
  main {
    kotlin.srcDirs("../android/src/main/java")
    // Android and React Native glue; it holds no logic of its own.
    kotlin.exclude(
      "com/rnota/RNOta.kt",
      "com/rnota/RNOtaModule.kt",
      "com/rnota/OtaPackage.kt",
      "com/rnota/OtaReactHost.kt",
    )
  }
  test {
    kotlin.srcDirs("../android/src/test/java")
  }
}

dependencies {
  // What Android API 24 (the library's minSdk) provides; see animalsniffer below.
  signature("com.toasttab.android:gummy-bears-api-24:0.17.0@signature")

  // Keep in step with android/build.gradle.
  implementation("org.bouncycastle:bcprov-jdk15to18:1.87")

  testImplementation("junit:junit:4.13.2")
  testImplementation("org.jetbrains.kotlin:kotlin-test-junit:2.0.21")
}

// Fails on any call from the Android main sources that does not exist on minSdk. The JVM tests
// run on a desktop Java, which has far more than the oldest supported device.
animalsniffer {
  sourceSets = listOf(project.sourceSets["main"])
}

tasks.test {
  // CI runs only `test`.
  dependsOn("animalsnifferMain")
  useJUnit()
  // Golden vectors shared with the Swift tests.
  val fixtures = file("../../protocol/fixtures")
  inputs.dir(fixtures)
  systemProperty("rnota.fixtures", fixtures.absolutePath)
  // Android 7 caches canonical paths; run with the JDK's equivalent so tests see the same.
  systemProperty("sun.io.useCanonCaches", "true")
}
