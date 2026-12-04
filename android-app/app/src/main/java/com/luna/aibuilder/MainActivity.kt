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
