import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// One version for both apps: read from the Windows app's Cargo.toml.
val doga: String = rootDir.resolve("../Cargo.toml").readLines()
    .first { it.startsWith("version") }.substringAfter('"').substringBefore('"')
val (major, minor, patch) = doga.split('.').map { it.toInt() }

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
    buildTypes {
        getByName("release") {
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName("debug")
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
