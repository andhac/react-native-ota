plugins {
  id("org.jetbrains.kotlin.jvm") version "2.0.21"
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
  }
  test {
    kotlin.srcDirs("../android/src/test/java")
  }
}

dependencies {
  // Keep in step with android/build.gradle.
  implementation("org.bouncycastle:bcprov-jdk15to18:1.87")

  testImplementation("junit:junit:4.13.2")
  testImplementation("org.jetbrains.kotlin:kotlin-test-junit:2.0.21")
}

tasks.test {
  useJUnit()
  // Golden vectors shared with the Swift tests.
  val fixtures = file("../../protocol/fixtures")
  inputs.dir(fixtures)
  systemProperty("rnota.fixtures", fixtures.absolutePath)
}
