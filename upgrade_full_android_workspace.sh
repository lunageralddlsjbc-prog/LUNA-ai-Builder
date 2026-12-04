#!/usr/bin/env bash
set -e

# 1. Seed a complete buildable Android Compose project in ProjectPatchEngine.kt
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

        val settingsFile = File(workspaceRoot, "settings.gradle.kts")
        if (settingsFile.exists()) return

        writeRel(
            ".github/workflows/build-apk.yml",
            """
            name: Build Generated App APK
            on:
              push:
                branches: [ "main" ]
              workflow_dispatch:
            jobs:
              build:
                runs-on: ubuntu-latest
                steps:
                  - uses: actions/checkout@v4
                  - uses: actions/setup-java@v4
                    with:
                      java-version: '17'
                      distribution: 'temurin'
                  - uses: android-actions/setup-android@v4
                    with:
                      packages: ''
                  - run: |
                      yes | sdkmanager --licenses || true
                      sdkmanager "platform-tools" "platforms;android-35" "build-tools;35.0.0"
                  - uses: gradle/actions/setup-gradle@v4
                    with:
                      gradle-version: '8.10.2'
                  - run: gradle assembleDebug
                  - uses: actions/upload-artifact@v4
                    with:
                      name: generated-app-apk
                      path: app/build/outputs/apk/debug/app-debug.apk
            """.trimIndent()
        )

        writeRel(
            "settings.gradle.kts",
            """
            pluginManagement {
                repositories {
                    google()
                    mavenCentral()
                    gradlePluginPortal()
                }
            }
            dependencyResolutionManagement {
                repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
                repositories {
                    google()
                    mavenCentral()
                }
            }
            rootProject.name = "LunaGeneratedApp"
            include(":app")
            """.trimIndent()
        )

        writeRel(
            "build.gradle.kts",
            """
            plugins {
                id("com.android.application") version "8.7.2" apply false
                id("org.jetbrains.kotlin.android") version "2.1.0" apply false
                id("org.jetbrains.kotlin.plugin.compose") version "2.1.0" apply false
            }
            """.trimIndent()
        )

        writeRel(
            "gradle.properties",
            """
            org.gradle.jvmargs=-Xmx2048m -Dfile.encoding=UTF-8
            android.useAndroidX=true
            kotlin.code.style=official
            """.trimIndent()
        )

        writeRel(
            "app/build.gradle.kts",
            """
            plugins {
                id("com.android.application")
                id("org.jetbrains.kotlin.android")
                id("org.jetbrains.kotlin.plugin.compose")
            }
            android {
                namespace = "com.luna.generated"
                compileSdk = 35
                defaultConfig {
                    applicationId = "com.luna.generated"
                    minSdk = 26
                    targetSdk = 35
                    versionCode = 1
                    versionName = "1.0"
                }
                buildFeatures { compose = true }
                compileOptions {
                    sourceCompatibility = JavaVersion.VERSION_17
                    targetCompatibility = JavaVersion.VERSION_17
                }
                kotlinOptions { jvmTarget = "17" }
            }
            dependencies {
                val bom = platform("androidx.compose:compose-bom:2024.10.01")
                implementation(bom)
                implementation("androidx.compose.ui:ui")
                implementation("androidx.compose.material3:material3")
                implementation("androidx.activity:activity-compose:1.9.3")
            }
            """.trimIndent()
        )

        writeRel(
            "app/src/main/AndroidManifest.xml",
            """
            <?xml version="1.0" encoding="utf-8"?>
            <manifest xmlns:android="http://schemas.android.com/apk/res/android">
                <application
                    android:label="Luna Generated App"
                    android:theme="@android:style/Theme.Material.NoActionBar">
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
            "app/src/main/java/com/luna/generated/MainActivity.kt",
            """
            package com.luna.generated

            import android.os.Bundle
            import androidx.activity.ComponentActivity
            import androidx.activity.compose.setContent
            import androidx.compose.foundation.layout.*
            import androidx.compose.material3.*
            import androidx.compose.runtime.*
            import androidx.compose.ui.Alignment
            import androidx.compose.ui.Modifier
            import androidx.compose.ui.unit.dp

            class MainActivity : ComponentActivity() {
                override fun onCreate(savedInstanceState: Bundle?) {
                    super.onCreate(savedInstanceState)
                    setContent {
                        MaterialTheme {
                            var count by remember { mutableIntStateOf(0) }
                            Column(
                                modifier = Modifier.fillMaxSize().padding(24.dp),
                                verticalArrangement = Arrangement.Center,
                                horizontalAlignment = Alignment.CenterHorizontally
                            ) {
                                Text("Built with Luna AI", style = MaterialTheme.typography.headlineMedium)
                                Spacer(Modifier.height(16.dp))
                                Button(onClick = { count++ }) {
                                    Text("Tapped $count times")
                                }
                            }
                        }
                    }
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
        "Exported ${files.size} build-ready Android project file(s) to ZIP."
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

echo "Full Android Gradle + Jetpack Compose project template ready!"
