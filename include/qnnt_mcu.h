/* qnnt for microcontrollers: a leaf node that publishes and subscribes over TCP in qnnt's
 * wire format and joins the bus through one gateway's federation port.
 *
 * No threads, no heap, no OS. The library holds ONE node, sized at build time (the limits
 * below). The application calls qnnt_mcu_poll() from its main loop; its network port
 * calls the qnnt_mcu_on_*() functions as things happen; message and event callbacks run
 * only from inside those calls, so they need no locking. Nothing here may be called from
 * an interrupt.
 *
 * See proposals/mcu-main-loop.md for the design and lib/mcu/ for the code.
 */
#ifndef QNNT_MCU_H
#define QNNT_MCU_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The limits this library was built with. */
#define QNNT_MCU_MAX_PUBLISHERS            2
#define QNNT_MCU_MAX_SUBSCRIBERS_PER_TOPIC 2
#define QNNT_MCU_MAX_SUBSCRIPTIONS         2
#define QNNT_MCU_MAX_FRAME_BYTES           1024
#define QNNT_MCU_MAX_TOPIC_LEN             64

/* Return codes. */
#define QNNT_MCU_OK            0
#define QNNT_MCU_BAD_ARGUMENT -1
#define QNNT_MCU_NO_SLOT      -2
#define QNNT_MCU_LISTEN_FAILED -3
#define QNNT_MCU_TOO_LARGE    -4
#define QNNT_MCU_WOULD_BLOCK  -5
#define QNNT_MCU_NOT_READY    -6

/* What a publisher does when a subscriber is too far behind for the next message. */
#define QNNT_MCU_LATEST 0 /* skip it forward by whole messages; never slow the publisher */
#define QNNT_MCU_STRICT 1 /* refuse the publish with QNNT_MCU_WOULD_BLOCK */

#define QNNT_MCU_TEXT   0 /* newline-terminated lines, delivered with the newline */
#define QNNT_MCU_FRAMES 1 /* TOLD frames, delivered whole */

/* Events, in the order of mcu.Event. */
enum {
    QNNT_MCU_EV_GATEWAY_UP,
    QNNT_MCU_EV_GATEWAY_DOWN,
    QNNT_MCU_EV_GATEWAY_REFUSED,
    QNNT_MCU_EV_TIME_SYNCED,
    QNNT_MCU_EV_SUBSCRIBER_JOINED,
    QNNT_MCU_EV_SUBSCRIBER_LEFT,
    QNNT_MCU_EV_SUBSCRIBER_DROPPED_SLOW,
    QNNT_MCU_EV_SUBSCRIBER_REFUSED_FULL,
    QNNT_MCU_EV_PUBLISHER_CONNECTED,
    QNNT_MCU_EV_PUBLISHER_LOST,
    QNNT_MCU_EV_SKIPPED,
    QNNT_MCU_EV_FRAME_TOO_LARGE
};

typedef uint16_t qnnt_mcu_handle;

/* The network port. Every function returns at once and never blocks. */
typedef struct {
    void *ctx;
    /* Listen on `port` (0 for any). 0 on success, with the handle in *out. */
    int (*listen)(void *ctx, uint16_t port, qnnt_mcu_handle *out);
    uint16_t (*local_port)(void *ctx, qnnt_mcu_handle listener);
    /* Begin connecting to a numeric address; completion is qnnt_mcu_on_connected(). */
    int (*connect)(void *ctx, const char *host, size_t host_len, uint16_t port, qnnt_mcu_handle *out);
    /* Take up to `len` bytes, copying them; return how many. qnnt_mcu_on_writable() says
     * when to expect room again. */
    size_t (*send)(void *ctx, qnnt_mcu_handle conn, const uint8_t *bytes, size_t len);
    /* Close; not reported back through qnnt_mcu_on_closed(). */
    void (*close)(void *ctx, qnnt_mcu_handle handle);
} qnnt_mcu_transport;

typedef struct {
    uint8_t node_id[16];          /* stable: derive it from the chip's unique id */
    const char *gateway_host;     /* numeric address, NUL-terminated */
    uint16_t gateway_port;        /* 0 means 2223 */
    const uint8_t *cluster_key;
    size_t cluster_key_len;       /* 1..64 */
    uint16_t publisher_port_min;  /* both 0: let the stack choose */
    uint16_t publisher_port_max;
    uint64_t (*now_us)(void);     /* free-running microseconds */
    void (*random)(uint8_t *out, size_t len); /* may be NULL; see lib/mcu/node.zig */
    uint32_t boot_counter;        /* incremented every boot, if storage allows */
    int require_gateway_proof;    /* refuse a gateway that cannot sign its time */
    void (*on_event)(void *ctx, int event, const char *topic, size_t topic_len); /* may be NULL */
    void *event_ctx;
} qnnt_mcu_options;

typedef void (*qnnt_mcu_message_fn)(void *ctx, const char *topic, size_t topic_len,
                                    const uint8_t *message, size_t len);

typedef struct {
    int synced;
    uint64_t error_bound_us;
    uint64_t last_sample_age_us;
    int64_t offset_us;
} qnnt_mcu_time_status;

int qnnt_mcu_init(const qnnt_mcu_options *options, const qnnt_mcu_transport *transport);

/* A publisher handle (>= 0), or a negative QNNT_MCU_* code. */
int qnnt_mcu_publisher(const char *topic, int policy);
int qnnt_mcu_publish(int publisher, const uint8_t *message, size_t len);
uint32_t qnnt_mcu_subscriber_count(int publisher);

int qnnt_mcu_subscribe(const char *topic, int kind, qnnt_mcu_message_fn handler, void *ctx);

/* Do what is due. Returns the local time (now_us() clock) to be called again by. */
uint64_t qnnt_mcu_poll(void);

/* From the network port. */
void qnnt_mcu_on_accepted(qnnt_mcu_handle listener, qnnt_mcu_handle conn);
void qnnt_mcu_on_connected(qnnt_mcu_handle conn, int ok);
void qnnt_mcu_on_data(qnnt_mcu_handle conn, const uint8_t *bytes, size_t len);
void qnnt_mcu_on_writable(qnnt_mcu_handle conn);
void qnnt_mcu_on_closed(qnnt_mcu_handle conn);

/* Gateway-referenced microseconds, monotonic; the local clock until the first sample. */
uint64_t qnnt_mcu_bus_now_us(void);
void qnnt_mcu_time_status_get(qnnt_mcu_time_status *out);
int qnnt_mcu_gateway_up(void);

#ifdef __cplusplus
}
#endif

#endif /* QNNT_MCU_H */
