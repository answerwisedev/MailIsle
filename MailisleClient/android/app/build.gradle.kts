import groovy.json.JsonSlurper
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        FileInputStream(keystorePropertiesFile).use { load(it) }
    }
}
val hasReleaseKeystore = keystorePropertiesFile.exists() &&
    !keystoreProperties.getProperty("storeFile").isNullOrBlank() &&
    !keystoreProperties.getProperty("keyAlias").isNullOrBlank()

val mailisleApplicationId = "ac.answer.mailisle"
val firebaseConfigFile = providers.gradleProperty("mailisleFirebaseConfig").orNull
    ?.takeIf(String::isNotBlank)
    ?.let(::file)
    ?: file("google-services.json").takeIf { it.exists() }
val firebaseConfig = firebaseConfigFile?.let { cfgFile ->
    val config = JsonSlurper().parse(cfgFile) as Map<*, *>
    val project = config["project_info"] as Map<*, *>
    val client = (config["client"] as List<*>).filterIsInstance<Map<*, *>>().single {
        val info = it["client_info"] as Map<*, *>
        (info["android_client_info"] as Map<*, *>)["package_name"] == mailisleApplicationId
    }
    val apiKey = (client["api_key"] as List<*>).filterIsInstance<Map<*, *>>().first()
    mapOf(
        "google_app_id" to (client["client_info"] as Map<*, *>)["mobilesdk_app_id"],
        "gcm_defaultSenderId" to project["project_number"],
        "project_id" to project["project_id"],
        "google_api_key" to apiKey["current_key"],
    ).mapValues { (name, value) ->
        (value as? String)?.takeIf(String::isNotBlank) ?: error("Missing Firebase setting: $name")
    }
}

android {
    buildFeatures.resValues = firebaseConfig != null
    sourceSets.named("main") {
        java.srcDir(if (firebaseConfig == null) "src/noPush/kotlin" else "src/push/kotlin")
    }

    namespace = "ac.answer.mailisle"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = mailisleApplicationId
        firebaseConfig?.forEach { (name, value) -> resValue("string", name, value) }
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
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = rootProject.file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Uses local ignored android/key.properties for Google Play uploads;
            // falls back to debug signing for open-source local builds.
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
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

if (firebaseConfig != null) {
    dependencies {
        implementation(project(":push-support"))
        implementation("com.google.firebase:firebase-messaging:25.0.1")
    }
}
