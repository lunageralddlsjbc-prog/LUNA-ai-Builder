#!/usr/bin/env bash
set -e

# 1. Add REQUEST_IGNORE_BATTERY_OPTIMIZATIONS permission to AndroidManifest.xml
if ! grep -q "REQUEST_IGNORE_BATTERY_OPTIMIZATIONS" android-app/app/src/main/AndroidManifest.xml; then
  sed -i 's|<uses-permission android:name="android.permission.WAKE_LOCK" />|<uses-permission android:name="android.permission.WAKE_LOCK" />\n    <uses-permission android:name="android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS" />|' android-app/app/src/main/AndroidManifest.xml
fi

# 2. Update LunaScreen.kt with Luna Orb, typing wave, pulsing cursor, spring message entrance & unpaused background banner
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt
package com.luna.aibuilder.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.*
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.slideInVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Build
import androidx.compose.material.icons.filled.Close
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
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.luna.aibuilder.data.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LunaBuilderScreen(
    uiState: LunaUiState,
    activeMode: LunaExecutionMode,
    isBatteryUnrestricted: Boolean,
    onRequestBatteryUnrestricted: () -> Unit,
    onToggleOffline: (Boolean) -> Unit,
    onToggleReleaseBuild: (Boolean) -> Unit,
    onSendMessage: (String) -> Unit,
    onStopGenerating: () -> Unit,
    onCancelDownload: () -> Unit,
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

    val isWorking = uiState.isStreaming || uiState.isBuildingApk

    LaunchedEffect(uiState.messages.size, uiState.messages.lastOrNull()?.text?.length) {
        if (uiState.messages.isNotEmpty()) {
            listState.animateScrollToItem(uiState.messages.lastIndex)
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
                        LunaAnimatedOrb(isActive = isWorking)
                        Spacer(Modifier.width(8.dp))
                        Text("LUNA", fontWeight = FontWeight.Bold)
                        Spacer(Modifier.width(8.dp))
                        AssistChip(
                            onClick = { onToggleOffline(!uiState.preferOffline) },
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
                        enabled = !isWorking,
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)
                    ) {
                        Icon(Icons.Default.Build, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text(
                            if (uiState.isBuildingApk) "Building..."
                            else if (uiState.releaseBuildMode) "Build Release" else "Build APK",
                            fontSize = 12.sp
                        )
                    }

                    if (uiState.hasBuiltApk) {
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

            if (!isBatteryUnrestricted) {
                Surface(
                    color = Color(0xFF2D2246),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable { onRequestBatteryUnrestricted() }
                ) {
                    Text(
                        text = "Tap here to allow unrestricted background CPU so Luna never pauses when switching to Facebook/other apps.",
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                        fontSize = 11.sp,
                        color = Color(0xFFD6C4FF)
                    )
                }
            }

            AnimatedVisibility(visible = uiState.isBuildingApk) {
                Column {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                    if (uiState.currentBuildStage != null) {
                        Text(
                            text = uiState.currentBuildStage,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
                            fontSize = 11.sp,
                            color = MaterialTheme.colorScheme.primary
                        )
                    }
                }
            }

            AnimatedVisibility(visible = uiState.statusBanner != null) {
                Surface(color = MaterialTheme.colorScheme.secondaryContainer) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        if (isWorking) {
                            PulsingDot(color = Color(0xFFB7A6FF))
                            Spacer(Modifier.width(8.dp))
                        }
                        Text(
                            text = uiState.statusBanner.orEmpty(),
                            modifier = Modifier.weight(1f),
                            fontSize = 12.sp
                        )
                        if (uiState.downloadProgress != null) {
                            IconButton(
                                onClick = onCancelDownload,
                                modifier = Modifier.size(24.dp)
                            ) {
                                Icon(Icons.Default.Close, contentDescription = "Cancel Download", modifier = Modifier.size(16.dp))
                            }
                        }
                    }
                }
            }

            if (uiState.lastBuiltApk != null && !uiState.isBuildingApk) {
                val info = uiState.lastBuiltApk
                Surface(tonalElevation = 1.dp) {
                    Text(
                        text = "${info.buildModeLabel} • ${info.sizeBytes / 1024} KB • " +
                               "Verified: ${info.signatureVerified} • ${info.totalDurationMs / 1000.0}s",
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 4.dp),
                        fontSize = 10.sp,
                        color = Color(0xFFB7A6FF)
                    )
                }
            }

            if (uiState.downloadProgress != null) {
                LinearProgressIndicator(
                    progress = { uiState.downloadProgress / 100f },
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
                    items(uiState.messages, key = { it.id }) { msg ->
                        val isLastLive = isWorking && msg.id == uiState.messages.lastOrNull()?.id && !msg.isUser
                        MessageBubble(
                            message = msg,
                            isActivelyStreaming = isLastLive,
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
                    if (isWorking) {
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
                                "Code Editor (${uiState.projectFiles.size} files)",
                                style = MaterialTheme.typography.titleMedium
                            )
                            TextButton(onClick = onExportProjectZip) {
                                Text("Export ZIP")
                            }
                        }
                    }
                    items(uiState.projectFiles, key = { it.path }) { file ->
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
                    Text("Recent Repairs (${uiState.repairHistory.size})", fontWeight = FontWeight.Bold, fontSize = 13.sp)
                    if (uiState.repairHistory.isEmpty()) {
                        Text("No repair attempts recorded in this session.", fontSize = 12.sp, color = Color.Gray)
                    } else {
                        uiState.repairHistory.takeLast(5).forEach { rec ->
                            Text(
                                "• Try #${rec.attempt}: ${rec.errorSummary.take(80)} " +
                                "[${if (rec.succeeded) "Fixed" else "Failed"}]",
                                fontSize = 11.sp
                            )
                        }
                    }
                    HorizontalDivider()
                    Text("Automatic Backups (${uiState.backups.size})", fontWeight = FontWeight.Bold, fontSize = 13.sp)
                    if (uiState.backups.isEmpty()) {
                        Text("Backups are created automatically before edits.", fontSize = 12.sp, color = Color.Gray)
                    } else {
                        uiState.backups.forEach { snap ->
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
            title = { Text("Luna AI Engine & Local Models") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        "• First-party engine—no external AI accounts or API keys.\n" +
                        "• Tip: Keep your .gguf file in Downloads so importing after reinstalling takes seconds.\n" +
                        "• Background Mode keeps running with a live notification timer when switching apps.",
                        fontSize = 12.sp
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text("Release APK Signing (V2+V3)", fontSize = 13.sp)
                        Switch(
                            checked = uiState.releaseBuildMode,
                            onCheckedChange = onToggleReleaseBuild
                        )
                    }
                    Text(
                        text = "Active Model: ${uiState.offlineModelLabel}",
                        fontWeight = FontWeight.Bold,
                        fontSize = 13.sp
                    )
                    Button(
                        onClick = {
                            showAboutDialog = false
                            onImportOfflineModel()
                        },
                        enabled = uiState.downloadProgress == null,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text("Import .gguf File from Phone (Fast)")
                    }
                    if (uiState.downloadProgress != null) {
                        OutlinedButton(
                            onClick = {
                                showAboutDialog = false
                                onCancelDownload()
                            },
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Text("Cancel Active Download (${uiState.downloadProgress}%)")
                        }
                    } else {
                        OutlinedButton(
                            onClick = {
                                showAboutDialog = false
                                onDownload3BModel()
                            },
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Text("Download Smarter 3B Coder (~1.93 GB)")
                        }
                        OutlinedButton(
                            onClick = {
                                showAboutDialog = false
                                onDownload15BModel()
                            },
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Text("Download Fast 1.5B Coder (~986 MB)")
                        }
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
private fun LunaAnimatedOrb(isActive: Boolean) {
    val infinite = rememberInfiniteTransition(label = "lunaOrb")
    val pulse by infinite.animateFloat(
        initialValue = 0.85f,
        targetValue = if (isActive) 1.22f else 1.02f,
        animationSpec = infiniteRepeatable(
            animation = tween(if (isActive) 650 else 2000, easing = FastOutSlowInEasing),
            repeatMode = RepeatMode.Reverse
        ),
        label = "orbPulse"
    )
    Canvas(
        modifier = Modifier
            .size(22.dp)
            .scale(pulse)
    ) {
        drawCircle(
            brush = Brush.radialGradient(
                colors = listOf(Color(0xFFE2D4FF), Color(0xFF9E7BFF), Color(0xFF4A2B99))
            )
        )
    }
}

@Composable
private fun PulsingDot(color: Color) {
    val infinite = rememberInfiniteTransition(label = "dot")
    val alpha by infinite.animateFloat(
        initialValue = 0.3f,
        targetValue = 1.0f,
        animationSpec = infiniteRepeatable(
            animation = tween(600, easing = FastOutSlowInEasing),
            repeatMode = RepeatMode.Reverse
        ),
        label = "dotAlpha"
    )
    Box(
        modifier = Modifier
            .size(8.dp)
            .alpha(alpha)
            .clip(CircleShape)
            .background(color)
    )
}

@Composable
private fun TypingThreeDots() {
    val infinite = rememberInfiniteTransition(label = "dots")
    Row(
        horizontalArrangement = Arrangement.spacedBy(5.dp),
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.padding(vertical = 4.dp)
    ) {
        for (i in 0..2) {
            val offset by infinite.animateFloat(
                initialValue = 0f,
                targetValue = -5f,
                animationSpec = infiniteRepeatable(
                    animation = tween(450, delayMillis = i * 130, easing = FastOutSlowInEasing),
                    repeatMode = RepeatMode.Reverse
                ),
                label = "dot$i"
            )
            Box(
                modifier = Modifier
                    .offset(y = offset.dp)
                    .size(7.dp)
                    .clip(CircleShape)
                    .background(Color(0xFFB7A6FF))
            )
        }
    }
}

@Composable
private fun MessageBubble(
    message: ChatMessage,
    isActivelyStreaming: Boolean,
    onApply: () -> Unit,
    onBuildApk: () -> Unit
) {
    var showTechDetails by remember { mutableStateOf(false) }
    var visible by remember { mutableStateOf(false) }
    LaunchedEffect(message.id) { visible = true }

    val bg = if (message.isUser) MaterialTheme.colorScheme.primaryContainer
    else MaterialTheme.colorScheme.surfaceVariant

    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(tween(220)) + slideInVertically(
            animationSpec = spring(dampingRatio = Spring.DampingRatioLowBouncy, stiffness = Spring.StiffnessMediumLow),
            initialOffsetY = { it / 3 }
        )
    ) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            horizontalAlignment = if (message.isUser) Alignment.End else Alignment.Start
        ) {
            Box(
                modifier = Modifier
                    .widthIn(max = 330.dp)
                    .animateContentSize()
                    .background(bg, RoundedCornerShape(16.dp))
                    .padding(12.dp)
            ) {
                Column {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        if (!message.isUser && isActivelyStreaming) {
                            PulsingDot(Color(0xFFB7A6FF))
                            Spacer(Modifier.width(6.dp))
                        }
                        Text(
                            text = if (message.isUser) "You" else "Luna AI • ${message.modeUsed.badge}",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold
                        )
                    }
                    Spacer(Modifier.height(4.dp))

                    val isWaitingStart = isActivelyStreaming &&
                        (message.text.startsWith("Thinking") || message.text.startsWith("Creating app"))
                    if (isWaitingStart) {
                        Text(message.text, fontSize = 13.sp, color = Color(0xFFD6C4FF))
                        TypingThreeDots()
                    } else {
                        Row(verticalAlignment = Alignment.Bottom) {
                            Text(
                                text = if (isActivelyStreaming) "${message.text} ●" else message.text,
                                fontSize = 14.sp
                            )
                        }
                    }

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
                        AnimatedVisibility(
                            visible = showTechDetails,
                            enter = expandVertically() + fadeIn(),
                            exit = shrinkVertically() + fadeOut()
                        ) {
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
}
EOF

echo "Part 1 (Animations + Battery Exemption UI) ready!"
