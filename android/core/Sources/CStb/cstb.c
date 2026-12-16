#include "cstb.h"
#include <stdlib.h>
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_ONLY_GIF
#define STBI_ONLY_BMP
#define STBI_NO_STDIO
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

unsigned char *cstb_decode(const unsigned char *data, size_t len, int *w, int *h) {
    int comp = 0;
    if (len == 0 || len > 0x7fffffff) return NULL;
    return stbi_load_from_memory(data, (int)len, w, h, &comp, 4);
}
void cstb_free(void *p) { stbi_image_free(p); }

int cstb_inflate(const unsigned char *data, size_t len, unsigned char *out, size_t cap) {
    if (len == 0 || len > 0x7fffffff || cap == 0 || cap > 0x7fffffff) return -1;
    return stbi_zlib_decode_buffer((char *)out, (int)cap, (const char *)data, (int)len);
}
