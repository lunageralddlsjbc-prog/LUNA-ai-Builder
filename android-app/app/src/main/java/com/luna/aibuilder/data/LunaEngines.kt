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
    external fun unloadModel()
    external fun initModel(modelPath: String): Boolean
    external fun cancelInference()
    external fun streamOffline(prompt: String, maxTokens: Int, minCtx: Int, callback: NativeTokenCallback)
}

class LunaEngineRouter(private val context: Context) {

    companion object {
        const val MODEL_1_5B_URL =
            "https://huggingface.co/Qwen/Qwen2.5-Coder-1.5B-Instruct-GGUF/resolve/main/qwen2.5-coder-1.5b-instruct-q4_k_m.gguf"
        const val MODEL_3B_URL =
            "https://huggingface.co/Qwen/Qwen2.5-Coder-3B-Instruct-GGUF/resolve/main/qwen2.5-coder-3b-instruct-q4_k_m.gguf"
    }

    private val prefs = context.getSharedPreferences("luna_prefs", Context.MODE_PRIVATE)

    private val client = OkHttpClient.Builder()
        .readTimeout(120, TimeUnit.SECONDS)
        .connectTimeout(15, TimeUnit.SECONDS)
        .build()

    private val downloadClient = OkHttpClient.Builder()
        .readTimeout(15, TimeUnit.MINUTES)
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

    fun warmupOfflineModelIfPresent(): Boolean {
        return if (hasOfflineModel()) LunaLocalNativeBridge.initModel(localModelFile.absolutePath) else false
    }

    fun getInstalledModelLabel(): String {
        if (!hasOfflineModel()) return "Not installed"
        val mb = localModelFile.length() / (1024L * 1024L)
        val saved = prefs.getString("offline_model_label", null)
        return saved ?: if (mb > 1400) "Qwen2.5-Coder 3B ($mb MB)" else "Qwen2.5-Coder 1.5B ($mb MB)"
    }

    fun isCloudConfigured(): Boolean = !BuildConfig.LUNA_CLOUD_BASE_URL.contains("example.com")

    fun resolveMode(preferOffline: Boolean): LunaExecutionMode {
        return if (preferOffline) LunaExecutionMode.OFFLINE else LunaExecutionMode.CLOUD
    }

    fun cancelCurrentGeneration() {
        LunaLocalNativeBridge.cancelInference()
    }

    suspend fun importLocalModelFromUri(uri: Uri): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            LunaLocalNativeBridge.unloadModel()
            localModelFile.parentFile?.mkdirs()
            val tmp = File(localModelFile.parentFile, "import.tmp")
            context.contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(tmp).use { output ->
                    input.copyTo(output, bufferSize = 65536)
                }
            } ?: error("Cannot open selected file.")
            if (localModelFile.exists()) localModelFile.delete()
            tmp.renameTo(localModelFile)
            val mb = localModelFile.length() / (1024 * 1024)
            prefs.edit().putString("offline_model_label", "Imported Local GGUF ($mb MB)").apply()
            LunaLocalNativeBridge.initModel(localModelFile.absolutePath)
            "Offline model imported & warmed up ($mb MB)."
        }
    }

    fun downloadOfflineModel(modelUrl: String, label: String): Flow<Int> = flow {
        LunaLocalNativeBridge.unloadModel()
        localModelFile.parentFile?.mkdirs()
        val tmp = File(localModelFile.parentFile, "luna-local-q4.gguf.part")
        val request = Request.Builder().url(modelUrl).build()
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
        val mb = localModelFile.length() / (1024 * 1024)
        prefs.edit().putString("offline_model_label", "$label ($mb MB)").apply()
        LunaLocalNativeBridge.initModel(localModelFile.absolutePath)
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
            """\b(code|file|fix|bug|error|edit|modify|create|build|app|project|java|main|ui|screen|add|apk|make|camera|calculator|design|button|improve)\b""",
            RegexOption.IGNORE_CASE
        ).containsMatchIn(prompt)
    }

    private fun sanitizeUserBuildPrompt(prompt: String): String {
        return prompt
            .replace(Regex("(?i)do\\s+not\\s+show\\s+code\\.?"), "")
            .replace(Regex("(?i)don't\\s+show\\s+code\\.?"), "")
            .replace(Regex("(?i)just\\s+build\\s+the\\s+apk\\.?"), "Implement this Android app cleanly in MainActivity.java.")
            .trim()
    }

    private fun formatNumberedLinesSafe(content: String, maxLines: Int = 75): String {
        val lines = content.lines()
        val shown = lines.take(maxLines).mapIndexed { i, l -> "${i + 1}: $l" }.joinToString("\n")
        return if (lines.size > maxLines) "$shown\n... (${lines.size - maxLines} more lines)" else shown
    }

    private fun runOfflineEngine(
        userMessage: String,
        projectFiles: List<ProjectFile>,
        history: List<ChatMessage>
    ): Flow<LunaStreamEvent> = flow {
        if (!hasOfflineModel()) {
            emit(
                LunaStreamEvent.Completed(
                    "No offline model installed yet. Tap (i) at top right to import your .gguf file."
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
        val manifest = projectFiles.firstOrNull { it.path.endsWith("AndroidManifest.xml") }
        val pkgName = manifest?.let {
            Regex("""package="([^"]+)"""").find(it.content)?.groupValues?.get(1)
        } ?: "com.luna.app.demo"
        val pkgPath = pkgName.replace('.', '/')

        val assistantPrefill = if (buildMode) {
            "<<<CREATE path=\"app/src/main/java/$pkgPath/MainActivity.java\"\n" +
            "package $pkgName;\n\n" +
            "import android.app.Activity;\n" +
            "import android.os.Bundle;\n" +
            "import android.view.*;\n" +
            "import android.widget.*;\n" +
            "import android.graphics.*;\n" +
            "import android.graphics.drawable.GradientDrawable;\n\n" +
            "public class MainActivity extends Activity {\n" +
            "    @Override\n" +
            "    protected void onCreate(Bundle savedInstanceState) {\n" +
            "        super.onCreate(savedInstanceState);\n" +
            "        LinearLayout root = new LinearLayout(this);\n" +
            "        root.setOrientation(LinearLayout.VERTICAL);\n" +
            "        root.setBackgroundColor(Color.BLACK);\n" +
            "        root.setFitsSystemWindows(true);\n" +
            "        LinearLayout topBar = new LinearLayout(this);\n" +
            "        topBar.setOrientation(LinearLayout.HORIZONTAL);\n" +
            "        topBar.setGravity(Gravity.CENTER_VERTICAL);\n" +
            "        topBar.setPadding(24, 16, 24, 16);\n" +
            "        FrameLayout centerArea = new FrameLayout(this);\n" +
            "        LinearLayout bottomBar = new LinearLayout(this);\n" +
            "        bottomBar.setOrientation(LinearLayout.VERTICAL);\n" +
            "        bottomBar.setGravity(Gravity.CENTER_HORIZONTAL);\n" +
            "        bottomBar.setPadding(24, 16, 24, 24);\n"
        } else {
            ""
        }

        val chatMlPrompt = buildString {
            append("<|im_start|>system\n")
            if (buildMode) {
                append("Complete MainActivity by adding views to topBar, centerArea, and bottomBar, then adding all three to root (centerArea with weight=1f) and calling setContentView(root). Use setSingleLine(true) on buttons. ")
                append("NEVER reference R.layout, R.id, or androidx. End cleanly with >>> on its own line.")
            } else {
                append("You are LUNA AI, an integrated assistant inside Luna AI Builder. Reply briefly and clearly.")
            }
            append("<|im_end|>\n")

            if (!buildMode && userMessage.length > 10) {
                history
                    .dropLast(2)
                    .filter { it.id != "welcome" && it.text.isNotBlank() && !it.text.startsWith("Build succeeded") }
                    .takeLast(2)
                    .forEach { msg ->
                        val role = if (msg.isUser) "user" else "assistant"
                        append("<|im_start|>").append(role).append("\n")
                        append(msg.text.lines().take(4).joinToString("\n")).append("<|im_end|>\n")
                    }
            }

            append("<|im_start|>user\n")
            if (buildMode && mainActivity != null &&
                (userMessage.lowercase().contains("fix") || userMessage.lowercase().contains("improve") || userMessage.lowercase().contains("add"))
            ) {
                append("Current MainActivity.java (complete lines):\n")
                append(formatNumberedLinesSafe(mainActivity.content, 75))
                append("\n\n")
            }
            append(cleanRequest).append("<|im_end|>\n")
            append("<|im_start|>assistant\n")
            append(assistantPrefill)
        }

        val maxTok = if (buildMode) 1800 else 256
        val minCtx = if (buildMode) 2560 else 1024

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
            LunaLocalNativeBridge.streamOffline(chatMlPrompt, maxTok, minCtx, cb)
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
        if (!isNetworkOnline()) {
            trySend(
                LunaStreamEvent.Error(
                    "No internet connection for LUNA ONLINE. Tap the top badge to switch to OFFLINE without losing your project."
                )
            )
            close()
            return@callbackFlow
        }
        if (!isCloudConfigured()) {
            trySend(
                LunaStreamEvent.Error(
                    "Luna Online server is not hosted yet. Switch the top badge to OFFLINE—your local model and on-phone compiler work with zero server needed."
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
                val msg = t?.localizedMessage ?: "Luna Online unreachable (HTTP ${response?.code})"
                trySend(LunaStreamEvent.Error("$msg — Tap badge to switch to OFFLINE without losing your project."))
                close()
            }
        }

        val eventSource = factory.newEventSource(request, listener)
        awaitClose { eventSource.cancel() }
    }
}
