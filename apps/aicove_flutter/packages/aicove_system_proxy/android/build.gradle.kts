plugins {
    id("com.android.library")
    id("kotlin-android")
}

android {
    namespace = "com.aicove.system_proxy"
    compileSdk = flutter.compileSdkVersion
    defaultConfig { minSdk = flutter.minSdkVersion }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
