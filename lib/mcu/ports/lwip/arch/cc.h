/* lwIP architecture glue for a bare-metal Cortex-M built by zig cc. Diagnostics go nowhere
 * and assertions to the board's panic, through qnnt_lwip_assert in lib/mcu/ports/lwip.zig,
 * so lwIP pulls in neither printf nor abort. */
#ifndef QNNT_LWIP_ARCH_CC_H
#define QNNT_LWIP_ARCH_CC_H

#include <stdint.h>
#include <stddef.h>

#define LWIP_NO_INTTYPES_H 1
#define LWIP_NO_CTYPE_H    1
#define LWIP_NO_UNISTD_H   1

/* Formats for the (disabled) diagnostics; lwIP insists they exist. */
#define X8_F  "02x"
#define U16_F "u"
#define S16_F "d"
#define X16_F "x"
#define U32_F "u"
#define S32_F "d"
#define X32_F "x"
#define SZT_F "u"

#define BYTE_ORDER LITTLE_ENDIAN

void qnnt_lwip_assert(const char *msg, const char *file, int line);
#define LWIP_PLATFORM_DIAG(x) do { } while (0)
#define LWIP_PLATFORM_ASSERT(x) qnnt_lwip_assert((x), __FILE__, __LINE__)

#endif
