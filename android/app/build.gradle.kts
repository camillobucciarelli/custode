import com.github.triplet.gradle.androidpublisher.ReleaseStatus
import java.util.Base64
import java.util.Properties

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(keystorePropertiesFile.inputStream())
}

// Flutter passes the dart-defines as comma-separated base64. Never print them:
// the same list holds the Google credentials.
val dropboxAppKey = (findProperty("dart-defines") as String?).orEmpty()
    .split(",")
    .filter { it.isNotEmpty() }
    .map { String(Base64.getDecoder().decode(it)) }
    .firstOrNull { it.startsWith("DROPBOX_APP_KEY=") }
    ?.substringAfter("=")
    ?.takeIf { it.matches(Regex("[A-Za-z0-9-]+")) }

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.github.triplet.play")
}

android {
    namespace = "dev.camillobucciarelli.kdbxKeyVault"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.camillobucciarelli.kdbxKeyVault"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 29
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Without the key the activity is disabled, so no scheme is registered.
        manifestPlaceholders["dropboxCallbackEnabled"] = (dropboxAppKey != null).toString()
        manifestPlaceholders["dropboxCallbackScheme"] = "db-${dropboxAppKey.orEmpty()}"
    }

    signingConfigs {
        create("upload") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        debug {
            // Google Sign-In on Android matches the package + signing SHA-1
            // registered in Google Cloud, so debug signs with the upload key
            // when one is configured. Without key.properties debug falls back to
            // the standard debug key: the app builds, but Drive sign-in fails.
            signingConfig = signingConfigs.getByName(
                if (keystorePropertiesFile.exists()) "upload" else "debug",
            )
        }

        release {
            signingConfig = signingConfigs.getByName("upload")
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

// Unit tests run on the debug variant only. `GeneratedPluginRegistrant.java` is
// generated once for all variants and registers dev-dependency plugins such as
// `integration_test`, which the Flutter Gradle plugin deliberately keeps out of
// release. Compiling release unit tests therefore fails on a symbol that is
// absent by design, and release unit tests buy nothing here.
androidComponents {
    beforeVariants(selector().withBuildType("release")) { variant ->
        variant.hostTests[com.android.build.api.variant.HostTestBuilder.UNIT_TEST_TYPE]?.enable = false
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
    implementation("androidx.biometric:biometric:1.1.0")
    // spec-016 T102: InlineSuggestionUi, the only supported way to build the
    // Slice an IME renders on its suggestion strip.
    implementation("androidx.autofill:autofill:1.3.0")
    // spec 023 T403: the Credential Manager *provider* APIs
    // (CredentialProviderService, BeginGetCredentialRequest,
    // PublicKeyCredentialEntry, PendingIntentHandler). Only the base artifact
    // is needed — `credentials-play-services-auth` is for the client side,
    // which this app is not.
    //
    // Every provider entry point is gated on API 34: `minSdk` here is 29, and
    // below 34 the platform has no credential provider to register with
    // (FR-013).
    implementation("androidx.credentials:credentials:1.6.0")
    // TOTP QR decoding (QrDecoder.kt). The canonical ZXing Java library from
    // github.com/zxing/zxing: pure Java, no Android or Google Play services
    // dependency, no network code.
    implementation("com.google.zxing:core:3.5.4")
    testImplementation("junit:junit:4.13.2")
    // android.jar stubs org.json on the JVM (every method throws "not mocked");
    // the AndroidAutofillJson tests need a real implementation.
    testImplementation("org.json:json:20231013")
}

play {
    val serviceAccountEnv = System.getenv("GOOGLE_PLAY_SERVICE_ACCOUNT_JSON")
    serviceAccountCredentials.set(
        if (serviceAccountEnv != null) file(serviceAccountEnv)
        else rootProject.file("play-service-account.json")
    )
    // Play rejects non-draft releases until the app has been published once.
    track.set(System.getenv("GOOGLE_PLAY_TRACK")?.takeIf { it.isNotBlank() } ?: "internal")
    // The GOOGLE_PLAY_RELEASE_STATUS repository variable may hold either the
    // enum constant (COMPLETED) or the name Play's own API uses (completed,
    // inProgress). `ReleaseStatus.valueOf` accepts only the first, exactly
    // cased, and failed the v1.0.1+114 release with "No enum constant
    // ReleaseStatus.completed". Both spellings are read here, in any case, and
    // anything else says so in words instead of naming a missing constant.
    val requestedStatus =
        System.getenv("GOOGLE_PLAY_RELEASE_STATUS")?.takeIf { it.isNotBlank() } ?: "DRAFT"
    releaseStatus.set(
        ReleaseStatus.values().firstOrNull {
            it.name.equals(requestedStatus, ignoreCase = true) ||
                it.publishedName.equals(requestedStatus, ignoreCase = true)
        }
            ?: throw GradleException(
                "GOOGLE_PLAY_RELEASE_STATUS is '$requestedStatus'. Expected one of " +
                    ReleaseStatus.values().joinToString { "${it.name} (${it.publishedName})" } +
                    "."
            )
    )
    artifactDir.set(
        rootProject.layout.buildDirectory.dir("app/outputs/bundle/release").get().asFile
    )
}
