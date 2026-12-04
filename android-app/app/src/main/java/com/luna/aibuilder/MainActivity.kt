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
