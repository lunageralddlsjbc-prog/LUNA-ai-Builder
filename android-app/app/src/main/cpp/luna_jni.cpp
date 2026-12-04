#include <jni.h>
#include <string>
#include <vector>
#include <mutex>
#include <algorithm>
#include <android/log.h>
#include "llama.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "LunaLocalEngine", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "LunaLocalEngine", __VA_ARGS__)

static std::mutex g_mutex;
static llama_model * g_model = nullptr;
static std::string g_loaded_path;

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

extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_inferOfflineBytes(
        JNIEnv* env, jobject /* this */, jstring prompt) {
    std::lock_guard<std::mutex> lock(g_mutex);

    auto makeBytes = [&](const std::string& s) -> jbyteArray {
        jbyteArray arr = env->NewByteArray((jsize)s.size());
        if (arr != nullptr && !s.empty()) {
            env->SetByteArrayRegion(arr, 0, (jsize)s.size(), reinterpret_cast<const jbyte*>(s.data()));
        }
        return arr;
    };

    if (g_model == nullptr) {
        return makeBytes("Error: Local model is not loaded.");
    }

    const char* rawPrompt = env->GetStringUTFChars(prompt, nullptr);
    std::string promptStr(rawPrompt);
    env->ReleaseStringUTFChars(prompt, rawPrompt);

    const llama_vocab* vocab = llama_model_get_vocab(g_model);
    const int n_prompt = -llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), nullptr, 0, true, true);
    if (n_prompt <= 0) {
        return makeBytes("Error: Failed to tokenize prompt.");
    }

    std::vector<llama_token> prompt_tokens(n_prompt);
    if (llama_tokenize(vocab, promptStr.c_str(), (int32_t)promptStr.size(), prompt_tokens.data(), (int32_t)prompt_tokens.size(), true, true) < 0) {
        return makeBytes("Error: Tokenization error.");
    }

    const int max_new_tokens = 384;
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = std::max(2048, n_prompt + max_new_tokens + 64);
    cparams.n_batch = std::max(512, n_prompt);
    cparams.n_threads = 4;
    cparams.n_threads_batch = 4;

    llama_context* ctx = llama_init_from_model(g_model, cparams);
    if (ctx == nullptr) {
        return makeBytes("Error: Not enough RAM to create inference context.");
    }

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler* smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.25f));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.95f, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));

    std::string output;
    llama_batch batch = llama_batch_get_one(prompt_tokens.data(), (int32_t)prompt_tokens.size());
    if (llama_decode(ctx, batch) != 0) {
        llama_sampler_free(smpl);
        llama_free(ctx);
        return makeBytes("Error: Failed during prompt evaluation.");
    }

    for (int i = 0; i < max_new_tokens; ++i) {
        llama_token tok = llama_sampler_sample(smpl, ctx, -1);
        if (llama_vocab_is_eog(vocab, tok)) {
            break;
        }
        char buf[256];
        int n = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, true);
        if (n > 0) {
            output.append(buf, n);
        }
        batch = llama_batch_get_one(&tok, 1);
        if (llama_decode(ctx, batch) != 0) {
            break;
        }
    }

    llama_sampler_free(smpl);
    llama_free(ctx);
    return makeBytes(output.empty() ? "(No response generated)" : output);
}
