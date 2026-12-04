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
