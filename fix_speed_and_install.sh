#!/usr/bin/env bash
set -e

# 1. Update luna_jni.cpp to accept dynamic maxTokens & minCtx for fast casual chat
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
        JNIEnv* env, jobject /* this */, jstring prompt, jint maxTokens, jint minCtx, jobject callback) {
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

    const int max_new_tokens = std::max(64, (int)maxTokens);
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = std::max((int)minCtx, n_prompt + max_new_tokens + 64);
    cparams.n_batch = std::max(512, n_prompt);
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

# 2. Update ProjectPatchEngine.kt: unique package com.luna.app.<slug> + versionCode + versionName
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/ProjectPatchEngine.kt
package com.luna.aibuilder.data

import android.content.Context
import android.net.Uri
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class ProjectPatchEngine(
    private val workspaceRoot: File,
    private val backupManager: ProjectBackupManager
) {

    private val modifyRegex = Regex(
        """<<<MODIFY path="([^"]+)"\s*<<<SEARCH\r?\n(.*?)\r?\n===\r?\n(.*?)\r?\n>>>""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    private val createRegex = Regex(
        """<<<CREATE path="([^"]+)"\r?\n(.*?)(?:\r?\n>>>|$)""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    fun currentPackageName(): String {
        val mf = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        if (!mf.exists()) return "com.luna.app.demo"
        return Regex("""package="([^"]+)"""").find(mf.readText())?.groupValues?.get(1)
            ?: "com.luna.app.demo"
    }

    fun seedSampleProjectIfEmpty() {
        if (!workspaceRoot.exists()) workspaceRoot.mkdirs()
        val hasMain = File(workspaceRoot, "app/src/main/java").walkTopDown()
            .any { it.isFile && it.name == "MainActivity.java" }
        if (hasMain) return

        val pkg = "com.luna.app.demo"
        writeRel(
            "app/src/main/AndroidManifest.xml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n" +
            "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"\n" +
            "    package=\"$pkg\"\n" +
            "    android:versionCode=\"1\"\n" +
            "    android:versionName=\"1.0\">\n" +
            "    <uses-sdk android:minSdkVersion=\"26\" android:targetSdkVersion=\"35\" />\n" +
            "    <application\n" +
            "        android:label=\"Luna App\"\n" +
            "        android:theme=\"@android:style/Theme.DeviceDefault.NoActionBar\">\n" +
            "        <activity\n" +
            "            android:name=\".MainActivity\"\n" +
            "            android:exported=\"true\">\n" +
            "            <intent-filter>\n" +
            "                <action android:name=\"android.intent.action.MAIN\" />\n" +
            "                <category android:name=\"android.intent.category.LAUNCHER\" />\n" +
            "            </intent-filter>\n" +
            "        </activity>\n" +
            "    </application>\n" +
            "</manifest>\n"
        )

        writeRel(
            "app/src/main/res/values/strings.xml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n    <string name=\"app_name\">Luna App</string>\n</resources>"
        )

        writeRel(
            "app/src/main/java/${pkg.replace('.', '/')}/MainActivity.java",
            """
            package $pkg;

            import android.app.Activity;
            import android.graphics.Color;
            import android.os.Bundle;
            import android.view.Gravity;
            import android.view.View;
            import android.widget.Button;
            import android.widget.LinearLayout;
            import android.widget.TextView;

            public class MainActivity extends Activity {
                private int count = 0;

                @Override
                protected void onCreate(Bundle savedInstanceState) {
                    super.onCreate(savedInstanceState);
                    LinearLayout root = new LinearLayout(this);
                    root.setOrientation(LinearLayout.VERTICAL);
                    root.setGravity(Gravity.CENTER);
                    root.setBackgroundColor(Color.parseColor("#111318"));
                    root.setPadding(48, 48, 48, 48);

                    final TextView title = new TextView(this);
                    title.setText("Built on Phone with Luna AI");
                    title.setTextColor(Color.WHITE);
                    title.setTextSize(22f);
                    title.setGravity(Gravity.CENTER);
                    root.addView(title);

                    final Button btn = new Button(this);
                    btn.setText("Tap Me (0)");
                    btn.setOnClickListener(new View.OnClickListener() {
                        @Override
                        public void onClick(View v) {
                            count++;
                            btn.setText("Tapped " + count + " times");
                        }
                    });
                    root.addView(btn);
                    setContentView(root);
                }
            }
            """.trimIndent()
        )
    }

    fun applyPromptMetadata(prompt: String) {
        val isBuildPrompt = Regex(
            """\b(build|create|make|app|apk|edit|modify|fix|camera|calculator|design)\b""",
            RegexOption.IGNORE_CASE
        ).containsMatchIn(prompt)
        if (!isBuildPrompt) return

        val nameMatch = Regex("""(?im)app\s*name\s*:\s*([A-Za-z0-9 _-]{2,32})""").find(prompt)
        val appName = nameMatch?.groupValues?.get(1)?.trim()

        val q = prompt.lowercase()
        val needsCamera = q.contains("camera") || q.contains("photo") || q.contains("cam")

        val manifestFile = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        val existingManifest = if (manifestFile.exists()) manifestFile.readText() else ""
        val existingLabel = Regex("""android:label="([^"]+)"""").find(existingManifest)?.groupValues?.get(1)
        val finalLabel = appName ?: existingLabel ?: "Luna App"
        val finalCamera = needsCamera || existingManifest.contains("android.permission.CAMERA")

        val slug = finalLabel.lowercase().replace(Regex("[^a-z0-9]"), "").ifEmpty { "demo" }.take(20)
        val pkgName = "com.luna.app.$slug"
        val pkgPath = pkgName.replace('.', '/')

        writeRel(
            "app/src/main/res/values/strings.xml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n    <string name=\"app_name\">$finalLabel</string>\n</resources>"
        )

        val oldVCode = Regex("""android:versionCode="(\d+)"""").find(existingManifest)?.groupValues?.get(1)?.toIntOrNull() ?: 1
        val nextVCode = oldVCode + 1

        val camLines = if (finalCamera) {
            "    <uses-permission android:name=\"android.permission.CAMERA\" />\n" +
            "    <uses-feature android:name=\"android.hardware.camera\" android:required=\"false\" />\n"
        } else ""

        val manifestXml = buildString {
            append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n")
            append("<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"\n")
            append("    package=\"").append(pkgName).append("\"\n")
            append("    android:versionCode=\"").append(nextVCode).append("\"\n")
            append("    android:versionName=\"1.").append(nextVCode).append("\">\n")
            append("    <uses-sdk android:minSdkVersion=\"26\" android:targetSdkVersion=\"35\" />\n")
            append(camLines)
            append("    <application\n")
            append("        android:label=\"").append(finalLabel).append("\"\n")
            append("        android:theme=\"@android:style/Theme.DeviceDefault.NoActionBar\">\n")
            append("        <activity\n")
            append("            android:name=\".MainActivity\"\n")
            append("            android:exported=\"true\">\n")
            append("            <intent-filter>\n")
            append("                <action android:name=\"android.intent.action.MAIN\" />\n")
            append("                <category android:name=\"android.intent.category.LAUNCHER\" />\n")
            append("            </intent-filter>\n")
            append("        </activity>\n")
            append("    </application>\n")
            append("</manifest>\n")
        }
        writeRel("app/src/main/AndroidManifest.xml", manifestXml)

        // Move existing MainActivity.java to matching package folder if needed
        val targetMain = File(workspaceRoot, "app/src/main/java/$pkgPath/MainActivity.java")
        val existingMains = File(workspaceRoot, "app/src/main/java").walkTopDown()
            .filter { it.isFile && it.name == "MainActivity.java" }
            .toList()
        if (existingMains.isNotEmpty() && !targetMain.exists()) {
            val old = existingMains.first()
            val updated = old.readText().replace(Regex("""(?m)^package\s+[^;]+;"""), "package $pkgName;")
            targetMain.parentFile?.mkdirs()
            targetMain.writeText(updated)
            existingMains.filter { it.canonicalPath != targetMain.canonicalPath }.forEach { it.delete() }
        }
    }

    fun updateSingleFileFromEditor(relPath: String, newContent: String): Result<String> = runCatching {
        val target = File(workspaceRoot, relPath).canonicalFile
        if (!target.path.startsWith(workspaceRoot.canonicalPath)) {
            error("Unsafe path: $relPath")
        }
        backupManager.createSnapshot("Manual Edit")
        target.parentFile?.mkdirs()
        target.writeText(if (relPath.endsWith(".xml")) newContent.trim() else newContent)
        "Saved $relPath"
    }

    private fun writeRel(relPath: String, content: String) {
        val f = File(workspaceRoot, relPath)
        f.parentFile?.mkdirs()
        f.writeText(if (relPath.endsWith(".xml")) content.trim() else content)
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
        "Exported ${files.size} project file(s) to ZIP."
    }

    private fun cleanCodeFence(raw: String): String {
        return raw.lines()
            .map { line ->
                val t = line.trim()
                when {
                    t.startsWith("```") -> ""
                    t == ">>>" || t == "<<<" -> ""
                    t.startsWith(">>> ") -> t.removePrefix(">>> ").trimStart()
                    t.startsWith("<<<CREATE") || t.startsWith("<<<MODIFY") -> ""
                    else -> line
                }
            }
            .filter { it.isNotEmpty() }
            .joinToString("\n")
            .trim()
    }

    fun parsePatches(aiOutput: String): List<CodePatch> {
        val patches = mutableListOf<CodePatch>()
        val pkg = currentPackageName()
        val expectedPath = "app/src/main/java/${pkg.replace('.', '/')}/MainActivity.java"

        modifyRegex.findAll(aiOutput).forEach { m ->
            patches.add(
                CodePatch.Modify(
                    path = m.groupValues[1],
                    searchBlock = cleanCodeFence(m.groupValues[2]),
                    replaceBlock = cleanCodeFence(m.groupValues[3])
                )
            )
        }
        createRegex.findAll(aiOutput).forEach { m ->
            val cleaned = cleanCodeFence(m.groupValues[2])
            if (cleaned.contains("class MainActivity")) {
                val p = if (m.groupValues[1].endsWith("MainActivity.java")) expectedPath else m.groupValues[1]
                patches.add(CodePatch.Create(path = p, content = cleaned))
            }
        }
        return patches
    }

    fun applyPatchesSafely(patches: List<CodePatch>, snapshotReason: String = "AI Patch"): Result<String> {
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

        backupManager.createSnapshot(snapshotReason)
        stagedWrites.forEach { (file, newContent) ->
            if (file.name == "MainActivity.java") {
                File(workspaceRoot, "app/src/main/java").walkTopDown()
                    .filter { it.isFile && it.name == "MainActivity.java" && it.canonicalPath != file.canonicalPath }
                    .forEach { it.delete() }
            }
            file.parentFile?.mkdirs()
            file.writeText(if (file.extension == "xml") newContent.trim() else newContent)
        }
        return Result.success("Applied ${stagedWrites.size} verified file update(s).")
    }
}
EOF

# 3. Sync MainActivity.java package & ALWAYS enable V1+V2+V3 in LocalApkCompiler.kt
sed -i 's/if (s.contains("package com.luna.generated;")) {/val pkgMatch = Regex("""(?m)^package\\s+[^;]+;""").find(s)\n        val actualPkgLine = pkgMatch?.value ?: "package com.luna.app.demo;"\n        val pkgFixedImports = defaultImports.replace("package com.luna.generated;", actualPkgLine)\n        if (pkgMatch != null) {/' android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt
sed -i 's/s = s.replaceFirst("package com.luna.generated;", defaultImports)/s = s.replaceFirst(pkgMatch.value, pkgFixedImports)/' android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt
sed -i 's/.setV1SigningEnabled(!releaseMode)/.setV1SigningEnabled(true)/' android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt

# 4. Update LunaEngines.kt: pass dynamic maxTokens/minCtx + fast casual chat + match active package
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
EOF

# 3. Warm up local GGUF model automatically in background on app launch in LunaSessionManager.kt
cat << 'EOF' >> /tmp/warmup_patch.py
from pathlib import Path
p = Path("android-app/app/src/main/java/com/luna/aibuilder/data/LunaSessionManager.kt")
txt = p.read_text()
if "warmupOfflineModelIfPresent" not in txt:
    txt = txt.replace(
        "import kotlinx.coroutines.flow.MutableStateFlow",
        "import kotlinx.coroutines.CoroutineScope\nimport kotlinx.coroutines.Dispatchers\nimport kotlinx.coroutines.launch\nimport kotlinx.coroutines.flow.MutableStateFlow"
    )
    txt = txt.replace(
        "offlineModelLabel = router.getInstalledModelLabel()\n        )",
        "offlineModelLabel = router.getInstalledModelLabel()\n        )\n        CoroutineScope(Dispatchers.IO).launch { router.warmupOfflineModelIfPresent() }"
    )
    p.write_text(txt)
EOF
python3 /tmp/warmup_patch.py

echo "Unique app package IDs, V1+V2+V3 signing, versionCode, and startup model warmup applied!"
