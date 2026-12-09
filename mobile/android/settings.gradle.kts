import java.util.Properties

pluginManagement {
    repositories {
        // Maven Central and Google Maven first: the Kotlin and Android Gradle plugins are published there, so the
        // build also works where the Gradle Plugin Portal is unreachable.
        mavenCentral()
        google()
        gradlePluginPortal()
    }
    plugins {
        kotlin("jvm") version "2.1.0"
        kotlin("android") version "2.1.0"
        kotlin("plugin.serialization") version "2.1.0"
        kotlin("plugin.compose") version "2.1.0"
        id("com.android.application") version "8.7.3"
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        mavenCentral()
        google()
    }
}

rootProject.name = "desk-remote-android"

include(":core")

/**
 * The Android app module needs an Android SDK. Include it only when one is configured (local.properties `sdk.dir`,
 * or ANDROID_HOME / ANDROID_SDK_ROOT), so `gradle :core:test` works on machines without the SDK (CI, servers).
 * Force it with `-PwithApp=true`.
 */
fun androidSdkConfigured(): Boolean {
    if (providers.gradleProperty("withApp").orNull == "true") return true
    val local = file("local.properties")
    if (local.isFile) {
        val props = Properties().apply { local.inputStream().use { load(it) } }
        val dir = props.getProperty("sdk.dir")
        if (!dir.isNullOrBlank() && file(dir).isDirectory) return true
    }
    return listOf("ANDROID_HOME", "ANDROID_SDK_ROOT").any { name ->
        System.getenv(name)?.let { it.isNotBlank() && file(it).isDirectory } == true
    }
}

if (androidSdkConfigured()) {
    include(":app")
} else {
    logger.lifecycle("Android SDK not found: building :core only (set sdk.dir in local.properties to include :app).")
}
