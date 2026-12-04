import os
import shutil
import subprocess
import tempfile
from pathlib import Path
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel

app = FastAPI(title="Luna AI First-Party Engine & APK Builder")

class SourceFile(BaseModel):
    path: str
    content: str

class BuildApkRequest(BaseModel):
    files: list[SourceFile]

@app.get("/health")
async def health():
    return {"status": "ok", "engine": "Luna AI"}

@app.post("/v1/luna/build-apk")
async def build_apk(req: BuildApkRequest):
    tmpdir = tempfile.mkdtemp(prefix="luna_build_")
    root = Path(tmpdir).resolve()
    try:
        for f in req.files:
            dest = (root / f.path).resolve()
            if not str(dest).startswith(str(root)):
                raise HTTPException(status_code=400, detail=f"Unsafe path: {f.path}")
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(f.content, encoding="utf-8")

        proc = subprocess.run(
            ["gradle", "assembleDebug", "--no-daemon"],
            cwd=str(root),
            capture_output=True,
            text=True,
            timeout=240,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout)[-1200:]
            shutil.rmtree(tmpdir, ignore_errors=True)
            raise HTTPException(status_code=422, detail=f"Gradle build failed:\n{err}")

        apk_path = root / "app/build/outputs/apk/debug/app-debug.apk"
        if not apk_path.exists():
            shutil.rmtree(tmpdir, ignore_errors=True)
            raise HTTPException(status_code=500, detail="APK not produced.")

        return FileResponse(
            path=str(apk_path),
            media_type="application/vnd.android.package-archive",
            filename="luna-generated-app.apk",
        )
    except HTTPException:
        raise
    except Exception as exc:
        shutil.rmtree(tmpdir, ignore_errors=True)
        raise HTTPException(status_code=500, detail=str(exc))
