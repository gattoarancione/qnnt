/* A complete qnnt node in C: publish TOLD frames on a schedule, consume them two ways. */
#include <qnnt.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#define CHECK(expr)                                                                    \
    do {                                                                               \
        qnnt_status _s = (expr);                                                        \
        if (_s != QNNT_OK) {                                                            \
            printf("FAIL %s:%d: %s -> %s\n", __FILE__, __LINE__, #expr,                 \
                   qnnt_status_name(_s));                                               \
            return 1;                                                                   \
        }                                                                               \
    } while (0)

static const char TOPIC[] = "test/c-node";

/* Counters for the glob section below. The pattern callback fires on the subscriber's own
 * thread, one thread per joined topic, so these are atomic. */
static atomic_ullong g_bus_one, g_bus_two, g_bus_miss;

static void on_bus(const char *topic, size_t topic_len, const uint8_t *data, size_t data_len,
                   void *user) {
    (void)data; (void)data_len; (void)user;
    /* The callback is told which topic it came from, which is what makes one handler
     * enough for a whole pattern. */
    if (topic_len == strlen("test/c-bus/one") && memcmp(topic, "test/c-bus/one", topic_len) == 0)
        atomic_fetch_add(&g_bus_one, 1);
    else if (topic_len == strlen("test/c-bus/two") && memcmp(topic, "test/c-bus/two", topic_len) == 0)
        atomic_fetch_add(&g_bus_two, 1);
    else
        atomic_fetch_add(&g_bus_miss, 1);
}

/* The source encodes into a long-lived encoder, so its bytes outlive the call. */
static told_encoder *g_enc;
static uint64_t g_seq;

static const uint8_t *source(const char *topic, size_t topic_len, size_t *out_len, void *user) {
    (void)topic; (void)topic_len;
    unsigned long long *sent = user;

    told_encoder_reset(g_enc);
    size_t obj;
    if (told_begin_object(g_enc, &obj) != TOLD_OK) return NULL;
    told_write_string(g_enc, (const uint8_t *)"seq", 3);
    told_write_u64(g_enc, ++g_seq);
    told_write_string(g_enc, (const uint8_t *)"payload", 7);
    /* Bytes hostile to line framing, on purpose. */
    const uint8_t raw[] = {0x0A, 0xFF, 0x00};
    told_write_buffer(g_enc, raw, sizeof raw);
    if (told_end_object(g_enc, obj) != TOLD_OK) return NULL;

    (*sent)++;
    return told_encoder_bytes(g_enc, out_len);
}

/* Callback mode: runs on a library thread, so keep it to atomics. */
static atomic_ullong g_callback_frames;
static atomic_ullong g_callback_seq_sum;

static void on_frame(const char *topic, size_t topic_len, const told_frame *frame, void *user) {
    (void)topic; (void)topic_len; (void)user;

    told_iter it;
    if (told_object_iter(frame, &it) != TOLD_OK) return;
    for (;;) {
        const uint8_t *key; size_t key_len; told_frame value; bool have;
        if (told_object_next(&it, &key, &key_len, &value, &have) != TOLD_OK) return;
        if (!have) break;
        if (key_len == 3 && memcmp(key, "seq", 3) == 0) {
            uint64_t n;
            if (told_as_u64(&value, &n) == TOLD_OK)
                atomic_fetch_add(&g_callback_seq_sum, n);
        }
    }
    atomic_fetch_add(&g_callback_frames, 1);
}

/* Shared-memory rings: frames carry their index, then its low byte as a pattern, so the
 * callback can check order and every byte. On a ring the frame it is handed lies in shared
 * memory, valid for the call only, as always. */
static const char RING_TOPIC[] = "test/c-ring";
#define RING_FRAMES 40
#define RING_PAYLOAD (64 * 1024)
static atomic_ullong g_ring_frames, g_ring_bad, g_ring_next;

static int ring_payload_ok(const uint8_t *p, size_t n, uint64_t *index) {
    if (n != RING_PAYLOAD) return 0;
    memcpy(index, p, 8);
    for (size_t i = 8; i < n; i++)
        if (p[i] != (uint8_t)*index) return 0;
    return 1;
}

static void on_ring_frame(const char *topic, size_t topic_len, const told_frame *frame, void *user) {
    (void)topic; (void)topic_len; (void)user;
    const uint8_t *p;
    size_t n;
    uint64_t index = UINT64_MAX; /* stays so when the frame is not one of ours */
    if (told_as_buffer(frame, &p, &n) != TOLD_OK || !ring_payload_ok(p, n, &index) ||
        index != atomic_load(&g_ring_next)) {
        atomic_fetch_add(&g_ring_bad, 1);
    }
    atomic_store(&g_ring_next, index + 1);
    atomic_fetch_add(&g_ring_frames, 1);
}

/* Receive/transmit: frames carry their index; the callback checks order, every byte and
 * the transmitter's sequence number. */
static const char RX_NAME[] = "test/c-rx";
static const char RXQ_NAME[] = "test/c-rx-queue";
static const char RXX_NAME[] = "test/c-rx-exclusive";
static const char RXK_NAME[] = "test/c-rx-keep-last";
#define RX_FRAMES 500
#define RX_PAYLOAD 256
static atomic_ullong g_rx_frames, g_rx_bad, g_rx_next, g_keep_frames;

static void on_rx(const char *name, size_t name_len, const told_frame *frame,
                  const qnnt_transmitter_info *from, void *user) {
    (void)user;
    const uint8_t *p;
    size_t n;
    uint64_t index = UINT64_MAX;
    if (name_len != strlen(RX_NAME) || memcmp(name, RX_NAME, name_len) != 0 ||
        told_as_buffer(frame, &p, &n) != TOLD_OK || n != RX_PAYLOAD) {
        atomic_fetch_add(&g_rx_bad, 1);
        return;
    }
    memcpy(&index, p, 8);
    for (size_t i = 8; i < n; i++) if (p[i] != (uint8_t)index) { atomic_fetch_add(&g_rx_bad, 1); break; }
    if (index != atomic_load(&g_rx_next) || from->seq != index + 1 || from->peer_len == 0)
        atomic_fetch_add(&g_rx_bad, 1);
    atomic_store(&g_rx_next, index + 1);
    atomic_fetch_add(&g_rx_frames, 1);
}

/* A slow keep_last receiver: the transmitter has to drop while it works. */
static void on_keep(const char *name, size_t name_len, const told_frame *frame,
                    const qnnt_transmitter_info *from, void *user) {
    (void)name; (void)name_len; (void)frame; (void)from; (void)user;
    qnnt_sleep_ms(20);
    atomic_fetch_add(&g_keep_frames, 1);
}

static const uint8_t *rx_frame(told_encoder *enc, uint64_t index, size_t *len) {
    static uint8_t payload[RX_PAYLOAD];
    memset(payload, (uint8_t)index, sizeof payload);
    memcpy(payload, &index, 8);
    told_encoder_reset(enc);
    if (told_write_buffer(enc, payload, sizeof payload) != TOLD_OK) return NULL;
    return told_encoder_bytes(enc, len);
}

/* Drain events until `want` appears for `name`, or `ms` pass. */
static int saw_event(qnnt_event want, const char *name, int ms) {
    qnnt_event_record records[64];
    for (int waited = 0; waited <= ms; waited += 10) {
        size_t count = 0;
        if (qnnt_poll_events(records, 64, &count) != QNNT_OK) return 0;
        for (size_t i = 0; i < count; i++)
            if (records[i].event == want && records[i].topic_len == strlen(name) &&
                memcmp(records[i].topic, name, records[i].topic_len) == 0) return 1;
        qnnt_sleep_ms(10);
    }
    return 0;
}

#define TX_CHECK(expr)                                                                 \
    do {                                                                               \
        qnnt_transmit_status _t = (expr);                                              \
        if (_t != QNNT_TRANSMIT_OK) {                                                  \
            printf("FAIL %s:%d: %s -> %s\n", __FILE__, __LINE__, #expr,                \
                   qnnt_transmit_status_name(_t));                                     \
            return 1;                                                                  \
        }                                                                              \
    } while (0)

/* Take what is queued, counting this receiver's frames and checking their order. Other
 * topics share the queue and are skipped. */
static int drain_rxq(uint64_t *queued, uint64_t *bad, int timeout_ms) {
    qnnt_message batch[64];
    size_t count = 0;
    if (qnnt_poll(batch, 64, timeout_ms, &count) != QNNT_OK) return 0;
    for (size_t j = 0; j < count; j++) {
        if (batch[j].topic_len != strlen(RXQ_NAME) ||
            memcmp(batch[j].topic, RXQ_NAME, batch[j].topic_len) != 0) continue;
        told_frame frame;
        const uint8_t *p;
        size_t n;
        uint64_t index = UINT64_MAX;
        if (told_decode(batch[j].data, batch[j].data_len, &frame) != TOLD_OK ||
            told_as_buffer(&frame, &p, &n) != TOLD_OK || n != RX_PAYLOAD) (*bad)++;
        else memcpy(&index, p, 8);
        if (index != *queued) (*bad)++;
        (*queued)++;
    }
    return 1;
}

static int receive_transmit(void) {
    told_encoder *enc = told_encoder_create();
    if (!enc) { printf("FAIL: encoder\n"); return 1; }
    size_t len;
    const uint8_t *bytes;

    /* Wrong arguments are refused, not guessed at. */
    qnnt_receiver_options bad = {0};
    bad.mode = (qnnt_receiver_mode)7;
    if (qnnt_add_receiver(RX_NAME, strlen(RX_NAME), &bad, on_rx, NULL) != QNNT_INVALID_ARGUMENT) {
        printf("FAIL: a receiver mode of 7 was accepted\n");
        return 1;
    }
    if (qnnt_transmit(NULL, "x", 1, 0) != QNNT_TRANSMIT_INVALID_ARGUMENT) {
        printf("FAIL: a NULL transmitter was accepted\n");
        return 1;
    }

    /* A callback receiver with a small window: 500 frames, all in order. */
    qnnt_receiver_options rx = {0};
    rx.credit = 4;
    CHECK(qnnt_add_receiver(RX_NAME, strlen(RX_NAME), &rx, on_rx, NULL));
    qnnt_transmitter *tx = qnnt_transmitter_open(RX_NAME, strlen(RX_NAME), NULL);
    if (!tx) { printf("FAIL: transmitter_open\n"); return 1; }
    for (uint64_t i = 0; i < RX_FRAMES; i++) {
        if (!(bytes = rx_frame(enc, i, &len))) { printf("FAIL: encode\n"); return 1; }
        TX_CHECK(qnnt_transmit(tx, bytes, len, 5000));
    }
    if (qnnt_transmit(tx, "not told", 8, 0) != QNNT_TRANSMIT_NOT_A_FRAME) {
        printf("FAIL: a non-frame was transmitted\n");
        return 1;
    }
    for (int waited = 0; atomic_load(&g_rx_frames) < RX_FRAMES && waited < 5000; waited += 10)
        qnnt_sleep_ms(10);
    printf("receiver     callback %llu frames (%llu bad), credit %u\n",
           (unsigned long long)atomic_load(&g_rx_frames), (unsigned long long)atomic_load(&g_rx_bad),
           qnnt_transmitter_credit(tx));
    if (atomic_load(&g_rx_frames) != RX_FRAMES || atomic_load(&g_rx_bad) != 0 ||
        !qnnt_transmitter_connected(tx) || qnnt_transmitter_lease(tx) != 0) {
        printf("FAIL: receiver callback\n");
        return 1;
    }
    qnnt_transmitter_close(tx);
    CHECK(qnnt_remove_receiver(RX_NAME, strlen(RX_NAME)));

    /* A queued receiver: the same frames through qnnt_poll, and none dropped. The queue is
     * shared with the subscriptions above, still running, so it is drained while sending:
     * a full queue holds the receiver, and so the transmitter, until it is. */
    uint64_t dropped_before = qnnt_queue_dropped();
    CHECK(qnnt_add_receiver_queue(RXQ_NAME, strlen(RXQ_NAME), NULL));
    tx = qnnt_transmitter_open(RXQ_NAME, strlen(RXQ_NAME), NULL);
    if (!tx) { printf("FAIL: transmitter_open\n"); return 1; }
    uint64_t queued = 0, queued_bad = 0;
    for (uint64_t i = 0; i < RX_FRAMES; i++) {
        if (!(bytes = rx_frame(enc, i, &len))) { printf("FAIL: encode\n"); return 1; }
        qnnt_transmit_status st;
        for (int tries = 0; (st = qnnt_transmit(tx, bytes, len, 10)) == QNNT_TRANSMIT_TIMED_OUT && tries < 500; tries++)
            if (!drain_rxq(&queued, &queued_bad, 0)) { printf("FAIL: poll\n"); return 1; }
        TX_CHECK(st);
        if (!drain_rxq(&queued, &queued_bad, 0)) { printf("FAIL: poll\n"); return 1; }
    }
    for (int waited = 0; queued < RX_FRAMES && waited < 5000; waited += 10)
        if (!drain_rxq(&queued, &queued_bad, 10)) { printf("FAIL: poll\n"); return 1; }
    printf("receiver     queue %llu frames (%llu bad, %llu dropped)\n", (unsigned long long)queued,
           (unsigned long long)queued_bad, (unsigned long long)(qnnt_queue_dropped() - dropped_before));
    if (queued != RX_FRAMES || queued_bad != 0 || qnnt_queue_dropped() != dropped_before) {
        printf("FAIL: queued receiver\n");
        return 1;
    }
    qnnt_transmitter_close(tx);
    CHECK(qnnt_remove_receiver(RXQ_NAME, strlen(RXQ_NAME)));

    /* Exclusive: a holder keeps it with heartbeats, a peer of the same priority is
     * refused, and when the holder falls silent the receiver hears about it. */
    qnnt_receiver_options ex = {0};
    ex.mode = QNNT_RECEIVER_EXCLUSIVE;
    ex.lease_ms = 200;
    CHECK(qnnt_add_receiver(RXX_NAME, strlen(RXX_NAME), &ex, on_rx, NULL));
    qnnt_transmitter_options prio = {0};
    prio.priority = 2;
    qnnt_transmitter *holder = qnnt_transmitter_open(RXX_NAME, strlen(RXX_NAME), &prio);
    if (!holder) { printf("FAIL: transmitter_open\n"); return 1; }
    for (int waited = 0; !qnnt_transmitter_connected(holder) && waited < 5000; waited += 10)
        qnnt_sleep_ms(10);
    if (qnnt_transmitter_lease(holder) != 200) { printf("FAIL: lease not 200 ms\n"); return 1; }
    qnnt_transmitter *peer = qnnt_transmitter_open(RXX_NAME, strlen(RXX_NAME), &prio);
    if (!peer) { printf("FAIL: transmitter_open\n"); return 1; }
    for (int i = 0; i < 20; i++) {
        TX_CHECK(qnnt_transmitter_heartbeat(holder));
        qnnt_sleep_ms(50);
    }
    int refused = saw_event(QNNT_EVENT_TRANSMIT_REFUSED, RXX_NAME, 2000);
    int expired = saw_event(QNNT_EVENT_LEASE_EXPIRED, RXX_NAME, 0);
    qnnt_transmitter_close(peer);
    /* Now silent: the lease runs out. */
    int expired_after = saw_event(QNNT_EVENT_LEASE_EXPIRED, RXX_NAME, 2000);
    printf("exclusive    peer refused %d, expired while heartbeating %d, after %d\n", refused, expired,
           expired_after);
    if (!refused || expired || !expired_after) { printf("FAIL: exclusive receiver\n"); return 1; }
    qnnt_transmitter_close(holder);
    CHECK(qnnt_remove_receiver(RXX_NAME, strlen(RXX_NAME)));

    /* keep_last: the transmitter follows the receiver, never waits, and drops. */
    qnnt_receiver_options kl = {0};
    kl.delivery = QNNT_DELIVERY_KEEP_LAST;
    kl.credit = 1;
    CHECK(qnnt_add_receiver(RXK_NAME, strlen(RXK_NAME), &kl, on_keep, NULL));
    tx = qnnt_transmitter_open(RXK_NAME, strlen(RXK_NAME), NULL);
    if (!tx) { printf("FAIL: transmitter_open\n"); return 1; }
    for (int waited = 0; !qnnt_transmitter_connected(tx) && waited < 5000; waited += 10)
        qnnt_sleep_ms(10);
    int64_t t0 = qnnt_now_micros();
    for (uint64_t i = 0; i < 100; i++) {
        if (!(bytes = rx_frame(enc, i, &len))) { printf("FAIL: encode\n"); return 1; }
        TX_CHECK(qnnt_transmit(tx, bytes, len, 5000));
    }
    int64_t took_us = qnnt_now_micros() - t0;
    uint64_t dropped = qnnt_transmitter_dropped(tx);
    printf("keep_last    100 sent in %lld us, %llu dropped\n", (long long)took_us, (unsigned long long)dropped);
    if (took_us > 1000000 || dropped == 0) { printf("FAIL: keep_last transmitter\n"); return 1; }
    qnnt_transmitter_close(tx);
    CHECK(qnnt_remove_receiver(RXK_NAME, strlen(RXK_NAME)));

    told_encoder_destroy(enc);
    return 0;
}

int main(void) {
    unsigned long long sent = 0;

    g_enc = told_encoder_create();
    if (!g_enc) { printf("FAIL: encoder\n"); return 1; }

    /* Our own registry, so this demo is independent of anything else running. */
    CHECK(qnnt_set_registry_port(22301));

    /* Small handler stacks, so every registry connection this demo makes runs on one. Below
     * the floor is refused; an accepted size comes back rounded up to a page. */
    if (qnnt_set_handler_stack_bytes(4096) == QNNT_OK) {
        printf("FAIL: a 4 KiB handler stack was accepted\n");
        return 1;
    }
    CHECK(qnnt_set_handler_stack_bytes(200000));
    if (qnnt_handler_stack_bytes() < 200000) {
        printf("FAIL: handler stack %zu, asked for 200000\n", qnnt_handler_stack_bytes());
        return 1;
    }

    /* Local sockets are on by default; a relative directory is refused, not created
     * somewhere surprising. */
    if (!qnnt_local_sockets() || qnnt_set_socket_dir("relative/dir") == QNNT_OK) {
        printf("FAIL: local socket defaults\n");
        return 1;
    }

    /* Rings for local frames of 16 KiB and up; off unless asked for. */
    if (qnnt_ring_threshold() != 0) { printf("FAIL: rings on by default\n"); return 1; }
    CHECK(qnnt_set_ring_threshold(16384));

    CHECK(qnnt_init());
    if (qnnt_set_ring_threshold(0) == QNNT_OK) {
        printf("FAIL: ring threshold changed while running\n");
        return 1;
    }
    printf("registry port %u\n", qnnt_registry_port());
    printf("qnnt %s, wire format TOLD %s\n", qnnt_version(), told_version());
    if (qnnt_version()[0] < '0' || qnnt_version()[0] > '9') {
        printf("FAIL: qnnt_version() is not a version\n");
        return 1;
    }
    if (qnnt_set_handler_stack_bytes(0) == QNNT_OK) {
        printf("FAIL: the handler stack changed under a running node\n");
        return 1;
    }
    /* Not installing signal handlers: this demo exits on its own. */

    CHECK(qnnt_publisher_start(TOPIC, strlen(TOPIC), source, 1000 /* us -> 1 kHz */, &sent));

    /* Both modes on the same topic at once. */
    CHECK(qnnt_subscribe_frames(TOPIC, strlen(TOPIC), on_frame, NULL));
    CHECK(qnnt_queue_reserve(512));
    CHECK(qnnt_subscribe_queue(TOPIC, strlen(TOPIC), QNNT_QUEUE_FRAMES));

    printf("publishing %s at 1 kHz; consumer wakes every 100ms\n", TOPIC);

    /* Drain batches on this thread -- the pattern a binding would use. */
    qnnt_message batch[256];
    unsigned long long polled = 0, polls = 0, bytes = 0;
    uint64_t first_us = 0, last_us = 0;

    /* A real consumer does work between drains. Sleeping first lets messages accumulate,
     * which is the whole point: one crossing carries a hundred messages instead of one.
     * Polling in a tight loop instead would return a single message each time and show
     * nothing about batching. */
    for (int i = 0; i < 10; i++) {
        qnnt_sleep_ms(100);
        size_t count = 0;
        CHECK(qnnt_poll(batch, 256, 0 /* already have data */, &count));
        polls++;
        for (size_t j = 0; j < count; j++) {
            if (batch[j].topic_len != strlen(TOPIC) ||
                memcmp(batch[j].topic, TOPIC, batch[j].topic_len) != 0) {
                printf("FAIL: wrong topic on a queued message\n");
                return 1;
            }
            /* The queued bytes are a real TOLD frame; decode to prove the copy is intact. */
            told_frame frame;
            if (told_decode(batch[j].data, batch[j].data_len, &frame) != TOLD_OK) {
                printf("FAIL: queued payload did not decode\n");
                return 1;
            }
            if (first_us == 0) first_us = batch[j].received_us;
            last_us = batch[j].received_us;
            bytes += batch[j].data_len;
            polled++;
        }
    }

    printf("published    %llu\n", sent);
    printf("callback got %llu frames (seq sum %llu)\n",
           (unsigned long long)atomic_load(&g_callback_frames),
           (unsigned long long)atomic_load(&g_callback_seq_sum));
    printf("queue got    %llu messages in %llu polls (%.1f per poll), %llu bytes\n",
           polled, polls, (double)polled / (double)polls, bytes);
    printf("queue span   %.2fs, dropped %llu\n",
           (double)(last_us - first_us) / 1e6, (unsigned long long)qnnt_queue_dropped());

    if (polled == 0) { printf("FAIL: queue delivered nothing\n"); return 1; }
    if (atomic_load(&g_callback_frames) == 0) { printf("FAIL: callback delivered nothing\n"); return 1; }

    /* A zero timeout must return promptly whether or not anything is waiting. */
    size_t count = 0;
    int64_t t0 = qnnt_now_micros();
    CHECK(qnnt_poll(batch, 256, 0, &count));
    int64_t elapsed = qnnt_now_micros() - t0;
    printf("non-blocking poll returned %zu in %lldus\n", count, (long long)elapsed);
    if (elapsed > 50000) { printf("FAIL: zero timeout blocked\n"); return 1; }

    /* --- a glob subscription ------------------------------------------------------
     *
     * One handler for every topic matching a pattern, including topics created after the
     * subscription started -- 'test/c-busy' is next to them and must be left alone. */
    CHECK(qnnt_publisher_start("test/c-bus/one", strlen("test/c-bus/one"), NULL, 0, NULL));
    CHECK(qnnt_publisher_start("test/c-busy", strlen("test/c-busy"), NULL, 0, NULL));
    CHECK(qnnt_subscribe_pattern("test/c-bus/*", strlen("test/c-bus/*"), on_bus, NULL, 200));

    /* Created after the pattern is running: reaching us proves the rescan found it. */
    CHECK(qnnt_publisher_start("test/c-bus/two", strlen("test/c-bus/two"), NULL, 0, NULL));

    for (int i = 0; i < 100 &&
                    (atomic_load(&g_bus_one) == 0 || atomic_load(&g_bus_two) == 0); i++) {
        CHECK(qnnt_publish("test/c-bus/one", strlen("test/c-bus/one"), (const uint8_t *)"tick\n", 5));
        CHECK(qnnt_publish("test/c-bus/two", strlen("test/c-bus/two"), (const uint8_t *)"tick\n", 5));
        CHECK(qnnt_publish("test/c-busy", strlen("test/c-busy"), (const uint8_t *)"tick\n", 5));
        qnnt_sleep_ms(100);
    }

    printf("glob got     one=%llu two=%llu near-miss=%llu\n",
           (unsigned long long)atomic_load(&g_bus_one),
           (unsigned long long)atomic_load(&g_bus_two),
           (unsigned long long)atomic_load(&g_bus_miss));
    if (atomic_load(&g_bus_one) == 0) { printf("FAIL: glob missed a topic present at the start\n"); return 1; }
    if (atomic_load(&g_bus_two) == 0) { printf("FAIL: glob missed a topic that appeared later\n"); return 1; }
    if (atomic_load(&g_bus_miss) != 0) { printf("FAIL: glob took a topic it should not match\n"); return 1; }

    /* The same matcher the subscription used, exposed so a consumer can ask the question
     * itself -- routing a message, or filtering out its own traffic. */
    #define MATCHES(pat, top) qnnt_topic_matches(pat, strlen(pat), top, strlen(top))
    if (!MATCHES("test/c-bus/*", "test/c-bus/one") ||
        !MATCHES("test/c-bus/*", "test/c-bus/deep/er") ||  /* '*' crosses '/' */
        !MATCHES("test/?-bus/one", "test/c-bus/one") ||
        !MATCHES("*", "anything") ||
        MATCHES("test/c-bus/*", "test/c-busy") ||
        MATCHES("test/c-bus/*", "other/c-bus/one") ||
        MATCHES("test/?-bus/one", "test/cc-bus/one")) {
        printf("FAIL: qnnt_topic_matches disagrees with the subscription\n");
        return 1;
    }
    #undef MATCHES

    /* ---------------------------------------------------------------- rings */
    {
        CHECK(qnnt_publisher_start(RING_TOPIC, strlen(RING_TOPIC), NULL, 0, NULL));
        CHECK(qnnt_subscribe_frames(RING_TOPIC, strlen(RING_TOPIC), on_ring_frame, NULL));
        CHECK(qnnt_subscribe_queue(RING_TOPIC, strlen(RING_TOPIC), QNNT_QUEUE_FRAMES));
        for (int waited = 0; qnnt_subscriber_count(RING_TOPIC, strlen(RING_TOPIC)) < 2; waited += 10) {
            if (waited > 5000) { printf("FAIL: ring subscribers never connected\n"); return 1; }
            qnnt_sleep_ms(10);
        }

        /* Its own encoder: g_enc belongs to the source above, which still runs on the
         * publisher's thread. */
        told_encoder *enc = told_encoder_create();
        if (!enc) { printf("FAIL: encoder\n"); return 1; }
        static uint8_t payload[RING_PAYLOAD];
        for (uint64_t i = 0; i < RING_FRAMES; i++) {
            memset(payload, (uint8_t)i, sizeof payload);
            memcpy(payload, &i, 8);
            told_encoder_reset(enc);
            if (told_write_buffer(enc, payload, sizeof payload) != TOLD_OK) { printf("FAIL: encode\n"); return 1; }
            size_t len;
            const uint8_t *bytes = told_encoder_bytes(enc, &len);
            CHECK(qnnt_publish(RING_TOPIC, strlen(RING_TOPIC), bytes, len));
        }
        told_encoder_destroy(enc);

        qnnt_ring_state ring;
        CHECK(qnnt_topic_ring(RING_TOPIC, strlen(RING_TOPIC), &ring));
        printf("ring         %zu readers, %llu KiB, %llu move(s)\n", ring.readers,
               (unsigned long long)ring.capacity / 1024, (unsigned long long)ring.upgrades);
        if (ring.readers != 2 || ring.capacity != 4u << 20 || ring.upgrades != 1) {
            printf("FAIL: the topic is not on a ring with both subscribers\n");
            return 1;
        }

        /* The queue copies each frame out of the ring; check the copies as the callback
         * checks the originals. Other topics share the queue, so filter. */
        uint64_t queued = 0, queued_bad = 0, next = 0;
        qnnt_message batch[64];
        for (int waited = 0; queued < RING_FRAMES && waited < 5000; waited += 10) {
            size_t count = 0;
            CHECK(qnnt_poll(batch, 64, 10, &count));
            for (size_t j = 0; j < count; j++) {
                if (batch[j].topic_len != strlen(RING_TOPIC) ||
                    memcmp(batch[j].topic, RING_TOPIC, batch[j].topic_len) != 0) continue;
                told_frame frame;
                const uint8_t *p;
                size_t n;
                uint64_t index = UINT64_MAX;
                if (told_decode(batch[j].data, batch[j].data_len, &frame) != TOLD_OK ||
                    told_as_buffer(&frame, &p, &n) != TOLD_OK || !ring_payload_ok(p, n, &index) ||
                    index != next) {
                    queued_bad++;
                }
                next = index + 1;
                queued++;
            }
        }
        for (int waited = 0; atomic_load(&g_ring_frames) < RING_FRAMES && waited < 5000; waited += 10)
            qnnt_sleep_ms(10);
        printf("ring         callback %llu frames (%llu bad), queue %llu (%llu bad)\n",
               (unsigned long long)atomic_load(&g_ring_frames), (unsigned long long)atomic_load(&g_ring_bad),
               (unsigned long long)queued, (unsigned long long)queued_bad);
        if (atomic_load(&g_ring_frames) != RING_FRAMES || atomic_load(&g_ring_bad) != 0 ||
            queued != RING_FRAMES || queued_bad != 0) {
            printf("FAIL: frames lost, reordered or damaged on the ring\n");
            return 1;
        }
    }

    /* ---------------------------------------------------------------- receive/transmit */
    if (receive_transmit() != 0) return 1;

    qnnt_deinit();
    told_encoder_destroy(g_enc);
    printf("OK\n");
    return 0;
}
