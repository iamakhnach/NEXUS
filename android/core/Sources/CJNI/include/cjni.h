#ifndef CJNI_H
#define CJNI_H
#ifdef __ANDROID__
#include <jni.h>
#endif
#include <stdint.h>
#include <stddef.h>
/// Реализуется в Swift (@_cdecl). Принимает метод и полезную нагрузку, возвращает malloc-буфер (освобождает C-слой).
uint8_t *nexus_call(const char *method, const uint8_t *payload, size_t len, size_t *outLen);
#endif
