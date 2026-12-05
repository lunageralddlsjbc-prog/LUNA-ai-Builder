package com.luna.aibuilder.data

import android.content.Context
import android.net.Uri
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class ProjectPatchEngine(
    private val workspaceRoot: File,
    private val backupManager: ProjectBackupManager
) {

    private val modifyRegex = Regex(
        """<<<MODIFY path="([^"]+)"\s*<<<SEARCH\r?\n(.*?)\r?\n===\r?\n(.*?)\r?\n>>>""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    private val createRegex = Regex(
        """<<<CREATE path="([^"]+)"\r?\n(.*?)(?:\r?\n>>>|$)""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    fun currentPackageName(): String {
        val mf = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        if (!mf.exists()) return "com.luna.app.demo"
        return Regex("""package="([^"]+)"""").find(mf.readText())?.groupValues?.get(1)
            ?: "com.luna.app.demo"
    }

    fun seedSampleProjectIfEmpty() {
        if (!workspaceRoot.exists()) workspaceRoot.mkdirs()
        val hasMain = File(workspaceRoot, "app/src/main/java").walkTopDown()
            .any { it.isFile && it.name == "MainActivity.java" }
        if (hasMain) return

        val pkg = "com.luna.app.demo"
        writeRel(
            "app/src/main/AndroidManifest.xml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n" +
            "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"\n" +
            "    package=\"$pkg\"\n" +
            "    android:versionCode=\"1\"\n" +
            "    android:versionName=\"1.0\">\n" +
            "    <uses-sdk android:minSdkVersion=\"26\" android:targetSdkVersion=\"35\" />\n" +
            "    <application\n" +
            "        android:label=\"Luna App\"\n" +
            "        android:theme=\"@android:style/Theme.DeviceDefault.NoActionBar\">\n" +
            "        <activity\n" +
            "            android:name=\".MainActivity\"\n" +
            "            android:exported=\"true\">\n" +
            "            <intent-filter>\n" +
            "                <action android:name=\"android.intent.action.MAIN\" />\n" +
            "                <category android:name=\"android.intent.category.LAUNCHER\" />\n" +
            "            </intent-filter>\n" +
            "        </activity>\n" +
            "    </application>\n" +
            "</manifest>\n"
        )

        writeRel(
            "app/src/main/res/values/strings.xml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n    <string name=\"app_name\">Luna App</string>\n</resources>"
        )

        writeRel(
            "app/src/main/java/${pkg.replace('.', '/')}/MainActivity.java",
            """
            package $pkg;

            import android.app.Activity;
            import android.graphics.Color;
            import android.os.Bundle;
            import android.view.Gravity;
            import android.view.View;
            import android.widget.Button;
            import android.widget.LinearLayout;
            import android.widget.TextView;

            public class MainActivity extends Activity {
                private int count = 0;

                @Override
                protected void onCreate(Bundle savedInstanceState) {
                    super.onCreate(savedInstanceState);
                    LinearLayout root = new LinearLayout(this);
                    root.setOrientation(LinearLayout.VERTICAL);
                    root.setGravity(Gravity.CENTER);
                    root.setBackgroundColor(Color.parseColor("#111318"));
                    root.setPadding(48, 48, 48, 48);

                    final TextView title = new TextView(this);
                    title.setText("Built on Phone with Luna AI");
                    title.setTextColor(Color.WHITE);
                    title.setTextSize(22f);
                    title.setGravity(Gravity.CENTER);
                    root.addView(title);

                    final Button btn = new Button(this);
                    btn.setText("Tap Me (0)");
                    btn.setOnClickListener(new View.OnClickListener() {
                        @Override
                        public void onClick(View v) {
                            count++;
                            btn.setText("Tapped " + count + " times");
                        }
                    });
                    root.addView(btn);
                    setContentView(root);
                }
            }
            """.trimIndent()
        )
    }

    fun applyPromptMetadata(prompt: String) {
        val isBuildPrompt = Regex(
            """\b(build|create|make|app|apk|edit|modify|fix|camera|calculator|design)\b""",
            RegexOption.IGNORE_CASE
        ).containsMatchIn(prompt)
        if (!isBuildPrompt) return

        val nameMatch = Regex("""(?im)app\s*name\s*:\s*([A-Za-z0-9 _-]{2,32})""").find(prompt)
        val appName = nameMatch?.groupValues?.get(1)?.trim()

        val q = prompt.lowercase()
        val needsCamera = q.contains("camera") || q.contains("photo") || q.contains("cam")

        val manifestFile = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        val existingManifest = if (manifestFile.exists()) manifestFile.readText() else ""
        val existingLabel = Regex("""android:label="([^"]+)"""").find(existingManifest)?.groupValues?.get(1)
        val finalLabel = appName ?: existingLabel ?: "Luna App"
        val finalCamera = needsCamera || existingManifest.contains("android.permission.CAMERA")

        val slug = finalLabel.lowercase().replace(Regex("[^a-z0-9]"), "").ifEmpty { "demo" }.take(20)
        val pkgName = "com.luna.app.$slug"
        val pkgPath = pkgName.replace('.', '/')

        writeRel(
            "app/src/main/res/values/strings.xml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n    <string name=\"app_name\">$finalLabel</string>\n</resources>"
        )

        val oldVCode = Regex("""android:versionCode="(\d+)"""").find(existingManifest)?.groupValues?.get(1)?.toIntOrNull() ?: 1
        val nextVCode = oldVCode + 1

        val camLines = if (finalCamera) {
            "    <uses-permission android:name=\"android.permission.CAMERA\" />\n" +
            "    <uses-feature android:name=\"android.hardware.camera\" android:required=\"false\" />\n"
        } else ""

        val manifestXml = buildString {
            append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n")
            append("<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"\n")
            append("    package=\"").append(pkgName).append("\"\n")
            append("    android:versionCode=\"").append(nextVCode).append("\"\n")
            append("    android:versionName=\"1.").append(nextVCode).append("\">\n")
            append("    <uses-sdk android:minSdkVersion=\"26\" android:targetSdkVersion=\"35\" />\n")
            append(camLines)
            append("    <application\n")
            append("        android:label=\"").append(finalLabel).append("\"\n")
            append("        android:theme=\"@android:style/Theme.DeviceDefault.NoActionBar\">\n")
            append("        <activity\n")
            append("            android:name=\".MainActivity\"\n")
            append("            android:exported=\"true\">\n")
            append("            <intent-filter>\n")
            append("                <action android:name=\"android.intent.action.MAIN\" />\n")
            append("                <category android:name=\"android.intent.category.LAUNCHER\" />\n")
            append("            </intent-filter>\n")
            append("        </activity>\n")
            append("    </application>\n")
            append("</manifest>\n")
        }
        writeRel("app/src/main/AndroidManifest.xml", manifestXml)

        // Move existing MainActivity.java to matching package folder if needed
        val targetMain = File(workspaceRoot, "app/src/main/java/$pkgPath/MainActivity.java")
        val existingMains = File(workspaceRoot, "app/src/main/java").walkTopDown()
            .filter { it.isFile && it.name == "MainActivity.java" }
            .toList()
        if (existingMains.isNotEmpty() && !targetMain.exists()) {
            val old = existingMains.first()
            val updated = old.readText().replace(Regex("""(?m)^package\s+[^;]+;"""), "package $pkgName;")
            targetMain.parentFile?.mkdirs()
            targetMain.writeText(updated)
            existingMains.filter { it.canonicalPath != targetMain.canonicalPath }.forEach { it.delete() }
        }
    }

    fun updateSingleFileFromEditor(relPath: String, newContent: String): Result<String> = runCatching {
        val target = File(workspaceRoot, relPath).canonicalFile
        if (!target.path.startsWith(workspaceRoot.canonicalPath)) {
            error("Unsafe path: $relPath")
        }
        backupManager.createSnapshot("Manual Edit")
        target.parentFile?.mkdirs()
        target.writeText(if (relPath.endsWith(".xml")) newContent.trim() else newContent)
        "Saved $relPath"
    }

    private fun writeRel(relPath: String, content: String) {
        val f = File(workspaceRoot, relPath)
        f.parentFile?.mkdirs()
        f.writeText(if (relPath.endsWith(".xml")) content.trim() else content)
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

    private fun cleanCodeFence(raw: String): String {
        return raw.lines()
            .map { line ->
                val t = line.trim()
                when {
                    t.startsWith("```") -> ""
                    t == ">>>" || t == "<<<" -> ""
                    t.startsWith(">>> ") -> t.removePrefix(">>> ").trimStart()
                    t.startsWith("<<<CREATE") || t.startsWith("<<<MODIFY") -> ""
                    else -> line
                }
            }
            .filter { it.isNotEmpty() }
            .joinToString("\n")
            .trim()
    }

    fun parsePatches(aiOutput: String): List<CodePatch> {
        val patches = mutableListOf<CodePatch>()
        val pkg = currentPackageName()
        val expectedPath = "app/src/main/java/${pkg.replace('.', '/')}/MainActivity.java"

        modifyRegex.findAll(aiOutput).forEach { m ->
            patches.add(
                CodePatch.Modify(
                    path = m.groupValues[1],
                    searchBlock = cleanCodeFence(m.groupValues[2]),
                    replaceBlock = cleanCodeFence(m.groupValues[3])
                )
            )
        }
        createRegex.findAll(aiOutput).forEach { m ->
            val cleaned = cleanCodeFence(m.groupValues[2])
            if (cleaned.contains("class MainActivity")) {
                val p = if (m.groupValues[1].endsWith("MainActivity.java")) expectedPath else m.groupValues[1]
                patches.add(CodePatch.Create(path = p, content = cleaned))
            }
        }
        return patches
    }

    fun applyPatchesSafely(patches: List<CodePatch>, snapshotReason: String = "AI Patch"): Result<String> {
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

        backupManager.createSnapshot(snapshotReason)
        stagedWrites.forEach { (file, newContent) ->
            if (file.name == "MainActivity.java") {
                File(workspaceRoot, "app/src/main/java").walkTopDown()
                    .filter { it.isFile && it.name == "MainActivity.java" && it.canonicalPath != file.canonicalPath }
                    .forEach { it.delete() }
            }
            file.parentFile?.mkdirs()
            file.writeText(if (file.extension == "xml") newContent.trim() else newContent)
        }
        return Result.success("Applied ${stagedWrites.size} verified file update(s).")
    }
}
