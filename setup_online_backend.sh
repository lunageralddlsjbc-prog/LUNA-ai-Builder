#!/usr/bin/env bash
set -e

mkdir -p luna-backend

cat << 'EOF' > luna-backend/requirements.txt
fastapi==0.115.5
uvicorn[standard]==0.32.1
httpx==0.28.0
pydantic-settings==2.6.1
EOF

cat << 'EOF' > luna-backend/Dockerfile
FROM eclipse-temurin:17-jdk-jammy

RUN apt-get update && apt-get install -y \
    python3 python3-pip wget curl unzip git cmake build-essential \
    && rm -rf /var/lib/apt/lists/*

# Build llama.cpp server (CPU-portable) for $0/mo HF Docker Spaces
RUN git clone --depth 1 https://github.com/ggml-org/llama.cpp.git /opt/llama.cpp \
    && cmake -S /opt/llama.cpp -B /opt/llama.cpp/build -DGGML_NATIVE=OFF -DLLAMA_CURL=OFF -DLLAMA_BUILD_TESTS=OFF \
    && cmake --build /opt/llama.cpp/build --target llama-server -j$(nproc) \
    && cp /opt/llama.cpp/build/bin/llama-server /usr/local/bin/llama-server \
    && rm -rf /opt/llama.cpp

# Install Android SDK 35 + Build Tools (aapt2, d8, zipalign, apksigner)
ENV ANDROID_HOME=/opt/android-sdk
ENV PATH="${PATH}:${ANDROID_HOME}/cmdline-tools/latest/bin:${ANDROID_HOME}/build-tools/35.0.0"

RUN mkdir -p ${ANDROID_HOME}/cmdline-tools \
    && wget -q https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip -O /tmp/cmd.zip \
    && unzip -q /tmp/cmd.zip -d ${ANDROID_HOME}/cmdline-tools \
    && mv ${ANDROID_HOME}/cmdline-tools/cmdline-tools ${ANDROID_HOME}/cmdline-tools/latest \
    && rm /tmp/cmd.zip \
    && yes | sdkmanager --licenses > /dev/null \
    && sdkmanager "platform-tools" "platforms;android-35" "build-tools;35.0.0"

# Non-root user UID 1000 required by Hugging Face Spaces
RUN useradd -m -u 1000 user
WORKDIR /app

COPY requirements.txt .
RUN pip3 install --no-cache-dir -r requirements.txt

RUN keytool -genkeypair -v \
    -keystore /app/luna_debug.p12 \
    -storetype PKCS12 \
    -alias luna \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass android -keypass android \
    -dname "CN=Luna AI Online,O=Luna,C=PH"

COPY main.py entrypoint.sh ./
RUN chmod +x /app/entrypoint.sh && chown -R user:user /app /opt/android-sdk

USER user
ENV HOME=/home/user
ENV PORT=7860
EXPOSE 7860

CMD ["/app/entrypoint.sh"]
EOF

cat << 'EOF' > luna-backend/entrypoint.sh
#!/usr/bin/env bash
set -e

MODEL_DIR="/home/user/models"
MODEL_PATH="${MODEL_DIR}/luna-coder.gguf"
MODEL_URL="${LUNA_LOCAL_GGUF_URL:-https://huggingface.co/Qwen/Qwen2.5-Coder-3B-Instruct-GGUF/resolve/main/qwen2.5-coder-3b-instruct-q4_k_m.gguf}"

mkdir -p "${MODEL_DIR}"

# Download GGUF + launch internal llama-server in background if no external VLLM_BASE_URL is configured
if [ -z "${VLLM_BASE_URL}" ]; then
  (
    if [ ! -f "${MODEL_PATH}" ]; then
      echo "Downloading Luna Online base model..."
      curl -fL "${MODEL_URL}" -o "${MODEL_PATH}.part" && mv "${MODEL_PATH}.part" "${MODEL_PATH}"
    fi
    echo "Starting internal Luna llama-server..."
    llama-server -m "${MODEL_PATH}" --host 127.0.0.1 --port 8001 -c 4096 -t 2
  ) &
fi

exec uvicorn main:app --host 0.0.0.0 --port "${PORT:-7860}"
EOF

cat << 'EOF' > luna-backend/main.py
import os
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path
from typing import AsyncGenerator

import httpx
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse, StreamingResponse
from pydantic import BaseModel

app = FastAPI(title="Luna AI First-Party Online Engine", version="luna-online-1.0")

ANDROID_HOME = os.environ.get("ANDROID_HOME", "/opt/android-sdk")
ANDROID_JAR = f"{ANDROID_HOME}/platforms/android-35/android.jar"
BUILD_TOOLS = f"{ANDROID_HOME}/build-tools/35.0.0"

VLLM_BASE_URL = os.environ.get("VLLM_BASE_URL", "").strip()
INTERNAL_MODEL_TOKEN = os.environ.get("INTERNAL_MODEL_TOKEN", "local")
ACTIVE_MODEL = os.environ.get("ACTIVE_CODER_MODEL", "Qwen/Qwen3-Coder-Next")

LUNA_ONLINE_SYSTEM = """You are LUNA AI, the first-party Android software engineering engine inside Luna AI Builder.
RULES:
1. Build pure Android Java applications (package com.luna.generated; MainActivity extends android.app.Activity).
2. Use ONLY standard Android SDK classes (android.app.*, android.os.*, android.view.*, android.widget.*, android.graphics.*, android.graphics.drawable.GradientDrawable, android.hardware.camera2.*).
3. NEVER use AndroidX, Jetpack Compose, R.layout, or R.id. Build all UI programmatically in Java.
4. NEVER output manual terminal or Android Studio instructions.
5. Output complete source files using:
<<<CREATE path="app/src/main/java/com/luna/generated/MainActivity.java"
package com.luna.generated;
...complete valid Java 8 file...
>>>"""

class ProjectFile(BaseModel):
    path: str
    content: str

class ChatRequest(BaseModel):
    conversation_id: str
    user_message: str
    project_tree: list[str]
    dependencies_summary: str
    relevant_files: list[ProjectFile]
    history: list[dict[str, str]]

class BuildApkRequest(BaseModel):
    files: list[ProjectFile]

def get_inference_endpoint() -> tuple[str, str]:
    if VLLM_BASE_URL:
        return VLLM_BASE_URL.rstrip("/"), ACTIVE_MODEL
    return "http://127.0.0.1:8001/v1", "luna-coder"

@app.get("/")
@app.get("/health")
async def health():
    model_file = Path("/home/user/models/luna-coder.gguf")
    ready = bool(VLLM_BASE_URL) or model_file.exists()
    return {
        "status": "ok",
        "engine": "Luna AI Online",
        "mode": "gpu_vllm" if VLLM_BASE_URL else "cpu_llama_server",
        "model_ready": ready,
    }

async def stream_llm(req: ChatRequest) -> AsyncGenerator[str, None]:
    endpoint, model_name = get_inference_endpoint()
    files_str = "\n\n".join(f"--- {f.path} ---\n{f.content[:2500]}" for f in req.relevant_files[:4])

    user_content = f"Workspace files:\n{files_str}\n\nRequest:\n{req.user_message}"
    messages = [{"role": "system", "content": LUNA_ONLINE_SYSTEM}]
    messages.extend(req.history[-6:])
    messages.append({"role": "user", "content": user_content})

    payload = {
        "model": model_name,
        "messages": messages,
        "temperature": 0.2,
        "max_tokens": 2048,
        "stream": True,
    }
    headers = {"Authorization": f"Bearer {INTERNAL_MODEL_TOKEN}"}

    try:
        async with httpx.AsyncClient(timeout=180.0) as client:
            async with client.stream("POST", f"{endpoint}/chat/completions", json=payload, headers=headers) as resp:
                resp.raise_for_status()
                async for line in resp.aiter_lines():
                    if line.startswith("data: "):
                        yield f"{line}\n\n"
    except httpx.ConnectError:
        err = '{"choices":[{"delta":{"content":"Luna Online model is still warming up (downloading weights on first boot). Please retry in ~30 seconds."}}]}'
        yield f"data: {err}\n\ndata: [DONE]\n\n"

@app.post("/v1/luna/chat/stream")
async def chat_stream(req: ChatRequest):
    return StreamingResponse(stream_llm(req), media_type="text/event-stream")

def run_cmd(cmd: list[str], cwd: Path):
    proc = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True, timeout=120)
    if proc.returncode != 0:
        raise HTTPException(status_code=422, detail=(proc.stderr or proc.stdout)[-1500:])

@app.post("/v1/luna/build-apk")
async def build_apk(req: BuildApkRequest):
    tmpdir = tempfile.mkdtemp(prefix="luna_online_build_")
    root = Path(tmpdir).resolve()
    try:
        for f in req.files:
            dest = (root / f.path).resolve()
            if not str(dest).startswith(str(root)):
                raise HTTPException(status_code=400, detail=f"Unsafe path: {f.path}")
            dest.parent.mkdir(parents=True, exist_ok=True)
            content = f.content.strip() if f.path.endswith(".xml") else f.content
            dest.write_text(content, encoding="utf-8")

        manifest = root / "app/src/main/AndroidManifest.xml"
        if not manifest.exists():
            raise HTTPException(status_code=400, detail="Missing app/src/main/AndroidManifest.xml")

        res_dir = root / "app/src/main/res"
        gen_java = root / "gen_java"
        classes_dir = root / "classes"
        dex_dir = root / "dex"
        gen_java.mkdir(exist_ok=True)
        classes_dir.mkdir(exist_ok=True)
        dex_dir.mkdir(exist_ok=True)

        compiled_res = root / "compiled_res.zip"
        has_res = res_dir.exists() and any(res_dir.rglob("*"))
        if has_res:
            run_cmd([f"{BUILD_TOOLS}/aapt2", "compile", "--dir", str(res_dir), "-o", str(compiled_res)], root)

        base_apk = root / "base.apk"
        link_cmd = [
            f"{BUILD_TOOLS}/aapt2", "link",
            "-I", ANDROID_JAR,
            "--manifest", str(manifest),
            "--java", str(gen_java),
            "-o", str(base_apk),
            "--auto-add-overlay",
        ]
        if has_res and compiled_res.exists():
            link_cmd.extend(["-R", str(compiled_res)])
        run_cmd(link_cmd, root)

        java_files = [str(p) for p in (root / "app/src/main/java").rglob("*.java")]
        java_files += [str(p) for p in gen_java.rglob("*.java")]
        if not java_files:
            raise HTTPException(status_code=400, detail="No Java source files found.")

        run_cmd(["javac", "-source", "1.8", "-target", "1.8", "-classpath", ANDROID_JAR, "-d", str(classes_dir)] + java_files, root)

        class_files = [str(p) for p in classes_dir.rglob("*.class")]
        run_cmd([f"{BUILD_TOOLS}/d8", "--min-api", "26", "--lib", ANDROID_JAR, "--output", str(dex_dir)] + class_files, root)

        merged_apk = root / "merged.apk"
        with zipfile.ZipFile(base_apk, "r") as zin, zipfile.ZipFile(merged_apk, "w") as zout:
            for item in zin.infolist():
                data = zin.read(item.filename)
                if item.filename == "resources.arsc":
                    zi = zipfile.ZipInfo("resources.arsc")
                    zi.compress_type = zipfile.ZIP_STORED
                    zout.writestr(zi, data)
                else:
                    zout.writestr(item, data)
            zout.write(dex_dir / "classes.dex", "classes.dex")

        aligned_apk = root / "aligned.apk"
        run_cmd([f"{BUILD_TOOLS}/zipalign", "-f", "4", str(merged_apk), str(aligned_apk)], root)

        final_apk = root / "luna-online-app.apk"
        run_cmd([
            f"{BUILD_TOOLS}/apksigner", "sign",
            "--ks", "/app/luna_debug.p12",
            "--ks-pass", "pass:android",
            "--ks-key-alias", "luna",
            "--key-pass", "pass:android",
            "--out", str(final_apk),
            str(aligned_apk),
        ], root)

        return FileResponse(
            path=str(final_apk),
            media_type="application/vnd.android.package-archive",
            filename="luna-generated-app.apk",
        )
    except HTTPException:
        raise
    except Exception as exc:
        shutil.rmtree(tmpdir, ignore_errors=True)
        raise HTTPException(status_code=500, detail=str(exc))
EOF

# Fix top bar mode chip wrapping on 1 line
sed -i 's/label = { Text(activeMode.badge, fontSize = 11.sp) }/label = { Text(if (activeMode == LunaExecutionMode.CLOUD) "ONLINE" else "OFFLINE", fontSize = 11.sp, maxLines = 1, softWrap = false) }/' android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt

# Add cloud APK build method into ApkBuilderClient.kt
cat << 'EOF' > android-app/app/src/main/java/com/luna/aibuilder/data/ApkBuilderClient.kt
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
EOF

echo "Luna Online Docker backend + App cloud wiring complete!"
