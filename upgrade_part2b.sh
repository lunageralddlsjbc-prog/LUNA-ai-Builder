#!/usr/bin/env bash
set -e

# 1. LunaScreen.kt: Code Editor, Backups & Repairs History, Expandable Technical Logs, Build Stage & Debug/Release Toggle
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
    offlineModelInstalled: Boolean,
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
    onDownloadOfflineModel: () -> Unit,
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
                        Icon(Icons.Default.Info, contentDescription = "Engine & Build Settings")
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
                               "Verified: ${lastBuiltApk.signatureVerified} • ${lastBuiltApk.totalDurationMs / 1000.0}s\n" +
                               "Output: ${lastBuiltApk.filePath}",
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
            title = { Text("Luna AI Engine & Build Settings") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        "• First-party integrated intelligence (no external AI accounts or API keys).\n" +
                        "• LUNA OFFLINE runs Apache-2.0 Qwen2.5-Coder 1.5B + on-phone compiler.\n" +
                        "• LUNA ONLINE connects to your owner-hosted Luna backend when deployed.",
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
                        text = if (offlineModelInstalled) "Offline Model: Installed & Ready"
                        else "Offline Model: Not installed (~986 MB)",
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

# 2. MainActivity.kt: Pre-build inspection, circular error detection, smart autonomous repair, backups, build telemetry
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
                                    text = "Welcome to Luna AI Builder. Describe any app—Luna inspects resources, auto-repairs errors, verifies signatures, and builds installable APKs.",
                                    modeUsed = activeMode
                                )
                            )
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

                        // Pre-build inspection (creates missing drawables like flash_icon, validates XML/braces)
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

                            val buildRes = apkBuilder.buildApkLocallyOnPhone(
                                files = files,
                                releaseMode = releaseBuildMode,
                                onStage = { st ->
                                    runOnUiThread {
                                        currentBuildStage = "${st.stageName}: ${st.detail} (${st.elapsedMs}ms)"
                                    }
                                }
                            )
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
                                    text = "Build succeeded (${info.buildModeLabel}, ${info.sizeBytes / 1024} KB, signature verified in ${info.totalDurationMs / 1000.0}s).\nTap Install APK or Save above.",
                                    technicalLog = info.stageTimings.joinToString("\n") {
                                        "${it.stageName}: ${it.detail} (${it.elapsedMs}ms)"
                                    }
                                )
                                store.saveMessages(messages)
                                return
                            }
                            rawBuildError = buildRes.exceptionOrNull()?.message ?: "Unknown compile error"
                        }

                        // Circular error detection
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
                    offlineModelInstalled = offlineModelInstalled,
                    downloadProgress = downloadProgress,
                    statusBanner = banner,
                    onToggleOffline = { next ->
                        preferOffline = next
                        store.savePreferOffline(next)
                        banner = if (next) "Switched to LUNA OFFLINE (project & chats preserved)."
                        else "Switched to LUNA ONLINE (project & chats preserved)."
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

echo "Part 2B complete!"
