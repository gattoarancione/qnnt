/* mem.c includes stdio.h unconditionally, for snprintf in overflow checks this
 * configuration leaves off. Declared so it compiles; never linked. */
#ifndef QNNT_LWIP_STDIO_H
#define QNNT_LWIP_STDIO_H
#include <stddef.h>
int snprintf(char *buf, size_t n, const char *fmt, ...);
#endif
