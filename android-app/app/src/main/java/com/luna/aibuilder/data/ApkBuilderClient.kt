package com.luna.aibuilder.data

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

class ApkBuilderClient(private val context: Context) {

    val localCompiler = LocalApkCompiler(context)

    val builtApkFile: File
        get() = File(context.filesDir, "built_apks/luna-generated-app.apk")

    fun hasBuiltApk(): Boolean = builtApkFile.exists() && builtApkFile.length() > 4096L

    fun currentApkSizeKb(): Long = if (hasBuiltApk()) builtApkFile.length() / 1024L else 0L

    suspend fun buildApkLocallyOnPhone(
        files: List<ProjectFile>,
        releaseMode: Boolean = false,
        onStage: (BuildStageStatus) -> Unit = {}
    ): Result<BuiltApkInfo> = withContext(Dispatchers.IO) {
        localCompiler.compileWorkspaceToApk(files, builtApkFile, releaseMode, onStage)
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

        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            builtApkFile
        )
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(installIntent)
    }
}
