import java.io.File

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Версия приложения берётся из общего файла VERSION в корне репозитория.
val appVersion = File(rootDir.parentFile, "VERSION").readText().trim()
// Код версии растёт вместе с номером: 1.2.3 → 10203. Без этого Android не примет обновление как более новое.
val appVersionCode = appVersion.split(".").map { it.toInt() }.let { (major, minor, patch) -> major * 10000 + minor * 100 + patch }

// Архитектуры APK: те, для которых собрано Swift-ядро (scripts/android/build-core.sh).
// -PnexusAbi=arm64-v8a ограничивает список.
val targetAbis: List<String> = providers.gradleProperty("nexusAbi").orNull?.split(",")
    ?: listOf("arm64-v8a", "armeabi-v7a", "x86_64").filter { File(projectDir, "src/main/jniLibs/$it/libnexuscore.so").exists() }
        .ifEmpty { listOf("arm64-v8a") }

// Постоянный ключ релизов: обновление ставится только поверх приложения с той же подписью.
val releaseKeystore: String? = System.getenv("NEXUS_KEYSTORE")?.takeIf { it.isNotEmpty() }

android {
    namespace = "com.nexus.android"
    compileSdk = 34

    defaultConfig {
        applicationId = "app.nexus.android"
        minSdk = 24
        targetSdk = 34
        versionCode = appVersionCode
        versionName = appVersion
    }

    // Отдельный APK на каждую архитектуру и, если их несколько, общий «universal».
    splits {
        abi {
            isEnable = true
            reset()
            include(*targetAbis.toTypedArray())
            isUniversalApk = targetAbis.size > 1
        }
    }

    signingConfigs {
        if (releaseKeystore != null) create("release") {
            storeFile = File(releaseKeystore)
            storePassword = System.getenv("NEXUS_KEYSTORE_PASSWORD")
            keyAlias = "nexus"
            keyPassword = System.getenv("NEXUS_KEYSTORE_PASSWORD")
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = signingConfigs.getByName(if (releaseKeystore != null) "release" else "debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    buildFeatures { compose = true }
    packaging {
        jniLibs { useLegacyPackaging = true }
        resources.excludes += "/META-INF/{AL2.0,LGPL2.1}"
    }
    // Ресурсы, общие с десктопом: строки локализации ядра.
    lint { checkReleaseBuilds = false }
}

// Копирует Localizable.strings десктопа в assets (файл в .gitignore): единый источник строк ядра.
val copyShared by tasks.registering(Copy::class) {
    from(File(rootDir.parentFile, "Sources/NEXUSKit/Resources/ru.lproj/Localizable.strings"))
    into(File(projectDir, "src/main/assets"))
}
tasks.named("preBuild") { dependsOn(copyShared) }

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2024.10.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.8.1")
}
