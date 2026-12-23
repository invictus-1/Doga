import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// One version for both apps: read from the Windows app's Cargo.toml.
val doga: String = rootDir.resolve("../Cargo.toml").readLines()
    .first { it.startsWith("version") }.substringAfter('"').substringBefore('"')
val (major, minor, patch) = doga.split('.').map { it.toInt() }

// The release key lives outside the repo (never commit it): %USERPROFILE%\.doga-release\
// android-release.jks, its password in android-release.pass beside it. DOGA_ANDROID_KEYSTORE
// points elsewhere. Without it a release build comes out unsigned rather than debug-signed.
val releaseKey = File(System.getenv("DOGA_ANDROID_KEYSTORE")
    ?: "${System.getProperty("user.home")}/.doga-release/android-release.jks")
val releasePass = File(releaseKey.path.removeSuffix(".jks") + ".pass")

android {
    compileSdk = 37
    namespace = "io.github.invictus1.doga"
    defaultConfig {
        applicationId = "io.github.invictus1.doga"
        minSdk = 28
        targetSdk = 37
        versionCode = major * 10000 + minor * 100 + patch
        versionName = doga
        ndk { abiFilters += listOf("arm64-v8a") }
    }
    if (releaseKey.isFile && releasePass.isFile) {
        signingConfigs.create("release") {
            storeFile = releaseKey
            storeType = "PKCS12"
            storePassword = releasePass.readText().trim()
            keyAlias = "doga"
            keyPassword = storePassword
        }
    }
    buildTypes {
        getByName("debug") {
            // DOGA_TEST_COPY=1: a test copy (io.github.invictus1.doga.test) beside the real Dōga, with its own data.
            if (System.getenv("DOGA_TEST_COPY") != null) applicationIdSuffix = ".test"
        }
        getByName("release") {
            isMinifyEnabled = false
            signingConfig = signingConfigs.findByName("release")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging {
        // libraries are loaded straight from the APK, uncompressed (faster start, smaller install)
        jniLibs.useLegacyPackaging = false
    }
    androidResources {
        // the UI script and fonts are copied out on first run; don't compress what's read once
        noCompress += listOf("ttf", "lua", "conf")
    }
}

kotlin {
    compilerOptions { jvmTarget.set(JvmTarget.JVM_17) }
}
