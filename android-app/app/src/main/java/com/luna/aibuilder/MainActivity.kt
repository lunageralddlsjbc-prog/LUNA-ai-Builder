package com.luna.aibuilder

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.*
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.luna.aibuilder.data.*
import com.luna.aibuilder.service.LunaBuildService
import com.luna.aibuilder.ui.LunaBuilderScreen
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {

    private lateinit var session: LunaSessionManager
    private var isBatteryUnrestrictedState = mutableStateOf(true)

    private val notifPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { }

    private fun checkBatteryUnrestricted(): Boolean {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    override fun onResume() {
        super.onResume()
        isBatteryUnrestrictedState.value = checkBatteryUnrestricted()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        session = LunaSessionManager.getInstance(applicationContext)
        isBatteryUnrestrictedState.value = checkBatteryUnrestricted()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED
            ) {
                notifPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            }
        }

        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                val uiState by session.state.collectAsState()
                val activeMode = session.router.resolveMode(uiState.preferOffline)
                val isBatteryUnrestricted by isBatteryUnrestrictedState

                val filePicker = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.OpenDocument()
                ) { uri ->
                    if (uri != null) {
                        lifecycleScope.launch {
                            session.importModel(uri)
                        }
                    }
                }

                val zipExporter = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.CreateDocument("application/zip")
                ) { uri ->
                    if (uri != null) {
                        session.patchEngine.exportProjectZip(applicationContext, uri)
                            .onSuccess { msg -> session.updateState { it.copy(statusBanner = msg) } }
                            .onFailure { err -> session.updateState { it.copy(statusBanner = "Export failed: ${err.message}") } }
                    }
                }

                val apkSaver = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.CreateDocument("application/vnd.android.package-archive")
                ) { uri ->
                    if (uri != null) {
                        session.apkBuilder.saveApkToUri(uri)
                            .onSuccess { msg -> session.updateState { it.copy(statusBanner = msg) } }
                            .onFailure { err -> session.updateState { it.copy(statusBanner = "Save failed: ${err.message}") } }
                    }
                }

                LunaBuilderScreen(
                    uiState = uiState,
                    activeMode = activeMode,
                    isBatteryUnrestricted = isBatteryUnrestricted,
                    onRequestBatteryUnrestricted = {
                        runCatching {
                            val intent = Intent(
                                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                Uri.parse("package:$packageName")
                            )
                            startActivity(intent)
                        }.onFailure {
                            runCatching {
                                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            }
                        }
                    },
                    onToggleOffline = { next -> session.setPreferOffline(next) },
                    onToggleReleaseBuild = { next -> session.setReleaseBuildMode(next) },
                    onClearChat = { session.clearChat() },
                    onStopGenerating = { LunaBuildService.stopActiveWork(this@MainActivity) },
                    onCancelDownload = { LunaBuildService.stopActiveWork(this@MainActivity) },
                    onNavigateBackToBackground = { moveTaskToBack(true) },
                    onSaveEditedFile = { path, content -> session.saveEditedFile(path, content) },
                    onRestoreBackup = { snapId -> session.restoreBackup(snapId) },
                    onApplyPatches = { msgId, patches -> session.applyManualPatches(msgId, patches) },
                    onBuildApk = { LunaBuildService.startBuildOnly(this@MainActivity) },
                    onInstallApk = {
                        session.apkBuilder.launchSystemApkInstaller()
                            .onFailure { err -> session.updateState { it.copy(statusBanner = err.message) } }
                    },
                    onDownloadApk = { apkSaver.launch("luna-generated-app.apk") },
                    onExportProjectZip = { zipExporter.launch("luna-project.zip") },
                    onDownload15BModel = {
                        LunaBuildService.startModelDownload(
                            this@MainActivity,
                            LunaEngineRouter.MODEL_1_5B_URL,
                            "Qwen2.5-Coder 1.5B"
                        )
                    },
                    onDownload3BModel = {
                        LunaBuildService.startModelDownload(
                            this@MainActivity,
                            LunaEngineRouter.MODEL_3B_URL,
                            "Qwen2.5-Coder 3B"
                        )
                    },
                    onImportOfflineModel = { filePicker.launch(arrayOf("*/*")) },
                    onSendMessage = { prompt ->
                        LunaBuildService.startPromptAndBuild(this@MainActivity, prompt)
                    }
                )
            }
        }
    }
}
