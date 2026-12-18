import java.io.File
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.kidandcat.minerva"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.kidandcat.minerva"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
    }

    packaging {
        jniLibs {
            // On the phone Minerva is only a remote: speech recognition and the voice run on the
            // desktop, so the local voice engine (sherpa-onnx) stays out of the APK.
            excludes += listOf("**/libonnxruntime.so", "**/libsherpa-onnx-*.so")
        }
    }

    // Release signing: android/key.properties, ~/.config/minerva/key.properties (storeFile,
    // storePassword, keyAlias, keyPassword), or the ANDROID_KEYSTORE_PATH /
    // ANDROID_KEYSTORE_PASSWORD / ANDROID_KEY_ALIAS / ANDROID_KEY_PASSWORD environment variables
    // (CI). Without any of them, the release build is signed with the debug keys so
    // `flutter run --release` and forks' CI builds still work.
    val keyPropertiesFile = listOf(
        rootProject.file("key.properties"),
        File(System.getProperty("user.home"), ".config/minerva/key.properties"),
    ).firstOrNull { it.exists() }
    val keyProperties = Properties().apply {
        keyPropertiesFile?.inputStream()?.use { load(it) }
    }
    fun envValue(vararg names: String): String? =
        names.firstNotNullOfOrNull { System.getenv(it)?.takeIf(String::isNotBlank) }
    fun signingValue(property: String, vararg envs: String): String? =
        envValue(*envs) ?: keyProperties.getProperty(property)?.takeIf(String::isNotBlank)

    val envStorePath = envValue("ANDROID_KEYSTORE_PATH", "MINERVA_KEYSTORE_FILE")
    val propStorePath = keyProperties.getProperty("storeFile")?.takeIf(String::isNotBlank)
    val releaseStoreFile: File? = when {
        envStorePath != null -> {
            val expanded = if (envStorePath.startsWith("~/")) {
                File(System.getProperty("user.home"), envStorePath.removePrefix("~/"))
            } else {
                File(envStorePath)
            }
            if (expanded.isAbsolute) expanded else rootProject.file(envStorePath)
        }
        propStorePath != null -> {
            val expanded = if (propStorePath.startsWith("~/")) {
                File(System.getProperty("user.home"), propStorePath.removePrefix("~/"))
            } else {
                File(propStorePath)
            }
            if (expanded.isAbsolute) expanded else keyPropertiesFile!!.parentFile.resolve(propStorePath)
        }
        else -> null
    }

    signingConfigs {
        if (releaseStoreFile != null) {
            create("release") {
                storeFile = releaseStoreFile
                storePassword = signingValue("storePassword", "ANDROID_KEYSTORE_PASSWORD", "MINERVA_KEYSTORE_PASSWORD")
                keyAlias = signingValue("keyAlias", "ANDROID_KEY_ALIAS", "MINERVA_KEY_ALIAS")
                keyPassword = signingValue("keyPassword", "ANDROID_KEY_PASSWORD", "MINERVA_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (releaseStoreFile != null) "release" else "debug")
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

dependencies {
    testImplementation("junit:junit:4.13.2")
}
