#!/usr/bin/env bash
set -e

# 1. Enable ARMv8.2-a + dotprod hardware acceleration in CMakeLists.txt
cat << 'EOF' > android-app/app/src/main/cpp/CMakeLists.txt
cmake_minimum_required(VERSION 3.22.1)
project("luna_local_engine")

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

string(REPLACE "-O0" "-O3" CMAKE_C_FLAGS_DEBUG "${CMAKE_C_FLAGS_DEBUG}")
string(REPLACE "-O0" "-O3" CMAKE_CXX_FLAGS_DEBUG "${CMAKE_CXX_FLAGS_DEBUG}")
set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -O3 -march=armv8.2-a+dotprod")
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -O3 -march=armv8.2-a+dotprod")

set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_CURL OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(GGML_LLAMAFILE OFF CACHE BOOL "" FORCE)

add_subdirectory(llama.cpp)

add_library(luna_local_engine SHARED luna_jni.cpp)
target_compile_options(luna_local_engine PRIVATE -O3 -march=armv8.2-a+dotprod)

find_library(log-lib log)
target_link_libraries(luna_local_engine llama ${log-lib})
EOF

# 2. Keep persistent llama_context (g_ctx) + 2 fast decode threads in luna_jni.cpp
cat << 'EOF' > android-app/app/src/main/cpp/luna_jni.cpp
#include <jni.h>
#include <string>
#include <vector>
#include <mutex>
#include <atomic>
#include <algorithm>
#include <android/log.h>
#include "llama.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "LunaLocalEngine", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "LunaLocalEngine", __VA_ARGS__)

static std::mutex g_mutex;
static llama_model * g_model = nullptr;
static llama_context * g_ctx = nullptr;
static int g_ctx_size = 0;
static std::string g_loaded_path;
static std::atomic<bool> g_cancel{false};

static void free_ctx_locked() {
    if (g_ctx != nullptr) {
        llama_free(g_ctx);
        g_ctx = nullptr;
        g_ctx_size = 0;
    }
}

static bool ensure_ctx_locked(int needed_ctx) {
    if (g_model == nullptr) return false;
    if (g_ctx != nullptr && g_ctx_size >= needed_ctx) {
        llama_memory_clear(llama_get_memory(g_ctx), true);
        return true;
    }
    free_ctx_locked();
    int target_ctx = std::max(3072, needed_ctx);
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = target_ctx;
    cparams.n_batch = 512;
    cparams.n_threads = 2;        // Stay on fast big CPU cores during token generation
    cparams.n_threads_batch = 4;  // Parallelize prompt prefill

    g_ctx = llama_init_from_model(g_model, cparams);
    if (g_ctx == nullptr) return false;
    g_ctx_size = target_ctx;
    return true;
}

extern "C" JNIEXPORT void JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_unloadModel(
        JNIEnv* /* env */, jobject /* this */) {
    std::lock_guard<std::mutex> lock(g_mutex);
    free_ctx_locked();
    if (g_model != nullptr) {
        llama_model_free(g_model);
        g_model = nullptr;
        g_loaded_path.clear();
        LOGI("Unloaded previous local GGUF model.");
    }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_initModel(
        JNIEnv* env, jobject /* this */, jstring modelPath) {
    std::lock_guard<std::mutex> lock(g_mutex);
    const char* path = env->GetStringUTFChars(modelPath, nullptr);
    std::string pathStr(path);
    env->ReleaseStringUTFChars(modelPath, path);

    if (g_model != nullptr && g_loaded_path == pathStr) {
        return ensure_ctx_locked(3072) ? JNI_TRUE : JNI_FALSE;
    }

    free_ctx_locked();
    if (g_model != nullptr) {
        llama_model_free(g_model);
        g_model = nullptr;
        g_loaded_path.clear();
    }

    llama_backend_init();
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;

    g_model = llama_model_load_from_file(pathStr.c_str(), mparams);
    if (g_model == nullptr) {
        LOGE("Failed to load GGUF model: %s", pathStr.c_str());
        return JNI_FALSE;
    }

    g_loaded_path = pathStr;
    if (!ensure_ctx_locked(3072)) {
        LOGE("Failed to pre-allocate inference context.");
        return JNI_FALSE;
    }
    LOGI("Loaded & pre-warmed GGUF model + context: %s", pathStr.c_str());
    return JNI_TRUE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_cancelInference(
        JNIEnv* /* env */, jobject /* this */) {
    g_cancel.store(true);
}

extern "C" JNIEXPORT void JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_streamOffline(
        JNIEnv* env, jobject /* this */, jstring prompt, jint maxTokens, jint minCtx, jobject callback) {
    std::lock_guard<std::mutex> lock(g_mutex);
    g_cancel.store(false);

    jclass cbClass = env->GetObjectClass(callback);
    jmethodID onTokenMethod = env->GetMethodID(cbClass, "onTokenBytes", "([B)V");
    jmethodID onErrorMethod = env->GetMethodID(cbClass, "onError", "(Ljava/lang/String;)V");

    auto sendBytes = [&](const char* data, size_t len) {
        if (len == 0) return;
        jbyteArray arr = env->NewByteArray((jsize)len);
        if (arr != nullptr) {
            env->SetByteArrayRegion(arr, 0, (jsize)len, reinterpret_cast<const jbyte*>(data));
            env->CallVoidMethod(callback, onTokenMethod, arr);
            env->DeleteLocalRef(arr);
        }
    };

    auto sendError = [&](const char* msg) {
        jstring jmsg = env->NewStringUTF(msg);
        env->CallVoidMethod(callback, onErrorMethod, jmsg);
        env->DeleteLocalRef(jmsg);
    };

    if (g_model == nullptr) {
        sendError("Local model is not loaded.");
        return;
    }

    const char* rawPrompt = env->GetStringUTFChars(prompt, nullptr);
    std::string promptStr(rawPrompt);
    env->ReleaseStringUTFChars(prompt, rawPrompt);

    const llama_vocab* vocab = llama_model_get_vocab(g_model);
    const int n_prompt = -llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), nullptr, 0, true, true);
    if (n_prompt <= 0) {
        sendError("Failed to tokenize prompt.");
        return;
    }

    std::vector<llama_token> prompt_tokens(n_prompt);
    if (llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), prompt_tokens.data(), (int32_t)prompt_tokens.size(), true, true) < 0) {
        sendError("Tokenization error.");
        return;
    }

    const int max_new_tokens = std::max(64, (int)maxTokens);
    const int needed_ctx = std::max((int)minCtx, n_prompt + max_new_tokens + 64);
    if (!ensure_ctx_locked(needed_ctx)) {
        sendError("Not enough RAM for inference context. Try the 1.5B model in settings.");
        return;
    }

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler* smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.25f));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.95f, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));

    // Evaluate prompt in <= 512 token chunks
    for (int pos = 0; pos < n_prompt; pos += 512) {
        int chunk = std::min(512, n_prompt - pos);
        llama_batch batch = llama_batch_get_one(prompt_tokens.data() + pos, chunk);
        if (llama_decode(g_ctx, batch) != 0) {
            llama_sampler_free(smpl);
            sendError("Failed during prompt evaluation.");
            return;
        }
    }

    for (int i = 0; i < max_new_tokens; ++i) {
        if (g_cancel.load()) break;

        llama_token tok = llama_sampler_sample(smpl, g_ctx, -1);
        if (llama_vocab_is_eog(vocab, tok)) break;

        char buf[256];
        int n = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, true);
        if (n > 0) {
            sendBytes(buf, (size_t)n);
        }

        llama_batch batch = llama_batch_get_one(&tok, 1);
        if (llama_decode(g_ctx, batch) != 0) break;
    }

    llama_sampler_free(smpl);
}
EOF

echo "ARMv8.2 dotprod + persistent KV context applied!"
