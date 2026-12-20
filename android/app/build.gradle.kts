plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.mauridev.mauriexplorer"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.mauridev.mauriexplorer"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    lint {
        // v2.0.29: el lint vital de release se estrella en CI
        // (NoSuchMethodError en JavaDocParser de lint, fallo de la
        // herramienta, no del código). El workflow ya corre
        // flutter analyze y flutter test antes de compilar.
        checkReleaseBuilds = false
    }

    signingConfigs {
        create("mauri") {
            storeFile = file("mauriexplorer.jks")
            storePassword = "mauriexplorer"
            keyAlias = "mauriexplorer"
            keyPassword = "mauriexplorer"
        }
    }
    buildTypes {
        debug { signingConfig = signingConfigs.getByName("mauri") }
        release {
            signingConfig = signingConfigs.getByName("mauri")
            // v2.0.29: nunca depurable en la APK entregada (MauriAudit lo
            // marcó crítico). Explícito para que nadie lo reactive sin verlo.
            isDebuggable = false
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
