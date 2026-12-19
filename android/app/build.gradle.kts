import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

android {
    namespace = "com.example.medicine_reminder_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        applicationId = System.getenv("ANDROID_APPLICATION_ID")
            ?.takeIf { it.isNotBlank() }
            ?: "com.example.medicine_reminder_app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    val keystoreProperties = Properties()
    val keystorePropertiesFile = rootProject.file("key.properties")
    if (keystorePropertiesFile.exists()) {
        keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
    }
    val releaseSigningConfig = if (
        System.getenv("ANDROID_KEYSTORE_PATH")?.isNotBlank() == true &&
        System.getenv("ANDROID_KEYSTORE_PASSWORD")?.isNotBlank() == true &&
        System.getenv("ANDROID_KEY_ALIAS")?.isNotBlank() == true &&
        System.getenv("ANDROID_KEY_PASSWORD")?.isNotBlank() == true
    ) {
        signingConfigs.create("release") {
            storeFile = file(System.getenv("ANDROID_KEYSTORE_PATH")!!)
            storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")!!
            keyAlias = System.getenv("ANDROID_KEY_ALIAS")!!
            keyPassword = System.getenv("ANDROID_KEY_PASSWORD")!!
        }
    } else if (
        keystorePropertiesFile.exists() &&
        listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
            .all(keystoreProperties::containsKey)
    ) {
        signingConfigs.create("release") {
            storeFile = file(keystoreProperties["storeFile"] as String)
            storePassword = keystoreProperties["storePassword"] as String
            keyAlias = keystoreProperties["keyAlias"] as String
            keyPassword = keystoreProperties["keyPassword"] as String
        }
    } else {
        null
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            if (releaseSigningConfig != null) {
                signingConfig = releaseSigningConfig
            } else if (System.getenv("ANDROID_RELEASE_BUILD") == "true") {
                throw GradleException("Release signing credentials are required for an Android release build.")
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
