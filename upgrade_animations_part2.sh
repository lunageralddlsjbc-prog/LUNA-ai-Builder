#!/usr/bin/env bash
set -e

# 1. Update MainActivity.kt with Battery Optimization check + onResume refresh
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/MainActivity.kt
package com.luna.aibuilder

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.*
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.luna.aibuilder.data.*
import com.luna.aibuilder.service.LunaBuildService
import com.luna.aibuilder.ui.LunaBuilderScreen
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {

    private lateinit var session: LunaSessionManager
    private var isBatteryUnrestrictedState = mutableStateOf(true)

    private val notifPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { }

    private fun checkBatteryUnrestricted(): Boolean {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    override fun onResume() {
        super.onResume()
        isBatteryUnrestrictedState.value = checkBatteryUnrestricted()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        session = LunaSessionManager.getInstance(applicationContext)
        isBatteryUnrestrictedState.value = checkBatteryUnrestricted()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED
            ) {
                notifPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            }
        }

        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                val uiState by session.state.collectAsState()
                val activeMode = session.router.resolveMode(uiState.preferOffline)
                val isBatteryUnrestricted by isBatteryUnrestrictedState

                val filePicker = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.OpenDocument()
                ) { uri ->
                    if (uri != null) {
                        lifecycleScope.launch {
                            session.importModel(uri)
                        }
                    }
                }

                val zipExporter = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.CreateDocument("application/zip")
                ) { uri ->
                    if (uri != null) {
                        session.patchEngine.exportProjectZip(applicationContext, uri)
                            .onSuccess { msg -> session.updateState { it.copy(statusBanner = msg) } }
                            .onFailure { err -> session.updateState { it.copy(statusBanner = "Export failed: ${err.message}") } }
                    }
                }

                val apkSaver = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.CreateDocument("application/vnd.android.package-archive")
                ) { uri ->
                    if (uri != null) {
                        session.apkBuilder.saveApkToUri(uri)
                            .onSuccess { msg -> session.updateState { it.copy(statusBanner = msg) } }
                            .onFailure { err -> session.updateState { it.copy(statusBanner = "Save failed: ${err.message}") } }
                    }
                }

                LunaBuilderScreen(
                    uiState = uiState,
                    activeMode = activeMode,
                    isBatteryUnrestricted = isBatteryUnrestricted,
                    onRequestBatteryUnrestricted = {
                        runCatching {
                            val intent = Intent(
                                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                Uri.parse("package:$packageName")
                            )
                            startActivity(intent)
                        }.onFailure {
                            runCatching {
                                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            }
                        }
                    },
                    onToggleOffline = { next -> session.setPreferOffline(next) },
                    onToggleReleaseBuild = { next -> session.setReleaseBuildMode(next) },
                    onClearChat = { session.clearChat() },
                    onStopGenerating = { LunaBuildService.stopActiveWork(this@MainActivity) },
                    onCancelDownload = { LunaBuildService.stopActiveWork(this@MainActivity) },
                    onNavigateBackToBackground = { moveTaskToBack(true) },
                    onSaveEditedFile = { path, content -> session.saveEditedFile(path, content) },
                    onRestoreBackup = { snapId -> session.restoreBackup(snapId) },
                    onApplyPatches = { msgId, patches -> session.applyManualPatches(msgId, patches) },
                    onBuildApk = { LunaBuildService.startBuildOnly(this@MainActivity) },
                    onInstallApk = {
                        session.apkBuilder.launchSystemApkInstaller()
                            .onFailure { err -> session.updateState { it.copy(statusBanner = err.message) } }
                    },
                    onDownloadApk = { apkSaver.launch("luna-generated-app.apk") },
                    onExportProjectZip = { zipExporter.launch("luna-project.zip") },
                    onDownload15BModel = {
                        LunaBuildService.startModelDownload(
                            this@MainActivity,
                            LunaEngineRouter.MODEL_1_5B_URL,
                            "Qwen2.5-Coder 1.5B"
                        )
                    },
                    onDownload3BModel = {
                        LunaBuildService.startModelDownload(
                            this@MainActivity,
                            LunaEngineRouter.MODEL_3B_URL,
                            "Qwen2.5-Coder 3B"
                        )
                    },
                    onImportOfflineModel = { filePicker.launch(arrayOf("*/*")) },
                    onSendMessage = { prompt ->
                        LunaBuildService.startPromptAndBuild(this@MainActivity, prompt)
                    }
                )
            }
        }
    }
}
EOF

# 2. Update LunaBuildService.kt with live 1.5s elapsed heartbeat & elevated thread priority
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/service/LunaBuildService.kt
package com.luna.aibuilder.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.Process
import androidx.core.app.NotificationCompat
import com.luna.aibuilder.MainActivity
import com.luna.aibuilder.data.LunaExecutionMode
import com.luna.aibuilder.data.LunaSessionManager
import com.luna.aibuilder.data.LunaStreamEvent
import com.luna.aibuilder.data.RepairRecord
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.catch
import java.util.UUID

class LunaBuildService : Service() {

    companion object {
        private const val CHANNEL_ID = "luna_background_worker"
        private const val PROGRESS_NOTIF_ID = 1001
        private const val DONE_NOTIF_ID = 1002

        const val ACTION_PROMPT_AND_BUILD = "com.luna.aibuilder.ACTION_PROMPT_AND_BUILD"
        const val ACTION_BUILD_ONLY = "com.luna.aibuilder.ACTION_BUILD_ONLY"
        const val ACTION_DOWNLOAD_MODEL = "com.luna.aibuilder.ACTION_DOWNLOAD_MODEL"
        const val ACTION_STOP_WORK = "com.luna.aibuilder.ACTION_STOP_WORK"

        const val EXTRA_PROMPT = "extra_prompt"
        const val EXTRA_MODEL_URL = "extra_model_url"
        const val EXTRA_MODEL_LABEL = "extra_model_label"

        fun startPromptAndBuild(context: Context, prompt: String) {
            val intent = Intent(context, LunaBuildService::class.java).apply {
                action = ACTION_PROMPT_AND_BUILD
                putExtra(EXTRA_PROMPT, prompt)
            }
            startForegroundCompat(context, intent)
        }

        fun startBuildOnly(context: Context) {
            val intent = Intent(context, LunaBuildService::class.java).apply {
                action = ACTION_BUILD_ONLY
            }
            startForegroundCompat(context, intent)
        }

        fun startModelDownload(context: Context, url: String, label: String) {
            val intent = Intent(context, LunaBuildService::class.java).apply {
                action = ACTION_DOWNLOAD_MODEL
                putExtra(EXTRA_MODEL_URL, url)
                putExtra(EXTRA_MODEL_LABEL, label)
            }
            startForegroundCompat(context, intent)
        }

        fun stopActiveWork(context: Context) {
            val intent = Intent(context, LunaBuildService::class.java).apply {
                action = ACTION_STOP_WORK
            }
            context.startService(intent)
        }

        private fun startForegroundCompat(context: Context, intent: Intent) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }
    }

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var activeJob: Job? = null
    private lateinit var session: LunaSessionManager
    private var wakeLock: PowerManager.WakeLock? = null

    @Volatile
    private var liveStageLabel: String = "Working..."

    override fun onCreate() {
        super.onCreate()
        session = LunaSessionManager.getInstance(applicationContext)
        createNotificationChannel()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP_WORK -> {
                session.userStopped = true
                session.router.cancelCurrentGeneration()
                activeJob?.cancel()
                session.updateState {
                    it.copy(
                        isStreaming = false,
                        isBuildingApk = false,
                        downloadProgress = null,
                        currentBuildStage = null,
                        statusBanner = "Stopped."
                    )
                }
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_PROMPT_AND_BUILD -> {
                val prompt = intent.getStringExtra(EXTRA_PROMPT).orEmpty()
                if (prompt.isNotBlank()) {
                    liveStageLabel = "Thinking..."
                    promoteToForeground("Luna AI working in background...")
                    launchWork { executeBuildPipeline(prompt) }
                }
            }

            ACTION_BUILD_ONLY -> {
                liveStageLabel = "Compiling APK..."
                promoteToForeground("Compiling APK in background...")
                launchWork { executeBuildPipeline(null) }
            }

            ACTION_DOWNLOAD_MODEL -> {
                val url = intent.getStringExtra(EXTRA_MODEL_URL).orEmpty()
                val label = intent.getStringExtra(EXTRA_MODEL_LABEL).orEmpty()
                if (url.isNotBlank()) {
                    liveStageLabel = "Downloading $label..."
                    promoteToForeground("Downloading $label...")
                    launchWork { executeModelDownload(url, label) }
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun launchWork(block: suspend () -> Unit) {
        activeJob?.cancel()
        activeJob = serviceScope.launch {
            Process.setThreadPriority(Process.THREAD_PRIORITY_DEFAULT)
            acquireWakeLock()
            val startMs = System.currentTimeMillis()
            val heartbeat = launch {
                while (isActive) {
                    delay(1500)
                    val sec = (System.currentTimeMillis() - startMs) / 1000L
                    val msg = "$liveStageLabel (${sec}s)"
                    updateProgressNotif(msg)
                    if (session.state.value.isStreaming || session.state.value.isBuildingApk) {
                        session.updateState {
                            it.copy(statusBanner = "Running in background (${sec}s) — safe to switch apps")
                        }
                    }
                }
            }
            try {
                block()
            } finally {
                heartbeat.cancel()
                releaseWakeLock()
                withContext(Dispatchers.Main) {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                }
            }
        }
    }

    private fun acquireWakeLock() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "LunaAIBuilder::BuildWakeLock").apply {
            acquire(15 * 60 * 1000L)
        }
    }

    private fun releaseWakeLock() {
        runCatching {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        }
        wakeLock = null
    }

    private fun promoteToForeground(text: String) {
        val notif = buildNotification("Luna AI Builder", text, ongoing = true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(PROGRESS_NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(PROGRESS_NOTIF_ID, notif)
        }
    }

    private fun updateProgressNotif(text: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(PROGRESS_NOTIF_ID, buildNotification("Luna AI Builder", text, ongoing = true))
    }

    private fun postCompletionNotif(title: String, text: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(DONE_NOTIF_ID, buildNotification(title, text, ongoing = false))
    }

    private fun buildNotification(title: String, body: String, ongoing: Boolean): Notification {
        val openAppIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            this, 0, openAppIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val stopIntent = Intent(this, LunaBuildService::class.java).apply { action = ACTION_STOP_WORK }
        val stopPi = PendingIntent.getService(
            this, 1, stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setContentIntent(pi)
            .setOngoing(ongoing)
            .setOnlyAlertOnce(ongoing)
            .setAutoCancel(!ongoing)

        if (ongoing) {
            builder.addAction(android.R.drawable.ic_media_pause, "Stop", stopPi)
        }
        return builder.build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "Luna AI Background Tasks",
                NotificationManager.IMPORTANCE_LOW
            )
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(ch)
        }
    }

    private suspend fun executeModelDownload(url: String, label: String) {
        session.updateState {
            it.copy(downloadProgress = 0, statusBanner = "Downloading $label in background...")
        }
        session.router.downloadOfflineModel(url, label)
            .catch { err ->
                session.updateState {
                    it.copy(downloadProgress = null, statusBanner = "Download error: ${err.message}")
                }
                postCompletionNotif("Luna Download Failed", err.message ?: "Error")
            }
            .collect { pct ->
                liveStageLabel = "Downloading $label: $pct%"
                session.updateState {
                    it.copy(
                        downloadProgress = if (pct < 100) pct else null,
                        statusBanner = if (pct < 100) "Downloading $label: $pct%" else "Model ready!"
                    )
                }
                if (pct == 100) {
                    session.store.savePreferOffline(true)
                    val activeLabel = session.router.getInstalledModelLabel()
                    session.updateState {
                        it.copy(
                            preferOffline = true,
                            offlineModelLabel = activeLabel,
                            statusBanner = "$activeLabel installed & ready!"
                        )
                    }
                    postCompletionNotif("Luna Model Ready", "$activeLabel is ready for offline coding.")
                }
            }
    }

    private suspend fun executeBuildPipeline(initialUserPrompt: String?) {
        val modeNow = session.activeMode()
        session.userStopped = false

        val replyId = UUID.randomUUID().toString()
        if (initialUserPrompt != null) {
            session.patchEngine.applyPromptMetadata(initialUserPrompt)
            val userMsg = com.luna.aibuilder.data.ChatMessage(
                id = UUID.randomUUID().toString(),
                isUser = true,
                text = initialUserPrompt,
                modeUsed = modeNow
            )
            val replyMsg = com.luna.aibuilder.data.ChatMessage(
                id = replyId,
                isUser = false,
                text = "Thinking (running safely in background)...",
                modeUsed = modeNow
            )
            session.updateState {
                it.copy(
                    messages = it.messages + userMsg + replyMsg,
                    projectFiles = session.patchEngine.listProjectFiles(),
                    statusBanner = "Running in background — safe to switch apps"
                )
            }
            session.persistMessages()
        } else {
            val replyMsg = com.luna.aibuilder.data.ChatMessage(
                id = replyId,
                isUser = false,
                text = "Inspecting & building APK in background...",
                modeUsed = modeNow
            )
            session.updateState { it.copy(messages = it.messages + replyMsg) }
        }

        var currentPrompt = initialUserPrompt
        val seenErrorSignatures = mutableSetOf<String>()

        for (attempt in 0..5) {
            if (session.userStopped) {
                session.updateMessageById(replyId) { it.copy(text = "(Stopped by user)") }
                session.persistMessages()
                return
            }

            if (currentPrompt != null) {
                session.updateState { it.copy(isStreaming = true) }
                val acc = StringBuilder()
                var completedText: String? = null
                var streamError: String? = null

                val snapshotState = session.state.value
                session.router.streamChat(
                    session.conversationId,
                    currentPrompt,
                    snapshotState.projectFiles,
                    snapshotState.messages,
                    modeNow
                ).collect { event ->
                    when (event) {
                        is LunaStreamEvent.Token -> {
                            if (event.text.startsWith("Generating app code")) {
                                val prefix = if (attempt == 0) "Creating app..." else "Repairing error (try $attempt)..."
                                val status = "$prefix ${event.text.substringAfter("... ", "")}"
                                liveStageLabel = status
                                session.updateMessageById(replyId) { it.copy(text = status) }
                            } else {
                                acc.append(event.text)
                                liveStageLabel = "Replying (${acc.length} chars)..."
                                session.updateMessageById(replyId) { it.copy(text = acc.toString()) }
                            }
                        }
                        is LunaStreamEvent.Completed -> completedText = event.fullText
                        is LunaStreamEvent.Error -> streamError = event.message
                    }
                }
                session.updateState { it.copy(isStreaming = false) }

                if (session.userStopped) {
                    session.updateMessageById(replyId) { it.copy(text = "(Stopped by user)") }
                    session.persistMessages()
                    return
                }

                if (streamError != null) {
                    session.updateMessageById(replyId) { it.copy(text = streamError!!) }
                    session.persistMessages()
                    postCompletionNotif("Luna AI Finished", streamError!!.take(80))
                    return
                }

                val fullText = completedText ?: ""
                val patches = session.patchEngine.parsePatches(fullText)
                if (patches.isEmpty()) {
                    session.updateMessageById(replyId) { it.copy(text = fullText) }
                    session.persistMessages()
                    session.updateState { it.copy(statusBanner = null) }
                    postCompletionNotif("Luna AI Replied", fullText.take(90))
                    return
                }

                val applyRes = session.patchEngine.applyPatchesSafely(
                    patches,
                    snapshotReason = if (attempt == 0) "Before Build" else "Repair #$attempt"
                )
                if (applyRes.isFailure) {
                    val errText = "Patch rejected: ${applyRes.exceptionOrNull()?.message}"
                    session.updateMessageById(replyId) { it.copy(text = errText, proposedPatches = patches) }
                    session.persistMessages()
                    postCompletionNotif("Luna Patch Error", errText)
                    return
                }

                session.updateState {
                    it.copy(
                        projectFiles = session.patchEngine.listProjectFiles(),
                        backups = session.backupManager.listSnapshots()
                    )
                }
                session.updateMessageById(replyId) { it.copy(proposedPatches = patches, patchesApplied = true) }
            }

            liveStageLabel = "Pre-build check..."
            session.updateState { it.copy(currentBuildStage = "Pre-build Inspection...") }
            val preReport = session.preBuildInspector.inspectAndAutoPrepare()
            val latestFiles = session.patchEngine.listProjectFiles()
            session.updateState {
                it.copy(
                    projectFiles = latestFiles,
                    statusBanner = if (preReport.autoFixedItems.isNotEmpty())
                        preReport.autoFixedItems.joinToString(" • ") else it.statusBanner
                )
            }

            var rawBuildError: String? = null
            if (!preReport.passed) {
                rawBuildError = "Pre-build check found issues:\n" + preReport.blockingIssues.joinToString("\n")
            } else {
                session.updateState { it.copy(isBuildingApk = true) }
                liveStageLabel = "Compiling APK..."
                session.updateMessageById(replyId) {
                    it.copy(
                        text = if (attempt == 0) "Code ready! Compiling APK in background..."
                        else "Repair #$attempt applied! Re-compiling APK..."
                    )
                }
                session.persistMessages()

                val releaseMode = session.state.value.releaseBuildMode
                val buildRes = if (modeNow == LunaExecutionMode.CLOUD && session.apkBuilder.isCloudBuildConfigured()) {
                    session.apkBuilder.buildApkOnline(latestFiles) { st ->
                        val msg = "${st.stageName}: ${st.detail} (${st.elapsedMs}ms)"
                        liveStageLabel = msg
                        session.updateState { it.copy(currentBuildStage = msg) }
                    }
                } else {
                    session.apkBuilder.buildApkLocallyOnPhone(latestFiles, releaseMode) { st ->
                        val msg = "${st.stageName}: ${st.detail} (${st.elapsedMs}ms)"
                        liveStageLabel = msg
                        session.updateState { it.copy(currentBuildStage = msg) }
                    }
                }

                session.updateState { it.copy(isBuildingApk = false, currentBuildStage = null) }

                if (buildRes.isSuccess) {
                    val info = buildRes.getOrThrow()
                    val rec = if (attempt > 0) {
                        listOf(RepairRecord(attempt, "Resolved compile issue", listOf("MainActivity.java"), true))
                    } else emptyList()

                    session.updateState {
                        it.copy(
                            lastBuiltApk = info,
                            hasBuiltApk = true,
                            repairHistory = it.repairHistory + rec,
                            statusBanner = "${info.buildModeLabel} ready (${info.sizeBytes / 1024} KB) in ${info.totalDurationMs / 1000.0}s!"
                        )
                    }
                    session.updateMessageById(replyId) {
                        it.copy(
                            text = "Build succeeded (${info.buildModeLabel}, ${info.sizeBytes / 1024} KB, verified in ${info.totalDurationMs / 1000.0}s).\nTap Install APK or Save above.",
                            technicalLog = info.stageTimings.joinToString("\n") { s ->
                                "${s.stageName}: ${s.detail} (${s.elapsedMs}ms)"
                            }
                        )
                    }
                    session.persistMessages()
                    postCompletionNotif(
                        "APK Built & Ready to Install!",
                        "${info.buildModeLabel} (${info.sizeBytes / 1024} KB) finished. Tap to install."
                    )
                    return
                }
                rawBuildError = buildRes.exceptionOrNull()?.message ?: "Unknown compile error"
            }

            val errorSig = rawBuildError.lines().firstOrNull {
                it.contains("ERROR") || it.contains("error:") || it.contains("Pre-build")
            } ?: rawBuildError.take(120)

            val readable = session.apkBuilder.localCompiler.formatReadableError(rawBuildError)
            session.updateState {
                it.copy(
                    repairHistory = it.repairHistory + RepairRecord(
                        attempt + 1, readable, listOf("MainActivity.java"), false
                    )
                )
            }

            if (seenErrorSignatures.contains(errorSig) || attempt == 5) {
                val failBanner = if (seenErrorSignatures.contains(errorSig))
                    "Stopped circular repair loop (same error repeated)."
                else "Reached safety limit after 5 repair attempts."

                session.updateState { it.copy(statusBanner = failBanner) }
                session.updateMessageById(replyId) {
                    it.copy(
                        text = "Could not complete build automatically:\n$readable",
                        technicalLog = rawBuildError
                    )
                }
                session.persistMessages()
                postCompletionNotif("Luna Build Stopped", readable.take(80))
                return
            }
            seenErrorSignatures.add(errorSig)

            liveStageLabel = "Auto-repairing (${attempt + 1}/5)..."
            session.updateState { it.copy(statusBanner = "Auto-repairing (${attempt + 1}/5)...") }
            session.updateMessageById(replyId) {
                it.copy(text = "Detected issue: $readable\nRepairing automatically in background...")
            }
            currentPrompt =
                "Fix this exact issue in MainActivity.java while preserving all existing features. " +
                "Use ONLY programmatic Android Views (FrameLayout, LinearLayout, TextView, Button, ImageView). " +
                "NEVER use R.layout, R.id, or androidx:\n${rawBuildError.take(750)}"
        }
    }

    override fun onDestroy() {
        releaseWakeLock()
        serviceScope.cancel()
        super.onDestroy()
    }
}
EOF

echo "Part 2 (Background live heartbeat + Battery Exemption) complete!"
