package com.luna.aibuilder.data

import android.content.Context
import com.android.apksig.ApkSigner
import java.io.File
import java.io.FileOutputStream
import java.io.PrintWriter
import java.io.StringWriter
import java.security.KeyStore
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

class LocalApkCompiler(private val context: Context) {

    private val toolchainDir = File(context.filesDir, "toolchain")
    private val androidJar = File(toolchainDir, "android.jar")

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

    fun compileWorkspaceToApk(files: List<ProjectFile>, outApk: File): Result<File> = runCatching {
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

        val resDir = File(buildDir, "app/src/main/res")
        val compiledResZip = File(buildDir, "compiled_res.zip")
        val genJavaDir = File(buildDir, "gen_java").apply { mkdirs() }
        val baseResApk = File(buildDir, "base_res.apk")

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

        val dexFile = File(buildDir, "classes.dex")
        val dxArgs = com.android.dx.command.dexer.Main.Arguments().apply {
            outName = dexFile.absolutePath
            fileNames = arrayOf(classesDir.absolutePath)
            minSdkVersion = 26
        }
        val dxCode = com.android.dx.command.dexer.Main.run(dxArgs)
        if (dxCode != 0 || !dexFile.exists()) error("DEX compilation failed (code $dxCode)")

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
        val signer = ApkSigner.Builder(listOf(signerConfig))
            .setInputApk(unsignedApk)
            .setOutputApk(outApk)
            .setV1SigningEnabled(true)
            .setV2SigningEnabled(true)
            .setV3SigningEnabled(true)
            .build()
        signer.sign()

        outApk
    }
}
