#!/usr/bin/env bash
set -e

# 1. On-Device APK Compiler (aapt2 + ECJ + dalvik-dx + 4-byte aligned resources.arsc + apksig)
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt
package com.luna.aibuilder.data

import android.content.Context
import com.android.apksig.ApkSigner
import java.io.ByteArrayOutputStream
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

    fun compileWorkspaceToApk(files: List<ProjectFile>, outApk: File): Result<File> = runCatching {
        ensureAndroidJar()

        val aapt2 = File(context.applicationInfo.nativeLibraryDir, "libaapt2.so")
        if (!aapt2.exists()) error("aapt2 binary missing in nativeLibraryDir.")

        val buildDir = File(context.cacheDir, "local_apk_build").apply {
            deleteRecursively()
            mkdirs()
        }

        // Write workspace files to temp build dir
        files.forEach { f ->
            val dest = File(buildDir, f.path)
            dest.parentFile?.mkdirs()
            dest.writeText(f.content)
        }

        val manifest = File(buildDir, "app/src/main/AndroidManifest.xml")
        if (!manifest.exists()) error("Missing app/src/main/AndroidManifest.xml")

        val resDir = File(buildDir, "app/src/main/res")
        val compiledResZip = File(buildDir, "compiled_res.zip")
        val genJavaDir = File(buildDir, "gen_java").apply { mkdirs() }
        val baseResApk = File(buildDir, "base_res.apk")

        // 1. Compile XML resources if present
        var hasCompiledRes = false
        if (resDir.exists() && resDir.walkTopDown().any { it.isFile }) {
            val (cCode, cOut) = runTool(
                listOf(aapt2.absolutePath, "compile", "--dir", resDir.absolutePath, "-o", compiledResZip.absolutePath)
            )
            if (cCode != 0) error("aapt2 compile failed:\n$cOut")
            hasCompiledRes = compiledResZip.exists()
        }

        // 2. Link resources + AndroidManifest.xml + generate R.java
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

        // 3. Compile Java sources (.java -> .class) with ECJ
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

        // 4. Convert .class -> classes.dex with dalvik-dx
        val dexFile = File(buildDir, "classes.dex")
        val dxArgs = com.android.dx.command.dexer.Main.Arguments()
        dxArgs.parse(arrayOf("--output=${dexFile.absolutePath}", classesDir.absolutePath))
        val dxCode = com.android.dx.command.dexer.Main.run(dxArgs)
        if (dxCode != 0 || !dexFile.exists()) error("DEX compilation failed (code $dxCode)")

        // 5. Merge baseResApk + classes.dex with STORED & 4-byte aligned resources.arsc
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

        // 6. Sign APK with V1+V2+V3 using bundled debug keystore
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
EOF

# 2. Update ApkBuilderClient.kt to build locally on the phone (no PC/server needed!)
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/ApkBuilderClient.kt
package com.luna.aibuilder.data

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

class ApkBuilderClient(private val context: Context) {

    private val localCompiler = LocalApkCompiler(context)

    val builtApkFile: File
        get() = File(context.filesDir, "built_apks/luna-generated-app.apk")

    fun hasBuiltApk(): Boolean = builtApkFile.exists() && builtApkFile.length() > 10_000L

    suspend fun buildApkLocallyOnPhone(files: List<ProjectFile>): Result<File> =
        withContext(Dispatchers.IO) {
            localCompiler.compileWorkspaceToApk(files, builtApkFile)
        }

    fun saveApkToUri(destUri: Uri): Result<String> = runCatching {
        if (!hasBuiltApk()) error("No compiled APK available yet.")
        context.contentResolver.openOutputStream(destUri)?.use { out ->
            builtApkFile.inputStream().use { input -> input.copyTo(out) }
        } ?: error("Cannot write APK file.")
        "Saved APK to your device!"
    }

    fun launchSystemApkInstaller(): Result<Unit> = runCatching {
        if (!hasBuiltApk()) error("Build the APK first before installing.")

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            val settingsIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}")
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(settingsIntent)
            error("Please allow 'Install unknown apps' for Luna AI Builder, then tap Install APK again.")
        }

        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            builtApkFile
        )
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(installIntent)
    }
}
EOF

# 3. Update LunaEngines.kt prompt so Luna writes compilable Java Android code for MainActivity.java
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/LunaEngines.kt
package com.luna.aibuilder.data

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import com.luna.aibuilder.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.withContext
import okhttp3.*
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.sse.EventSource
import okhttp3.sse.EventSourceListener
import okhttp3.sse.EventSources
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.util.concurrent.TimeUnit

interface NativeTokenCallback {
    fun onTokenBytes(bytes: ByteArray)
    fun onError(message: String)
}

object LunaLocalNativeBridge {
    init {
        System.loadLibrary("luna_local_engine")
    }
    external fun initModel(modelPath: String): Boolean
    external fun cancelInference()
    external fun streamOffline(prompt: String, callback: NativeTokenCallback)
}

class LunaEngineRouter(private val context: Context) {

    companion object {
        const val DEFAULT_OFFLINE_MODEL_URL =
            "https://huggingface.co/Qwen/Qwen2.5-Coder-1.5B-Instruct-GGUF/resolve/main/qwen2.5-coder-1.5b-instruct-q4_k_m.gguf"
    }

    private val client = OkHttpClient.Builder()
        .readTimeout(120, TimeUnit.SECONDS)
        .connectTimeout(15, TimeUnit.SECONDS)
        .build()

    private val downloadClient = OkHttpClient.Builder()
        .readTimeout(10, TimeUnit.MINUTES)
        .connectTimeout(30, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()

    val localModelFile: File
        get() = File(context.filesDir, "models/luna-local-q4.gguf")

    fun isNetworkOnline(): Boolean {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val net = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(net) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    }

    fun hasOfflineModel(): Boolean = localModelFile.exists() && localModelFile.length() > 10_000_000L

    fun isCloudConfigured(): Boolean = !BuildConfig.LUNA_CLOUD_BASE_URL.contains("example.com")

    fun resolveMode(preferOffline: Boolean): LunaExecutionMode {
        return when {
            preferOffline -> LunaExecutionMode.OFFLINE
            isNetworkOnline() && isCloudConfigured() -> LunaExecutionMode.CLOUD
            isNetworkOnline() && !hasOfflineModel() -> LunaExecutionMode.CLOUD
            else -> LunaExecutionMode.OFFLINE
        }
    }

    fun cancelCurrentGeneration() {
        LunaLocalNativeBridge.cancelInference()
    }

    suspend fun importLocalModelFromUri(uri: Uri): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            localModelFile.parentFile?.mkdirs()
            val tmp = File(localModelFile.parentFile, "import.tmp")
            context.contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(tmp).use { output ->
                    input.copyTo(output, bufferSize = 65536)
                }
            } ?: error("Cannot open selected file.")
            if (localModelFile.exists()) localModelFile.delete()
            tmp.renameTo(localModelFile)
            "Offline model imported (${localModelFile.length() / (1024 * 1024)} MB)."
        }
    }

    fun downloadOfflineModel(): Flow<Int> = flow {
        localModelFile.parentFile?.mkdirs()
        val tmp = File(localModelFile.parentFile, "luna-local-q4.gguf.part")
        val request = Request.Builder().url(DEFAULT_OFFLINE_MODEL_URL).build()
        downloadClient.newCall(request).execute().use { resp ->
            if (!resp.isSuccessful) error("Download failed (HTTP ${resp.code})")
            val body = resp.body ?: error("Empty download response")
            val total = body.contentLength()
            var downloaded = 0L
            var lastPct = -1
            body.byteStream().use { input ->
                FileOutputStream(tmp).use { out ->
                    val buf = ByteArray(65536)
                    while (true) {
                        val read = input.read(buf)
                        if (read == -1) break
                        out.write(buf, 0, read)
                        downloaded += read
                        if (total > 0) {
                            val pct = ((downloaded * 100) / total).toInt().coerceIn(0, 99)
                            if (pct != lastPct) {
                                lastPct = pct
                                emit(pct)
                            }
                        }
                    }
                }
            }
        }
        if (localModelFile.exists()) localModelFile.delete()
        tmp.renameTo(localModelFile)
        emit(100)
    }.flowOn(Dispatchers.IO)

    fun streamChat(
        conversationId: String,
        userMessage: String,
        projectFiles: List<ProjectFile>,
        history: List<ChatMessage>,
        mode: LunaExecutionMode
    ): Flow<LunaStreamEvent> {
        return if (mode == LunaExecutionMode.OFFLINE) {
            runOfflineEngine(userMessage, projectFiles, history)
        } else {
            runCloudEngine(conversationId, userMessage, projectFiles, history)
        }
    }

    private fun isBuildOrCodeRequest(prompt: String): Boolean {
        val q = prompt.lowercase()
        val keywords = listOf(
            "code", "file", "fix", "bug", "error", "edit", "modify", "create",
            "build", "app", "project", "java", "main", "ui", "screen", "add", "apk", "make"
        )
        return keywords.any { q.contains(it) }
    }

    private fun runOfflineEngine(
        userMessage: String,
        projectFiles: List<ProjectFile>,
        history: List<ChatMessage>
    ): Flow<LunaStreamEvent> = flow {
        if (!hasOfflineModel()) {
            emit(
                LunaStreamEvent.Completed(
                    "No offline model installed yet. Tap (i) at top right to download Offline Coder."
                )
            )
            return@flow
        }

        val ready = LunaLocalNativeBridge.initModel(localModelFile.absolutePath)
        if (!ready) {
            emit(LunaStreamEvent.Error("Failed to load local GGUF model."))
            return@flow
        }

        val buildMode = isBuildOrCodeRequest(userMessage)
        val mainActivity = projectFiles.firstOrNull { it.path.endsWith("MainActivity.java") }

        val contextSection = if (buildMode && mainActivity != null) {
            "Existing MainActivity.java:\n${mainActivity.content.take(900)}\n\n"
        } else ""

        val pastTurns = history
            .dropLast(2)
            .filter { it.id != "welcome" && it.text.isNotBlank() }
            .takeLast(2)

        val chatMlPrompt = buildString {
            append("<|im_start|>system\n")
            if (buildMode) {
                append("You are LUNA AI, an Android Java app builder inside Luna AI Builder. ")
                append("NEVER write terminal or Android Studio instructions. ")
                append("Use ONLY standard Android SDK classes (android.app.Activity, LinearLayout, RelativeLayout, FrameLayout, TextView, Button, EditText, ImageView, GradientDrawable, Color, Gravity) — NO AndroidX, NO Jetpack Compose, NO Kotlin. ")
                append("Output the complete updated file inside:\n")
                append("<<<CREATE path=\"app/src/main/java/com/luna/generated/MainActivity.java\"\n")
                append("package com.luna.generated;\n...valid Java 8 class MainActivity extends Activity...\n>>>")
            } else {
                append("You are LUNA AI, an integrated assistant inside Luna AI Builder. Be clear and concise.")
            }
            append("<|im_end|>\n")

            pastTurns.forEach { msg ->
                val role = if (msg.isUser) "user" else "assistant"
                append("<|im_start|>").append(role).append("\n")
                append(msg.text.take(250)).append("<|im_end|>\n")
            }

            append("<|im_start|>user\n")
            append(contextSection)
            append(userMessage).append("<|im_end|>\n")
            append("<|im_start|>assistant\n")
        }

        val allBytes = ByteArrayOutputStream()
        var lastLen = 0
        var errorMsg: String? = null

        val collectorFlow = callbackFlow<String> {
            val cb = object : NativeTokenCallback {
                override fun onTokenBytes(bytes: ByteArray) {
                    allBytes.write(bytes)
                    val full = String(allBytes.toByteArray(), StandardCharsets.UTF_8)
                    if (full.length > lastLen) {
                        val delta = full.substring(lastLen)
                        lastLen = full.length
                        trySend(delta)
                    }
                }

                override fun onError(message: String) {
                    errorMsg = message
                    close()
                }
            }
            LunaLocalNativeBridge.streamOffline(chatMlPrompt, cb)
            close()
            awaitClose { LunaLocalNativeBridge.cancelInference() }
        }.flowOn(Dispatchers.IO)

        collectorFlow.collect { delta ->
            emit(LunaStreamEvent.Token(delta))
        }

        if (errorMsg != null) {
            emit(LunaStreamEvent.Error(errorMsg!!))
        } else {
            val finalOutput = String(allBytes.toByteArray(), StandardCharsets.UTF_8).trim()
            emit(LunaStreamEvent.Completed(finalOutput.ifEmpty { "(Stopped)" }))
        }
    }

    private fun runCloudEngine(
        conversationId: String,
        userMessage: String,
        projectFiles: List<ProjectFile>,
        history: List<ChatMessage>
    ): Flow<LunaStreamEvent> = callbackFlow {
        if (!isCloudConfigured()) {
            trySend(
                LunaStreamEvent.Error(
                    "Luna Cloud backend URL is not deployed yet. Tap the chip at the top to switch to LUNA OFFLINE."
                )
            )
            close()
            return@callbackFlow
        }

        val treeArr = JSONArray(projectFiles.map { it.path })
        val filesArr = JSONArray().apply {
            projectFiles.take(12).forEach { f ->
                put(JSONObject().put("path", f.path).put("content", f.content))
            }
        }
        val histArr = JSONArray().apply {
            history.takeLast(10).forEach { msg ->
                put(
                    JSONObject()
                        .put("role", if (msg.isUser) "user" else "assistant")
                        .put("content", msg.text)
                )
            }
        }

        val bodyJson = JSONObject()
            .put("conversation_id", conversationId)
            .put("user_message", userMessage)
            .put("project_tree", treeArr)
            .put("dependencies_summary", "Managed via Luna Workspace")
            .put("relevant_files", filesArr)
            .put("history", histArr)

        val request = Request.Builder()
            .url("${BuildConfig.LUNA_CLOUD_BASE_URL}/v1/luna/chat/stream")
            .post(bodyJson.toString().toRequestBody("application/json".toMediaType()))
            .build()

        val accumulator = StringBuilder()
        val factory = EventSources.createFactory(client)
        val listener = object : EventSourceListener() {
            override fun onEvent(es: EventSource, id: String?, type: String?, data: String) {
                if (data == "[DONE]") {
                    trySend(LunaStreamEvent.Completed(accumulator.toString()))
                    close()
                    return
                }
                try {
                    val obj = JSONObject(data)
                    val delta = obj.getJSONArray("choices")
                        .getJSONObject(0)
                        .getJSONObject("delta")
                        .optString("content", "")
                    if (delta.isNotEmpty()) {
                        accumulator.append(delta)
                        trySend(LunaStreamEvent.Token(delta))
                    }
                } catch (_: Exception) {
                }
            }

            override fun onFailure(es: EventSource, t: Throwable?, response: Response?) {
                val msg = t?.localizedMessage ?: "Luna Cloud unavailable (HTTP ${response?.code})"
                trySend(LunaStreamEvent.Error("$msg — Tap chip to switch to LUNA OFFLINE."))
                close()
            }
        }

        val eventSource = factory.newEventSource(request, listener)
        awaitClose { eventSource.cancel() }
    }
}
EOF

# 4. Update MainActivity.kt to wire on-phone APK compiling
sed -i 's/apkBuilder.buildApkOnLunaBackend(files)/apkBuilder.buildApkLocallyOnPhone(files)/g' android-app/app/src/main/java/com/luna/aibuilder/MainActivity.kt
sed -i 's/Compiling Android APK via Luna Build Server.../Compiling APK directly on your phone.../g' android-app/app/src/main/java/com/luna/aibuilder/MainActivity.kt

echo "Part 2 complete! Pushing to GitHub..."
