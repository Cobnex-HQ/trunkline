plugins { id("com.android.application") }
android {
    namespace = "com.trunkline.android"
    compileSdk = 37
    defaultConfig {
        applicationId = "com.trunkline.android"
        minSdk = 28
        targetSdk = 37
        versionCode = 3
        versionName = "0.3.0"
    }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
}
dependencies {
    implementation(project(":shared"))
    implementation("com.google.android.material:material:1.14.0")
}
