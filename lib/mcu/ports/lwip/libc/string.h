/* The few string functions lwIP uses, for a freestanding build. memcpy, memmove, memset
 * and memcmp come from Zig's compiler-rt; strlen and friends from lib/mcu/ports/lwip.zig. */
#ifndef QNNT_LWIP_STRING_H
#define QNNT_LWIP_STRING_H
#include <stddef.h>
void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
void *memset(void *dst, int c, size_t n);
int memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
int strncmp(const char *a, const char *b, size_t n);
#endif
