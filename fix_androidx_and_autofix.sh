#!/usr/bin/env bash
set -e

# 1. Sanitize Java sources inside LocalApkCompiler before ecj compiles (fixes existing workspace too)
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt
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

        if (!s.contains("import android.app.Activity;") && s.contains("extends Activity")) {
            s = s.replace("package com.luna.generated;", "package com.luna.generated;\nimport android.app.Activity;")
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
EOF

# 2. Prefill pure Android SDK imports in LunaEngines.kt so 1.5B skips AndroidX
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
        return Regex(
            """\b(code|file|fix|bug|error|edit|modify|create|build|app|project|java|main|ui|screen|add|apk|make|camera|calculator|design|button)\b""",
            RegexOption.IGNORE_CASE
        ).containsMatchIn(prompt)
    }

    private fun sanitizeUserBuildPrompt(prompt: String): String {
        return prompt
            .replace(Regex("(?i)do\\s+not\\s+show\\s+code\\.?"), "")
            .replace(Regex("(?i)don't\\s+show\\s+code\\.?"), "")
            .replace(Regex("(?i)just\\s+build\\s+the\\s+apk\\.?"), "Implement this Android app completely in MainActivity.java.")
            .trim()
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
        val cleanRequest = if (buildMode) sanitizeUserBuildPrompt(userMessage) else userMessage
        val mainActivity = projectFiles.firstOrNull { it.path.endsWith("MainActivity.java") }

        val assistantPrefill = if (buildMode) {
            "<<<CREATE path=\"app/src/main/java/com/luna/generated/MainActivity.java\"\n" +
            "package com.luna.generated;\n\n" +
            "import android.app.Activity;\n" +
            "import android.os.Bundle;\n" +
            "import android.view.*;\n" +
            "import android.widget.*;\n" +
            "import android.graphics.*;\n" +
            "import android.graphics.drawable.GradientDrawable;\n\n" +
            "// Programmatic UI only (no R.layout, no androidx)\n"
        } else {
            ""
        }

        val chatMlPrompt = buildString {
            append("<|im_start|>system\n")
            if (buildMode) {
                append("Complete the Java 8 class MainActivity extending Activity using only standard Android SDK Views and APIs. ")
                append("Do NOT use R.layout, R.id, or androidx. End with >>> on its own line.")
            } else {
                append("You are LUNA AI, an integrated assistant inside Luna AI Builder. Be clear and concise.")
            }
            append("<|im_end|>\n")

            if (!buildMode) {
                history
                    .dropLast(2)
                    .filter { it.id != "welcome" && it.text.isNotBlank() }
                    .takeLast(2)
                    .forEach { msg ->
                        val role = if (msg.isUser) "user" else "assistant"
                        append("<|im_start|>").append(role).append("\n")
                        append(msg.text.take(250)).append("<|im_end|>\n")
                    }
            }

            append("<|im_start|>user\n")
            if (buildMode && mainActivity != null && userMessage.lowercase().contains("fix")) {
                append("Current MainActivity.java:\n").append(mainActivity.content.take(1200)).append("\n\n")
            }
            append(cleanRequest).append("<|im_end|>\n")
            append("<|im_start|>assistant\n")
            append(assistantPrefill)
        }

        val allBytes = ByteArrayOutputStream()
        if (assistantPrefill.isNotEmpty()) {
            emit(LunaStreamEvent.Token("Generating app code...\n"))
        }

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
            if (!buildMode) {
                emit(LunaStreamEvent.Token(delta))
            } else if (lastLen % 40 < 8) {
                emit(LunaStreamEvent.Token("Generating app code... ($lastLen chars)"))
            }
        }

        if (errorMsg != null) {
            emit(LunaStreamEvent.Error(errorMsg!!))
        } else {
            val generated = String(allBytes.toByteArray(), StandardCharsets.UTF_8).trim()
            val fullOutput = if (buildMode) {
                val combined = assistantPrefill + generated
                if (combined.endsWith(">>>")) combined else "$combined\n>>>"
            } else {
                generated
            }
            emit(LunaStreamEvent.Completed(fullOutput.ifEmpty { "(Stopped)" }))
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

# 3. Update MainActivity.kt to pass lastCompileError into fix requests
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/MainActivity.kt
package com.luna.aibuilder

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.*
import androidx.lifecycle.lifecycleScope
import com.luna.aibuilder.data.*
import com.luna.aibuilder.ui.LunaBuilderScreen
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID

class MainActivity : ComponentActivity() {

    private lateinit var patchEngine: ProjectPatchEngine
    private lateinit var router: LunaEngineRouter
    private lateinit var store: ConversationStore
    private lateinit var apkBuilder: ApkBuilderClient

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        patchEngine = ProjectPatchEngine(File(filesDir, "luna_workspace"))
        patchEngine.seedSampleProjectIfEmpty()
        router = LunaEngineRouter(applicationContext)
        store = ConversationStore(applicationContext)
        apkBuilder = ApkBuilderClient(applicationContext)

        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                var preferOffline by remember {
                    mutableStateOf(store.loadPreferOffline(defaultValue = true))
                }
                var files by remember { mutableStateOf(patchEngine.listProjectFiles()) }
                var isStreaming by remember { mutableStateOf(false) }
                var isBuildingApk by remember { mutableStateOf(false) }
                var hasBuiltApk by remember { mutableStateOf(apkBuilder.hasBuiltApk()) }
                var offlineModelInstalled by remember { mutableStateOf(router.hasOfflineModel()) }
                var downloadProgress by remember { mutableStateOf<Int?>(null) }
                var banner by remember { mutableStateOf<String?>(null) }
                var lastCompileError by remember { mutableStateOf<String?>(null) }
                val conversationId = remember { UUID.randomUUID().toString() }

                val filePicker = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.OpenDocument()
                ) { uri ->
                    if (uri != null) {
                        lifecycleScope.launch {
                            banner = "Importing local .gguf model..."
                            router.importLocalModelFromUri(uri)
                                .onSuccess {
                                    offlineModelInstalled = router.hasOfflineModel()
                                    banner = it
                                }
                                .onFailure {
                                    banner = "Import failed: ${it.message}"
                                }
                        }
                    }
                }

                val zipExporter = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.CreateDocument("application/zip")
                ) { uri ->
                    if (uri != null) {
                        patchEngine.exportProjectZip(applicationContext, uri)
                            .onSuccess { banner = it }
                            .onFailure { banner = "Export failed: ${it.message}" }
                    }
                }

                val apkSaver = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.CreateDocument("application/vnd.android.package-archive")
                ) { uri ->
                    if (uri != null) {
                        apkBuilder.saveApkToUri(uri)
                            .onSuccess { banner = it }
                            .onFailure { banner = "Save failed: ${it.message}" }
                    }
                }

                val activeMode = router.resolveMode(preferOffline)
                val messages = remember {
                    val saved = store.loadMessages(patchEngine)
                    mutableStateListOf<ChatMessage>().apply {
                        if (saved.isNotEmpty()) {
                            addAll(saved)
                        } else {
                            add(
                                ChatMessage(
                                    id = "welcome",
                                    isUser = false,
                                    text = "Welcome to Luna AI Builder. Describe the app you want and Luna will build the APK directly on your phone.",
                                    modeUsed = activeMode
                                )
                            )
                        }
                    }
                }

                suspend fun compileCurrentWorkspace(replyIdx: Int? = null) {
                    isBuildingApk = true
                    banner = "Compiling APK on your phone..."
                    val latestFiles = patchEngine.listProjectFiles()
                    files = latestFiles
                    apkBuilder.buildApkLocallyOnPhone(latestFiles)
                        .onSuccess {
                            lastCompileError = null
                            hasBuiltApk = true
                            banner = "APK built successfully! Tap Install APK or Save."
                            if (replyIdx != null && replyIdx in messages.indices) {
                                messages[replyIdx] = messages[replyIdx].copy(
                                    text = "Your app APK is built and ready! Tap Install APK or Save above."
                                )
                                store.saveMessages(messages)
                            }
                        }
                        .onFailure { err ->
                            lastCompileError = err.message
                            banner = "Compile error: ${err.message?.take(180)}"
                            if (replyIdx != null && replyIdx in messages.indices) {
                                messages[replyIdx] = messages[replyIdx].copy(
                                    text = "Code generated, but compile hit an error:\n${err.message?.take(500)}\n\nSend \"fix compile error\" to let Luna repair it."
                                )
                                store.saveMessages(messages)
                            }
                        }
                    isBuildingApk = false
                }

                LunaBuilderScreen(
                    messages = messages,
                    projectFiles = files,
                    activeMode = activeMode,
                    preferOffline = preferOffline,
                    isStreaming = isStreaming,
                    isBuildingApk = isBuildingApk,
                    hasBuiltApk = hasBuiltApk,
                    offlineModelInstalled = offlineModelInstalled,
                    downloadProgress = downloadProgress,
                    statusBanner = banner,
                    onToggleOffline = { next ->
                        preferOffline = next
                        store.savePreferOffline(next)
                    },
                    onClearChat = {
                        store.clearMessages()
                        lastCompileError = null
                        messages.clear()
                        messages.add(
                            ChatMessage(
                                id = UUID.randomUUID().toString(),
                                isUser = false,
                                text = "Chat cleared. Ready for your next app!",
                                modeUsed = router.resolveMode(preferOffline)
                            )
                        )
                        store.saveMessages(messages)
                    },
                    onStopGenerating = {
                        router.cancelCurrentGeneration()
                    },
                    onNavigateBackToBackground = {
                        moveTaskToBack(true)
                    },
                    onBuildApk = {
                        lifecycleScope.launch {
                            compileCurrentWorkspace()
                        }
                    },
                    onInstallApk = {
                        apkBuilder.launchSystemApkInstaller()
                            .onFailure { banner = it.message }
                    },
                    onDownloadApk = {
                        apkSaver.launch("luna-generated-app.apk")
                    },
                    onExportProjectZip = {
                        zipExporter.launch("luna-project.zip")
                    },
                    onDownloadOfflineModel = {
                        lifecycleScope.launch {
                            downloadProgress = 0
                            banner = "Downloading Qwen2.5-Coder 1.5B (Apache 2.0) for offline mode..."
                            router.downloadOfflineModel()
                                .catch { err ->
                                    downloadProgress = null
                                    banner = "Download error: ${err.message}"
                                }
                                .collect { pct ->
                                    downloadProgress = pct
                                    banner = "Downloading offline model: $pct%"
                                    if (pct == 100) {
                                        downloadProgress = null
                                        offlineModelInstalled = router.hasOfflineModel()
                                        preferOffline = true
                                        store.savePreferOffline(true)
                                        banner = "Offline model installed! Ready to code offline."
                                    }
                                }
                        }
                    },
                    onImportOfflineModel = {
                        filePicker.launch(arrayOf("*/*"))
                    },
                    onSendMessage = { prompt ->
                        val modeNow = router.resolveMode(preferOffline)
                        patchEngine.applyPromptMetadata(prompt)
                        files = patchEngine.listProjectFiles()

                        val effectivePrompt = if (prompt.lowercase().contains("fix") && lastCompileError != null) {
                            "Fix this Java compile error in MainActivity.java:\n${lastCompileError!!.take(700)}\n\nUser request: $prompt"
                        } else {
                            prompt
                        }

                        messages.add(ChatMessage(UUID.randomUUID().toString(), true, prompt, modeNow))
                        val replyId = UUID.randomUUID().toString()
                        messages.add(ChatMessage(replyId, false, "Thinking...", modeNow))
                        store.saveMessages(messages)
                        isStreaming = true
                        banner = null

                        lifecycleScope.launch {
                            val acc = StringBuilder()
                            router.streamChat(conversationId, effectivePrompt, files, messages, modeNow)
                                .collect { event ->
                                    val idx = messages.indexOfFirst { it.id == replyId }
                                    if (idx == -1) return@collect
                                    when (event) {
                                        is LunaStreamEvent.Token -> {
                                            if (event.text.startsWith("Generating app code")) {
                                                messages[idx] = messages[idx].copy(text = event.text)
                                            } else {
                                                acc.append(event.text)
                                                messages[idx] = messages[idx].copy(text = acc.toString())
                                            }
                                        }
                                        is LunaStreamEvent.Completed -> {
                                            val patches = patchEngine.parsePatches(event.fullText)
                                            isStreaming = false
                                            if (patches.isNotEmpty()) {
                                                val applyRes = patchEngine.applyPatchesSafely(patches)
                                                if (applyRes.isSuccess) {
                                                    files = patchEngine.listProjectFiles()
                                                    messages[idx] = messages[idx].copy(
                                                        text = "Code generated & applied! Compiling APK...",
                                                        proposedPatches = patches,
                                                        patchesApplied = true
                                                    )
                                                    store.saveMessages(messages)
                                                    compileCurrentWorkspace(idx)
                                                    return@collect
                                                }
                                            }
                                            messages[idx] = messages[idx].copy(
                                                text = event.fullText,
                                                proposedPatches = patches
                                            )
                                            store.saveMessages(messages)
                                        }
                                        is LunaStreamEvent.Error -> {
                                            messages[idx] = messages[idx].copy(text = event.message)
                                            store.saveMessages(messages)
                                            isStreaming = false
                                        }
                                    }
                                }
                        }
                    },
                    onApplyPatches = { msgId, patches ->
                        val res = patchEngine.applyPatchesSafely(patches)
                        res.onSuccess { msg ->
                            banner = msg
                            files = patchEngine.listProjectFiles()
                            val idx = messages.indexOfFirst { it.id == msgId }
                            if (idx != -1) {
                                messages[idx] = messages[idx].copy(patchesApplied = true)
                                store.saveMessages(messages)
                            }
                        }.onFailure { err ->
                            banner = "Patch rejected: ${err.message}"
                        }
                    }
                )
            }
        }
    }
}
EOF

echo "AndroidX sanitizer, SDK prefill, and compile error context ready!"
