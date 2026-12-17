import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing from android/key.properties (local, git-ignored) or the
// KOSMOS_KEYSTORE_* environment variables set by the release workflow.
val keyProperties = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}
fun signingValue(property: String, env: String): String? =
    keyProperties.getProperty(property) ?: System.getenv(env)
// The Insta360 SDK (X6) is licensed and not public. Its access data is in
// android/insta360.properties (git-ignored) or the environment. Without it the
// app builds normally, only the Insta360 camera is missing.
val instaProperties = Properties().apply {
    val file = rootProject.file("insta360.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}
val instaUser = instaProperties.getProperty("user") ?: System.getenv("INSTA360_USER")
val instaPassword = instaProperties.getProperty("password") ?: System.getenv("INSTA360_PASSWORD")
val withInsta = !instaUser.isNullOrBlank() && !instaPassword.isNullOrBlank()

if (withInsta) {
    repositories {
        maven {
            url = uri("https://androidsdk.insta360.com/repository/maven-public/")
            credentials {
                username = instaUser
                password = instaPassword
            }
            // Nothing else may ever be loaded from this server.
            content { includeGroupByRegex("com\\.arashivision.*|com\\.insta360.*") }
        }
    }
}

val releaseStore = signingValue("storeFile", "KOSMOS_KEYSTORE_FILE")

android {
    namespace = "com.kosmos3d.kosmos3d"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "com.kosmos3d.kosmos3d"
        minSdk = if (withInsta) 29 else 24 // required by the Insta360 SDK
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    sourceSets["main"].kotlin.srcDir(if (withInsta) "src/insta360/kotlin" else "src/noinsta360/kotlin")
    packaging { jniLibs { pickFirsts += "**/libc++_shared.so" } }

    signingConfigs {
        if (releaseStore != null) {
            create("release") {
                storeFile = file(releaseStore)
                storePassword = signingValue("storePassword", "KOSMOS_KEYSTORE_PASSWORD")
                keyAlias = signingValue("keyAlias", "KOSMOS_KEY_ALIAS")
                keyPassword = signingValue("keyPassword", "KOSMOS_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            // Without a release key (local test builds) fall back to the debug key.
            signingConfig = signingConfigs.findByName("release")
                ?: signingConfigs.getByName("debug")
            proguardFiles(getDefaultProguardFile("proguard-android.txt"), "proguard-rules.pro")
        }
    }
}


flutter {
    source = "../.."
}

dependencies {
    implementation("androidx.media3:media3-exoplayer:1.9.4")
    implementation("androidx.media3:media3-ui:1.9.4")
    if (withInsta) {
        implementation("com.arashivision.sdk:sdk-camera:2.3.2")
        implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    }
}
