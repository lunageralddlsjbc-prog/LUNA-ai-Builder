#include <jni.h>
#include <string>
#include <vector>
#include <mutex>
#include <atomic>
#include <algorithm>
#include <thread>
#include <android/log.h>
#include "llama.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "LunaLocalEngine", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "LunaLocalEngine", __VA_ARGS__)

static std::mutex g_mutex;
static llama_model * g_model = nullptr;
static std::string g_loaded_path;
static std::atomic<bool> g_cancel{false};

extern "C" JNIEXPORT void JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_unloadModel(
        JNIEnv* /* env */, jobject /* this */) {
    std::lock_guard<std::mutex> lock(g_mutex);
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
        return JNI_TRUE;
    }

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
    LOGI("Loaded local GGUF model: %s", pathStr.c_str());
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

    unsigned int hw_threads = std::thread::hardware_concurrency();
    int threads = (int)std::clamp(hw_threads == 0 ? 4u : hw_threads / 2, 2u, 6u);

    const int max_new_tokens = std::max(64, (int)maxTokens);
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = std::max((int)minCtx, n_prompt + max_new_tokens + 64);
    cparams.n_batch = std::max(512, n_prompt);
    cparams.n_threads = threads;
    cparams.n_threads_batch = threads;

    llama_context* ctx = llama_init_from_model(g_model, cparams);
    if (ctx == nullptr) {
        sendError("Not enough RAM to create inference context. Try the 1.5B model in settings.");
        return;
    }

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler* smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.25f));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.95f, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));

    llama_batch batch = llama_batch_get_one(prompt_tokens.data(), (int32_t)prompt_tokens.size());
    if (llama_decode(ctx, batch) != 0) {
        llama_sampler_free(smpl);
        llama_free(ctx);
        sendError("Failed during prompt evaluation.");
        return;
    }

    for (int i = 0; i < max_new_tokens; ++i) {
        if (g_cancel.load()) break;

        llama_token tok = llama_sampler_sample(smpl, ctx, -1);
        if (llama_vocab_is_eog(vocab, tok)) break;

        char buf[256];
        int n = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, true);
        if (n > 0) {
            sendBytes(buf, (size_t)n);
        }

        batch = llama_batch_get_one(&tok, 1);
        if (llama_decode(ctx, batch) != 0) break;
    }

    llama_sampler_free(smpl);
    llama_free(ctx);
}
