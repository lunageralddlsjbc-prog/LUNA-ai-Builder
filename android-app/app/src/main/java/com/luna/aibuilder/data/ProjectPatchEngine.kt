package com.luna.aibuilder.data

import android.content.Context
import android.net.Uri
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class ProjectPatchEngine(private val workspaceRoot: File) {

    private val modifyRegex = Regex(
        """<<<MODIFY path="([^"]+)"\s*<<<SEARCH\r?\n(.*?)\r?\n===\r?\n(.*?)\r?\n>>>""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    private val createRegex = Regex(
        """<<<CREATE path="([^"]+)"\r?\n(.*?)\r?\n>>>""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    fun seedSampleProjectIfEmpty() {
        if (!workspaceRoot.exists()) workspaceRoot.mkdirs()
        val mainFile = File(workspaceRoot, "app/Main.kt")
        if (!mainFile.exists()) {
            mainFile.parentFile?.mkdirs()
            mainFile.writeText(
                """
                package com.example.myapp

                fun main() {
                    println("Hello from Luna Project!")
                }
                """.trimIndent()
            )
            File(workspaceRoot, "README.md").writeText("# My Luna Project\nBuilt with Luna AI.")
        }
    }

    fun listProjectFiles(): List<ProjectFile> {
        if (!workspaceRoot.exists()) return emptyList()
        return workspaceRoot.walkTopDown()
            .filter { it.isFile && !it.name.endsWith(".gguf") }
            .map { file ->
                val rel = file.relativeTo(workspaceRoot).path.replace("\\", "/")
                ProjectFile(rel, file.readText())
            }
            .sortedBy { it.path }
            .toList()
    }

    fun exportProjectZip(context: Context, destUri: Uri): Result<String> = runCatching {
        val files = listProjectFiles()
        context.contentResolver.openOutputStream(destUri)?.use { out ->
            ZipOutputStream(out).use { zip ->
                files.forEach { f ->
                    zip.putNextEntry(ZipEntry(f.path))
                    zip.write(f.content.toByteArray(Charsets.UTF_8))
                    zip.closeEntry()
                }
            }
        } ?: error("Unable to open export destination.")
        "Exported ${files.size} project file(s) to ZIP."
    }

    fun parsePatches(aiOutput: String): List<CodePatch> {
        val patches = mutableListOf<CodePatch>()
        modifyRegex.findAll(aiOutput).forEach { m ->
            patches.add(
                CodePatch.Modify(
                    path = m.groupValues[1],
                    searchBlock = m.groupValues[2],
                    replaceBlock = m.groupValues[3]
                )
            )
        }
        createRegex.findAll(aiOutput).forEach { m ->
            patches.add(
                CodePatch.Create(
                    path = m.groupValues[1],
                    content = m.groupValues[2]
                )
            )
        }
        return patches
    }

    fun applyPatchesSafely(patches: List<CodePatch>): Result<String> {
        val stagedWrites = mutableListOf<Pair<File, String>>()

        for (patch in patches) {
            val relPath = when (patch) {
                is CodePatch.Modify -> patch.path
                is CodePatch.Create -> patch.path
            }
            val target = File(workspaceRoot, relPath).canonicalFile
            if (!target.path.startsWith(workspaceRoot.canonicalPath)) {
                return Result.failure(SecurityException("Blocked unsafe path: $relPath"))
            }

            when (patch) {
                is CodePatch.Modify -> {
                    if (!target.exists()) {
                        return Result.failure(IllegalStateException("File not found: $relPath"))
                    }
                    val current = target.readText()
                    if (!current.contains(patch.searchBlock)) {
                        return Result.failure(
                            IllegalStateException("Code changed in $relPath; SEARCH block not matched.")
                        )
                    }
                    stagedWrites.add(target to current.replaceFirst(patch.searchBlock, patch.replaceBlock))
                }
                is CodePatch.Create -> {
                    stagedWrites.add(target to patch.content)
                }
            }
        }

        stagedWrites.forEach { (file, newContent) ->
            file.parentFile?.mkdirs()
            file.writeText(newContent)
        }
        return Result.success("Applied ${stagedWrites.size} verified file update(s).")
    }
}
