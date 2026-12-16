#include "cjni.h"
#include <stdlib.h>
#include <string.h>

#ifdef __ANDROID__
// com.nexus.android.core.NativeCore: byte[] call(String method, byte[] payload)
JNIEXPORT jbyteArray JNICALL Java_com_nexus_android_core_NativeCore_call(JNIEnv *env, jobject thiz, jstring method, jbyteArray payload) {
    (void)thiz;
    const char *m = (*env)->GetStringUTFChars(env, method, NULL);
    jsize n = payload ? (*env)->GetArrayLength(env, payload) : 0;
    uint8_t *in = NULL;
    if (n > 0) {
        in = (uint8_t *)malloc((size_t)n);
        (*env)->GetByteArrayRegion(env, payload, 0, n, (jbyte *)in);
    }
    size_t outLen = 0;
    uint8_t *out = nexus_call(m, in, (size_t)n, &outLen);
    (*env)->ReleaseStringUTFChars(env, method, m);
    free(in);
    jbyteArray result = (*env)->NewByteArray(env, (jsize)outLen);
    if (result && outLen > 0) (*env)->SetByteArrayRegion(env, result, 0, (jsize)outLen, (const jbyte *)out);
    free(out);
    return result;
}
#else
// На Mac (проверки SSHChecks) мост вызывается напрямую через nexus_call, JNI не нужен.
typedef int nexus_jni_unused;
#endif
