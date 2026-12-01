#include <jni.h>
#include <cstddef>

extern "C" std::size_t init(const char* path);
extern "C" int rank_words(const float* probabilities, char* output);

extern "C" JNIEXPORT jboolean JNICALL
Java_com_godot_game_FutoSwipe_nativeLoadVocabulary(JNIEnv* env, jclass, jstring path) {
    const char* chars = env->GetStringUTFChars(path, nullptr);
    if (!chars) return JNI_FALSE;
    std::size_t count = 0;
    try { count = init(chars); } catch (...) {}
    env->ReleaseStringUTFChars(path, chars);
    return count == 32000 ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_godot_game_FutoSwipe_nativeRank(JNIEnv* env, jclass, jfloatArray input) {
    constexpr jsize size = 32 * 27;
    if (env->GetArrayLength(input) != size) return env->NewStringUTF("");
    float probability[size];
    env->GetFloatArrayRegion(input, 0, size, probability);
    if (env->ExceptionCheck()) return nullptr;
    char words[256] = {};
    try {
        const int count = rank_words(probability, words);
        return env->NewStringUTF(count > 0 && count <= 3 ? words : "");
    } catch (...) {
        return env->NewStringUTF("");
    }
}
