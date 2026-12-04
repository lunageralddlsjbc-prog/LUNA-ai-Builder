package com.luna.aibuilder.data

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

class ConversationStore(private val context: Context) {

    private val historyFile: File
        get() = File(context.filesDir, "luna_conversations/chat_history.json")

    private val prefs = context.getSharedPreferences("luna_prefs", Context.MODE_PRIVATE)

    fun savePreferOffline(value: Boolean) {
        prefs.edit().putBoolean("prefer_offline", value).apply()
    }

    fun loadPreferOffline(defaultValue: Boolean): Boolean {
        return prefs.getBoolean("prefer_offline", defaultValue)
    }

    fun saveMessages(messages: List<ChatMessage>) {
        historyFile.parentFile?.mkdirs()
        val arr = JSONArray()
        messages.takeLast(100).forEach { msg ->
            arr.put(
                JSONObject()
                    .put("id", msg.id)
                    .put("isUser", msg.isUser)
                    .put("text", msg.text)
                    .put("modeUsed", msg.modeUsed.name)
                    .put("patchesApplied", msg.patchesApplied)
            )
        }
        historyFile.writeText(arr.toString())
    }

    fun loadMessages(patchEngine: ProjectPatchEngine): List<ChatMessage> {
        if (!historyFile.exists()) return emptyList()
        return runCatching {
            val arr = JSONArray(historyFile.readText())
            buildList {
                for (i in 0 until arr.length()) {
                    val obj = arr.getJSONObject(i)
                    val text = obj.getString("text")
                    val isUser = obj.getBoolean("isUser")
                    val mode = runCatching {
                        LunaExecutionMode.valueOf(obj.getString("modeUsed"))
                    }.getOrDefault(LunaExecutionMode.OFFLINE)
                    add(
                        ChatMessage(
                            id = obj.getString("id"),
                            isUser = isUser,
                            text = text,
                            modeUsed = mode,
                            proposedPatches = if (isUser) emptyList() else patchEngine.parsePatches(text),
                            patchesApplied = obj.optBoolean("patchesApplied", false)
                        )
                    )
                }
            }
        }.getOrDefault(emptyList())
    }

    fun clearMessages() {
        if (historyFile.exists()) historyFile.delete()
    }
}
