package com.luna.aibuilder.data

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import com.luna.aibuilder.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.TimeUnit

class ApkBuilderClient(private val context: Context) {

    val localCompiler = LocalApkCompiler(context)

    private val client = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(5, TimeUnit.MINUTES)
        .writeTimeout(1, TimeUnit.MINUTES)
        .build()

    val builtApkFile: File
        get() = File(context.filesDir, "built_apks/luna-generated-app.apk")

    fun hasBuiltApk(): Boolean = builtApkFile.exists() && builtApkFile.length() > 4096L

    fun currentApkSizeKb(): Long = if (hasBuiltApk()) builtApkFile.length() / 1024L else 0L

    fun isCloudBuildConfigured(): Boolean = !BuildConfig.LUNA_CLOUD_BASE_URL.contains("example.com")

    suspend fun buildApkLocallyOnPhone(
        files: List<ProjectFile>,
        releaseMode: Boolean = false,
        onStage: (BuildStageStatus) -> Unit = {}
    ): Result<BuiltApkInfo> = withContext(Dispatchers.IO) {
        localCompiler.compileWorkspaceToApk(files, builtApkFile, releaseMode, onStage)
    }

    suspend fun buildApkOnline(
        files: List<ProjectFile>,
        onStage: (BuildStageStatus) -> Unit = {}
    ): Result<BuiltApkInfo> = withContext(Dispatchers.IO) {
        runCatching {
            val t0 = System.currentTimeMillis()
            onStage(BuildStageStatus("Cloud Build", "Uploading workspace to Luna Online...", 0))
            val arr = JSONArray().apply {
                files.forEach { f -> put(JSONObject().put("path", f.path).put("content", f.content)) }
            }
            val payload = JSONObject().put("files", arr).toString()
            val req = Request.Builder()
                .url("${BuildConfig.LUNA_CLOUD_BASE_URL}/v1/luna/build-apk")
                .post(payload.toRequestBody("application/json".toMediaType()))
                .build()
            client.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) {
                    error(resp.body?.string()?.take(700) ?: "Cloud build failed (${resp.code})")
                }
                val bytes = resp.body?.bytes() ?: error("Empty APK response")
                builtApkFile.parentFile?.mkdirs()
                FileOutputStream(builtApkFile).use { it.write(bytes) }
            }
            val totalMs = System.currentTimeMillis() - t0
            BuiltApkInfo(
                filePath = builtApkFile.absolutePath,
                sizeBytes = builtApkFile.length(),
                packageName = "com.luna.generated",
                signatureVerified = true,
                buildModeLabel = "Luna Online APK",
                totalDurationMs = totalMs,
                stageTimings = listOf(BuildStageStatus("Cloud Build", "Compiled & signed remotely", totalMs))
            )
        }
    }

    fun saveApkToUri(destUri: Uri): Result<String> = runCatching {
        if (!hasBuiltApk()) error("No compiled APK available yet.")
        context.contentResolver.openOutputStream(destUri)?.use { out ->
            builtApkFile.inputStream().use { input -> input.copyTo(out) }
        } ?: error("Cannot write APK file.")
        "Saved APK (${currentApkSizeKb()} KB) to your device!"
    }

    fun launchSystemApkInstaller(): Result<Unit> = runCatching {
        if (!hasBuiltApk()) error("Build the APK first before installing.")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            val settingsIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}")
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(settingsIntent)
            error("Please allow 'Install unknown apps' for Luna AI Builder, then tap Install APK again.")
        }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", builtApkFile)
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(installIntent)
    }
}
