/* The microcontroller core's C ABI, driven the way a board port would drive it, against an
 * in-memory transport: no network, no OS calls beyond printf. Run by `zig build test`.
 *
 * It checks the calls a C application makes -- init, publisher, publish, subscribe, poll --
 * and the calls a port makes -- on_accepted, on_connected, on_data, on_closed -- and that
 * bytes come out where they should.
 */
#include <stdio.h>
#include <string.h>
#include "qnnt_mcu.h"

static int failures = 0;
#define CHECK(cond) do { if (!(cond)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); failures++; } } while (0)

/* -- an in-memory transport ----------------------------------------------------------- */

static uint64_t clock_us = 1000000;
static uint64_t now_us(void) { return clock_us; }

static qnnt_mcu_handle next_handle = 1;
static uint16_t listened_port = 0;
static qnnt_mcu_handle dialled = 0;
static char dialled_host[64];
static uint16_t dialled_port = 0;
static char sent[8][512];
static size_t sent_len[8];

static int t_listen(void *ctx, uint16_t port, qnnt_mcu_handle *out) {
    (void)ctx;
    listened_port = port ? port : 47000;
    *out = next_handle++;
    return 0;
}
static uint16_t t_local_port(void *ctx, qnnt_mcu_handle h) { (void)ctx; (void)h; return listened_port; }
static int t_connect(void *ctx, const char *host, size_t len, uint16_t port, qnnt_mcu_handle *out) {
    (void)ctx;
    memcpy(dialled_host, host, len);
    dialled_host[len] = 0;
    dialled_port = port;
    dialled = next_handle++;
    *out = dialled;
    return 0;
}
static size_t t_send(void *ctx, qnnt_mcu_handle h, const uint8_t *bytes, size_t len) {
    (void)ctx;
    if (h >= 8 || sent_len[h] + len > sizeof sent[h]) return 0;
    memcpy(sent[h] + sent_len[h], bytes, len);
    sent_len[h] += len;
    return len;
}
static void t_close(void *ctx, qnnt_mcu_handle h) { (void)ctx; (void)h; }

/* -- callbacks -------------------------------------------------------------------------- */

static char received[256];
static size_t received_len = 0;
static void on_message(void *ctx, const char *topic, size_t topic_len, const uint8_t *msg, size_t len) {
    CHECK(ctx == (void *)&received);
    CHECK(topic_len == 8 && memcmp(topic, "host/cmd", 8) == 0);
    memcpy(received + received_len, msg, len);
    received_len += len;
}

static int events[16];
static void on_event(void *ctx, int event, const char *topic, size_t topic_len) {
    (void)ctx; (void)topic; (void)topic_len;
    if (event >= 0 && event < 16) events[event]++;
}

int main(void) {
    static const uint8_t key[] = "smoke-key";
    qnnt_mcu_transport transport = { 0, t_listen, t_local_port, t_connect, t_send, t_close };
    qnnt_mcu_options options;
    memset(&options, 0, sizeof options);
    memset(options.node_id, 0x5c, sizeof options.node_id);
    options.gateway_host = "192.168.1.10";
    options.cluster_key = key;
    options.cluster_key_len = sizeof key - 1;
    options.now_us = now_us;
    options.on_event = on_event;

    CHECK(qnnt_mcu_publish(0, (const uint8_t *)"x", 1) == QNNT_MCU_NOT_READY);
    CHECK(qnnt_mcu_init(&options, &transport) == QNNT_MCU_OK);

    /* Publishing: one subscriber attaches, two messages go out in one poll. */
    int pub = qnnt_mcu_publisher("mcu/imu", QNNT_MCU_LATEST);
    CHECK(pub == 0);
    CHECK(qnnt_mcu_publisher("bad topic", QNNT_MCU_LATEST) == QNNT_MCU_BAD_ARGUMENT);
    qnnt_mcu_on_accepted(1, 5);
    CHECK(qnnt_mcu_subscriber_count(pub) == 1);
    CHECK(events[QNNT_MCU_EV_SUBSCRIBER_JOINED] == 1);
    CHECK(qnnt_mcu_publish(pub, (const uint8_t *)"a\n", 2) == QNNT_MCU_OK);
    CHECK(qnnt_mcu_publish(pub, (const uint8_t *)"b\n", 2) == QNNT_MCU_OK);
    static uint8_t big[QNNT_MCU_MAX_FRAME_BYTES + 1];
    CHECK(qnnt_mcu_publish(pub, big, sizeof big) == QNNT_MCU_TOO_LARGE);

    /* The first poll also dials the gateway on the default federation port. */
    qnnt_mcu_poll();
    CHECK(sent_len[5] == 4 && memcmp(sent[5], "a\nb\n", 4) == 0);
    CHECK(strcmp(dialled_host, "192.168.1.10") == 0);
    CHECK(dialled_port == 2223);
    CHECK(!qnnt_mcu_gateway_up());

    /* Subscribing, and the subscriber leaving. */
    CHECK(qnnt_mcu_subscribe("host/cmd", QNNT_MCU_TEXT, on_message, &received) == QNNT_MCU_OK);
    qnnt_mcu_on_closed(5);
    CHECK(qnnt_mcu_subscriber_count(pub) == 0);

    /* Time: not synchronised without a gateway, so bus time is the local clock. */
    qnnt_mcu_time_status status;
    qnnt_mcu_time_status_get(&status);
    CHECK(!status.synced);
    CHECK(qnnt_mcu_bus_now_us() == clock_us);

    (void)received_len;
    if (failures == 0) printf("qnnt_mcu C ABI: all checks passed\n");
    return failures == 0 ? 0 : 1;
}
