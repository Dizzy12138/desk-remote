plugins {
    id("com.android.application")
    kotlin("android")
    kotlin("plugin.compose")
    // Kept for @Serializable app models; :core's models are compiled by :core.
    kotlin("plugin.serialization")
}

/**
 * Server pre-filled on the sign-in screen. Mirrors `DeskAPI.defaultServer` of the desktop clients
 * (Sources/DeskCore/DeskAPI.swift). Override at build time with `-PdeskDefaultServer=https://desk.example.com`
 * or the `DESK_DEFAULT_SERVER` environment variable; an empty value leaves the field empty.
 */
val deskDefaultServer: String = (findProperty("deskDefaultServer") as String?)
    ?: System.getenv("DESK_DEFAULT_SERVER")
    ?: "https://183.195.251.174:44205"

/**
 * Embedded mesh node: the direct-only tailscale node built by `scripts/build-android-network.sh` into
 * `network/build/deskmesh.aar` (gitignored). With the AAR, `src/mesh` wires the app to it; without it (an Android
 * Studio build before running the script) `src/nomesh` compiles a stub that reports the component as missing, so the
 * rest of the app still builds. CI passes `-PrequireMesh=true`, which fails the build when the AAR is absent.
 */
val meshAar = rootProject.file("network/build/deskmesh.aar")
val meshNotices = rootProject.file("network/build/notices")
if (findProperty("requireMesh") == "true" && !meshAar.isFile) {
    throw GradleException("network/build/deskmesh.aar is missing: run scripts/build-android-network.sh first")
}

android {
    namespace = "com.deskremote.android"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.deskremote.android"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "1.0.0"
        buildConfigField("String", "DEFAULT_SERVER", "\"${deskDefaultServer.replace("\\", "").replace("\"", "")}\"")
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    sourceSets {
        getByName("main") {
            java.srcDir(if (meshAar.isFile) "src/mesh/kotlin" else "src/nomesh/kotlin")
            // Licences of the Go code inside the AAR (tailscale, Go), shipped in the APK as assets.
            if (meshNotices.isDirectory) assets.srcDir(meshNotices)
        }
    }

    packaging {
        resources.excludes += setOf("META-INF/AL2.0", "META-INF/LGPL2.1", "META-INF/*.kotlin_module")
    }
}

dependencies {
    implementation(project(":core"))
    if (meshAar.isFile) implementation(files(meshAar))

    val composeBom = platform("androidx.compose:compose-bom:2024.12.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.compose.ui:ui-tooling-preview")
    debugImplementation("androidx.compose.ui:ui-tooling")

    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.security:security-crypto:1.1.0-alpha06")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
}
