#!/usr/bin/env bash
set -e

# 1. Increase token limit to 1024 in luna_jni.cpp so replies never cut off early
sed -i 's/const int max_new_tokens = 256;/const int max_new_tokens = 1024;/g' android-app/app/src/main/cpp/luna_jni.cpp
sed -i 's/cparams.n_ctx = std::max(1024, n_prompt + max_new_tokens + 64);/cparams.n_ctx = std::max(2048, n_prompt + max_new_tokens + 64);/g' android-app/app/src/main/cpp/luna_jni.cpp

# 2. Update LunaEngines.kt system prompt so it outputs real patches instead of tutorials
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
            "build", "app", "project", "kotlin", "main", "ui", "screen", "add", "apk", "make"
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
        val mainActivity = projectFiles.firstOrNull { it.path.endsWith("MainActivity.kt") }
        val manifest = projectFiles.firstOrNull { it.path.endsWith("AndroidManifest.xml") }

        val contextSection = if (buildMode && mainActivity != null) {
            buildString {
                append("Workspace files you will update:\n")
                append("FILE: ${mainActivity.path}\n${mainActivity.content.take(900)}\n")
                if (manifest != null) {
                    append("FILE: ${manifest.path}\n${manifest.content.take(400)}\n")
                }
                append("\n")
            }
        } else ""

        // Keep last 2 turns only so offline prompt evaluation stays fast
        val pastTurns = history
            .dropLast(2)
            .filter { it.id != "welcome" && it.text.isNotBlank() }
            .takeLast(2)

        val chatMlPrompt = buildString {
            append("<|im_start|>system\n")
            if (buildMode) {
                append("You are LUNA AI, an Android Jetpack Compose app generator inside Luna AI Builder. ")
                append("NEVER write step-by-step terminal or Android Studio instructions. ")
                append("ALWAYS output file blocks using <<<CREATE path=\"...\">>> so Luna applies them to the project automatically. ")
                append("Update app/src/main/java/com/luna/generated/MainActivity.kt (package com.luna.generated) with complete, compilable Jetpack Compose code:\n")
                append("<<<CREATE path=\"app/src/main/java/com/luna/generated/MainActivity.kt\"\n")
                append("package com.luna.generated\n...full Kotlin file...\n>>>")
            } else {
                append("You are LUNA AI, an integrated software assistant. Be clear and concise.")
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

# 3. Auto-apply valid patches in MainActivity.kt and hide raw code blocks when applied
sed -i 's/val patches = patchEngine.parsePatches(event.fullText)/val patches = patchEngine.parsePatches(event.fullText); var autoApplied = false; var displayText = event.fullText; if (patches.isNotEmpty()) { val applyRes = patchEngine.applyPatchesSafely(patches); if (applyRes.isSuccess) { autoApplied = true; files = patchEngine.listProjectFiles(); val touched = patches.joinToString { when(it) { is CodePatch.Create -> it.path; is CodePatch.Modify -> it.path } }; displayText = "App updated automatically!\\nFiles updated: " + touched + "\\n\\nTap Build APK (if server connected) or Export ZIP to compile." } }/' android-app/app/src/main/java/com/luna/aibuilder/MainActivity.kt
sed -i 's/text = event.fullText,/text = displayText,/' android-app/app/src/main/java/com/luna/aibuilder/MainActivity.kt
sed -i 's/proposedPatches = patches/proposedPatches = patches, patchesApplied = autoApplied/' android-app/app/src/main/java/com/luna/aibuilder/MainActivity.kt

echo "Auto-apply + 1024 token limit + fast context applied!"
