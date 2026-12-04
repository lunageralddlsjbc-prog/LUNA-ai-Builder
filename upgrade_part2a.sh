#!/usr/bin/env bash
set -e

# 1. ApkBuilderClient.kt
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

    val localCompiler = LocalApkCompiler(context)

    val builtApkFile: File
        get() = File(context.filesDir, "built_apks/luna-generated-app.apk")

    fun hasBuiltApk(): Boolean = builtApkFile.exists() && builtApkFile.length() > 4096L

    fun currentApkSizeKb(): Long = if (hasBuiltApk()) builtApkFile.length() / 1024L else 0L

    suspend fun buildApkLocallyOnPhone(
        files: List<ProjectFile>,
        releaseMode: Boolean = false,
        onStage: (BuildStageStatus) -> Unit = {}
    ): Result<BuiltApkInfo> = withContext(Dispatchers.IO) {
        localCompiler.compileWorkspaceToApk(files, builtApkFile, releaseMode, onStage)
    }

    fun saveApkToUri(destUri: Uri): Result<String> = runCatching {
        if (!hasBuiltApk()) error("No compiled APK available yet.")
        context.contentResolver.openOutputStream(destUri)?.use { out ->
            builtApkFile.inputStream().use { input -> input.copyTo(out) }
        } ?: error("Cannot write APK file.")
        "Saved APK (${currentApkSizeKb()} KB) to your device!"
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

# 2. ProjectPatchEngine.kt (with backup integration & direct Code Editor save)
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

    fun seedSampleProjectIfEmpty() {
        if (!workspaceRoot.exists()) workspaceRoot.mkdirs()
        val javaMain = File(workspaceRoot, "app/src/main/java/com/luna/generated/MainActivity.java")
        if (javaMain.exists()) return

        writeRel(
            "app/src/main/AndroidManifest.xml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n" +
            "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"\n" +
            "    package=\"com.luna.generated\">\n" +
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
            "app/src/main/java/com/luna/generated/MainActivity.java",
            """
            package com.luna.generated;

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

        if (appName != null) {
            writeRel(
                "app/src/main/res/values/strings.xml",
                "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n    <string name=\"app_name\">$appName</string>\n</resources>"
            )
        }

        val manifestFile = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        val existingManifest = if (manifestFile.exists()) manifestFile.readText() else ""
        val existingLabel = Regex("""android:label="([^"]+)"""").find(existingManifest)?.groupValues?.get(1)
        val finalLabel = appName ?: existingLabel ?: "Luna App"
        val finalCamera = needsCamera || existingManifest.contains("android.permission.CAMERA")

        val camLines = if (finalCamera) {
            "    <uses-permission android:name=\"android.permission.CAMERA\" />\n" +
            "    <uses-feature android:name=\"android.hardware.camera\" android:required=\"false\" />\n"
        } else ""

        val manifestXml = buildString {
            append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n")
            append("<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"\n")
            append("    package=\"com.luna.generated\">\n")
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
                patches.add(
                    CodePatch.Create(
                        path = m.groupValues[1],
                        content = cleaned
                    )
                )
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
            file.parentFile?.mkdirs()
            file.writeText(if (file.extension == "xml") newContent.trim() else newContent)
        }
        return Result.success("Applied ${stagedWrites.size} verified file update(s).")
    }
}
EOF

# 3. LunaEngines.kt (line-safe context—fixes mid-word "top.ad" truncation permanently)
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
        return if (preferOffline) LunaExecutionMode.OFFLINE else LunaExecutionMode.CLOUD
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
                    "No internet connection for LUNA ONLINE. Tap the top badge to switch to LUNA OFFLINE without losing your project."
                )
            )
            close()
            return@callbackFlow
        }
        if (!isCloudConfigured()) {
            trySend(
                LunaStreamEvent.Error(
                    "Luna Online backend is not deployed at a public HTTPS URL yet (still example.com). Switch to LUNA OFFLINE to build locally on your phone—your project and chats stay intact."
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
                trySend(LunaStreamEvent.Error("$msg — Tap badge to switch to LUNA OFFLINE without losing your project."))
                close()
            }
        }

        val eventSource = factory.newEventSource(request, listener)
        awaitClose { eventSource.cancel() }
    }
}
EOF

echo "Part 2A complete!"
