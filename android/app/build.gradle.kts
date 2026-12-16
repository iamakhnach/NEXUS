import java.io.File

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Версия приложения берётся из общего файла VERSION в корне репозитория.
val appVersion = File(rootDir.parentFile, "VERSION").readText().trim()

android {
    namespace = "com.nexus.android"
    compileSdk = 34

    defaultConfig {
        applicationId = "app.nexus.android"
        minSdk = 24
        targetSdk = 34
        versionCode = 1
        versionName = appVersion
        ndk { abiFilters += listOf("arm64-v8a") }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = signingConfigs.getByName("debug")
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
