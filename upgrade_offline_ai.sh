#!/usr/bin/env bash
set -e

# 1. Update GitHub Actions workflow to clone llama.cpp during APK build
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

# 2. Link llama.cpp in CMakeLists.txt (cross-compile safe for arm64-v8a)
cat << 'EOF' > android-app/app/src/main/cpp/CMakeLists.txt
cmake_minimum_required(VERSION 3.22.1)
project("luna_local_engine")

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_CURL OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(GGML_LLAMAFILE OFF CACHE BOOL "" FORCE)

add_subdirectory(llama.cpp)

add_library(luna_local_engine SHARED luna_jni.cpp)

find_library(log-lib log)
target_link_libraries(luna_local_engine llama ${log-lib})
EOF

# 3. Real llama.cpp JNI Inference Bridge
cat << 'EOF' > android-app/app/src/main/cpp/luna_jni.cpp
#include <jni.h>
#include <string>
#include <vector>
#include <mutex>
#include <algorithm>
#include <android/log.h>
#include "llama.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "LunaLocalEngine", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "LunaLocalEngine", __VA_ARGS__)

static std::mutex g_mutex;
static llama_model * g_model = nullptr;
static std::string g_loaded_path;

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

extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_inferOfflineBytes(
        JNIEnv* env, jobject /* this */, jstring prompt) {
    std::lock_guard<std::mutex> lock(g_mutex);

    auto makeBytes = [&](const std::string& s) -> jbyteArray {
        jbyteArray arr = env->NewByteArray((jsize)s.size());
        if (arr != nullptr && !s.empty()) {
            env->SetByteArrayRegion(arr, 0, (jsize)s.size(), reinterpret_cast<const jbyte*>(s.data()));
        }
        return arr;
    };

    if (g_model == nullptr) {
        return makeBytes("Error: Local model is not loaded.");
    }

    const char* rawPrompt = env->GetStringUTFChars(prompt, nullptr);
    std::string promptStr(rawPrompt);
    env->ReleaseStringUTFChars(prompt, rawPrompt);

    const llama_vocab* vocab = llama_model_get_vocab(g_model);
    const int n_prompt = -llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), nullptr, 0, true, true);
    if (n_prompt <= 0) {
        return makeBytes("Error: Failed to tokenize prompt.");
    }

    std::vector<llama_token> prompt_tokens(n_prompt);
    if (llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), prompt_tokens.data(), (int32_t)prompt_tokens.size(), true, true) < 0) {
        return makeBytes("Error: Tokenization error.");
    }

    const int max_new_tokens = 384;
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = std::max(2048, n_prompt + max_new_tokens + 64);
    cparams.n_batch = std::max(512, n_prompt);
    cparams.n_threads = 4;
    cparams.n_threads_batch = 4;

    llama_context* ctx = llama_init_from_model(g_model, cparams);
    if (ctx == nullptr) {
        return makeBytes("Error: Not enough RAM to create inference context.");
    }

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler* smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.25f));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.95f, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));

    std::string output;
    llama_batch batch = llama_batch_get_one(prompt_tokens.data(), (int32_t)prompt_tokens.size());
    if (llama_decode(ctx, batch) != 0) {
        llama_sampler_free(smpl);
        llama_free(ctx);
        return makeBytes("Error: Failed during prompt evaluation.");
    }

    for (int i = 0; i < max_new_tokens; ++i) {
        llama_token tok = llama_sampler_sample(smpl, ctx, -1);
        if (llama_vocab_is_eog(vocab, tok)) {
            break;
        }
        char buf[256];
        int n = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, true);
        if (n > 0) {
            output.append(buf, n);
        }
        batch = llama_batch_get_one(&tok, 1);
        if (llama_decode(ctx, batch) != 0) {
            break;
        }
    }

    llama_sampler_free(smpl);
    llama_free(ctx);
    return makeBytes(output.empty() ? "(No response generated)" : output);
}
EOF

# 4. Update LunaEngines.kt with real UTF-8 decoding, Qwen ChatML prompt, and GGUF downloader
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
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.util.concurrent.TimeUnit

object LunaLocalNativeBridge {
    init {
        System.loadLibrary("luna_local_engine")
    }
    external fun initModel(modelPath: String): Boolean
    external fun inferOfflineBytes(prompt: String): ByteArray
}

class LunaEngineRouter(private val context: Context) {

    companion object {
        // Apache 2.0 Qwen2.5-Coder-1.5B-Instruct Q4_K_M (~986 MB)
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

    fun resolveMode(preferOffline: Boolean): LunaExecutionMode {
        return when {
            preferOffline -> LunaExecutionMode.OFFLINE
            isNetworkOnline() -> LunaExecutionMode.CLOUD
            else -> LunaExecutionMode.OFFLINE
        }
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
            runOfflineEngine(userMessage, projectFiles)
        } else {
            runCloudEngine(conversationId, userMessage, projectFiles, history)
        }
    }

    private fun runOfflineEngine(
        userMessage: String,
        projectFiles: List<ProjectFile>
    ): Flow<LunaStreamEvent> = flow {
        if (!hasOfflineModel()) {
            emit(
                LunaStreamEvent.Completed(
                    "No offline model installed yet.\n\n" +
                    "Tap the (i) Info button at the top right and choose:\n" +
                    "• Download Luna Offline Coder (~986 MB), or\n" +
                    "• Import a .gguf model from your phone."
                )
            )
            return@flow
        }

        val ready = LunaLocalNativeBridge.initModel(localModelFile.absolutePath)
        if (!ready) {
            emit(LunaStreamEvent.Error("Failed to load local GGUF model."))
            return@flow
        }

        val filesContext = projectFiles.take(4).joinToString("\n\n") { f ->
            "FILE: ${f.path}\n${f.content.take(1200)}"
        }

        val chatMlPrompt = buildString {
            append("<|im_start|>system\n")
            append("You are LUNA AI, an offline software engineering assistant inside Luna AI Builder. ")
            append("Preserve existing code. For edits use:\n")
            append("<<<MODIFY path=\"file\"\n<<<SEARCH\nexisting\n===\nreplacement\n>>>\n")
            append("For new files use:\n<<<CREATE path=\"file\"\ncontents\n>>>\n<|im_end|>\n")
            append("<|im_start|>user\n")
            append("Project files:\n").append(filesContext).append("\n\n")
            append("Request: ").append(userMessage).append("<|im_end|>\n")
            append("<|im_start|>assistant\n")
        }

        val bytes = LunaLocalNativeBridge.inferOfflineBytes(chatMlPrompt)
        val output = String(bytes, StandardCharsets.UTF_8).trim()
        emit(LunaStreamEvent.Completed(output))
    }.flowOn(Dispatchers.IO)

    private fun runCloudEngine(
        conversationId: String,
        userMessage: String,
        projectFiles: List<ProjectFile>,
        history: List<ChatMessage>
    ): Flow<LunaStreamEvent> = callbackFlow {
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
                trySend(LunaStreamEvent.Error("$msg — Tap LUNA CLOUD chip to switch to LUNA OFFLINE, or configure your backend URL."))
                close()
            }
        }

        val eventSource = factory.newEventSource(request, listener)
        awaitClose { eventSource.cancel() }
    }
}
EOF

# 5. Update LunaScreen.kt with Offline Model Downloader & Importer UI
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt
package com.luna.aibuilder.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Code
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.PhoneAndroid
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
    activeMode: LunaExecutionMode,
    preferOffline: Boolean,
    isStreaming: Boolean,
    offlineModelInstalled: Boolean,
    downloadProgress: Int?,
    statusBanner: String?,
    onToggleOffline: (Boolean) -> Unit,
    onSendMessage: (String) -> Unit,
    onApplyPatches: (String, List<CodePatch>) -> Unit,
    onDownloadOfflineModel: () -> Unit,
    onImportOfflineModel: () -> Unit
) {
    var input by remember { mutableStateOf("") }
    var selectedTab by remember { mutableIntStateOf(0) }
    var showAboutDialog by remember { mutableStateOf(false) }
    var openedFile by remember { mutableStateOf<ProjectFile?>(null) }

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("LUNA AI", fontWeight = FontWeight.Bold)
                        Spacer(Modifier.width(8.dp))
                        AssistChip(
                            onClick = { onToggleOffline(!preferOffline) },
                            label = { Text(activeMode.badge, fontSize = 11.sp) },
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
                    IconButton(onClick = { selectedTab = if (selectedTab == 0) 1 else 0 }) {
                        Icon(Icons.Default.Code, contentDescription = "Project Files")
                    }
                    IconButton(onClick = { showAboutDialog = true }) {
                        Icon(Icons.Default.Info, contentDescription = "Luna Engine & Offline Setup")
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

            if (downloadProgress != null) {
                LinearProgressIndicator(
                    progress = { downloadProgress / 100f },
                    modifier = Modifier.fillMaxWidth()
                )
            }

            if (selectedTab == 0) {
                LazyColumn(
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
                            onApply = { onApplyPatches(msg.id, msg.proposedPatches) }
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
                        placeholder = { Text("Ask Luna AI to build, modify, or debug...") },
                        maxLines = 4
                    )
                    Spacer(Modifier.width(8.dp))
                    FilledIconButton(
                        onClick = {
                            if (input.isNotBlank() && !isStreaming) {
                                onSendMessage(input.trim())
                                input = ""
                            }
                        },
                        enabled = !isStreaming && input.isNotBlank()
                    ) {
                        Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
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
                        Text(
                            "Local Workspace (${projectFiles.size} files)",
                            style = MaterialTheme.typography.titleMedium
                        )
                    }
                    items(projectFiles, key = { it.path }) { file ->
                        Card(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { openedFile = file }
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

    if (openedFile != null) {
        AlertDialog(
            onDismissRequest = { openedFile = null },
            title = { Text(openedFile!!.path) },
            text = {
                Text(
                    openedFile!!.content,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 12.sp
                )
            },
            confirmButton = {
                TextButton(onClick = { openedFile = null }) { Text("Close") }
            }
        )
    }

    if (showAboutDialog) {
        AlertDialog(
            onDismissRequest = { showAboutDialog = false },
            title = { Text("Luna AI Engine & Offline Setup") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        "• First-party integrated intelligence (no external AI accounts or user API keys).\n" +
                        "• Cloud Mode connects to your owner-hosted Luna backend.\n" +
                        "• Offline Mode runs Apache-2.0 Qwen2.5-Coder 1.5B (Q4_K_M) directly on your phone via llama.cpp."
                    )
                    Text(
                        text = if (offlineModelInstalled) "Offline Model Status: Installed & Ready"
                        else "Offline Model Status: Not installed (~986 MB)",
                        fontWeight = FontWeight.Bold,
                        fontSize = 13.sp
                    )
                    Button(
                        onClick = {
                            showAboutDialog = false
                            onDownloadOfflineModel()
                        },
                        enabled = downloadProgress == null,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text(if (offlineModelInstalled) "Re-download Offline Coder" else "Download Offline Coder (~986 MB)")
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
private fun MessageBubble(message: ChatMessage, onApply: () -> Unit) {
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

                if (message.proposedPatches.isNotEmpty()) {
                    Spacer(Modifier.height(8.dp))
                    Button(
                        onClick = onApply,
                        enabled = !message.patchesApplied
                    ) {
                        Text(
                            if (message.patchesApplied) "Changes Applied"
                            else "Apply ${message.proposedPatches.size} Verified Patch(es)"
                        )
                    }
                }
            }
        }
    }
}
EOF

# 6. Update MainActivity.kt to wire Offline Downloader + File Importer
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

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        patchEngine = ProjectPatchEngine(File(filesDir, "luna_workspace"))
        patchEngine.seedSampleProjectIfEmpty()
        router = LunaEngineRouter(applicationContext)

        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                var preferOffline by remember { mutableStateOf(true) }
                var files by remember { mutableStateOf(patchEngine.listProjectFiles()) }
                var isStreaming by remember { mutableStateOf(false) }
                var offlineModelInstalled by remember { mutableStateOf(router.hasOfflineModel()) }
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
                                    offlineModelInstalled = router.hasOfflineModel()
                                    banner = it
                                }
                                .onFailure {
                                    banner = "Import failed: ${it.message}"
                                }
                        }
                    }
                }

                val activeMode = router.resolveMode(preferOffline)
                val messages = remember {
                    mutableStateListOf(
                        ChatMessage(
                            id = "welcome",
                            isUser = false,
                            text = "Welcome to Luna AI Builder. No API keys or external accounts needed. Tap (i) at top right to download the Offline Coder model (~986 MB) or switch to Cloud once your backend is live.",
                            modeUsed = activeMode
                        )
                    )
                }

                LunaBuilderScreen(
                    messages = messages,
                    projectFiles = files,
                    activeMode = activeMode,
                    preferOffline = preferOffline,
                    isStreaming = isStreaming,
                    offlineModelInstalled = offlineModelInstalled,
                    downloadProgress = downloadProgress,
                    statusBanner = banner,
                    onToggleOffline = { preferOffline = it },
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
                        messages.add(ChatMessage(UUID.randomUUID().toString(), true, prompt, modeNow))
                        val replyId = UUID.randomUUID().toString()
                        messages.add(ChatMessage(replyId, false, "Thinking...", modeNow))
                        isStreaming = true
                        banner = null

                        lifecycleScope.launch {
                            val acc = StringBuilder()
                            router.streamChat(conversationId, prompt, files, messages, modeNow)
                                .collect { event ->
                                    val idx = messages.indexOfFirst { it.id == replyId }
                                    if (idx == -1) return@collect
                                    when (event) {
                                        is LunaStreamEvent.Token -> {
                                            acc.append(event.text)
                                            messages[idx] = messages[idx].copy(text = acc.toString())
                                        }
                                        is LunaStreamEvent.Completed -> {
                                            val patches = patchEngine.parsePatches(event.fullText)
                                            messages[idx] = messages[idx].copy(
                                                text = event.fullText,
                                                proposedPatches = patches
                                            )
                                            isStreaming = false
                                        }
                                        is LunaStreamEvent.Error -> {
                                            messages[idx] = messages[idx].copy(text = event.message)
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

echo "Offline llama.cpp engine & model downloader updated!"
