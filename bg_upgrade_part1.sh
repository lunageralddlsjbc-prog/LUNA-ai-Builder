#!/usr/bin/env bash
set -e

mkdir -p android-app/app/src/main/java/com/luna/aibuilder/service

# 1. AndroidManifest.xml: Foreground service (dataSync), Notifications (Android 13+), WakeLock
cat << 'EOF' > android-app/app/src/main/AndroidManifest.xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_DATA_SYNC" />
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
    <uses-permission android:name="android.permission.WAKE_LOCK" />

    <application
        android:allowBackup="false"
        android:label="Luna AI Builder"
        android:networkSecurityConfig="@xml/network_security_config"
        android:supportsRtl="true"
        android:theme="@android:style/Theme.Material.NoActionBar">

        <provider
            android:name="androidx.core.content.FileProvider"
            android:authorities="${applicationId}.fileprovider"
            android:exported="false"
            android:grantUriPermissions="true">
            <meta-data
                android:name="android.support.FILE_PROVIDER_PATHS"
                android:resource="@xml/file_paths" />
        </provider>

        <service
            android:name=".service.LunaBuildService"
            android:exported="false"
            android:foregroundServiceType="dataSync" />

        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:launchMode="singleTask"
            android:configChanges="orientation|screenSize|screenLayout|keyboardHidden"
            android:windowSoftInputMode="adjustResize">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
EOF

# 2. LunaSessionManager.kt: Shared app-wide state so leaving to Facebook never loses progress
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/LunaSessionManager.kt
package com.luna.aibuilder.data

import android.content.Context
import android.net.Uri
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File
import java.util.UUID

data class LunaUiState(
    val messages: List<ChatMessage> = emptyList(),
    val projectFiles: List<ProjectFile> = emptyList(),
    val backups: List<BackupSnapshot> = emptyList(),
    val repairHistory: List<RepairRecord> = emptyList(),
    val lastBuiltApk: BuiltApkInfo? = null,
    val currentBuildStage: String? = null,
    val preferOffline: Boolean = true,
    val releaseBuildMode: Boolean = false,
    val isStreaming: Boolean = false,
    val isBuildingApk: Boolean = false,
    val hasBuiltApk: Boolean = false,
    val offlineModelLabel: String = "Not installed",
    val downloadProgress: Int? = null,
    val statusBanner: String? = null
)

class LunaSessionManager private constructor(private val appContext: Context) {

    companion object {
        @Volatile
        private var INSTANCE: LunaSessionManager? = null

        fun getInstance(context: Context): LunaSessionManager {
            return INSTANCE ?: synchronized(this) {
                INSTANCE ?: LunaSessionManager(context.applicationContext).also { INSTANCE = it }
            }
        }
    }

    val workspaceDir = File(appContext.filesDir, "luna_workspace")
    val backupManager = ProjectBackupManager(workspaceDir, File(appContext.filesDir, "luna_backups"))
    val preBuildInspector = PreBuildInspector(workspaceDir)
    val patchEngine = ProjectPatchEngine(workspaceDir, backupManager)
    val router = LunaEngineRouter(appContext)
    val store = ConversationStore(appContext)
    val apkBuilder = ApkBuilderClient(appContext)
    val conversationId: String = UUID.randomUUID().toString()

    @Volatile
    var userStopped: Boolean = false

    private val _state = MutableStateFlow(LunaUiState())
    val state: StateFlow<LunaUiState> = _state.asStateFlow()

    init {
        patchEngine.seedSampleProjectIfEmpty()
        val preferOff = store.loadPreferOffline(defaultValue = true)
        val saved = store.loadMessages(patchEngine)
        val initialMessages = if (saved.isNotEmpty()) saved else listOf(
            ChatMessage(
                id = "welcome",
                isUser = false,
                text = "Welcome to Luna AI Builder. Import your local .gguf model in (i), describe any app, and feel free to switch apps—Luna keeps building in the background!",
                modeUsed = router.resolveMode(preferOff)
            )
        )
        _state.value = LunaUiState(
            messages = initialMessages,
            projectFiles = patchEngine.listProjectFiles(),
            backups = backupManager.listSnapshots(),
            preferOffline = preferOff,
            hasBuiltApk = apkBuilder.hasBuiltApk(),
            offlineModelLabel = router.getInstalledModelLabel()
        )
    }

    fun updateState(transform: (LunaUiState) -> LunaUiState) {
        _state.value = transform(_state.value)
    }

    fun activeMode(): LunaExecutionMode = router.resolveMode(_state.value.preferOffline)

    fun setPreferOffline(next: Boolean) {
        store.savePreferOffline(next)
        updateState {
            it.copy(
                preferOffline = next,
                statusBanner = if (next) "Switched to OFFLINE (project & chats preserved)."
                else "Switched to ONLINE (project & chats preserved)."
            )
        }
    }

    fun setReleaseBuildMode(next: Boolean) {
        updateState { it.copy(releaseBuildMode = next) }
    }

    fun clearChat() {
        store.clearMessages()
        val cleared = listOf(
            ChatMessage(
                id = UUID.randomUUID().toString(),
                isUser = false,
                text = "Chat cleared. Your project files and backups remain safely preserved.",
                modeUsed = activeMode()
            )
        )
        store.saveMessages(cleared)
        updateState { it.copy(messages = cleared) }
    }

    fun saveEditedFile(path: String, content: String) {
        patchEngine.updateSingleFileFromEditor(path, content)
            .onSuccess { msg ->
                updateState {
                    it.copy(
                        projectFiles = patchEngine.listProjectFiles(),
                        backups = backupManager.listSnapshots(),
                        statusBanner = msg
                    )
                }
            }
            .onFailure { err -> updateState { it.copy(statusBanner = err.message) } }
    }

    fun restoreBackup(snapId: String) {
        backupManager.restoreSnapshot(snapId)
            .onSuccess { msg ->
                updateState {
                    it.copy(
                        projectFiles = patchEngine.listProjectFiles(),
                        statusBanner = msg
                    )
                }
            }
            .onFailure { err -> updateState { it.copy(statusBanner = err.message) } }
    }

    fun applyManualPatches(msgId: String, patches: List<CodePatch>) {
        patchEngine.applyPatchesSafely(patches)
            .onSuccess { msg ->
                val updatedMsgs = _state.value.messages.map {
                    if (it.id == msgId) it.copy(patchesApplied = true) else it
                }
                store.saveMessages(updatedMsgs)
                updateState {
                    it.copy(
                        messages = updatedMsgs,
                        projectFiles = patchEngine.listProjectFiles(),
                        backups = backupManager.listSnapshots(),
                        statusBanner = msg
                    )
                }
            }
            .onFailure { err -> updateState { it.copy(statusBanner = "Patch rejected: ${err.message}") } }
    }

    suspend fun importModel(uri: Uri) {
        updateState { it.copy(statusBanner = "Importing .gguf model from phone...") }
        router.importLocalModelFromUri(uri)
            .onSuccess { msg ->
                store.savePreferOffline(true)
                updateState {
                    it.copy(
                        preferOffline = true,
                        offlineModelLabel = router.getInstalledModelLabel(),
                        statusBanner = msg
                    )
                }
            }
            .onFailure { err ->
                updateState { it.copy(statusBanner = "Import failed: ${err.message}") }
            }
    }

    fun updateMessageById(id: String, transform: (ChatMessage) -> ChatMessage) {
        updateState { cur ->
            val nextMsgs = cur.messages.map { if (it.id == id) transform(it) else it }
            cur.copy(messages = nextMsgs)
        }
    }

    fun persistMessages() {
        store.saveMessages(_state.value.messages)
    }
}
EOF

# 3. LunaBuildService.kt: Foreground Service so AI + APK build continues while using Facebook/other apps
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
                    promoteToForeground("Luna AI is working in background...")
                    launchWork { executeBuildPipeline(prompt) }
                }
            }

            ACTION_BUILD_ONLY -> {
                promoteToForeground("Luna AI is compiling APK in background...")
                launchWork { executeBuildPipeline(null) }
            }

            ACTION_DOWNLOAD_MODEL -> {
                val url = intent.getStringExtra(EXTRA_MODEL_URL).orEmpty()
                val label = intent.getStringExtra(EXTRA_MODEL_LABEL).orEmpty()
                if (url.isNotBlank()) {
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
            acquireWakeLock()
            try {
                block()
            } finally {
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
                updateProgressNotif("Downloading $label: $pct%")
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
                    statusBanner = "Running in background — safe to switch to other apps!"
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
                                updateProgressNotif(status)
                                session.updateMessageById(replyId) { it.copy(text = status) }
                            } else {
                                acc.append(event.text)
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

            // Pre-build & Compile
            updateProgressNotif("Pre-build inspection & APK compiling...")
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
                        updateProgressNotif(msg)
                        session.updateState { it.copy(currentBuildStage = msg) }
                    }
                } else {
                    session.apkBuilder.buildApkLocallyOnPhone(latestFiles, releaseMode) { st ->
                        val msg = "${st.stageName}: ${st.detail} (${st.elapsedMs}ms)"
                        updateProgressNotif(msg)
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

            updateProgressNotif("Auto-repairing compile error (${attempt + 1}/5)...")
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

echo "Part 1 (Manifest + SessionManager + Foreground Service) complete!"
