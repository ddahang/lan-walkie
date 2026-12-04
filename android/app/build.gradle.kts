plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.kang.walkie"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.kang.walkie"
        minSdk = 24
        targetSdk = 34
        // 发版时同步更新：versionCode 递增、versionName 与 APK 文件名版本号一致
        versionCode = 9
        versionName = "1.9"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    // 内嵌 WS+HTTP 服务器（主机模式）
    implementation("org.nanohttpd:nanohttpd-websocket:2.3.1")
    // 主机模式：网页接入二维码
    implementation("com.google.zxing:core:3.5.3")
}
