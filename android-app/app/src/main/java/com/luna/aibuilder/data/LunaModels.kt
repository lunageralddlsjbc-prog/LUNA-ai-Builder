package com.luna.aibuilder.data

enum class LunaExecutionMode(val badge: String) {
    CLOUD("LUNA CLOUD"),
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
    val patchesApplied: Boolean = false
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
