#!/usr/bin/env bash
set -e

# 1. Increase token ceiling in luna_jni.cpp so large apps don't cut off mid-method
sed -i 's/const int max_new_tokens = 1024;/const int max_new_tokens = 1800;/g' android-app/app/src/main/cpp/luna_jni.cpp
sed -i 's/cparams.n_ctx = std::max(2048, n_prompt + max_new_tokens + 64);/cparams.n_ctx = std::max(3072, n_prompt + max_new_tokens + 64);/g' android-app/app/src/main/cpp/luna_jni.cpp

# 2. Strip stray >>> / <<< / markdown fences in ProjectPatchEngine.kt
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/ProjectPatchEngine.kt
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
        """<<<CREATE path="([^"]+)"\r?\n(.*?)(?:\r?\n>>>|$)""",
        setOf(RegexOption.DOT_MATCHES_ALL)
    )

    fun seedSampleProjectIfEmpty() {
        if (!workspaceRoot.exists()) workspaceRoot.mkdirs()
        val javaMain = File(workspaceRoot, "app/src/main/java/com/luna/generated/MainActivity.java")
        if (javaMain.exists()) return

        writeRel(
            "app/src/main/AndroidManifest.xml",
            """
            <?xml version="1.0" encoding="utf-8"?>
            <manifest xmlns:android="http://schemas.android.com/apk/res/android"
                package="com.luna.generated">
                <uses-sdk android:minSdkVersion="26" android:targetSdkVersion="35" />
                <application
                    android:label="Luna App"
                    android:theme="@android:style/Theme.DeviceDefault.NoActionBar">
                    <activity
                        android:name=".MainActivity"
                        android:exported="true">
                        <intent-filter>
                            <action android:name="android.intent.action.MAIN" />
                            <category android:name="android.intent.category.LAUNCHER" />
                        </intent-filter>
                    </activity>
                </application>
            </manifest>
            """.trimIndent()
        )

        writeRel(
            "app/src/main/res/values/strings.xml",
            """
            <?xml version="1.0" encoding="utf-8"?>
            <resources>
                <string name="app_name">Luna App</string>
            </resources>
            """.trimIndent()
        )

        writeRel(
            "app/src/main/java/com/luna/generated/MainActivity.java",
            """
            package com.luna.generated;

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

        if (appName != null) {
            writeRel(
                "app/src/main/res/values/strings.xml",
                "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n    <string name=\"app_name\">$appName</string>\n</resources>"
            )
        }

        val manifestFile = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        val existingManifest = if (manifestFile.exists()) manifestFile.readText() else ""
        val existingLabel = Regex("""android:label="([^"]+)"""").find(existingManifest)?.groupValues?.get(1)
        val finalLabel = appName ?: existingLabel ?: "Luna App"
        val finalCamera = needsCamera || existingManifest.contains("android.permission.CAMERA")

        val camLines = if (finalCamera) {
            "    <uses-permission android:name=\"android.permission.CAMERA\" />\n" +
            "    <uses-feature android:name=\"android.hardware.camera\" android:required=\"false\" />\n"
        } else ""

        val manifestXml = buildString {
            append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n")
            append("<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"\n")
            append("    package=\"com.luna.generated\">\n")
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
                patches.add(
                    CodePatch.Create(
                        path = m.groupValues[1],
                        content = cleaned
                    )
                )
            }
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
            file.writeText(if (file.extension == "xml") newContent.trim() else newContent)
        }
        return Result.success("Applied ${stagedWrites.size} verified file update(s).")
    }
}
EOF

# 3. Auto-inject SDK wildcard imports & strip stray >>> in LocalApkCompiler.kt
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt
package com.luna.aibuilder.data

import android.content.Context
import com.android.apksig.ApkSigner
import java.io.File
import java.io.FileOutputStream
import java.io.PrintWriter
import java.io.StringWriter
import java.security.KeyStore
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

class LocalApkCompiler(private val context: Context) {

    private val toolchainDir = File(context.filesDir, "toolchain")
    private val androidJar = File(toolchainDir, "android.jar")

    private fun ensureAndroidJar() {
        toolchainDir.mkdirs()
        if (!androidJar.exists() || androidJar.length() < 100_000L) {
            context.assets.open("android.jar").use { input ->
                FileOutputStream(androidJar).use { out -> input.copyTo(out) }
            }
        }
    }

    private fun runTool(cmd: List<String>): Pair<Int, String> {
        val pb = ProcessBuilder(cmd).redirectErrorStream(true)
        val proc = pb.start()
        val output = proc.inputStream.bufferedReader().readText()
        val code = proc.waitFor()
        return code to output
    }

    private fun sanitizeJavaForSdk(source: String): String {
        var s = source
            .lines()
            .map { line ->
                val t = line.trim()
                when {
                    t == ">>>" || t == "<<<" || t.startsWith("```") -> ""
                    t.startsWith(">>> ") -> t.removePrefix(">>> ").trimStart()
                    else -> line
                }
            }
            .joinToString("\n")
            .replace(Regex("""(?m)^\s*import\s+androidx\..*?;\s*$"""), "")
            .replace(Regex("""(?m)^\s*import\s+com\.google\.android\.material\..*?;\s*$"""), "")
            .replace(Regex("""(?m)^\s*import\s+android\.support\..*?;\s*$"""), "")
            .replace(Regex("""@(?:NonNull|Nullable|RequiresApi\([^)]*\))\s*"""), "")
            .replace("extends AppCompatActivity", "extends android.app.Activity")
            .replace("extends FragmentActivity", "extends android.app.Activity")
            .replace("extends ComponentActivity", "extends android.app.Activity")
            .replace("getSupportActionBar()", "getActionBar()")
            .replace("ContextCompat.checkSelfPermission(", "checkSelfPermission(")
            .replace("ActivityCompat.requestPermissions(", "requestPermissions(")

        val defaultImports = """
            package com.luna.generated;
            import android.Manifest;
            import android.app.*;
            import android.os.*;
            import android.content.*;
            import android.content.pm.*;
            import android.view.*;
            import android.widget.*;
            import android.graphics.*;
            import android.graphics.drawable.*;
            import android.hardware.camera2.*;
            import android.hardware.camera2.params.*;
            import android.util.*;
            import android.animation.*;
            import java.util.*;
        """.trimIndent()

        if (s.contains("package com.luna.generated;")) {
            s = s.replaceFirst("package com.luna.generated;", defaultImports)
        }
        return s
    }

    fun compileWorkspaceToApk(files: List<ProjectFile>, outApk: File): Result<File> = runCatching {
        ensureAndroidJar()

        val aapt2 = File(context.applicationInfo.nativeLibraryDir, "libaapt2.so")
        if (!aapt2.exists()) error("aapt2 binary missing in nativeLibraryDir.")

        val buildDir = File(context.cacheDir, "local_apk_build").apply {
            deleteRecursively()
            mkdirs()
        }

        files.forEach { f ->
            val dest = File(buildDir, f.path)
            dest.parentFile?.mkdirs()
            val content = when {
                f.path.endsWith(".xml") -> f.content.trim()
                f.path.endsWith(".java") -> sanitizeJavaForSdk(f.content)
                else -> f.content
            }
            dest.writeText(content)
        }

        val manifest = File(buildDir, "app/src/main/AndroidManifest.xml")
        if (!manifest.exists()) error("Missing app/src/main/AndroidManifest.xml")

        val resDir = File(buildDir, "app/src/main/res")
        val compiledResZip = File(buildDir, "compiled_res.zip")
        val genJavaDir = File(buildDir, "gen_java").apply { mkdirs() }
        val baseResApk = File(buildDir, "base_res.apk")

        var hasCompiledRes = false
        if (resDir.exists() && resDir.walkTopDown().any { it.isFile }) {
            val (cCode, cOut) = runTool(
                listOf(aapt2.absolutePath, "compile", "--dir", resDir.absolutePath, "-o", compiledResZip.absolutePath)
            )
            if (cCode != 0) error("aapt2 compile failed:\n$cOut")
            hasCompiledRes = compiledResZip.exists()
        }

        val linkCmd = mutableListOf(
            aapt2.absolutePath, "link",
            "-I", androidJar.absolutePath,
            "--manifest", manifest.absolutePath,
            "--java", genJavaDir.absolutePath,
            "-o", baseResApk.absolutePath,
            "--auto-add-overlay"
        )
        if (hasCompiledRes) {
            linkCmd.add("-R")
            linkCmd.add(compiledResZip.absolutePath)
        }
        val (lCode, lOut) = runTool(linkCmd)
        if (lCode != 0) error("aapt2 link failed:\n$lOut")

        val classesDir = File(buildDir, "classes").apply { mkdirs() }
        val javaSources = (
            File(buildDir, "app/src/main/java").walkTopDown().filter { it.isFile && it.extension == "java" } +
            genJavaDir.walkTopDown().filter { it.isFile && it.extension == "java" }
        ).map { it.absolutePath }.toList()

        if (javaSources.isEmpty()) error("No .java source files found in workspace.")

        val outSw = StringWriter()
        val errSw = StringWriter()
        val ecj = org.eclipse.jdt.internal.compiler.batch.Main(
            PrintWriter(outSw), PrintWriter(errSw), false, null
        )
        val ecjArgs = mutableListOf(
            "-1.8", "-proc:none", "-nowarn",
            "-classpath", androidJar.absolutePath,
            "-d", classesDir.absolutePath
        ).apply { addAll(javaSources) }.toTypedArray()

        if (!ecj.compile(ecjArgs)) {
            error("Java compile error:\n$errSw\n$outSw")
        }

        val dexFile = File(buildDir, "classes.dex")
        val dxArgs = com.android.dx.command.dexer.Main.Arguments().apply {
            outName = dexFile.absolutePath
            fileNames = arrayOf(classesDir.absolutePath)
            minSdkVersion = 26
        }
        val dxCode = com.android.dx.command.dexer.Main.run(dxArgs)
        if (dxCode != 0 || !dexFile.exists()) error("DEX compilation failed (code $dxCode)")

        val unsignedApk = File(buildDir, "unsigned.apk")
        ZipOutputStream(FileOutputStream(unsignedApk)).use { zos ->
            var offset = 0L
            ZipInputStream(baseResApk.inputStream()).use { zis ->
                while (true) {
                    val entry = zis.nextEntry ?: break
                    val bytes = zis.readBytes()
                    val newEntry = ZipEntry(entry.name)
                    if (entry.name == "resources.arsc") {
                        newEntry.method = ZipEntry.STORED
                        newEntry.size = bytes.size.toLong()
                        newEntry.compressedSize = bytes.size.toLong()
                        newEntry.crc = CRC32().apply { update(bytes) }.value
                        val nameBytesLen = entry.name.toByteArray(Charsets.UTF_8).size
                        val headerBase = offset + 30 + nameBytesLen
                        val pad = ((4 - (headerBase % 4)) % 4).toInt()
                        if (pad > 0) newEntry.extra = ByteArray(pad)
                        zos.putNextEntry(newEntry)
                        zos.write(bytes)
                        zos.closeEntry()
                        offset += 30 + nameBytesLen + pad + bytes.size
                    } else {
                        zos.putNextEntry(newEntry)
                        zos.write(bytes)
                        zos.closeEntry()
                    }
                    zis.closeEntry()
                }
            }
            val dexBytes = dexFile.readBytes()
            zos.putNextEntry(ZipEntry("classes.dex"))
            zos.write(dexBytes)
            zos.closeEntry()
        }

        outApk.parentFile?.mkdirs()
        val ks = KeyStore.getInstance("PKCS12")
        context.assets.open("luna_debug.p12").use { ks.load(it, "android".toCharArray()) }
        val privateKey = ks.getKey("luna", "android".toCharArray()) as PrivateKey
        val cert = ks.getCertificate("luna") as X509Certificate

        val signerConfig = ApkSigner.SignerConfig.Builder("luna", privateKey, listOf(cert)).build()
        val signer = ApkSigner.Builder(listOf(signerConfig))
            .setInputApk(unsignedApk)
            .setOutputApk(outApk)
            .setV1SigningEnabled(true)
            .setV2SigningEnabled(true)
            .setV3SigningEnabled(true)
            .build()
        signer.sign()

        outApk
    }
}
EOF

# 4. Update LunaEngines.kt prefill: start right inside MainActivity.onCreate with FrameLayout root
sed -i 's/"\/\/ Programmatic UI only (no R.layout, no androidx)\\n"/"public class MainActivity extends Activity {\\n    @Override\\n    protected void onCreate(Bundle savedInstanceState) {\\n        super.onCreate(savedInstanceState);\\n        FrameLayout root = new FrameLayout(this);\\n        root.setBackgroundColor(Color.BLACK);\\n"/' android-app/app/src/main/java/com/luna/aibuilder/data/LunaEngines.kt

# 5. Update MainActivity.kt with Autonomous Self-Healing Build Loop (up to 3 auto-repairs, zero manual prompts)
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

    private lateinit var patchEngine: ProjectPatchEngine
    private lateinit var router: LunaEngineRouter
    private lateinit var store: ConversationStore
    private lateinit var apkBuilder: ApkBuilderClient

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        patchEngine = ProjectPatchEngine(File(filesDir, "luna_workspace"))
        patchEngine.seedSampleProjectIfEmpty()
        router = LunaEngineRouter(applicationContext)
        store = ConversationStore(applicationContext)
        apkBuilder = ApkBuilderClient(applicationContext)

        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                var preferOffline by remember {
                    mutableStateOf(store.loadPreferOffline(defaultValue = true))
                }
                var files by remember { mutableStateOf(patchEngine.listProjectFiles()) }
                var isStreaming by remember { mutableStateOf(false) }
                var isBuildingApk by remember { mutableStateOf(false) }
                var userStopped by remember { mutableStateOf(false) }
                var hasBuiltApk by remember { mutableStateOf(apkBuilder.hasBuiltApk()) }
                var offlineModelInstalled by remember { mutableStateOf(router.hasOfflineModel()) }
                var downloadProgress by remember { mutableStateOf<Int?>(null) }
                var banner by remember { mutableStateOf<String?>(null) }
                var lastCompileError by remember { mutableStateOf<String?>(null) }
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
                                    text = "Welcome to Luna AI Builder. Describe any app—Luna writes the code, fixes any compile errors automatically, and prepares the APK for you to install.",
                                    modeUsed = activeMode
                                )
                            )
                        }
                    }
                }

                suspend fun runAutonomousBuildLoop(
                    initialPrompt: String?,
                    replyIdx: Int,
                    modeNow: LunaExecutionMode
                ) {
                    var currentPrompt = initialPrompt
                    userStopped = false

                    for (attempt in 0..3) {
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
                                                else "Auto-fixing error (try $attempt/3)..."
                                                messages[replyIdx] = messages[replyIdx].copy(
                                                    text = "$prefix ${event.text.substringAfter("... ", "")}"
                                                )
                                            } else {
                                                acc.append(event.text)
                                                messages[replyIdx] = messages[replyIdx].copy(text = acc.toString())
                                            }
                                        }
                                        is LunaStreamEvent.Completed -> {
                                            completedText = event.fullText
                                        }
                                        is LunaStreamEvent.Error -> {
                                            streamError = event.message
                                        }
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
                                // Normal chat response
                                messages[replyIdx] = messages[replyIdx].copy(text = fullText)
                                store.saveMessages(messages)
                                return
                            }

                            val applyRes = patchEngine.applyPatchesSafely(patches)
                            if (applyRes.isFailure) {
                                messages[replyIdx] = messages[replyIdx].copy(
                                    text = "Patch error: ${applyRes.exceptionOrNull()?.message}",
                                    proposedPatches = patches
                                )
                                store.saveMessages(messages)
                                return
                            }
                            files = patchEngine.listProjectFiles()
                            messages[replyIdx] = messages[replyIdx].copy(
                                proposedPatches = patches,
                                patchesApplied = true
                            )
                        }

                        // Compile APK now
                        isBuildingApk = true
                        banner = if (attempt == 0) "Compiling APK on your phone..."
                        else "Re-compiling APK after auto-fix #$attempt..."
                        messages[replyIdx] = messages[replyIdx].copy(
                            text = if (attempt == 0) "Code ready! Compiling APK..."
                            else "Applied auto-fix #$attempt! Re-compiling APK..."
                        )
                        store.saveMessages(messages)

                        val buildRes = apkBuilder.buildApkLocallyOnPhone(files)
                        isBuildingApk = false

                        if (buildRes.isSuccess) {
                            lastCompileError = null
                            hasBuiltApk = true
                            banner = "APK built successfully! Tap Install APK or Save."
                            messages[replyIdx] = messages[replyIdx].copy(
                                text = "Done! Your app APK is built and ready. Tap Install APK or Save at the top."
                            )
                            store.saveMessages(messages)
                            return
                        }

                        val errMsg = buildRes.exceptionOrNull()?.message ?: "Compile error"
                        lastCompileError = errMsg

                        if (attempt == 3) {
                            banner = "Stopped after 3 automatic repair attempts."
                            messages[replyIdx] = messages[replyIdx].copy(
                                text = "Could not compile cleanly after 3 automatic fixes:\n${errMsg.take(450)}"
                            )
                            store.saveMessages(messages)
                            return
                        }

                        // Feed exact error back into Luna automatically for next loop
                        banner = "Auto-fixing compile error (${attempt + 1}/3)..."
                        messages[replyIdx] = messages[replyIdx].copy(
                            text = "Found a compile error—Luna is fixing it automatically (${attempt + 1}/3)..."
                        )
                        currentPrompt =
                            "Fix this Java compile error in MainActivity.java. " +
                            "Use ONLY programmatic Views (FrameLayout, LinearLayout, TextView, Button, TextureView). " +
                            "NEVER use R.layout, R.id, androidx, or >>> tokens:\n${errMsg.take(650)}"
                    }
                }

                LunaBuilderScreen(
                    messages = messages,
                    projectFiles = files,
                    activeMode = activeMode,
                    preferOffline = preferOffline,
                    isStreaming = isStreaming,
                    isBuildingApk = isBuildingApk,
                    hasBuiltApk = hasBuiltApk,
                    offlineModelInstalled = offlineModelInstalled,
                    downloadProgress = downloadProgress,
                    statusBanner = banner,
                    onToggleOffline = { next ->
                        preferOffline = next
                        store.savePreferOffline(next)
                    },
                    onClearChat = {
                        store.clearMessages()
                        lastCompileError = null
                        messages.clear()
                        messages.add(
                            ChatMessage(
                                id = UUID.randomUUID().toString(),
                                isUser = false,
                                text = "Chat cleared. Ready for your next app!",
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
                    onBuildApk = {
                        val modeNow = router.resolveMode(preferOffline)
                        val replyId = UUID.randomUUID().toString()
                        messages.add(ChatMessage(replyId, false, "Compiling APK...", modeNow))
                        val idx = messages.lastIndex
                        lifecycleScope.launch {
                            runAutonomousBuildLoop(initialPrompt = null, replyIdx = idx, modeNow = modeNow)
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
                            runAutonomousBuildLoop(initialPrompt = prompt, replyIdx = idx, modeNow = modeNow)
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

echo "Autonomous self-healing APK build loop ready!"
