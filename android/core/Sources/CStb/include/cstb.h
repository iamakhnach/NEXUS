#ifndef CSTB_H
#define CSTB_H
#include <stddef.h>
/// Декодирует PNG/JPEG/GIF/BMP в RGBA8. Возвращает malloc-буфер (освобождать cstb_free) или NULL.
unsigned char *cstb_decode(const unsigned char *data, size_t len, int *w, int *h);
/// Распаковка zlib (RFC 1950) в буфер заданного размера; -1 — ошибка или не помещается.
int cstb_inflate(const unsigned char *data, size_t len, unsigned char *out, size_t cap);
void cstb_free(void *p);
#endif
