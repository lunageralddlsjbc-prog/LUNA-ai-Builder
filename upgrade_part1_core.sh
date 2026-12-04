#!/usr/bin/env bash
set -e

mkdir -p android-app/app/src/main/java/com/luna/aibuilder/data

# 1. LunaModels.kt: Mode badges, Pre-build report, Build stage telemetry, Repair history
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/LunaModels.kt
package com.luna.aibuilder.data

enum class LunaExecutionMode(val badge: String) {
    CLOUD("LUNA ONLINE"),
    OFFLINE("LUNA OFFLINE")
}

data class ProjectFile(
    val path: String,
    val content: String
)

data class ChatMessage(
    val id: String,
    val isUser: Boolean,
    val text: String,
    val modeUsed: LunaExecutionMode,
    val proposedPatches: List<CodePatch> = emptyList(),
    val patchesApplied: Boolean = false,
    val technicalLog: String? = null
)

sealed class CodePatch {
    data class Modify(
        val path: String,
        val searchBlock: String,
        val replaceBlock: String
    ) : CodePatch()

    data class Create(
        val path: String,
        val content: String
    ) : CodePatch()
}

sealed class LunaStreamEvent {
    data class Token(val text: String) : LunaStreamEvent()
    data class Completed(val fullText: String) : LunaStreamEvent()
    data class Error(val message: String) : LunaStreamEvent()
}

data class PreBuildReport(
    val passed: Boolean,
    val autoFixedItems: List<String>,
    val blockingIssues: List<String>
)

data class BuildStageStatus(
    val stageName: String,
    val detail: String,
    val elapsedMs: Long
)

data class BuiltApkInfo(
    val filePath: String,
    val sizeBytes: Long,
    val packageName: String,
    val signatureVerified: Boolean,
    val buildModeLabel: String,
    val totalDurationMs: Long,
    val stageTimings: List<BuildStageStatus>
)

data class RepairRecord(
    val attempt: Int,
    val errorSummary: String,
    val filesModified: List<String>,
    val succeeded: Boolean
)
EOF

# 2. ProjectBackupManager.kt: Snapshot before risky edits + 1-tap Rollback
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/ProjectBackupManager.kt
package com.luna.aibuilder.data

import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

data class BackupSnapshot(
    val id: String,
    val label: String,
    val fileCount: Int
)

class ProjectBackupManager(
    private val workspaceRoot: File,
    private val backupRoot: File
) {
    fun createSnapshot(reason: String): BackupSnapshot? {
        if (!workspaceRoot.exists()) return null
        val files = workspaceRoot.walkTopDown().filter { it.isFile && !it.name.endsWith(".gguf") }.toList()
        if (files.isEmpty()) return null

        val ts = SimpleDateFormat("yyyyMMdd_HHmmss_SSS", Locale.US).format(Date())
        val snapDir = File(backupRoot, ts).apply { mkdirs() }
        File(snapDir, ".luna_label").writeText(reason)

        files.forEach { src ->
            val rel = src.relativeTo(workspaceRoot).path
            val dest = File(snapDir, rel)
            dest.parentFile?.mkdirs()
            src.copyTo(dest, overwrite = true)
        }

        // Keep last 10 snapshots to save phone storage
        backupRoot.listFiles()
            ?.filter { it.isDirectory }
            ?.sortedByDescending { it.name }
            ?.drop(10)
            ?.forEach { it.deleteRecursively() }

        return BackupSnapshot(ts, "$ts ($reason)", files.size)
    }

    fun listSnapshots(): List<BackupSnapshot> {
        if (!backupRoot.exists()) return emptyList()
        return backupRoot.listFiles()
            ?.filter { it.isDirectory }
            ?.sortedByDescending { it.name }
            ?.map { dir ->
                val label = File(dir, ".luna_label").takeIf { it.exists() }?.readText()?.trim() ?: "Snapshot"
                val count = dir.walkTopDown().count { it.isFile && it.name != ".luna_label" }
                BackupSnapshot(dir.name, "${dir.name} • $label", count)
            } ?: emptyList()
    }

    fun restoreSnapshot(snapshotId: String): Result<String> = runCatching {
        val snapDir = File(backupRoot, snapshotId)
        if (!snapDir.exists()) error("Backup snapshot not found.")

        workspaceRoot.walkTopDown()
            .filter { it.isFile && !it.name.endsWith(".gguf") }
            .forEach { it.delete() }

        var restored = 0
        snapDir.walkTopDown()
            .filter { it.isFile && it.name != ".luna_label" }
            .forEach { src ->
                val rel = src.relativeTo(snapDir).path
                val dest = File(workspaceRoot, rel)
                dest.parentFile?.mkdirs()
                src.copyTo(dest, overwrite = true)
                restored++
            }
        "Restored $restored file(s) from backup $snapshotId."
    }
}
EOF

# 3. PreBuildInspector.kt: Auto-generates missing R.drawable.* icons (e.g. flash_icon), validates XML, catches truncated code
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/PreBuildInspector.kt
package com.luna.aibuilder.data

import org.xmlpull.v1.XmlPullParser
import org.xmlpull.v1.XmlPullParserFactory
import java.io.File
import java.io.StringReader

class PreBuildInspector(private val workspaceRoot: File) {

    private fun vectorXmlForName(name: String): String {
        val n = name.lowercase()
        val pathData = when {
            n.contains("flash") || n.contains("bolt") ->
                "M7,2v11h3v9l7,-12h-4l4,-8z"
            n.contains("night") || n.contains("moon") ->
                "M12,3a9,9 0 1,0 9,9c0,-0.46 -0.04,-0.92 -0.1,-1.36a5.389,5.389 0 0,1 -4.4,2.26 5.403,5.403 0 0,1 -3.14,-9.8c-0.44,-0.06 -0.9,-0.1 -1.36,-0.1z"
            n.contains("shutter") || n.contains("capture") || n.contains("record") ->
                "M12,2C6.48,2 2,6.48 2,12s4.48,10 10,10 10,-4.48 10,-10S17.52,2 12,2z"
            n.contains("flip") || n.contains("switch") || n.contains("rotate") ->
                "M12,6v3l4,-4 -4,-4v3c-4.42,0 -8,3.58 -8,8 0,1.57 0.46,3.03 1.24,4.26L6.7,14.8c-0.45,-0.83 -0.7,-1.79 -0.7,-2.8 0,-3.31 2.69,-6 6,-6zm6.76,1.74L17.3,9.2c0.44,0.84 0.7,1.79 0.7,2.8 0,3.31 -2.69,6 -6,6v-3l-4,4 4,4v-3c4.42,0 8,-3.58 8,-8 0,-1.57 -0.46,-3.03 -1.24,-4.26z"
            n.contains("cam") || n.contains("photo") ->
                "M9,2L7.17,4H4c-1.1,0 -2,0.9 -2,2v12c0,1.1 0.9,2 2,2h16c1.1,0 2,-0.9 2,-2V6c0,-1.1 -0.9,-2 -2,-2h-3.17L15,2H9zm3,15c-2.76,0 -5,-2.24 -5,-5s2.24,-5 5,-5 5,2.24 5,5 -2.24,5 -5,5z"
            n.contains("setting") || n.contains("gear") ->
                "M19.14,12.94c0.04,-0.3 0.06,-0.61 0.06,-0.94 0,-0.32 -0.02,-0.64 -0.07,-0.94l2.03,-1.58a0.49,0.49 0 0,0 0.12,-0.61l-1.92,-3.32a0.488,0.488 0 0,0 -0.59,-0.22l-2.39,0.96c-0.5,-0.38 -1.03,-0.7 -1.62,-0.94L14.4,2.81a0.488,0.488 0 0,0 -0.48,-0.41h-3.84c-0.24,0 -0.43,0.17 -0.47,0.41L9.25,5.35C8.66,5.59 8.12,5.92 7.63,6.29L5.24,5.33c-0.22,-0.08 -0.47,0 -0.59,0.22L2.74,8.87c-0.12,0.21 -0.08,0.47 0.12,0.61l2.03,1.58c-0.05,0.3 -0.09,0.63 -0.09,0.94s0.02,0.64 0.07,0.94l-2.03,1.58a0.49,0.49 0 0,0 -0.12,0.61l1.92,3.32c0.12,0.22 0.37,0.29 0.59,0.22l2.39,-0.96c0.5,0.38 1.03,0.7 1.62,0.94l0.36,2.54c0.05,0.24 0.24,0.41 0.48,0.41h3.84c0.24,0 0.44,-0.17 0.47,-0.41l0.36,-2.54c0.59,-0.24 1.13,-0.56 1.62,-0.94l2.39,0.96c0.22,0.08 0.47,0 0.59,-0.22l1.92,-3.32c0.12,-0.22 0.07,-0.47 -0.12,-0.61l-2.01,-1.58zM12,15.6c-1.98,0 -3.6,-1.62 -3.6,-3.6s1.62,-3.6 3.6,-3.6 3.6,1.62 3.6,3.6 -1.62,3.6 -3.6,3.6z"
            else ->
                "M12,2L14.5,9.5L22,12L14.5,14.5L12,22L9.5,14.5L2,12L9.5,9.5Z"
        }
        return """<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp"
    android:height="24dp"
    android:viewportWidth="24"
    android:viewportHeight="24">
    <path
        android:fillColor="#FFFFFF"
        android:pathData="$pathData" />
</vector>
"""
    }

    private fun isValidXml(xml: String): String? {
        return try {
            val parser = XmlPullParserFactory.newInstance().newPullParser()
            parser.setInput(StringReader(xml.trim()))
            while (parser.next() != XmlPullParser.END_DOCUMENT) { /* parse */ }
            null
        } catch (e: Exception) {
            e.message ?: "Malformed XML"
        }
    }

    fun inspectAndAutoPrepare(): PreBuildReport {
        val autoFixed = mutableListOf<String>()
        val blocking = mutableListOf<String>()

        val manifestFile = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        if (!manifestFile.exists()) {
            blocking.add("Missing app/src/main/AndroidManifest.xml")
        } else {
            val trimmed = manifestFile.readText().trim()
            if (trimmed != manifestFile.readText()) {
                manifestFile.writeText(trimmed)
                autoFixed.add("Trimmed leading whitespace in AndroidManifest.xml")
            }
            val xmlErr = isValidXml(trimmed)
            if (xmlErr != null) {
                blocking.add("Broken AndroidManifest.xml: $xmlErr")
            }
        }

        // Check all XML files in res/
        val resDir = File(workspaceRoot, "app/src/main/res")
        if (resDir.exists()) {
            resDir.walkTopDown().filter { it.isFile && it.extension == "xml" }.forEach { xmlFile ->
                val raw = xmlFile.readText()
                val trimmed = raw.trim()
                if (trimmed != raw) {
                    xmlFile.writeText(trimmed)
                    autoFixed.add("Trimmed ${xmlFile.name}")
                }
                val err = isValidXml(trimmed)
                if (err != null) blocking.add("Invalid XML in ${xmlFile.name}: $err")
            }
        }

        // Scan Java files for missing R.drawable.*, R.layout.*, R.id.*, brace mismatches, stray >>>
        val javaDir = File(workspaceRoot, "app/src/main/java")
        val javaFiles = if (javaDir.exists()) {
            javaDir.walkTopDown().filter { it.isFile && it.extension == "java" }.toList()
        } else emptyList()

        if (javaFiles.isEmpty()) {
            blocking.add("No .java source files found in app/src/main/java")
        }

        val drawableRegex = Regex("""R\.drawable\.([a-zA-Z0-9_]+)""")
        val layoutRegex = Regex("""R\.layout\.([a-zA-Z0-9_]+)""")

        javaFiles.forEach { jf ->
            val src = jf.readText()

            // Auto-create any missing R.drawable.<name> as valid Vector Drawable XML
            drawableRegex.findAll(src).map { it.groupValues[1] }.distinct().forEach { resName ->
                val validName = resName.lowercase().replace(Regex("[^a-z0-9_]"), "_")
                val targetXml = File(workspaceRoot, "app/src/main/res/drawable/$validName.xml")
                val targetPng = File(workspaceRoot, "app/src/main/res/drawable/$validName.png")
                val targetNodpi = File(workspaceRoot, "app/src/main/res/drawable-nodpi/$validName.png")
                if (!targetXml.exists() && !targetPng.exists() && !targetNodpi.exists()) {
                    targetXml.parentFile?.mkdirs()
                    targetXml.writeText(vectorXmlForName(validName))
                    autoFixed.add("Generated missing vector icon res/drawable/$validName.xml")
                }
            }

            // Detect missing R.layout.*
            layoutRegex.findAll(src).map { it.groupValues[1] }.distinct().forEach { layName ->
                val layFile = File(workspaceRoot, "app/src/main/res/layout/$layName.xml")
                if (!layFile.exists()) {
                    blocking.add("${jf.name} references missing R.layout.$layName (use programmatic Views instead)")
                }
            }

            // Check balanced braces (outside strings/comments rough check)
            val opens = src.count { it == '{' }
            val closes = src.count { it == '}' }
            if (opens != closes) {
                blocking.add("${jf.name} has unbalanced braces ($opens '{' vs $closes '}'), likely truncated generation")
            }

            if (src.lines().any { it.trim() == ">>>" || it.trim() == "<<<" }) {
                val cleaned = src.lines()
                    .filterNot { val t = it.trim(); t == ">>>" || t == "<<<" || t.startsWith("```") }
                    .joinToString("\n")
                jf.writeText(cleaned)
                autoFixed.add("Cleaned stray patch markers from ${jf.name}")
            }
        }

        return PreBuildReport(
            passed = blocking.isEmpty(),
            autoFixedItems = autoFixed,
            blockingIssues = blocking
        )
    }
}
EOF

# 4. LocalApkCompiler.kt: Incremental resource cache + Stage timings + ApkVerifier + Debug/Release signing
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt
package com.luna.aibuilder.data

import android.content.Context
import com.android.apksig.ApkSigner
import com.android.apksig.ApkVerifier
import java.io.File
import java.io.FileOutputStream
import java.io.PrintWriter
import java.io.StringWriter
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

class LocalApkCompiler(private val context: Context) {

    private val toolchainDir = File(context.filesDir, "toolchain")
    private val androidJar = File(toolchainDir, "android.jar")
    private val resCacheDir = File(context.cacheDir, "luna_res_cache")

    private fun ensureAndroidJar() {
        toolchainDir.mkdirs()
        if (!androidJar.exists() || androidJar.length() < 100_000L) {
            context.assets.open("android.jar").use { input ->
                FileOutputStream(androidJar).use { out -> input.copyTo(out) }
            }
        }
    }

    private fun runTool(cmd: List<String>): Pair<Int, String> {
        val pb = ProcessBuilder(cmd).redirectErrorStream(true)
        val proc = pb.start()
        val output = proc.inputStream.bufferedReader().readText()
        val code = proc.waitFor()
        return code to output
    }

    private fun sanitizeJavaForSdk(source: String): String {
        var s = source
            .lines()
            .map { line ->
                val t = line.trim()
                when {
                    t == ">>>" || t == "<<<" || t.startsWith("```") -> ""
                    t.startsWith(">>> ") -> t.removePrefix(">>> ").trimStart()
                    else -> line
                }
            }
            .joinToString("\n")
            .replace(Regex("""(?m)^\s*import\s+androidx\..*?;\s*$"""), "")
            .replace(Regex("""(?m)^\s*import\s+com\.google\.android\.material\..*?;\s*$"""), "")
            .replace(Regex("""(?m)^\s*import\s+android\.support\..*?;\s*$"""), "")
            .replace(Regex("""@(?:NonNull|Nullable|RequiresApi\([^)]*\))\s*"""), "")
            .replace("extends AppCompatActivity", "extends android.app.Activity")
            .replace("extends FragmentActivity", "extends android.app.Activity")
            .replace("extends ComponentActivity", "extends android.app.Activity")
            .replace("getSupportActionBar()", "getActionBar()")
            .replace("ContextCompat.checkSelfPermission(", "checkSelfPermission(")
            .replace("ActivityCompat.requestPermissions(", "requestPermissions(")

        val defaultImports = """
            package com.luna.generated;
            import android.Manifest;
            import android.app.*;
            import android.os.*;
            import android.content.*;
            import android.content.pm.*;
            import android.view.*;
            import android.widget.*;
            import android.graphics.*;
            import android.graphics.drawable.*;
            import android.hardware.camera2.*;
            import android.hardware.camera2.params.*;
            import android.util.*;
            import android.animation.*;
            import java.util.*;
        """.trimIndent()

        if (s.contains("package com.luna.generated;")) {
            s = s.replaceFirst("package com.luna.generated;", defaultImports)
        }
        return s
    }

    private fun sha256OfResources(files: List<ProjectFile>): String {
        val md = MessageDigest.getInstance("SHA-256")
        files.filter { it.path.endsWith(".xml") || it.path.contains("/res/") }
            .sortedBy { it.path }
            .forEach {
                md.update(it.path.toByteArray())
                md.update(it.content.trim().toByteArray())
            }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    fun formatReadableError(raw: String): String {
        val lines = raw.lines()
        val firstErr = lines.firstOrNull { it.contains("ERROR in") || it.contains("error:") }
        val hint = when {
            raw.contains("cannot be resolved or is not a field") ->
                "A missing resource or field name was referenced."
            raw.contains("Syntax error") ->
                "There is an incomplete statement or syntax typo in Java."
            raw.contains("cannot be resolved to a type") ->
                "An unknown class or missing Android SDK import was used."
            raw.contains("aapt2") ->
                "Android resource or AndroidManifest.xml packaging failed."
            else -> "Java compilation or APK packaging encountered an issue."
        }
        return if (firstErr != null) "$hint\n(${firstErr.trim()})" else hint
    }

    fun compileWorkspaceToApk(
        files: List<ProjectFile>,
        outApk: File,
        releaseMode: Boolean = false,
        onStage: (BuildStageStatus) -> Unit = {}
    ): Result<BuiltApkInfo> = runCatching {
        val totalStart = System.currentTimeMillis()
        val stages = mutableListOf<BuildStageStatus>()
        fun recordStage(name: String, detail: String, startMs: Long) {
            val st = BuildStageStatus(name, detail, System.currentTimeMillis() - startMs)
            stages.add(st)
            onStage(st)
        }

        var t0 = System.currentTimeMillis()
        ensureAndroidJar()
        val aapt2 = File(context.applicationInfo.nativeLibraryDir, "libaapt2.so")
        if (!aapt2.exists()) error("aapt2 binary missing in nativeLibraryDir.")

        val buildDir = File(context.cacheDir, "local_apk_build").apply {
            deleteRecursively()
            mkdirs()
        }

        files.forEach { f ->
            val dest = File(buildDir, f.path)
            dest.parentFile?.mkdirs()
            val content = when {
                f.path.endsWith(".xml") -> f.content.trim()
                f.path.endsWith(".java") -> sanitizeJavaForSdk(f.content)
                else -> f.content
            }
            dest.writeText(content)
        }

        val manifest = File(buildDir, "app/src/main/AndroidManifest.xml")
        if (!manifest.exists()) error("Missing app/src/main/AndroidManifest.xml")
        val pkgName = Regex("""package="([^"]+)"""").find(manifest.readText())?.groupValues?.get(1) ?: "com.luna.generated"
        recordStage("Preparation", "Toolchain & workspace staged", t0)

        // Stage 2: Resource processing with incremental SHA-256 cache
        t0 = System.currentTimeMillis()
        val resHash = sha256OfResources(files)
        val cachedHashFile = File(resCacheDir, "res.sha256")
        val cachedBaseApk = File(resCacheDir, "base_res.apk")
        val cachedGenJava = File(resCacheDir, "gen_java")

        val genJavaDir = File(buildDir, "gen_java").apply { mkdirs() }
        val baseResApk = File(buildDir, "base_res.apk")

        if (cachedHashFile.exists() && cachedHashFile.readText() == resHash &&
            cachedBaseApk.exists() && cachedGenJava.exists()
        ) {
            cachedBaseApk.copyTo(baseResApk, overwrite = true)
            cachedGenJava.copyRecursively(genJavaDir, overwrite = true)
            recordStage("Resources", "Cached resources reused (0ms compile)", t0)
        } else {
            val resDir = File(buildDir, "app/src/main/res")
            val compiledResZip = File(buildDir, "compiled_res.zip")
            var hasCompiledRes = false
            if (resDir.exists() && resDir.walkTopDown().any { it.isFile }) {
                val (cCode, cOut) = runTool(
                    listOf(aapt2.absolutePath, "compile", "--dir", resDir.absolutePath, "-o", compiledResZip.absolutePath)
                )
                if (cCode != 0) error("aapt2 compile failed:\n$cOut")
                hasCompiledRes = compiledResZip.exists()
            }

            val linkCmd = mutableListOf(
                aapt2.absolutePath, "link",
                "-I", androidJar.absolutePath,
                "--manifest", manifest.absolutePath,
                "--java", genJavaDir.absolutePath,
                "-o", baseResApk.absolutePath,
                "--auto-add-overlay"
            )
            if (hasCompiledRes) {
                linkCmd.add("-R")
                linkCmd.add(compiledResZip.absolutePath)
            }
            val (lCode, lOut) = runTool(linkCmd)
            if (lCode != 0) error("aapt2 link failed:\n$lOut")

            resCacheDir.deleteRecursively()
            resCacheDir.mkdirs()
            baseResApk.copyTo(cachedBaseApk, overwrite = true)
            genJavaDir.copyRecursively(cachedGenJava, overwrite = true)
            cachedHashFile.writeText(resHash)
            recordStage("Resources", "aapt2 compiled & linked", t0)
        }

        // Stage 3: Java Compilation (ECJ)
        t0 = System.currentTimeMillis()
        val classesDir = File(buildDir, "classes").apply { mkdirs() }
        val javaSources = (
            File(buildDir, "app/src/main/java").walkTopDown().filter { it.isFile && it.extension == "java" } +
            genJavaDir.walkTopDown().filter { it.isFile && it.extension == "java" }
        ).map { it.absolutePath }.toList()
        if (javaSources.isEmpty()) error("No .java source files found in workspace.")

        val outSw = StringWriter()
        val errSw = StringWriter()
        val ecj = org.eclipse.jdt.internal.compiler.batch.Main(
            PrintWriter(outSw), PrintWriter(errSw), false, null
        )
        val ecjArgs = mutableListOf(
            "-1.8", "-proc:none", "-nowarn",
            "-classpath", androidJar.absolutePath,
            "-d", classesDir.absolutePath
        ).apply { addAll(javaSources) }.toTypedArray()

        if (!ecj.compile(ecjArgs)) {
            error("Java compile error:\n$errSw\n$outSw")
        }
        recordStage("Java Compile", "Compiled ${javaSources.size} source file(s)", t0)

        // Stage 4: DEX conversion
        t0 = System.currentTimeMillis()
        val dexFile = File(buildDir, "classes.dex")
        val dxArgs = com.android.dx.command.dexer.Main.Arguments().apply {
            outName = dexFile.absolutePath
            fileNames = arrayOf(classesDir.absolutePath)
            minSdkVersion = 26
        }
        val dxCode = com.android.dx.command.dexer.Main.run(dxArgs)
        if (dxCode != 0 || !dexFile.exists()) error("DEX compilation failed (code $dxCode)")
        recordStage("DEX Packaging", "Generated classes.dex", t0)

        // Stage 5: APK Zip Packaging + Signing
        t0 = System.currentTimeMillis()
        val unsignedApk = File(buildDir, "unsigned.apk")
        ZipOutputStream(FileOutputStream(unsignedApk)).use { zos ->
            var offset = 0L
            ZipInputStream(baseResApk.inputStream()).use { zis ->
                while (true) {
                    val entry = zis.nextEntry ?: break
                    val bytes = zis.readBytes()
                    val newEntry = ZipEntry(entry.name)
                    if (entry.name == "resources.arsc") {
                        newEntry.method = ZipEntry.STORED
                        newEntry.size = bytes.size.toLong()
                        newEntry.compressedSize = bytes.size.toLong()
                        newEntry.crc = CRC32().apply { update(bytes) }.value
                        val nameBytesLen = entry.name.toByteArray(Charsets.UTF_8).size
                        val headerBase = offset + 30 + nameBytesLen
                        val pad = ((4 - (headerBase % 4)) % 4).toInt()
                        if (pad > 0) newEntry.extra = ByteArray(pad)
                        zos.putNextEntry(newEntry)
                        zos.write(bytes)
                        zos.closeEntry()
                        offset += 30 + nameBytesLen + pad + bytes.size
                    } else {
                        zos.putNextEntry(newEntry)
                        zos.write(bytes)
                        zos.closeEntry()
                    }
                    zis.closeEntry()
                }
            }
            val dexBytes = dexFile.readBytes()
            zos.putNextEntry(ZipEntry("classes.dex"))
            zos.write(dexBytes)
            zos.closeEntry()
        }

        outApk.parentFile?.mkdirs()
        val ks = KeyStore.getInstance("PKCS12")
        context.assets.open("luna_debug.p12").use { ks.load(it, "android".toCharArray()) }
        val privateKey = ks.getKey("luna", "android".toCharArray()) as PrivateKey
        val cert = ks.getCertificate("luna") as X509Certificate

        val signerConfig = ApkSigner.SignerConfig.Builder("luna", privateKey, listOf(cert)).build()
        ApkSigner.Builder(listOf(signerConfig))
            .setInputApk(unsignedApk)
            .setOutputApk(outApk)
            .setV1SigningEnabled(!releaseMode)
            .setV2SigningEnabled(true)
            .setV3SigningEnabled(true)
            .build()
            .sign()
        recordStage("APK Packaging", if (releaseMode) "Release-signed (V2+V3)" else "Debug-signed (V1+V2+V3)", t0)

        // Stage 6: Integrity Verification
        t0 = System.currentTimeMillis()
        if (!outApk.exists() || outApk.length() < 4096L) {
            error("Output APK verification failed: file missing or empty.")
        }
        val verifyRes = ApkVerifier.Builder(outApk).build().verify()
        if (!verifyRes.isVerified) {
            error("APK signature verification failed.")
        }
        recordStage("Verification", "Signature & archive verified", t0)

        BuiltApkInfo(
            filePath = outApk.absolutePath,
            sizeBytes = outApk.length(),
            packageName = pkgName,
            signatureVerified = verifyRes.isVerified,
            buildModeLabel = if (releaseMode) "Release APK" else "Debug APK",
            totalDurationMs = System.currentTimeMillis() - totalStart,
            stageTimings = stages
        )
    }
}
EOF

echo "Part 1 Core (PreBuildInspector, Backups, Fast Verified LocalApkCompiler) complete!"
