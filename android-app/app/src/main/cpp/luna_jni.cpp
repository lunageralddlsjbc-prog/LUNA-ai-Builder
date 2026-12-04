#include <jni.h>
#include <string>
#include <cstdio>
#include <cstring>
#include <android/log.h>

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "LunaLocalEngine", __VA_ARGS__)

extern "C" JNIEXPORT jboolean JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_initModel(
        JNIEnv* env, jobject /* this */, jstring modelPath) {
    const char* path = env->GetStringUTFChars(modelPath, nullptr);
    LOGI("Checking local GGUF model at: %s", path);
    FILE* f = fopen(path, "rb");
    bool exists = (f != nullptr);
    if (f) fclose(f);
    env->ReleaseStringUTFChars(modelPath, path);
    return exists ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_luna_aibuilder_data_LunaLocalNativeBridge_inferOffline(
        JNIEnv* env, jobject /* this */, jstring prompt) {
    const char* p = env->GetStringUTFChars(prompt, nullptr);
    std::string response =
        "[Luna Local Offline Mode]\n"
        "Local model file verified. Link llama.cpp in CMakeLists.txt to run on-device tokens.\n"
        "Received offline prompt length: " + std::to_string(std::strlen(p)) + " chars.";
    env->ReleaseStringUTFChars(prompt, p);
    return env->NewStringUTF(response.c_str());
}
