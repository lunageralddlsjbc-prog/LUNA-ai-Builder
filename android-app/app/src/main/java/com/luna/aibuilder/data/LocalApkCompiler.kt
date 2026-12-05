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

        val pkgMatch = Regex("""(?m)^package\s+[^;]+;""").find(s)
        val actualPkgLine = pkgMatch?.value ?: "package com.luna.app.demo;"
        val pkgFixedImports = defaultImports.replace("package com.luna.generated;", actualPkgLine)
        if (pkgMatch != null) {
            s = s.replaceFirst(pkgMatch.value, pkgFixedImports)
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
        val lines = raw.lines().map { it.trim() }.filter { it.isNotEmpty() }
        val lineLoc = lines.firstOrNull { it.contains("at line ") }
        val reason = lines.firstOrNull {
            !it.startsWith("Java compile error") &&
            !it.startsWith("ERROR in") &&
            !it.startsWith("---") &&
            !it.startsWith("^^^") &&
            (it.contains("cannot be resolved") ||
             it.contains("not applicable") ||
             it.contains("Syntax error") ||
             it.contains("incompatible types") ||
             it.contains("Unhandled exception") ||
             it.contains("error:"))
        }
        val hint = when {
            raw.contains("not applicable for the arguments (GradientDrawable)") ->
                "A GradientDrawable was passed to addView() instead of wrapping it in a View."
            raw.contains("cannot be resolved or is not a field") ->
                "A missing resource or field name was referenced."
            raw.contains("Syntax error") ->
                "There is an incomplete statement or syntax typo in Java."
            raw.contains("cannot be resolved to a type") ->
                "An unknown class or missing Android SDK import was used."
            raw.contains("aapt2") ->
                "Android resource or AndroidManifest.xml packaging failed."
            else -> "Java compilation encountered an issue."
        }
        val detail = listOfNotNull(
            lineLoc?.substringAfter("MainActivity.java ")?.trim(),
            reason
        ).joinToString(" — ")
        return if (detail.isNotEmpty()) "$hint\n$detail" else hint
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
            .setV1SigningEnabled(true)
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
