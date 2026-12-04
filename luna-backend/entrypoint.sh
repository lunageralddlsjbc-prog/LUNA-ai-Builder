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
