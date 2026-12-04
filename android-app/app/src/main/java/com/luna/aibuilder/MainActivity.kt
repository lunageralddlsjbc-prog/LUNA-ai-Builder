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
                var userStopped by remember { mutableStateOf(false) }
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
                                    text = "Welcome to Luna AI Builder. Describe any app—Luna writes the code, fixes any compile errors automatically, and prepares the APK for you to install.",
                                    modeUsed = activeMode
                                )
                            )
                        }
                    }
                }

                suspend fun runAutonomousBuildLoop(
                    initialPrompt: String?,
                    replyIdx: Int,
                    modeNow: LunaExecutionMode
                ) {
                    var currentPrompt = initialPrompt
                    userStopped = false

                    for (attempt in 0..3) {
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
                                                else "Auto-fixing error (try $attempt/3)..."
                                                messages[replyIdx] = messages[replyIdx].copy(
                                                    text = "$prefix ${event.text.substringAfter("... ", "")}"
                                                )
                                            } else {
                                                acc.append(event.text)
                                                messages[replyIdx] = messages[replyIdx].copy(text = acc.toString())
                                            }
                                        }
                                        is LunaStreamEvent.Completed -> {
                                            completedText = event.fullText
                                        }
                                        is LunaStreamEvent.Error -> {
                                            streamError = event.message
                                        }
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
                                // Normal chat response
                                messages[replyIdx] = messages[replyIdx].copy(text = fullText)
                                store.saveMessages(messages)
                                return
                            }

                            val applyRes = patchEngine.applyPatchesSafely(patches)
                            if (applyRes.isFailure) {
                                messages[replyIdx] = messages[replyIdx].copy(
                                    text = "Patch error: ${applyRes.exceptionOrNull()?.message}",
                                    proposedPatches = patches
                                )
                                store.saveMessages(messages)
                                return
                            }
                            files = patchEngine.listProjectFiles()
                            messages[replyIdx] = messages[replyIdx].copy(
                                proposedPatches = patches,
                                patchesApplied = true
                            )
                        }

                        // Compile APK now
                        isBuildingApk = true
                        banner = if (attempt == 0) "Compiling APK on your phone..."
                        else "Re-compiling APK after auto-fix #$attempt..."
                        messages[replyIdx] = messages[replyIdx].copy(
                            text = if (attempt == 0) "Code ready! Compiling APK..."
                            else "Applied auto-fix #$attempt! Re-compiling APK..."
                        )
                        store.saveMessages(messages)

                        val buildRes = apkBuilder.buildApkLocallyOnPhone(files)
                        isBuildingApk = false

                        if (buildRes.isSuccess) {
                            lastCompileError = null
                            hasBuiltApk = true
                            banner = "APK built successfully! Tap Install APK or Save."
                            messages[replyIdx] = messages[replyIdx].copy(
                                text = "Done! Your app APK is built and ready. Tap Install APK or Save at the top."
                            )
                            store.saveMessages(messages)
                            return
                        }

                        val errMsg = buildRes.exceptionOrNull()?.message ?: "Compile error"
                        lastCompileError = errMsg

                        if (attempt == 3) {
                            banner = "Stopped after 3 automatic repair attempts."
                            messages[replyIdx] = messages[replyIdx].copy(
                                text = "Could not compile cleanly after 3 automatic fixes:\n${errMsg.take(450)}"
                            )
                            store.saveMessages(messages)
                            return
                        }

                        // Feed exact error back into Luna automatically for next loop
                        banner = "Auto-fixing compile error (${attempt + 1}/3)..."
                        messages[replyIdx] = messages[replyIdx].copy(
                            text = "Found a compile error—Luna is fixing it automatically (${attempt + 1}/3)..."
                        )
                        currentPrompt =
                            "Fix this Java compile error in MainActivity.java. " +
                            "Use ONLY programmatic Views (FrameLayout, LinearLayout, TextView, Button, TextureView). " +
                            "NEVER use R.layout, R.id, androidx, or >>> tokens:\n${errMsg.take(650)}"
                    }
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
                        userStopped = true
                        router.cancelCurrentGeneration()
                    },
                    onNavigateBackToBackground = {
                        moveTaskToBack(true)
                    },
                    onBuildApk = {
                        val modeNow = router.resolveMode(preferOffline)
                        val replyId = UUID.randomUUID().toString()
                        messages.add(ChatMessage(replyId, false, "Compiling APK...", modeNow))
                        val idx = messages.lastIndex
                        lifecycleScope.launch {
                            runAutonomousBuildLoop(initialPrompt = null, replyIdx = idx, modeNow = modeNow)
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

                        messages.add(ChatMessage(UUID.randomUUID().toString(), true, prompt, modeNow))
                        val replyId = UUID.randomUUID().toString()
                        messages.add(ChatMessage(replyId, false, "Thinking...", modeNow))
                        store.saveMessages(messages)
                        banner = null

                        val idx = messages.indexOfFirst { it.id == replyId }
                        lifecycleScope.launch {
                            runAutonomousBuildLoop(initialPrompt = prompt, replyIdx = idx, modeNow = modeNow)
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
