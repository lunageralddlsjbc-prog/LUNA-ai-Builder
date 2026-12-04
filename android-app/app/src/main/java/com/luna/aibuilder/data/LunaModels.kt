package com.luna.aibuilder.data

enum class LunaExecutionMode(val badge: String) {
    CLOUD("LUNA ONLINE"),
    OFFLINE("LUNA OFFLINE")
}

data class ProjectFile(
    val path: String,
    val content: String
)

data class ChatMessage(
    val id: String,
    val isUser: Boolean,
    val text: String,
    val modeUsed: LunaExecutionMode,
    val proposedPatches: List<CodePatch> = emptyList(),
    val patchesApplied: Boolean = false,
    val technicalLog: String? = null
)

sealed class CodePatch {
    data class Modify(
        val path: String,
        val searchBlock: String,
        val replaceBlock: String
    ) : CodePatch()

    data class Create(
        val path: String,
        val content: String
    ) : CodePatch()
}

sealed class LunaStreamEvent {
    data class Token(val text: String) : LunaStreamEvent()
    data class Completed(val fullText: String) : LunaStreamEvent()
    data class Error(val message: String) : LunaStreamEvent()
}

data class PreBuildReport(
    val passed: Boolean,
    val autoFixedItems: List<String>,
    val blockingIssues: List<String>
)

data class BuildStageStatus(
    val stageName: String,
    val detail: String,
    val elapsedMs: Long
)

data class BuiltApkInfo(
    val filePath: String,
    val sizeBytes: Long,
    val packageName: String,
    val signatureVerified: Boolean,
    val buildModeLabel: String,
    val totalDurationMs: Long,
    val stageTimings: List<BuildStageStatus>
)

data class RepairRecord(
    val attempt: Int,
    val errorSummary: String,
    val filesModified: List<String>,
    val succeeded: Boolean
)
