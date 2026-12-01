/* What lwIP takes from stdlib.h in this configuration: atoi, for netif names. */
#ifndef QNNT_LWIP_STDLIB_H
#define QNNT_LWIP_STDLIB_H
#include <stddef.h>
int atoi(const char *s);
#endif
