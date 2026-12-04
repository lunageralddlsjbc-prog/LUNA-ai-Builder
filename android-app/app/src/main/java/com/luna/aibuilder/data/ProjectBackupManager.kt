package com.luna.aibuilder.data

import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

data class BackupSnapshot(
    val id: String,
    val label: String,
    val fileCount: Int
)

class ProjectBackupManager(
    private val workspaceRoot: File,
    private val backupRoot: File
) {
    fun createSnapshot(reason: String): BackupSnapshot? {
        if (!workspaceRoot.exists()) return null
        val files = workspaceRoot.walkTopDown().filter { it.isFile && !it.name.endsWith(".gguf") }.toList()
        if (files.isEmpty()) return null

        val ts = SimpleDateFormat("yyyyMMdd_HHmmss_SSS", Locale.US).format(Date())
        val snapDir = File(backupRoot, ts).apply { mkdirs() }
        File(snapDir, ".luna_label").writeText(reason)

        files.forEach { src ->
            val rel = src.relativeTo(workspaceRoot).path
            val dest = File(snapDir, rel)
            dest.parentFile?.mkdirs()
            src.copyTo(dest, overwrite = true)
        }

        // Keep last 10 snapshots to save phone storage
        backupRoot.listFiles()
            ?.filter { it.isDirectory }
            ?.sortedByDescending { it.name }
            ?.drop(10)
            ?.forEach { it.deleteRecursively() }

        return BackupSnapshot(ts, "$ts ($reason)", files.size)
    }

    fun listSnapshots(): List<BackupSnapshot> {
        if (!backupRoot.exists()) return emptyList()
        return backupRoot.listFiles()
            ?.filter { it.isDirectory }
            ?.sortedByDescending { it.name }
            ?.map { dir ->
                val label = File(dir, ".luna_label").takeIf { it.exists() }?.readText()?.trim() ?: "Snapshot"
                val count = dir.walkTopDown().count { it.isFile && it.name != ".luna_label" }
                BackupSnapshot(dir.name, "${dir.name} • $label", count)
            } ?: emptyList()
    }

    fun restoreSnapshot(snapshotId: String): Result<String> = runCatching {
        val snapDir = File(backupRoot, snapshotId)
        if (!snapDir.exists()) error("Backup snapshot not found.")

        workspaceRoot.walkTopDown()
            .filter { it.isFile && !it.name.endsWith(".gguf") }
            .forEach { it.delete() }

        var restored = 0
        snapDir.walkTopDown()
            .filter { it.isFile && it.name != ".luna_label" }
            .forEach { src ->
                val rel = src.relativeTo(snapDir).path
                val dest = File(workspaceRoot, rel)
                dest.parentFile?.mkdirs()
                src.copyTo(dest, overwrite = true)
                restored++
            }
        "Restored $restored file(s) from backup $snapshotId."
    }
}
