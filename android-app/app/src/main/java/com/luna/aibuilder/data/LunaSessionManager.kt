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
        Thread { router.warmupOfflineModelIfPresent() }.start()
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
