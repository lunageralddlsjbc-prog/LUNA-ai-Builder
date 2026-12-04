#!/usr/bin/env bash
set -e

mkdir -p android-app/app/src/main/jniLibs/arm64-v8a
mkdir -p android-app/app/src/main/assets
mkdir -p android-app/app/src/main/res/xml
mkdir -p android-app/app/src/main/java/com/luna/aibuilder/data

cat << 'EOF' > .github/workflows/build-apk.yml
name: Build Luna AI Builder APK

on:
  push:
    branches: [ "main" ]
  workflow_dispatch:

jobs:
  build-apk:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4
        with:
          submodules: recursive

      - name: Fetch llama.cpp engine
        run: |
          rm -rf android-app/app/src/main/cpp/llama.cpp
          git clone --depth 1 https://github.com/ggml-org/llama.cpp.git android-app/app/src/main/cpp/llama.cpp

      - name: Set up JDK 17
        uses: actions/setup-java@v4
        with:
          java-version: '17'
          distribution: 'temurin'

      - name: Setup Android SDK
        uses: android-actions/setup-android@v4
        with:
          packages: ''

      - name: Install Android Platform, Build Tools, CMake & NDK
        run: |
          yes | sdkmanager --licenses || true
          sdkmanager "platform-tools" "platforms;android-35" "build-tools;35.0.0" "cmake;3.22.1" "ndk;27.0.12077973"

      - name: Bundle On-Phone Toolchain (aapt2 arm64, android.jar, debug keystore)
        run: |
          mkdir -p android-app/app/src/main/jniLibs/arm64-v8a
          mkdir -p android-app/app/src/main/assets
          curl -fL "https://github.com/ReVanced/aapt2/releases/download/v1.0.0/aapt2-arm64-v8a" \
            -o android-app/app/src/main/jniLibs/arm64-v8a/libaapt2.so
          chmod +x android-app/app/src/main/jniLibs/arm64-v8a/libaapt2.so
          cp "$ANDROID_HOME/platforms/android-35/android.jar" android-app/app/src/main/assets/android.jar
          rm -f android-app/app/src/main/assets/luna_debug.p12
          keytool -genkeypair -v \
            -keystore android-app/app/src/main/assets/luna_debug.p12 \
            -storetype PKCS12 \
            -alias luna \
            -keyalg RSA -keysize 2048 -validity 10000 \
            -storepass android -keypass android \
            -dname "CN=Luna AI Builder,O=Luna,C=PH"

      - name: Setup Gradle
        uses: gradle/actions/setup-gradle@v4
        with:
          gradle-version: '8.10.2'

      - name: Build Debug APK
        working-directory: android-app
        run: gradle assembleDebug

      - name: Upload Downloadable APK
        uses: actions/upload-artifact@v4
        with:
          name: luna-ai-builder-debug-apk
          path: android-app/app/build/outputs/apk/debug/app-debug.apk
EOF

cat << 'EOF' > android-app/app/build.gradle.kts
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.luna.aibuilder"
    compileSdk = 35
    ndkVersion = "27.0.12077973"

    defaultConfig {
        applicationId = "com.luna.aibuilder"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "1.0.0"

        buildConfigField("String", "LUNA_CLOUD_BASE_URL", "\"https://api.luna-builder.example.com\"")

        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
        resources {
            excludes += setOf(
                "META-INF/INDEX.LIST",
                "META-INF/DEPENDENCIES",
                "META-INF/LICENSE*",
                "META-INF/NOTICE*",
                "META-INF/*.SF",
                "META-INF/*.DSA",
                "META-INF/*.RSA",
                "module-info.class"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.15.0")
    val composeBom = platform("androidx.compose:compose-bom:2024.10.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")

    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.squareup.okhttp3:okhttp-sse:4.12.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")

    // On-device Android APK compiler (100% offline on phone)
    implementation("org.eclipse.jdt:ecj:3.13.102")
    implementation("com.jakewharton.android.repackaged:dalvik-dx:16.0.1")
    implementation("com.android.tools.build:apksig:8.3.0")
}
EOF

cat << 'EOF' > android-app/app/src/main/AndroidManifest.xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />

    <application
        android:allowBackup="false"
        android:extractNativeLibs="true"
        android:label="Luna AI Builder"
        android:networkSecurityConfig="@xml/network_security_config"
        android:supportsRtl="true"
        android:theme="@android:style/Theme.Material.NoActionBar">

        <provider
            android:name="androidx.core.content.FileProvider"
            android:authorities="${applicationId}.fileprovider"
            android:exported="false"
            android:grantUriPermissions="true">
            <meta-data
                android:name="android.support.FILE_PROVIDER_PATHS"
                android:resource="@xml/file_paths" />
        </provider>

        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:launchMode="singleTask"
            android:configChanges="orientation|screenSize|screenLayout|keyboardHidden"
            android:windowSoftInputMode="adjustResize">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
EOF

cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/ProjectPatchEngine.kt
package com.luna.aibuilder.data

import android.content.Context
import android.net.Uri
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class ProjectPatchEngine(private val workspaceRoot: File) {

    private val modifyRegex = Regex(
        """<<<MODIFY path="([^"]+)"\s*<<<SEARCH\r?\n(.*?)\r?\n===\r?\n(.*?)\r?\n>>>""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    private val createRegex = Regex(
        """<<<CREATE path="([^"]+)"\r?\n(.*?)\r?\n>>>""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    fun seedSampleProjectIfEmpty() {
        if (!workspaceRoot.exists()) workspaceRoot.mkdirs()
        val javaMain = File(workspaceRoot, "app/src/main/java/com/luna/generated/MainActivity.java")
        if (javaMain.exists()) return

        writeRel(
            "app/src/main/AndroidManifest.xml",
            """
            <?xml version="1.0" encoding="utf-8"?>
            <manifest xmlns:android="http://schemas.android.com/apk/res/android"
                package="com.luna.generated">
                <uses-sdk android:minSdkVersion="26" android:targetSdkVersion="35" />
                <application
                    android:label="Luna App"
                    android:theme="@android:style/Theme.DeviceDefault.NoActionBar">
                    <activity
                        android:name=".MainActivity"
                        android:exported="true">
                        <intent-filter>
                            <action android:name="android.intent.action.MAIN" />
                            <category android:name="android.intent.category.LAUNCHER" />
                        </intent-filter>
                    </activity>
                </application>
            </manifest>
            """.trimIndent()
        )

        writeRel(
            "app/src/main/res/values/strings.xml",
            """
            <?xml version="1.0" encoding="utf-8"?>
            <resources>
                <string name="app_name">Luna App</string>
            </resources>
            """.trimIndent()
        )

        writeRel(
            "app/src/main/java/com/luna/generated/MainActivity.java",
            """
            package com.luna.generated;

            import android.app.Activity;
            import android.graphics.Color;
            import android.os.Bundle;
            import android.view.Gravity;
            import android.view.View;
            import android.widget.Button;
            import android.widget.LinearLayout;
            import android.widget.TextView;

            public class MainActivity extends Activity {
                private int count = 0;

                @Override
                protected void onCreate(Bundle savedInstanceState) {
                    super.onCreate(savedInstanceState);
                    LinearLayout root = new LinearLayout(this);
                    root.setOrientation(LinearLayout.VERTICAL);
                    root.setGravity(Gravity.CENTER);
                    root.setBackgroundColor(Color.parseColor("#111318"));
                    root.setPadding(48, 48, 48, 48);

                    final TextView title = new TextView(this);
                    title.setText("Built on Phone with Luna AI");
                    title.setTextColor(Color.WHITE);
                    title.setTextSize(22f);
                    title.setGravity(Gravity.CENTER);
                    root.addView(title);

                    final Button btn = new Button(this);
                    btn.setText("Tap Me (0)");
                    btn.setOnClickListener(new View.OnClickListener() {
                        @Override
                        public void onClick(View v) {
                            count++;
                            btn.setText("Tapped " + count + " times");
                        }
                    });
                    root.addView(btn);
                    setContentView(root);
                }
            }
            """.trimIndent()
        )
    }

    private fun writeRel(relPath: String, content: String) {
        val f = File(workspaceRoot, relPath)
        f.parentFile?.mkdirs()
        f.writeText(content)
    }

    fun listProjectFiles(): List<ProjectFile> {
        if (!workspaceRoot.exists()) return emptyList()
        return workspaceRoot.walkTopDown()
            .filter { it.isFile && !it.name.endsWith(".gguf") }
            .map { file ->
                val rel = file.relativeTo(workspaceRoot).path.replace("\\", "/")
                ProjectFile(rel, file.readText())
            }
            .sortedBy { it.path }
            .toList()
    }

    fun exportProjectZip(context: Context, destUri: Uri): Result<String> = runCatching {
        val files = listProjectFiles()
        context.contentResolver.openOutputStream(destUri)?.use { out ->
            ZipOutputStream(out).use { zip ->
                files.forEach { f ->
                    zip.putNextEntry(ZipEntry(f.path))
                    zip.write(f.content.toByteArray(Charsets.UTF_8))
                    zip.closeEntry()
                }
            }
        } ?: error("Unable to open export destination.")
        "Exported ${files.size} project file(s) to ZIP."
    }

    fun parsePatches(aiOutput: String): List<CodePatch> {
        val patches = mutableListOf<CodePatch>()
        modifyRegex.findAll(aiOutput).forEach { m ->
            patches.add(
                CodePatch.Modify(
                    path = m.groupValues[1],
                    searchBlock = m.groupValues[2],
                    replaceBlock = m.groupValues[3]
                )
            )
        }
        createRegex.findAll(aiOutput).forEach { m ->
            patches.add(
                CodePatch.Create(
                    path = m.groupValues[1],
                    content = m.groupValues[2]
                )
            )
        }
        return patches
    }

    fun applyPatchesSafely(patches: List<CodePatch>): Result<String> {
        val stagedWrites = mutableListOf<Pair<File, String>>()

        for (patch in patches) {
            val relPath = when (patch) {
                is CodePatch.Modify -> patch.path
                is CodePatch.Create -> patch.path
            }
            val target = File(workspaceRoot, relPath).canonicalFile
            if (!target.path.startsWith(workspaceRoot.canonicalPath)) {
                return Result.failure(SecurityException("Blocked unsafe path: $relPath"))
            }

            when (patch) {
                is CodePatch.Modify -> {
                    if (!target.exists()) {
                        return Result.failure(IllegalStateException("File not found: $relPath"))
                    }
                    val current = target.readText()
                    if (!current.contains(patch.searchBlock)) {
                        return Result.failure(
                            IllegalStateException("Code changed in $relPath; SEARCH block not matched.")
                        )
                    }
                    stagedWrites.add(target to current.replaceFirst(patch.searchBlock, patch.replaceBlock))
                }
                is CodePatch.Create -> {
                    stagedWrites.add(target to patch.content)
                }
            }
        }

        stagedWrites.forEach { (file, newContent) ->
            file.parentFile?.mkdirs()
            file.writeText(newContent)
        }
        return Result.success("Applied ${stagedWrites.size} verified file update(s).")
    }
}
EOF

echo "Part 1 complete!"
