// Location: android/app/build.gradle.kts
plugins {
    id("com.android.application")
    // No kotlin-android plugin: AGP 9 has built-in Kotlin, applying
    // the Kotlin Gradle Plugin breaks the build on AGP 9.
    id("dev.flutter.flutter-gradle-plugin")
    // v1.1.29 — Firebase (google-services.json in android/app/).
    id("com.google.gms.google-services")
}

android {
    namespace = "com.buraq.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // v1.0.0 fix: flutter_local_notifications needs core library
        // desugaring (it uses java.time APIs). Without this the release
        // build fails at :app:checkReleaseAarMetadata.
        isCoreLibraryDesugaringEnabled = true
    }

    sourceSets {
        getByName("main").java.srcDirs("src/main/kotlin")
    }

    defaultConfig {
        // Package com.buraq.app (renamed in v1.1.28).
        // before release (see README.md).
        applicationId = "com.buraq.app"
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Size (v1.4.5): the app is English-only, so keep only the
        // English resources from libraries (AppCompat etc. bundle
        // many locales) — the rest is stripped from the APK.
        resConfigs("en")
        // NOTE: no ndk abiFilters here — `--split-per-abi` sets Gradle's
        // splits.abi filters, and having both at once fails the build
        // ("Conflicting configuration ... cannot be present when splits
        // abi filters are set"). ABI splitting comes from the build
        // command, not from this file.
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
            // Size: R8 shrinks unused Java/Kotlin code + unused resources.
            // Was off before — a big reason the APK was so large.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    // Release build-e lint check off: image_picker_android-er
    // ExifDataCopier.java-te AGP lint nijei crash kore
    // (NoSuchMethodError List.removeLast() — lint-er bug, amader code-er
    // dosh na) ar release build atke jay. Lint sudhu warning-er jonno,
    // build-er jonno dorkar nai.
    lint {
        checkReleaseBuilds = false
    }
}

// AGP 9: kotlinOptions no longer exists. Use the top-level
// kotlin.compilerOptions block instead (Flutter's official migration).
kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
}

flutter {
    source = "../.."
}
