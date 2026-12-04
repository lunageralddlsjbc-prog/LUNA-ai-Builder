#!/usr/bin/env bash
set -e

# 1. Add unloadModel() to luna_jni.cpp so switching 1.5B <-> 3B reloads weights immediately
cat << 'EOF' > android-app/app/src/main/cpp/luna_jni.cpp
#include <jni.h>
#include <string>
#include <vector>
#include <mutex>
#include <atomic>
#include <algorithm>
#include <thread>
#include <android/log.h>
#include "llama.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "LunaLocalEngine", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "LunaLocalEngine", __VA_ARGS__)

static std::mutex g_mutex;
static llama_model * g_model = nullptr;
static std::string g_loaded_path;
static std::atomic<bool> g_cancel{false};

extern "C" JNIEXPORT void JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_unloadModel(
        JNIEnv* /* env */, jobject /* this */) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_model != nullptr) {
        llama_model_free(g_model);
        g_model = nullptr;
        g_loaded_path.clear();
        LOGI("Unloaded previous local GGUF model.");
    }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_initModel(
        JNIEnv* env, jobject /* this */, jstring modelPath) {
    std::lock_guard<std::mutex> lock(g_mutex);
    const char* path = env->GetStringUTFChars(modelPath, nullptr);
    std::string pathStr(path);
    env->ReleaseStringUTFChars(modelPath, path);

    if (g_model != nullptr && g_loaded_path == pathStr) {
        return JNI_TRUE;
    }

    if (g_model != nullptr) {
        llama_model_free(g_model);
        g_model = nullptr;
        g_loaded_path.clear();
    }

    llama_backend_init();
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;

    g_model = llama_model_load_from_file(pathStr.c_str(), mparams);
    if (g_model == nullptr) {
        LOGE("Failed to load GGUF model: %s", pathStr.c_str());
        return JNI_FALSE;
    }

    g_loaded_path = pathStr;
    LOGI("Loaded local GGUF model: %s", pathStr.c_str());
    return JNI_TRUE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_cancelInference(
        JNIEnv* /* env */, jobject /* this */) {
    g_cancel.store(true);
}

extern "C" JNIEXPORT void JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_streamOffline(
        JNIEnv* env, jobject /* this */, jstring prompt, jobject callback) {
    std::lock_guard<std::mutex> lock(g_mutex);
    g_cancel.store(false);

    jclass cbClass = env->GetObjectClass(callback);
    jmethodID onTokenMethod = env->GetMethodID(cbClass, "onTokenBytes", "([B)V");
    jmethodID onErrorMethod = env->GetMethodID(cbClass, "onError", "(Ljava/lang/String;)V");

    auto sendBytes = [&](const char* data, size_t len) {
        if (len == 0) return;
        jbyteArray arr = env->NewByteArray((jsize)len);
        if (arr != nullptr) {
            env->SetByteArrayRegion(arr, 0, (jsize)len, reinterpret_cast<const jbyte*>(data));
            env->CallVoidMethod(callback, onTokenMethod, arr);
            env->DeleteLocalRef(arr);
        }
    };

    auto sendError = [&](const char* msg) {
        jstring jmsg = env->NewStringUTF(msg);
        env->CallVoidMethod(callback, onErrorMethod, jmsg);
        env->DeleteLocalRef(jmsg);
    };

    if (g_model == nullptr) {
        sendError("Local model is not loaded.");
        return;
    }

    const char* rawPrompt = env->GetStringUTFChars(prompt, nullptr);
    std::string promptStr(rawPrompt);
    env->ReleaseStringUTFChars(prompt, rawPrompt);

    const llama_vocab* vocab = llama_model_get_vocab(g_model);
    const int n_prompt = -llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), nullptr, 0, true, true);
    if (n_prompt <= 0) {
        sendError("Failed to tokenize prompt.");
        return;
    }

    std::vector<llama_token> prompt_tokens(n_prompt);
    if (llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), prompt_tokens.data(), (int32_t)prompt_tokens.size(), true, true) < 0) {
        sendError("Tokenization error.");
        return;
    }

    unsigned int hw_threads = std::thread::hardware_concurrency();
    int threads = (int)std::clamp(hw_threads == 0 ? 4u : hw_threads / 2, 2u, 6u);

    const int max_new_tokens = 1800;
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = std::max(3072, n_prompt + max_new_tokens + 64);
    cparams.n_batch = std::max(256, n_prompt);
    cparams.n_threads = threads;
    cparams.n_threads_batch = threads;

    llama_context* ctx = llama_init_from_model(g_model, cparams);
    if (ctx == nullptr) {
        sendError("Not enough RAM to create inference context. Try the 1.5B model in settings.");
        return;
    }

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler* smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.25f));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.95f, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));

    llama_batch batch = llama_batch_get_one(prompt_tokens.data(), (int32_t)prompt_tokens.size());
    if (llama_decode(ctx, batch) != 0) {
        llama_sampler_free(smpl);
        llama_free(ctx);
        sendError("Failed during prompt evaluation.");
        return;
    }

    for (int i = 0; i < max_new_tokens; ++i) {
        if (g_cancel.load()) break;

        llama_token tok = llama_sampler_sample(smpl, ctx, -1);
        if (llama_vocab_is_eog(vocab, tok)) break;

        char buf[256];
        int n = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, true);
        if (n > 0) {
            sendBytes(buf, (size_t)n);
        }

        batch = llama_batch_get_one(&tok, 1);
        if (llama_decode(ctx, batch) != 0) break;
    }

    llama_sampler_free(smpl);
    llama_free(ctx);
}
EOF

# 2. Update LunaEngines.kt with 1.5B + 3B model URLs, unloadModel(), and active model label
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
    external fun unloadModel()
    external fun initModel(modelPath: String): Boolean
    external fun cancelInference()
    external fun streamOffline(prompt: String, callback: NativeTokenCallback)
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
            prefs.edit().putString("offline_model_label", "Custom Local GGUF ($mb MB)").apply()
            "Offline model imported ($mb MB)."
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
                    "No offline model installed yet. Tap (i) at top right to download 1.5B or 3B Coder."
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
            "public class MainActivity extends Activity {\n" +
            "    @Override\n" +
            "    protected void onCreate(Bundle savedInstanceState) {\n" +
            "        super.onCreate(savedInstanceState);\n" +
            "        FrameLayout root = new FrameLayout(this);\n" +
            "        root.setBackgroundColor(Color.BLACK);\n"
        } else {
            ""
        }

        val chatMlPrompt = buildString {
            append("<|im_start|>system\n")
            if (buildMode) {
                append("Complete MainActivity extending android.app.Activity using ONLY standard Android SDK Views created in Java. ")
                append("NEVER reference R.layout, R.id, or androidx. End cleanly with >>> on its own line.")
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
                        append(msg.text.lines().take(8).joinToString("\n")).append("<|im_end|>\n")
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
                    "Luna Online server is not hosted yet. Switch the top badge to OFFLINE—your 1.5B/3B local models and on-phone compiler work with zero server needed."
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
EOF

# 3. Update LunaScreen.kt: single-line chip + 3B & 1.5B download buttons + active model label
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt
package com.luna.aibuilder.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Build
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Code
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.InstallMobile
import androidx.compose.material.icons.filled.PhoneAndroid
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.luna.aibuilder.data.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LunaBuilderScreen(
    messages: List<ChatMessage>,
    projectFiles: List<ProjectFile>,
    backups: List<BackupSnapshot>,
    repairHistory: List<RepairRecord>,
    lastBuiltApk: BuiltApkInfo?,
    currentBuildStage: String?,
    activeMode: LunaExecutionMode,
    preferOffline: Boolean,
    releaseBuildMode: Boolean,
    isStreaming: Boolean,
    isBuildingApk: Boolean,
    hasBuiltApk: Boolean,
    offlineModelLabel: String,
    downloadProgress: Int?,
    statusBanner: String?,
    onToggleOffline: (Boolean) -> Unit,
    onToggleReleaseBuild: (Boolean) -> Unit,
    onSendMessage: (String) -> Unit,
    onStopGenerating: () -> Unit,
    onClearChat: () -> Unit,
    onApplyPatches: (String, List<CodePatch>) -> Unit,
    onSaveEditedFile: (String, String) -> Unit,
    onRestoreBackup: (String) -> Unit,
    onBuildApk: () -> Unit,
    onInstallApk: () -> Unit,
    onDownloadApk: () -> Unit,
    onExportProjectZip: () -> Unit,
    onDownload15BModel: () -> Unit,
    onDownload3BModel: () -> Unit,
    onImportOfflineModel: () -> Unit,
    onNavigateBackToBackground: () -> Unit
) {
    var input by remember { mutableStateOf("") }
    var selectedTab by remember { mutableIntStateOf(0) }
    var showAboutDialog by remember { mutableStateOf(false) }
    var showBackupDialog by remember { mutableStateOf(false) }
    var editingFile by remember { mutableStateOf<ProjectFile?>(null) }
    var editorText by remember { mutableStateOf("") }
    val listState = rememberLazyListState()

    LaunchedEffect(messages.size, messages.lastOrNull()?.text?.length) {
        if (messages.isNotEmpty()) {
            listState.animateScrollToItem(messages.lastIndex)
        }
    }

    BackHandler {
        when {
            editingFile != null -> editingFile = null
            showBackupDialog -> showBackupDialog = false
            showAboutDialog -> showAboutDialog = false
            selectedTab == 1 -> selectedTab = 0
            else -> onNavigateBackToBackground()
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("LUNA", fontWeight = FontWeight.Bold)
                        Spacer(Modifier.width(8.dp))
                        AssistChip(
                            onClick = { onToggleOffline(!preferOffline) },
                            label = {
                                Text(
                                    text = if (activeMode == LunaExecutionMode.CLOUD) "ONLINE" else "OFFLINE",
                                    fontSize = 11.sp,
                                    maxLines = 1,
                                    softWrap = false
                                )
                            },
                            leadingIcon = {
                                Icon(
                                    imageVector = if (activeMode == LunaExecutionMode.CLOUD)
                                        Icons.Default.Cloud else Icons.Default.PhoneAndroid,
                                    contentDescription = null,
                                    modifier = Modifier.size(16.dp)
                                )
                            }
                        )
                    }
                },
                actions = {
                    IconButton(onClick = { showBackupDialog = true }) {
                        Icon(Icons.Default.History, contentDescription = "Backups & Repairs")
                    }
                    IconButton(onClick = onClearChat) {
                        Icon(Icons.Default.DeleteOutline, contentDescription = "Clear Chat")
                    }
                    IconButton(onClick = { selectedTab = if (selectedTab == 0) 1 else 0 }) {
                        Icon(Icons.Default.Code, contentDescription = "Code Editor & Files")
                    }
                    IconButton(onClick = { showAboutDialog = true }) {
                        Icon(Icons.Default.Info, contentDescription = "Engine & Models")
                    }
                }
            )
        }
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
        ) {
            Surface(tonalElevation = 2.dp) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 10.dp, vertical = 6.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Button(
                        onClick = onBuildApk,
                        enabled = !isBuildingApk && !isStreaming,
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)
                    ) {
                        Icon(Icons.Default.Build, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text(
                            if (isBuildingApk) "Building..."
                            else if (releaseBuildMode) "Build Release" else "Build APK",
                            fontSize = 12.sp
                        )
                    }

                    if (hasBuiltApk) {
                        Button(
                            onClick = onInstallApk,
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)
                        ) {
                            Icon(Icons.Default.InstallMobile, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Install APK", fontSize = 12.sp)
                        }
                        OutlinedButton(
                            onClick = onDownloadApk,
                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp)
                        ) {
                            Icon(Icons.Default.Download, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Save", fontSize = 12.sp)
                        }
                    } else {
                        OutlinedButton(
                            onClick = onExportProjectZip,
                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp)
                        ) {
                            Icon(Icons.Default.Download, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Export ZIP", fontSize = 12.sp)
                        }
                    }
                }
            }

            if (isBuildingApk) {
                LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                if (currentBuildStage != null) {
                    Text(
                        text = currentBuildStage,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
                        fontSize = 11.sp,
                        color = MaterialTheme.colorScheme.primary
                    )
                }
            }

            if (statusBanner != null) {
                Surface(color = MaterialTheme.colorScheme.secondaryContainer) {
                    Text(
                        text = statusBanner,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 6.dp),
                        fontSize = 12.sp
                    )
                }
            }

            if (lastBuiltApk != null && !isBuildingApk) {
                Surface(tonalElevation = 1.dp) {
                    Text(
                        text = "${lastBuiltApk.buildModeLabel} • ${lastBuiltApk.sizeBytes / 1024} KB • " +
                               "Verified: ${lastBuiltApk.signatureVerified} • ${lastBuiltApk.totalDurationMs / 1000.0}s",
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 4.dp),
                        fontSize = 10.sp,
                        color = Color(0xFFB7A6FF)
                    )
                }
            }

            if (downloadProgress != null) {
                LinearProgressIndicator(
                    progress = { downloadProgress / 100f },
                    modifier = Modifier.fillMaxWidth()
                )
            }

            if (selectedTab == 0) {
                LazyColumn(
                    state = listState,
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .padding(horizontal = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                    contentPadding = PaddingValues(vertical = 12.dp)
                ) {
                    items(messages, key = { it.id }) { msg ->
                        MessageBubble(
                            message = msg,
                            onApply = { onApplyPatches(msg.id, msg.proposedPatches) },
                            onBuildApk = onBuildApk
                        )
                    }
                }

                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    OutlinedTextField(
                        value = input,
                        onValueChange = { input = it },
                        modifier = Modifier.weight(1f),
                        placeholder = { Text("Tell Luna what app to create or edit...") },
                        maxLines = 4
                    )
                    Spacer(Modifier.width(8.dp))
                    if (isStreaming) {
                        FilledIconButton(
                            onClick = onStopGenerating,
                            colors = IconButtonDefaults.filledIconButtonColors(
                                containerColor = MaterialTheme.colorScheme.error
                            )
                        ) {
                            Icon(Icons.Default.Stop, contentDescription = "Stop")
                        }
                    } else {
                        FilledIconButton(
                            onClick = {
                                if (input.isNotBlank()) {
                                    onSendMessage(input.trim())
                                    input = ""
                                }
                            },
                            enabled = input.isNotBlank()
                        ) {
                            Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                        }
                    }
                }
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    item {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                "Code Editor (${projectFiles.size} files)",
                                style = MaterialTheme.typography.titleMedium
                            )
                            TextButton(onClick = onExportProjectZip) {
                                Text("Export ZIP")
                            }
                        }
                    }
                    items(projectFiles, key = { it.path }) { file ->
                        Card(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    editingFile = file
                                    editorText = file.content
                                }
                        ) {
                            Column(Modifier.padding(12.dp)) {
                                Text(file.path, fontWeight = FontWeight.SemiBold)
                                Text(
                                    file.content.take(120).replace("\n", " "),
                                    fontSize = 12.sp,
                                    fontFamily = FontFamily.Monospace,
                                    color = Color.Gray
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    if (editingFile != null) {
        AlertDialog(
            onDismissRequest = { editingFile = null },
            title = { Text("Edit: ${editingFile!!.path}", fontSize = 14.sp) },
            text = {
                OutlinedTextField(
                    value = editorText,
                    onValueChange = { editorText = it },
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 240.dp, max = 380.dp),
                    textStyle = LocalTextStyle.current.copy(
                        fontFamily = FontFamily.Monospace,
                        fontSize = 11.sp
                    )
                )
            },
            confirmButton = {
                Button(onClick = {
                    val path = editingFile!!.path
                    editingFile = null
                    onSaveEditedFile(path, editorText)
                }) { Text("Save") }
            },
            dismissButton = {
                TextButton(onClick = { editingFile = null }) { Text("Cancel") }
            }
        )
    }

    if (showBackupDialog) {
        AlertDialog(
            onDismissRequest = { showBackupDialog = false },
            title = { Text("Backups & Repair History") },
            text = {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 360.dp)
                        .verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Text("Recent Repairs (${repairHistory.size})", fontWeight = FontWeight.Bold, fontSize = 13.sp)
                    if (repairHistory.isEmpty()) {
                        Text("No repair attempts recorded in this session.", fontSize = 12.sp, color = Color.Gray)
                    } else {
                        repairHistory.takeLast(5).forEach { rec ->
                            Text(
                                "• Try #${rec.attempt}: ${rec.errorSummary.take(80)} " +
                                "[${if (rec.succeeded) "Fixed" else "Failed"}]",
                                fontSize = 11.sp
                            )
                        }
                    }
                    HorizontalDivider()
                    Text("Automatic Backups (${backups.size})", fontWeight = FontWeight.Bold, fontSize = 13.sp)
                    if (backups.isEmpty()) {
                        Text("Backups are created automatically before edits.", fontSize = 12.sp, color = Color.Gray)
                    } else {
                        backups.forEach { snap ->
                            OutlinedButton(
                                onClick = {
                                    showBackupDialog = false
                                    onRestoreBackup(snap.id)
                                },
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Text("Restore: ${snap.label} (${snap.fileCount} files)", fontSize = 11.sp)
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showBackupDialog = false }) { Text("Close") }
            }
        )
    }

    if (showAboutDialog) {
        AlertDialog(
            onDismissRequest = { showAboutDialog = false },
            title = { Text("Luna AI Engine & Offline Models") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        "• First-party integrated intelligence (no external AI accounts or API keys).\n" +
                        "• Upgrade to 3B for stronger Android coding quality on 6GB+ RAM phones.",
                        fontSize = 12.sp
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text("Release APK Signing (V2+V3)", fontSize = 13.sp)
                        Switch(
                            checked = releaseBuildMode,
                            onCheckedChange = onToggleReleaseBuild
                        )
                    }
                    Text(
                        text = "Active Model: $offlineModelLabel",
                        fontWeight = FontWeight.Bold,
                        fontSize = 13.sp
                    )
                    Button(
                        onClick = {
                            showAboutDialog = false
                            onDownload3BModel()
                        },
                        enabled = downloadProgress == null,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text("Download Smarter 3B Coder (~1.93 GB)")
                    }
                    OutlinedButton(
                        onClick = {
                            showAboutDialog = false
                            onDownload15BModel()
                        },
                        enabled = downloadProgress == null,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text("Download Fast 1.5B Coder (~986 MB)")
                    }
                    OutlinedButton(
                        onClick = {
                            showAboutDialog = false
                            onImportOfflineModel()
                        },
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text("Import .gguf File from Phone")
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showAboutDialog = false }) { Text("Close") }
            }
        )
    }
}

@Composable
private fun MessageBubble(
    message: ChatMessage,
    onApply: () -> Unit,
    onBuildApk: () -> Unit
) {
    var showTechDetails by remember { mutableStateOf(false) }
    val bg = if (message.isUser) MaterialTheme.colorScheme.primaryContainer
    else MaterialTheme.colorScheme.surfaceVariant

    Column(
        modifier = Modifier.fillMaxWidth(),
        horizontalAlignment = if (message.isUser) Alignment.End else Alignment.Start
    ) {
        Box(
            modifier = Modifier
                .widthIn(max = 330.dp)
                .background(bg, RoundedCornerShape(14.dp))
                .padding(12.dp)
        ) {
            Column {
                Text(
                    text = if (message.isUser) "You" else "Luna AI • ${message.modeUsed.badge}",
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold
                )
                Spacer(Modifier.height(4.dp))
                Text(message.text, fontSize = 14.sp)

                if (message.technicalLog != null) {
                    Spacer(Modifier.height(6.dp))
                    TextButton(
                        onClick = { showTechDetails = !showTechDetails },
                        contentPadding = PaddingValues(0.dp)
                    ) {
                        Text(
                            if (showTechDetails) "Hide Technical Details" else "Show Technical Details",
                            fontSize = 11.sp
                        )
                    }
                    if (showTechDetails) {
                        Text(
                            text = message.technicalLog,
                            fontSize = 10.sp,
                            fontFamily = FontFamily.Monospace,
                            color = Color(0xFFCCCCCC)
                        )
                    }
                }

                if (message.proposedPatches.isNotEmpty()) {
                    Spacer(Modifier.height(8.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            onClick = onApply,
                            enabled = !message.patchesApplied
                        ) {
                            Text(
                                if (message.patchesApplied) "Applied"
                                else "Apply (${message.proposedPatches.size})"
                            )
                        }
                        if (message.patchesApplied) {
                            OutlinedButton(onClick = onBuildApk) {
                                Text("Build APK")
                            }
                        }
                    }
                }
            }
        }
    }
}
EOF

# 4. Update MainActivity.kt to wire 3B & 1.5B downloads and active model label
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

    private lateinit var workspaceDir: File
    private lateinit var backupManager: ProjectBackupManager
    private lateinit var preBuildInspector: PreBuildInspector
    private lateinit var patchEngine: ProjectPatchEngine
    private lateinit var router: LunaEngineRouter
    private lateinit var store: ConversationStore
    private lateinit var apkBuilder: ApkBuilderClient

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        workspaceDir = File(filesDir, "luna_workspace")
        backupManager = ProjectBackupManager(workspaceDir, File(filesDir, "luna_backups"))
        preBuildInspector = PreBuildInspector(workspaceDir)
        patchEngine = ProjectPatchEngine(workspaceDir, backupManager)
        patchEngine.seedSampleProjectIfEmpty()
        router = LunaEngineRouter(applicationContext)
        store = ConversationStore(applicationContext)
        apkBuilder = ApkBuilderClient(applicationContext)

        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                var preferOffline by remember {
                    mutableStateOf(store.loadPreferOffline(defaultValue = true))
                }
                var releaseBuildMode by remember { mutableStateOf(false) }
                var files by remember { mutableStateOf(patchEngine.listProjectFiles()) }
                var backups by remember { mutableStateOf(backupManager.listSnapshots()) }
                val repairHistory = remember { mutableStateListOf<RepairRecord>() }
                var lastBuiltApk by remember { mutableStateOf<BuiltApkInfo?>(null) }
                var currentBuildStage by remember { mutableStateOf<String?>(null) }
                var isStreaming by remember { mutableStateOf(false) }
                var isBuildingApk by remember { mutableStateOf(false) }
                var userStopped by remember { mutableStateOf(false) }
                var hasBuiltApk by remember { mutableStateOf(apkBuilder.hasBuiltApk()) }
                var offlineModelLabel by remember { mutableStateOf(router.getInstalledModelLabel()) }
                var downloadProgress by remember { mutableStateOf<Int?>(null) }
                var banner by remember { mutableStateOf<String?>(null) }
                val conversationId = remember { UUID.randomUUID().toString() }

                val filePicker = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.OpenDocument()
                ) { uri ->
                    if (uri != null) {
                        lifecycleScope.launch {
                            banner = "Importing local .gguf model..."
                            router.importLocalModelFromUri(uri)
                                .onSuccess {
                                    offlineModelLabel = router.getInstalledModelLabel()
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
                                    text = "Welcome to Luna AI Builder. Describe any app—Luna inspects resources, auto-repairs errors, verifies signatures, and builds installable APKs directly on your phone.",
                                    modeUsed = activeMode
                                )
                            )
                        }
                    }
                }

                fun startModelDownload(url: String, label: String) {
                    lifecycleScope.launch {
                        downloadProgress = 0
                        banner = "Downloading $label..."
                        router.downloadOfflineModel(url, label)
                            .catch { err ->
                                downloadProgress = null
                                banner = "Download error: ${err.message}"
                            }
                            .collect { pct ->
                                downloadProgress = pct
                                banner = "Downloading $label: $pct%"
                                if (pct == 100) {
                                    downloadProgress = null
                                    offlineModelLabel = router.getInstalledModelLabel()
                                    preferOffline = true
                                    store.savePreferOffline(true)
                                    banner = "$offlineModelLabel installed & ready!"
                                }
                            }
                    }
                }

                suspend fun runSmartBuildAndRepair(
                    initialPrompt: String?,
                    replyIdx: Int,
                    modeNow: LunaExecutionMode
                ) {
                    var currentPrompt = initialPrompt
                    val seenErrorSignatures = mutableSetOf<String>()
                    userStopped = false

                    for (attempt in 0..5) {
                        if (userStopped) {
                            messages[replyIdx] = messages[replyIdx].copy(text = "(Stopped by user)")
                            store.saveMessages(messages)
                            return
                        }

                        if (currentPrompt != null) {
                            isStreaming = true
                            val acc = StringBuilder()
                            var completedText: String? = null
                            var streamError: String? = null

                            router.streamChat(conversationId, currentPrompt, files, messages, modeNow)
                                .collect { event ->
                                    when (event) {
                                        is LunaStreamEvent.Token -> {
                                            if (event.text.startsWith("Generating app code")) {
                                                val prefix = if (attempt == 0) "Creating app..."
                                                else "Repairing error (try $attempt)..."
                                                messages[replyIdx] = messages[replyIdx].copy(
                                                    text = "$prefix ${event.text.substringAfter("... ", "")}"
                                                )
                                            } else {
                                                acc.append(event.text)
                                                messages[replyIdx] = messages[replyIdx].copy(text = acc.toString())
                                            }
                                        }
                                        is LunaStreamEvent.Completed -> completedText = event.fullText
                                        is LunaStreamEvent.Error -> streamError = event.message
                                    }
                                }
                            isStreaming = false

                            if (userStopped) {
                                messages[replyIdx] = messages[replyIdx].copy(text = "(Stopped by user)")
                                store.saveMessages(messages)
                                return
                            }

                            if (streamError != null) {
                                messages[replyIdx] = messages[replyIdx].copy(text = streamError!!)
                                store.saveMessages(messages)
                                return
                            }

                            val fullText = completedText ?: ""
                            val patches = patchEngine.parsePatches(fullText)
                            if (patches.isEmpty()) {
                                messages[replyIdx] = messages[replyIdx].copy(text = fullText)
                                store.saveMessages(messages)
                                return
                            }

                            val applyRes = patchEngine.applyPatchesSafely(
                                patches,
                                snapshotReason = if (attempt == 0) "Before Build" else "Repair #$attempt"
                            )
                            if (applyRes.isFailure) {
                                messages[replyIdx] = messages[replyIdx].copy(
                                    text = "Patch rejected: ${applyRes.exceptionOrNull()?.message}",
                                    proposedPatches = patches
                                )
                                store.saveMessages(messages)
                                return
                            }
                            files = patchEngine.listProjectFiles()
                            backups = backupManager.listSnapshots()
                            messages[replyIdx] = messages[replyIdx].copy(
                                proposedPatches = patches,
                                patchesApplied = true
                            )
                        }

                        currentBuildStage = "Pre-build Inspection: checking resources & syntax..."
                        val preReport = preBuildInspector.inspectAndAutoPrepare()
                        files = patchEngine.listProjectFiles()

                        if (preReport.autoFixedItems.isNotEmpty()) {
                            banner = preReport.autoFixedItems.joinToString(" • ")
                        }

                        var rawBuildError: String? = null
                        if (!preReport.passed) {
                            rawBuildError = "Pre-build check found issues:\n" + preReport.blockingIssues.joinToString("\n")
                        } else {
                            isBuildingApk = true
                            messages[replyIdx] = messages[replyIdx].copy(
                                text = if (attempt == 0) "Pre-build passed! Compiling APK..."
                                else "Repair #$attempt applied! Re-compiling APK..."
                            )
                            store.saveMessages(messages)

                            val buildRes = if (modeNow == LunaExecutionMode.CLOUD && apkBuilder.isCloudBuildConfigured()) {
                                apkBuilder.buildApkOnline(files) { st ->
                                    runOnUiThread {
                                        currentBuildStage = "${st.stageName}: ${st.detail} (${st.elapsedMs}ms)"
                                    }
                                }
                            } else {
                                apkBuilder.buildApkLocallyOnPhone(
                                    files = files,
                                    releaseMode = releaseBuildMode,
                                    onStage = { st ->
                                        runOnUiThread {
                                            currentBuildStage = "${st.stageName}: ${st.detail} (${st.elapsedMs}ms)"
                                        }
                                    }
                                )
                            }
                            isBuildingApk = false
                            currentBuildStage = null

                            if (buildRes.isSuccess) {
                                val info = buildRes.getOrThrow()
                                lastBuiltApk = info
                                hasBuiltApk = true
                                if (attempt > 0) {
                                    repairHistory.add(
                                        RepairRecord(
                                            attempt = attempt,
                                            errorSummary = "Resolved compile issue",
                                            filesModified = listOf("MainActivity.java"),
                                            succeeded = true
                                        )
                                    )
                                }
                                banner = "${info.buildModeLabel} ready (${info.sizeBytes / 1024} KB) in ${info.totalDurationMs / 1000.0}s!"
                                messages[replyIdx] = messages[replyIdx].copy(
                                    text = "Build succeeded (${info.buildModeLabel}, ${info.sizeBytes / 1024} KB, verified in ${info.totalDurationMs / 1000.0}s).\nTap Install APK or Save above.",
                                    technicalLog = info.stageTimings.joinToString("\n") {
                                        "${it.stageName}: ${it.detail} (${it.elapsedMs}ms)"
                                    }
                                )
                                store.saveMessages(messages)
                                return
                            }
                            rawBuildError = buildRes.exceptionOrNull()?.message ?: "Unknown compile error"
                        }

                        val errorSig = rawBuildError.lines().firstOrNull {
                            it.contains("ERROR") || it.contains("error:") || it.contains("Pre-build")
                        } ?: rawBuildError.take(120)

                        val readable = apkBuilder.localCompiler.formatReadableError(rawBuildError)
                        repairHistory.add(
                            RepairRecord(
                                attempt = attempt + 1,
                                errorSummary = readable,
                                filesModified = listOf("MainActivity.java"),
                                succeeded = false
                            )
                        )

                        if (seenErrorSignatures.contains(errorSig) || attempt == 5) {
                            banner = if (seenErrorSignatures.contains(errorSig))
                                "Stopped circular repair loop (same error repeated)."
                            else "Reached safety limit after 5 repair attempts."

                            messages[replyIdx] = messages[replyIdx].copy(
                                text = "Could not complete build automatically:\n$readable",
                                technicalLog = rawBuildError
                            )
                            store.saveMessages(messages)
                            return
                        }
                        seenErrorSignatures.add(errorSig)

                        banner = "Auto-repairing (${attempt + 1}/5)..."
                        messages[replyIdx] = messages[replyIdx].copy(
                            text = "Detected issue: $readable\nRepairing automatically..."
                        )
                        currentPrompt =
                            "Fix this exact issue in MainActivity.java while preserving all existing features. " +
                            "Use ONLY programmatic Android Views (FrameLayout, LinearLayout, TextView, Button, ImageView). " +
                            "NEVER use R.layout, R.id, or androidx:\n${rawBuildError.take(750)}"
                    }
                }

                LunaBuilderScreen(
                    messages = messages,
                    projectFiles = files,
                    backups = backups,
                    repairHistory = repairHistory,
                    lastBuiltApk = lastBuiltApk,
                    currentBuildStage = currentBuildStage,
                    activeMode = activeMode,
                    preferOffline = preferOffline,
                    releaseBuildMode = releaseBuildMode,
                    isStreaming = isStreaming,
                    isBuildingApk = isBuildingApk,
                    hasBuiltApk = hasBuiltApk,
                    offlineModelLabel = offlineModelLabel,
                    downloadProgress = downloadProgress,
                    statusBanner = banner,
                    onToggleOffline = { next ->
                        preferOffline = next
                        store.savePreferOffline(next)
                        banner = if (next) "Switched to OFFLINE (project & chats preserved)."
                        else "Switched to ONLINE (project & chats preserved)."
                    },
                    onToggleReleaseBuild = { releaseBuildMode = it },
                    onClearChat = {
                        store.clearMessages()
                        messages.clear()
                        messages.add(
                            ChatMessage(
                                id = UUID.randomUUID().toString(),
                                isUser = false,
                                text = "Chat cleared. Your project files and backups remain safely preserved.",
                                modeUsed = router.resolveMode(preferOffline)
                            )
                        )
                        store.saveMessages(messages)
                    },
                    onStopGenerating = {
                        userStopped = true
                        router.cancelCurrentGeneration()
                    },
                    onNavigateBackToBackground = {
                        moveTaskToBack(true)
                    },
                    onSaveEditedFile = { path, content ->
                        patchEngine.updateSingleFileFromEditor(path, content)
                            .onSuccess {
                                files = patchEngine.listProjectFiles()
                                backups = backupManager.listSnapshots()
                                banner = it
                            }
                            .onFailure { banner = it.message }
                    },
                    onRestoreBackup = { snapId ->
                        backupManager.restoreSnapshot(snapId)
                            .onSuccess {
                                files = patchEngine.listProjectFiles()
                                banner = it
                            }
                            .onFailure { banner = it.message }
                    },
                    onBuildApk = {
                        val modeNow = router.resolveMode(preferOffline)
                        val replyId = UUID.randomUUID().toString()
                        messages.add(ChatMessage(replyId, false, "Inspecting & building APK...", modeNow))
                        val idx = messages.lastIndex
                        lifecycleScope.launch {
                            runSmartBuildAndRepair(initialPrompt = null, replyIdx = idx, modeNow = modeNow)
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
                    onDownload15BModel = {
                        startModelDownload(LunaEngineRouter.MODEL_1_5B_URL, "Qwen2.5-Coder 1.5B")
                    },
                    onDownload3BModel = {
                        startModelDownload(LunaEngineRouter.MODEL_3B_URL, "Qwen2.5-Coder 3B")
                    },
                    onImportOfflineModel = {
                        filePicker.launch(arrayOf("*/*"))
                    },
                    onSendMessage = { prompt ->
                        val modeNow = router.resolveMode(preferOffline)
                        patchEngine.applyPromptMetadata(prompt)
                        files = patchEngine.listProjectFiles()

                        messages.add(ChatMessage(UUID.randomUUID().toString(), true, prompt, modeNow))
                        val replyId = UUID.randomUUID().toString()
                        messages.add(ChatMessage(replyId, false, "Thinking...", modeNow))
                        store.saveMessages(messages)
                        banner = null

                        val idx = messages.indexOfFirst { it.id == replyId }
                        lifecycleScope.launch {
                            runSmartBuildAndRepair(initialPrompt = prompt, replyIdx = idx, modeNow = modeNow)
                        }
                    },
                    onApplyPatches = { msgId, patches ->
                        val res = patchEngine.applyPatchesSafely(patches)
                        res.onSuccess { msg ->
                            banner = msg
                            files = patchEngine.listProjectFiles()
                            backups = backupManager.listSnapshots()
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

echo "Option B (3B Offline Coder + Hot Reload + Clean UI) ready!"
