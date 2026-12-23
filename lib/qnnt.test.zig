//! Lifecycle tests. These exist because the interesting failure is not a wrong value,
//! it is a thread still running after `deinit` returned — so they drive the node through
//! start/stop cycles with workers parked in every blocking call the library has, and
//! rely on the join in `nodeDeinit` to prove nothing is left behind. A regression shows
//! up as a hang (the join never completes) or a crash (a worker touching a torn-down
//! `io`), not as a failed assertion.

const std = @import("std");
const testing = std.testing;
const qnnt = @import("./qnnt.zig").Qnnt;
const told = @import("./qnnt.zig").Told;
const QueuedMessage = @import("./qnnt.zig").QueuedMessage;
const fed = @import("./federation.zig");

// A port of our own, so this binary neither disturbs a node the developer is running nor
// competes with the example programs — which used to have to be serialised against it.
const test_registry_port = 22300;

// Every test starts its node through here, so the port is set exactly once per run.
fn startNode() !void {
    try testing.expect(qnnt.setRegistryPort(test_registry_port));
    try testing.expect(qnnt.run());
}

fn source(_: []const u8, _: ?*anyopaque) ?[]const u8 {
    return "tick\n";
}

fn onMessage(_: []const u8, _: []const u8, _: ?*anyopaque) void {}

fn onFrame(_: []const u8, _: told.Frame, _: ?*anyopaque) void {}

test "start and stop with no workers beyond the registry" {
    try startNode();
    qnnt.deinit();
}

test "repeated start/stop cycles" {
    // Ten cycles: a worker leaked from an earlier cycle would still be looping on a
    // torn-down `io` during the next one.
    for (0..10) |_| {
        try startNode();
        qnnt.deinit();
    }
}

test "stop with a publisher, subscriber and scheduler mid-flight" {
    for (0..5) |_| {
        try startNode();

        // A scheduled publisher (scheduler thread + register loop + accept loop), a
        // manual publisher, and both subscriber flavours. That covers every worker
        // kind: accept, blocking read, connect-and-retry, and paced sleep.
        try testing.expect(qnnt.runPublisher("test/lifecycle-a", source, 1_000, null));
        try testing.expect(qnnt.runPublisher("test/lifecycle-b", null, null, null));
        try testing.expect(qnnt.subscribe("test/lifecycle-a", onMessage, null));
        try testing.expect(qnnt.subscribeFrames("test/lifecycle-c", onFrame, null));

        // Long enough for the registry to be elected, registrations to land and the
        // subscriber to connect, so the workers are actually parked in their blocking
        // calls rather than still starting up.
        qnnt.sleepMs(120);

        qnnt.deinit();
    }
}

test "stop while a subscriber is retrying a topic that does not exist" {
    // The subscriber sits in resolveTopic/connect and sleeps between attempts. This is
    // the case a naive shutdown flag misses: without an interruptible sleep the join
    // waits out a full probe interval.
    try startNode();
    try testing.expect(qnnt.subscribe("test/never-published", onMessage, null));
    qnnt.sleepMs(50);

    const start = qnnt.nowMicros();
    qnnt.deinit();
    const elapsed_us = qnnt.nowMicros() - start;

    // Well under the 2000 ms probe interval it would take if the sleep were not sliced.
    try testing.expect(elapsed_us < 1_000_000);
}

test "stop immediately after start, before workers reach their blocking calls" {
    // Races the shutdown against worker startup: the flag may be set before a worker
    // has even entered its loop, so every loop has to check it on entry rather than
    // only after its first blocking call.
    for (0..10) |_| {
        try startNode();
        try testing.expect(qnnt.runPublisher("test/race", source, 100, null));
        try testing.expect(qnnt.subscribe("test/race", onMessage, null));
        qnnt.deinit();
    }
}

test "unpaced publisher stops promptly" {
    // The unpaced scheduler never sleeps, so the only thing that stops it is the flag
    // check at the top of its loop.
    try startNode();
    try testing.expect(qnnt.runPublisher("test/unpaced", source, 0, null));
    qnnt.sleepMs(50);

    const start = qnnt.nowMicros();
    qnnt.deinit();
    try testing.expect(qnnt.nowMicros() - start < 1_000_000);
}

// ---------------------------------------------------------------- context

const Captured = struct {
    seen: std.atomic.Value(u32) = .init(0),
    tag: u32,
};

fn countingHandler(_: []const u8, _: []const u8, context: ?*anyopaque) void {
    const captured: *Captured = @ptrCast(@alignCast(context orelse return));
    _ = captured.seen.fetchAdd(1, .monotonic);
}

fn taggedSource(_: []const u8, context: ?*anyopaque) ?[]const u8 {
    const captured: *Captured = @ptrCast(@alignCast(context orelse return null));
    _ = captured.seen.fetchAdd(1, .monotonic);
    return switch (captured.tag) {
        1 => "one\n",
        else => "other\n",
    };
}

test "context reaches a source, and distinguishes two subscriptions" {
    var pub_ctx: Captured = .{ .tag = 1 };
    var sub_a: Captured = .{ .tag = 10 };
    var sub_b: Captured = .{ .tag = 20 };

    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/ctx", taggedSource, 1_000, &pub_ctx));

    // One handler, two subscriptions to the same topic, told apart only by context.
    try testing.expect(qnnt.subscribe("test/ctx", countingHandler, &sub_a));
    try testing.expect(qnnt.subscribe("test/ctx", countingHandler, &sub_b));

    var waited_ms: u64 = 0;
    while (waited_ms < 3_000) {
        if (sub_a.seen.load(.monotonic) > 0 and sub_b.seen.load(.monotonic) > 0) break;
        qnnt.sleepMs(100);
        waited_ms += 100;
    }

    // The source runs on the scheduler thread with no network involved, so this half is
    // unconditional: the publish path must have carried our pointer through.
    try testing.expect(pub_ctx.seen.load(.monotonic) > 0);

    // The subscriber half needs discovery to work. This used to be skipped here: a
    // server-side TIME_WAIT on the registry port, left by a previous cycle's shutdown,
    // blocked every later bind, so most tests ran with no registry at all. The listener
    // now sets SO_REUSEADDR, so a missing registry is a real fault and fails loudly.
    if (sub_a.seen.load(.monotonic) == 0 or sub_b.seen.load(.monotonic) == 0) {
        std.debug.print(
            "[ctx] no delivery after {d}ms (source ran {d} times, sub_a={d} sub_b={d})\n",
            .{
                waited_ms,
                pub_ctx.seen.load(.monotonic),
                sub_a.seen.load(.monotonic),
                sub_b.seen.load(.monotonic),
            },
        );
    }

    // Both saw traffic, so context was neither dropped nor crossed between them.
    try testing.expect(sub_a.seen.load(.monotonic) > 0);
    try testing.expect(sub_b.seen.load(.monotonic) > 0);
}

test "a null context is delivered as null, not as garbage" {
    try startNode();
    defer qnnt.deinit();

    // taggedSource returns null when its context is null, so the topic exists but
    // publishes nothing. Reaching here without a crash is the assertion.
    try testing.expect(qnnt.runPublisher("test/ctx-null", taggedSource, 1_000, null));
    qnnt.sleepMs(80);
}

// ---------------------------------------------------------------- signals

test "signal handlers are not installed by run()" {
    // A library must not take over the process's signal disposition unasked. Verify by
    // reading back the disposition around run(): it must be untouched.
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &before);

    try startNode();
    var during: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &during);
    qnnt.deinit();

    try testing.expectEqual(before.handler.handler, during.handler.handler);
}

test "installSignalHandlers requests a stop instead of killing the process" {
    try startNode();
    qnnt.installSignalHandlers();

    try testing.expect(!qnnt.stopRequested());

    // Raising SIGINT here would have terminated the test binary outright with the old
    // _exit(0) handler; now it only sets the flag, so the test survives to assert it.
    try std.posix.raise(.INT);
    try testing.expect(qnnt.stopRequested());

    qnnt.deinit();
    // deinit clears the flag path for the next run(), so a node can be restarted.
    try startNode();
    try testing.expect(!qnnt.stopRequested());
    qnnt.deinit();
}

// ---------------------------------------------------------------- buffered queue

test "queue delivers, tags by topic, and blocks until something arrives" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.reserveQueue(64));
    try testing.expect(qnnt.runPublisher("test/q", source, 1_000, null));
    try testing.expect(qnnt.subscribeQueue("test/q", .text));

    var batch: [32]QueuedMessage = undefined;

    // A blocking poll must return as soon as a message lands, not after the timeout.
    const start = qnnt.nowMicros();
    var got = qnnt.poll(&batch, 3_000);
    const waited_us = qnnt.nowMicros() - start;

    try testing.expect(got.len > 0);
    try testing.expect(waited_us < 3_000_000); // woken by arrival, not by the timeout
    for (got) |msg| {
        try testing.expectEqualStrings("test/q", msg.topic);
        try testing.expectEqualStrings("tick\n", msg.data);
        try testing.expect(msg.received_us > 0);
    }

    // A zero timeout never blocks.
    const immediate = qnnt.nowMicros();
    _ = qnnt.poll(&batch, 0);
    try testing.expect(qnnt.nowMicros() - immediate < 100_000);

    // Draining repeatedly keeps working, which is what exercises buffer recycling.
    var total: usize = got.len;
    for (0..5) |_| {
        got = qnnt.poll(&batch, 1_000);
        total += got.len;
    }
    try testing.expect(total > 1);
}

test "an empty queue with a zero timeout returns nothing rather than waiting" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.reserveQueue(8));
    var batch: [4]QueuedMessage = undefined;
    try testing.expectEqual(@as(usize, 0), qnnt.poll(&batch, 0).len);
}

test "a full queue drops the newest and counts it" {
    try startNode();
    defer qnnt.deinit();

    // Two slots against a 1 kHz publisher: overflow is certain.
    try testing.expect(qnnt.reserveQueue(2));
    try testing.expect(qnnt.runPublisher("test/q-full", source, 1_000, null));
    try testing.expect(qnnt.subscribeQueue("test/q-full", .text));

    qnnt.sleepMs(400); // fill it and keep pushing, without draining

    try testing.expect(qnnt.queueDropped() > 0);

    // What survived is still intact -- dropping the newest must not corrupt the rest.
    var batch: [4]QueuedMessage = undefined;
    const got = qnnt.poll(&batch, 0);
    try testing.expect(got.len > 0);
    try testing.expect(got.len <= 2);
    for (got) |msg| try testing.expectEqualStrings("tick\n", msg.data);
}

test "realtime priority is accepted only where it can be honoured" {
    const builtin = @import("builtin");

    if (builtin.os.tag == .linux) {
        // Accepted here means "the request is valid", not "the kernel will grant it":
        // privilege is only discoverable when a thread tries, and is reported then.
        try testing.expect(qnnt.setRealtimePriority(10));
        try testing.expectEqual(@as(u8, 10), qnnt.realtimePriority());

        // Out of the SCHED_FIFO range, which the kernel is asked for rather than assumed.
        try testing.expect(!qnnt.setRealtimePriority(200));
        try testing.expectEqual(@as(u8, 10), qnnt.realtimePriority());
    } else {
        // Refused rather than silently doing nothing useful: on macOS a POSIX priority
        // would not deliver what a caller asking for SCHED_FIFO is asking for.
        try testing.expect(!qnnt.setRealtimePriority(10));
        try testing.expectEqual(@as(u8, 0), qnnt.realtimePriority());
    }

    // Leave it off: every later test spawns workers, and they would each try to promote
    // themselves and complain about it.
    try testing.expect(qnnt.setRealtimePriority(0));
    try testing.expectEqual(@as(u8, 0), qnnt.realtimePriority());
}

test "memory locking is accepted only where it is implemented" {
    const builtin = @import("builtin");

    if (builtin.os.tag == .linux) {
        try testing.expect(qnnt.setLockMemory(true));
        try testing.expect(qnnt.lockMemory());
    } else {
        try testing.expect(!qnnt.setLockMemory(true));
        try testing.expect(!qnnt.lockMemory());
    }

    // Leave it off. MCL_FUTURE would apply to every allocation the rest of the suite makes,
    // and on a machine with a low RLIMIT_MEMLOCK that turns into allocation failures in
    // tests that have nothing to do with this one.
    try testing.expect(qnnt.setLockMemory(false));
    try testing.expect(!qnnt.lockMemory());
}

// -- connection events ------------------------------------------------------------------

const EventLog = struct {
    // Handlers fire on several library threads at once, so the slot is claimed atomically
    // and each writer then owns its own entry.
    var kinds: [64]qnnt.Event = undefined;
    var topics: [64][48]u8 = undefined;
    var topic_lens: [64]usize = @splat(0);
    var count = std.atomic.Value(usize).init(0);

    fn record(event: qnnt.Event, topic: []const u8, _: []const u8, _: usize, _: ?*anyopaque) void {
        const slot = count.fetchAdd(1, .monotonic);
        if (slot >= kinds.len) return;
        kinds[slot] = event;
        const n = @min(topic.len, topics[slot].len);
        @memcpy(topics[slot][0..n], topic[0..n]);
        topic_lens[slot] = n;
    }

    fn reset() void {
        count.store(0, .monotonic);
    }

    fn seen(event: qnnt.Event, topic: []const u8) bool {
        const n = @min(count.load(.monotonic), kinds.len);
        for (kinds[0..n], topics[0..n], topic_lens[0..n]) |k, *t, len| {
            if (k == event and std.mem.eql(u8, t[0..len], topic)) return true;
        }
        return false;
    }

    fn countOf(event: qnnt.Event, topic: []const u8) usize {
        const n = @min(count.load(.monotonic), kinds.len);
        var found: usize = 0;
        for (kinds[0..n], topics[0..n], topic_lens[0..n]) |k, *t, len| {
            if (k == event and std.mem.eql(u8, t[0..len], topic)) found += 1;
        }
        return found;
    }
};

fn eventSource(_: []const u8, _: ?*anyopaque) ?[]const u8 {
    return "tick\n";
}

fn eventSink(_: []const u8, _: []const u8, _: ?*anyopaque) void {}

test "a publisher learns when a subscriber connects, and can wait for one" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();

    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    try testing.expect(qnnt.runPublisher("test/events", eventSource, 20_000, null));

    // Nobody is connected yet, so a zero-timeout wait must say so rather than block.
    try testing.expectEqual(@as(usize, 0), qnnt.subscriberCount("test/events"));
    try testing.expect(!qnnt.waitForSubscriber("test/events", 0));

    try testing.expect(qnnt.subscribe("test/events", eventSink, null));

    // This is the call the mesh examples wanted instead of a fixed sleep.
    try testing.expect(qnnt.waitForSubscriber("test/events", 5000));
    try testing.expect(qnnt.subscriberCount("test/events") >= 1);

    try testing.expect(EventLog.seen(.subscriber_connected, "test/events"));
    // The subscriber side of the same connection.
    try testing.expect(EventLog.seen(.publisher_connected, "test/events"));
}

test "a quiet subscription is reported stale only when a timeout is set" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();

    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);
    // Off by default: a topic may legitimately be quiet.
    try testing.expectEqual(@as(u64, 0), qnnt.staleTimeout());
    qnnt.setStaleTimeout(300);
    defer qnnt.setStaleTimeout(0);

    // A publisher that never publishes: the subscription connects and then hears nothing.
    try testing.expect(qnnt.runPublisher("test/quiet", null, null, null));
    try testing.expect(qnnt.subscribe("test/quiet", eventSink, null));
    try testing.expect(qnnt.waitForSubscriber("test/quiet", 5000));

    // The sweeper wakes every 200 ms, so allow it a few passes past the timeout.
    var waited: usize = 0;
    while (waited < 3000 and !EventLog.seen(.publisher_stale, "test/quiet")) : (waited += 100) {
        qnnt.sleepMs(100);
    }
    try testing.expect(EventLog.seen(.publisher_stale, "test/quiet"));
}

test "events are buffered for a poller, not only pushed to a handler" {
    try startNode();
    defer qnnt.deinit();

    // No handler registered at all: the queue is filled regardless, which is what stops a
    // consumer losing the connections that happen before its first poll.
    try testing.expect(qnnt.runPublisher("test/polled", eventSource, 20_000, null));
    try testing.expect(qnnt.subscribe("test/polled", eventSink, null));
    try testing.expect(qnnt.waitForSubscriber("test/polled", 5000));

    var buffer: [16]qnnt.PolledEvent = undefined;
    var saw_subscriber = false;
    var saw_publisher = false;
    var count: usize = 0;

    // Drain a few times: the two sides of the connection are established by different
    // threads, so they need not both be queued by the time the wait returns.
    var attempts: usize = 0;
    while (attempts < 50 and !(saw_subscriber and saw_publisher)) : (attempts += 1) {
        for (qnnt.pollEvents(&buffer)) |event| {
            count += 1;
            if (event.event == .subscriber_connected and
                std.mem.eql(u8, event.topic, "test/polled"))
            {
                saw_subscriber = true;
                // The count is the point: it is what lets a publisher wait for a known
                // number of peers rather than merely the first.
                try testing.expect(event.subscribers >= 1);
                try testing.expect(event.peer.len > 0);
            }
            if (event.event == .publisher_connected and
                std.mem.eql(u8, event.topic, "test/polled"))
            {
                saw_publisher = true;
            }
        }
        if (!(saw_subscriber and saw_publisher)) qnnt.sleepMs(20);
    }

    try testing.expect(saw_subscriber);
    try testing.expect(saw_publisher);

    // Draining is destructive: what has been handed over is gone.
    var again: [16]qnnt.PolledEvent = undefined;
    try testing.expectEqual(@as(usize, 0), qnnt.pollEvents(&again).len);
    try testing.expectEqual(@as(u64, 0), qnnt.eventsDropped());
}

test "listTopics reads back the topics the registry is publishing" {
    try startNode();
    defer qnnt.deinit();

    // Two topics, so the test would catch a parser that returns only the first row, and a
    // name with a slash, since that is what every real topic looks like.
    try testing.expect(qnnt.runPublisher("test/listed-one", eventSource, 20_000, null));
    try testing.expect(qnnt.runPublisher("test/listed/two", eventSource, 20_000, null));

    var names: [32][]const u8 = undefined;
    var buf: [1024]u8 = undefined;

    // Registration is another thread's work, so the listing may be empty for a moment.
    var found_one = false;
    var found_two = false;
    var attempts: usize = 0;
    while (attempts < 50 and !(found_one and found_two)) : (attempts += 1) {
        const n = try qnnt.listTopics(&names, &buf);
        for (names[0..n]) |name| {
            if (std.mem.eql(u8, name, "test/listed-one")) found_one = true;
            if (std.mem.eql(u8, name, "test/listed/two")) found_two = true;
        }
        if (found_one and found_two) break;
        qnnt.sleepMs(20);
    }

    try testing.expect(found_one);
    try testing.expect(found_two);

    // Only the first column, and nothing from the header or the summary: a row's remaining
    // columns are addresses and counts, and both bracketing lines start with '#'.
    const n = try qnnt.listTopics(&names, &buf);
    for (names[0..n]) |name| {
        try testing.expect(name.len > 0);
        try testing.expect(!std.mem.startsWith(u8, name, "#"));
        try testing.expect(std.mem.indexOfAny(u8, name, " \t") == null);
        try testing.expect(!std.mem.eql(u8, name, "topic"));
    }

    // The caller's buffer bounds the answer instead of overrunning it.
    var tiny: [1][]const u8 = undefined;
    try testing.expect(try qnnt.listTopics(&tiny, &buf) <= 1);
}

test "the frame cap applies to publishing as well as subscribing" {
    try startNode();
    defer qnnt.deinit();

    // The default is generous enough for a 1080p depth frame, which a megabyte was not.
    try testing.expect(qnnt.maxFrameBytes() >= 6 * 1024 * 1024);

    try testing.expect(qnnt.runPublisher("test/capped", null, null, null));

    // Small enough: fine.
    const ok = try testing.allocator.alloc(u8, 1024);
    defer testing.allocator.free(ok);
    @memset(ok, 0);
    try qnnt.publish("test/capped", ok);

    // Tighten the cap, then exceed it. The publish fails HERE rather than at every
    // subscriber, which is the whole point: an oversized frame makes a subscriber break its
    // read loop and reconnect into the same frame, while the producer sees nothing wrong.
    try testing.expect(qnnt.setMaxFrameBytes(4096));
    try testing.expectEqual(@as(usize, 4096), qnnt.maxFrameBytes());

    const too_big = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(too_big);
    @memset(too_big, 0);
    try testing.expectError(error.FrameTooLarge, qnnt.publish("test/capped", too_big));

    // Still fine at exactly the limit.
    try qnnt.publish("test/capped", too_big[0..4096]);

    // A nonsense cap is refused rather than accepted and then blocking everything.
    try testing.expect(!qnnt.setMaxFrameBytes(0));
    try testing.expect(!qnnt.setMaxFrameBytes(16));
    try testing.expectEqual(@as(usize, 4096), qnnt.maxFrameBytes());

    try testing.expect(qnnt.setMaxFrameBytes(qnnt.default_max_frame_bytes));
}

// A pattern subscriber's sink. Records which topics it heard from, which is the only thing
// the pattern tests care about — the payload path is `subscribe`'s and tested above.
const PatternSink = struct {
    // Same shape as EventLog: one pattern subscriber runs a worker per joined topic, so the
    // slot is claimed atomically and the length is published last, with release, so a
    // reader never sees a name that is only half written.
    var names: [32][64]u8 = undefined;
    var lens: [32]std.atomic.Value(usize) = @splat(std.atomic.Value(usize).init(0));
    var claimed = std.atomic.Value(usize).init(0);

    fn reset() void {
        for (&lens) |*l| l.store(0, .monotonic);
        claimed.store(0, .monotonic);
    }

    fn record(topic: []const u8, _: []const u8, _: ?*anyopaque) void {
        const slot = claimed.fetchAdd(1, .monotonic);
        if (slot >= names.len or topic.len > names[slot].len) return;
        @memcpy(names[slot][0..topic.len], topic);
        lens[slot].store(topic.len, .release);
    }

    fn seen(topic: []const u8) bool {
        for (0..names.len) |i| {
            const n = lens[i].load(.acquire);
            if (n != 0 and std.mem.eql(u8, names[i][0..n], topic)) return true;
        }
        return false;
    }

    fn waitFor(topic: []const u8, ms: usize) bool {
        var waited: usize = 0;
        while (waited < ms) : (waited += 25) {
            if (seen(topic)) return true;
            qnnt.sleepMs(25);
        }
        return seen(topic);
    }
};

test "subscribePattern joins matching topics and ignores the rest" {
    PatternSink.reset();
    try startNode();
    defer qnnt.deinit();

    // Two that match and one that does not. The near-miss matters: `bus/*` must not be
    // read as "anything containing bus", which is how a substring check would behave.
    try testing.expect(qnnt.runPublisher("test/bus/left", source, 50_000, null));
    try testing.expect(qnnt.runPublisher("test/bus/right", source, 50_000, null));
    try testing.expect(qnnt.runPublisher("test/busy-elsewhere", source, 50_000, null));

    try testing.expect(qnnt.subscribePattern("test/bus/*", PatternSink.record, null, 100));

    try testing.expect(PatternSink.waitFor("test/bus/left", 5000));
    try testing.expect(PatternSink.waitFor("test/bus/right", 5000));

    // Given both matches arrived, a rescan has certainly run, so the near-miss having
    // stayed away is a result and not just a race we won.
    try testing.expect(!PatternSink.seen("test/busy-elsewhere"));
}

test "subscribePattern joins a topic that appears after it started" {
    PatternSink.reset();
    try startNode();
    defer qnnt.deinit();

    // Subscribing to nothing at all: the pattern has no match when it starts, which is the
    // arrangement `subscribe` cannot express and the reason this call polls.
    try testing.expect(qnnt.subscribePattern("test/late/*", PatternSink.record, null, 100));
    qnnt.sleepMs(300);
    try testing.expect(!PatternSink.seen("test/late/arrival"));

    try testing.expect(qnnt.runPublisher("test/late/arrival", source, 50_000, null));
    try testing.expect(PatternSink.waitFor("test/late/arrival", 5000));
}

test "subscribePattern refuses an empty pattern" {
    try startNode();
    defer qnnt.deinit();

    // Empty matches nothing in the matcher, so this would be a worker polling for ever
    // over a pattern that can never join anything.
    try testing.expect(!qnnt.subscribePattern("", PatternSink.record, null, 100));
}

test "a zero rescan joins what exists now and then stops looking" {
    PatternSink.reset();
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/once/early", source, 50_000, null));
    // Registered before the pattern starts, so the single pass is certain to see it.
    var waited: usize = 0;
    var names: [32][]const u8 = undefined;
    var buf: [1024]u8 = undefined;
    while (waited < 2000) : (waited += 25) {
        const n = qnnt.listTopics(&names, &buf) catch 0;
        var there = false;
        for (names[0..n]) |name| {
            if (std.mem.eql(u8, name, "test/once/early")) there = true;
        }
        if (there) break;
        qnnt.sleepMs(25);
    }

    try testing.expect(qnnt.subscribePattern("test/once/*", PatternSink.record, null, 0));
    try testing.expect(PatternSink.waitFor("test/once/early", 5000));

    // Anything appearing afterwards is not picked up: this is the one-shot capture shape,
    // where polling for ever would keep a process alive that meant to take a snapshot.
    try testing.expect(qnnt.runPublisher("test/once/later", source, 50_000, null));
    qnnt.sleepMs(1500);
    try testing.expect(!PatternSink.seen("test/once/later"));
}

/// The port the registry says `topic` should use. Asked the way a publisher asks.
fn askPort(topic: []const u8, skip: u16) !u16 {
    var cmd: [128]u8 = undefined;
    const command = if (skip == 0)
        try std.fmt.bufPrint(&cmd, "port {s}", .{topic})
    else
        try std.fmt.bufPrint(&cmd, "port {s} skip {d}", .{ topic, skip });

    var buf: [512]u8 = undefined;
    const reply = try qnnt.registryCommand(command, &buf);
    var lines = std.mem.splitScalar(u8, reply, '\n');
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0 or text[0] == '#') continue;
        return std.fmt.parseInt(u16, text, 10) catch error.NotAPort;
    }
    return error.NoReply;
}

test "with no range the registry tells a publisher to take what it likes" {
    try startNode();
    defer qnnt.deinit();

    // The default, and the whole existing behaviour: port 0, chosen by the OS.
    try testing.expectEqual(@as(u16, 0), try askPort("test/ports/none", 0));
}

test "publishers take their ports from the configured range" {
    try testing.expect(qnnt.setPublisherPorts(23400, 23409));
    defer _ = qnnt.setPublisherPorts(0, 0);

    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/ports/one", null, null, null));
    try testing.expect(qnnt.runPublisher("test/ports/two", null, null, null));

    // Registered asynchronously, so wait for the directory rather than guessing.
    var names: [32][]const u8 = undefined;
    var buf: [2048]u8 = undefined;
    var waited: usize = 0;
    while (waited < 3000) : (waited += 25) {
        const n = try qnnt.listTopics(&names, &buf);
        var seen: usize = 0;
        for (names[0..n]) |name| {
            if (std.mem.startsWith(u8, name, "test/ports/")) seen += 1;
        }
        if (seen >= 2) break;
        qnnt.sleepMs(25);
    }

    const one = try askPort("test/ports/one", 0);
    const two = try askPort("test/ports/two", 0);
    try testing.expect(one >= 23400 and one <= 23409);
    try testing.expect(two >= 23400 and two <= 23409);
    // Two topics never share a port, or one publisher's bind would fail against the other.
    try testing.expect(one != two);

    // STICKY. Asking again gives the same answer, because the directory already holds it.
    // This is what makes a stale entry harmless: a restarting publisher reclaims its own
    // port, so an address a peer is still serving points at the topic it always meant.
    try testing.expectEqual(one, try askPort("test/ports/one", 0));
    try testing.expectEqual(two, try askPort("test/ports/two", 0));

    // Unless the asker says that port just failed to bind, which is the race the registry
    // cannot see: it names a port, it does not hold the socket.
    const moved = try askPort("test/ports/one", one);
    try testing.expect(moved != one);
    try testing.expect(moved >= 23400 and moved <= 23409);
}

test "a freed port is the last to be handed out again, not the first" {
    try testing.expect(qnnt.setPublisherPorts(23500, 23503));
    defer _ = qnnt.setPublisherPorts(0, 0);

    try startNode();
    defer qnnt.deinit();

    // Four topics that never register, so nothing is held and each ask allocates afresh.
    // Round-robin means consecutive asks walk the range rather than repeating its floor.
    const a = try askPort("test/rr/a", 0);
    const b = try askPort("test/rr/b", 0);
    const c = try askPort("test/rr/c", 0);
    try testing.expect(a != b and b != c and a != c);

    // Lowest-free allocation would have answered 23500 every time, since nothing is
    // registered -- and a port freed by a dead publisher would be reissued immediately,
    // while a peer may still be serving the address that used to mean it.
    try testing.expect(a == 23500);
    try testing.expect(b == 23501);
    try testing.expect(c == 23502);
}

test "a full range is refused rather than quietly falling back" {
    try testing.expect(qnnt.setPublisherPorts(23600, 23601));
    defer _ = qnnt.setPublisherPorts(0, 0);

    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/full/one", null, null, null));
    try testing.expect(qnnt.runPublisher("test/full/two", null, null, null));

    var names: [32][]const u8 = undefined;
    var buf: [2048]u8 = undefined;
    var waited: usize = 0;
    while (waited < 3000) : (waited += 25) {
        const n = try qnnt.listTopics(&names, &buf);
        var seen: usize = 0;
        for (names[0..n]) |name| {
            if (std.mem.startsWith(u8, name, "test/full/")) seen += 1;
        }
        if (seen >= 2) break;
        qnnt.sleepMs(25);
    }

    // Both slots are held by registered publishers, so a third topic cannot be placed. The
    // reply is an error, NOT 0: answering 0 would give the publisher an ephemeral port,
    // which works locally and is unreachable through the firewall the range exists for.
    try testing.expectError(error.NotAPort, askPort("test/full/three", 0));
}

test "the range is refused when it is not a range" {
    try testing.expect(qnnt.setPublisherPorts(2300, 2399));
    defer _ = qnnt.setPublisherPorts(0, 0);

    // High below low, and port 0 as a bound, are both configuration errors rather than
    // something to interpret.
    try testing.expect(!qnnt.setPublisherPorts(2400, 2300));
    try testing.expect(!qnnt.setPublisherPorts(0, 2300));

    var low: u16 = 0;
    var high: u16 = 0;
    try testing.expect(qnnt.parsePublisherPorts("2300-2399", &low, &high));
    try testing.expectEqual(@as(u16, 2300), low);
    try testing.expectEqual(@as(u16, 2399), high);

    // A single port is a range of one, which is what pinning one topic looks like.
    try testing.expect(qnnt.parsePublisherPorts("2300", &low, &high));
    try testing.expectEqual(low, high);

    try testing.expect(!qnnt.parsePublisherPorts("2399-2300", &low, &high));
    try testing.expect(!qnnt.parsePublisherPorts("", &low, &high));
    try testing.expect(!qnnt.parsePublisherPorts("2300-", &low, &high));
    try testing.expect(!qnnt.parsePublisherPorts("http", &low, &high));
}

test "a peer's port inside our range does not consume a slot here" {
    // The range is a HOST resource. A peer running the same range fills the directory with
    // ports bound on ITS machine; counting those would make this host report itself out of
    // ports while every one of them was free. Only entries registered here hold a port here.
    try testing.expect(qnnt.setPublisherPorts(23700, 23701));
    defer _ = qnnt.setPublisherPorts(0, 0);

    try startNode();
    defer qnnt.deinit();

    // Two slots, one taken locally.
    try testing.expect(qnnt.runPublisher("test/peerport/mine", null, null, null));
    var names: [32][]const u8 = undefined;
    var buf: [2048]u8 = undefined;
    var waited: usize = 0;
    while (waited < 3000) : (waited += 25) {
        const n = try qnnt.listTopics(&names, &buf);
        for (names[0..n]) |name| {
            if (std.mem.eql(u8, name, "test/peerport/mine")) break;
        } else {
            qnnt.sleepMs(25);
            continue;
        }
        break;
    }

    // A federated entry arrives carrying the other slot, on another host's address. Fed in
    // the way a standby learns one, which is the path that marks an entry as NOT local.
    const learned = fed.applyMirrorEntries(
        "fed-entry 5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a 1 test/peerport/theirs 10.9.9.9 23701 0\n",
        "10.9.9.9",
    );
    try testing.expectEqual(@as(u64, 1), learned);

    // The remaining slot is still ours to give, because 23701 is bound on 10.9.9.9.
    const port = try askPort("test/peerport/other", 0);
    try testing.expectEqual(@as(u16, 23701), port);
}

// ---------------------------------------------------------------- per-topic teardown
//
// The interesting failure here is the same one the rest of this file exists for: a worker
// still running after the call returned. `removePublisher` and `removeSubscriber` join,
// so a regression shows up as a hang or as a worker touching freed memory, not as a
// failed assertion. What the assertions add is that the topic is actually *gone* --
// unregistered, and not merely quiet.

fn waitForTopic(name: []const u8, want: bool, timeout_ms: usize) !void {
    var names: [64][]const u8 = undefined;
    var buf: [4096]u8 = undefined;
    var waited: usize = 0;
    while (waited < timeout_ms) : (waited += 25) {
        const n = qnnt.listTopics(&names, &buf) catch 0;
        var seen = false;
        for (names[0..n]) |listed| {
            if (std.mem.eql(u8, listed, name)) seen = true;
        }
        if (seen == want) return;
        qnnt.sleepMs(25);
    }
    return error.TopicDidNotSettle;
}

test "removePublisher stops the publisher and drops its registration" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/remove/pub", &source, 1000, null));
    try waitForTopic("test/remove/pub", true, 3000);

    try testing.expect(qnnt.removePublisher("test/remove/pub"));

    // Gone from the directory, and it stays gone: the refresh loop was joined before the
    // `unpub` went out, so nothing re-registers it afterwards.
    try waitForTopic("test/remove/pub", false, 3000);
    qnnt.sleepMs(300);
    try waitForTopic("test/remove/pub", false, 500);
}

test "removePublisher reports whether there was anything to remove" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(!qnnt.removePublisher("test/remove/never-published"));

    try testing.expect(qnnt.runPublisher("test/remove/once", null, null, null));
    try waitForTopic("test/remove/once", true, 3000);

    try testing.expect(qnnt.removePublisher("test/remove/once"));
    // Second call has nothing left: the token was detached and freed by the first.
    try testing.expect(!qnnt.removePublisher("test/remove/once"));
}

test "removeSubscriber stops a subscription" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/remove/feed", &source, 1000, null));
    try testing.expect(qnnt.subscribe("test/remove/feed", &onMessage, null));
    qnnt.sleepMs(300); // let it connect, so the join has a live read to break

    try testing.expect(qnnt.removeSubscriber("test/remove/feed"));
    try testing.expect(!qnnt.removeSubscriber("test/remove/feed"));

    // The publisher is untouched by its subscriber going away.
    try waitForTopic("test/remove/feed", true, 3000);
}

test "removeSubscriber stops a frames subscription too" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.subscribeFrames("test/remove/frames", &onFrame, null));
    qnnt.sleepMs(100); // parked in resolve, which is the retry path rather than a read

    try testing.expect(qnnt.removeSubscriber("test/remove/frames"));
    try testing.expect(!qnnt.removeSubscriber("test/remove/frames"));
}

test "removeSubscriber takes every subscription on the topic" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.subscribe("test/remove/twice", &onMessage, null));
    try testing.expect(qnnt.subscribe("test/remove/twice", &onMessage, null));
    qnnt.sleepMs(100);

    // One call, both gone -- otherwise the second would outlive the node's own bookkeeping
    // and the next call would find it.
    try testing.expect(qnnt.removeSubscriber("test/remove/twice"));
    try testing.expect(!qnnt.removeSubscriber("test/remove/twice"));
}

/// Descriptors open in this process. Publisher and subscriber both live here, so a
/// connection either side fails to close shows up in the count.
fn openDescriptors() usize {
    var n: usize = 0;
    var fd: std.c.fd_t = 0;
    while (fd < 4096) : (fd += 1) {
        if (std.c.fcntl(fd, std.c.F.GETFD) != -1) n += 1;
    }
    return n;
}

test "a subscriber that leaves does not leak the publisher's descriptor" {
    try startNode();
    defer qnnt.deinit();

    // No source: the test publishes itself, so it knows when the failed write happens.
    try testing.expect(qnnt.runPublisher("test/leak/feed", null, null, null));
    try waitForTopic("test/leak/feed", true, 3000);

    const Cycle = struct {
        fn run() !void {
            try testing.expect(qnnt.subscribe("test/leak/feed", &onMessage, null));
            try testing.expect(qnnt.waitForSubscriber("test/leak/feed", 5000));
            try testing.expect(qnnt.removeSubscriber("test/leak/feed"));
            // Publishing finds the departure at once, by a failed write (deliver, in
            // qnnt.zig); the tests under "departed subscribers" cover a topic that is
            // never published.
            var waited: usize = 0;
            while (qnnt.subscriberCount("test/leak/feed") != 0) : (waited += 10) {
                if (waited > 5000) return error.SubscriberNeverDropped;
                qnnt.publish("test/leak/feed", "tick\n") catch {};
                qnnt.sleepMs(10);
            }
        }
    };

    // One cycle first, so whatever the library opens once and keeps is in the baseline.
    try Cycle.run();
    const before = openDescriptors();
    const cycles = 20;
    for (0..cycles) |_| try Cycle.run();
    const after = openDescriptors();

    // Without the close in deliver, one descriptor per cycle. A little slack for a socket
    // still being torn down when the count is taken.
    if (after > before + 2) {
        std.debug.print("descriptors: {d} before {d} cycles, {d} after\n", .{ before, cycles, after });
        return error.DescriptorLeak;
    }
}

test "a publisher can be removed and the topic published again" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/remove/cycle", &source, 1000, null));
    try waitForTopic("test/remove/cycle", true, 3000);
    try testing.expect(qnnt.removePublisher("test/remove/cycle"));
    try waitForTopic("test/remove/cycle", false, 3000);

    // The name was freed with the first token, so this is a fresh allocation under the
    // same string -- the case that catches a token holding a borrowed slice.
    try testing.expect(qnnt.runPublisher("test/remove/cycle", &source, 1000, null));
    try waitForTopic("test/remove/cycle", true, 3000);
    try testing.expect(qnnt.removePublisher("test/remove/cycle"));
}

test "removing one topic leaves the others running" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/remove/keep-a", &source, 1000, null));
    try testing.expect(qnnt.runPublisher("test/remove/keep-b", &source, 1000, null));
    try waitForTopic("test/remove/keep-a", true, 3000);
    try waitForTopic("test/remove/keep-b", true, 3000);

    try testing.expect(qnnt.removePublisher("test/remove/keep-a"));

    try waitForTopic("test/remove/keep-a", false, 3000);
    // The whole point of a per-topic token: b's accept loop and refresh were never
    // signalled, so it is still registering long after a was joined.
    qnnt.sleepMs(300);
    try waitForTopic("test/remove/keep-b", true, 1000);
}

test "deinit after removing everything, and after removing nothing" {
    try startNode();
    try testing.expect(qnnt.runPublisher("test/remove/all", &source, 1000, null));
    try testing.expect(qnnt.subscribe("test/remove/all", &onMessage, null));
    qnnt.sleepMs(200);
    try testing.expect(qnnt.removePublisher("test/remove/all"));
    try testing.expect(qnnt.removeSubscriber("test/remove/all"));
    qnnt.deinit();

    // And the other order: tokens still live when deinit runs, so joinTopicTokens is what
    // reaps them. A leak here hangs the join or faults on a torn-down `io`.
    try startNode();
    try testing.expect(qnnt.runPublisher("test/remove/all", &source, 1000, null));
    try testing.expect(qnnt.subscribe("test/remove/all", &onMessage, null));
    qnnt.sleepMs(200);
    qnnt.deinit();
}

test "a topic removed from under a glob is not rejoined" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/remove/glob-a", &source, 1000, null));
    try waitForTopic("test/remove/glob-a", true, 3000);

    // Rescan fast, so the "did it come back" window below covers several passes.
    try testing.expect(qnnt.subscribePattern("test/remove/glob-*", &onMessage, null, 100));

    // Wait for the pattern to have joined it -- observable as there being a subscription
    // to remove.
    var waited: usize = 0;
    while (waited < 3000) : (waited += 50) {
        if (qnnt.removeSubscriber("test/remove/glob-a")) break;
        qnnt.sleepMs(50);
    } else return error.PatternNeverJoined;

    // Ten rescans' worth. `joined` is append-only, so the name is still in it and the
    // pattern skips it -- if it rejoined, there would be a subscription to remove again.
    qnnt.sleepMs(1000);
    try testing.expect(!qnnt.removeSubscriber("test/remove/glob-a"));
}

test "removing after deinit is refused, not a crash" {
    try startNode();
    try testing.expect(qnnt.runPublisher("test/remove/after", &source, 1000, null));
    try testing.expect(qnnt.subscribe("test/remove/after", &onMessage, null));
    qnnt.sleepMs(200);
    qnnt.deinit();

    // The natural place to call one of these is on the way out, which is easily one line
    // too late. Both mutexes would otherwise reach for an `io` that deinit tore down.
    try testing.expect(!qnnt.removePublisher("test/remove/after"));
    try testing.expect(!qnnt.removeSubscriber("test/remove/after"));
}

// ---------------------------------------------------------------- request / reply

fn echoHandler(_: []const u8, request: []const u8, _: ?*anyopaque) ?[]const u8 {
    // Static, because the reply is written to the socket AFTER this returns.
    const store = struct {
        var buf: [4096]u8 = undefined;
    };
    if (request.len > store.buf.len) return null;
    @memcpy(store.buf[0..request.len], request);
    return store.buf[0..request.len];
}

fn refusingHandler(_: []const u8, _: []const u8, _: ?*anyopaque) ?[]const u8 {
    return null;
}

fn rpcCountingHandler(_: []const u8, _: []const u8, context: ?*anyopaque) ?[]const u8 {
    const seen: *usize = @ptrCast(@alignCast(context.?));
    seen.* += 1;
    return "ok";
}

/// Responders register asynchronously, like publishers, so wait rather than guess.
fn waitForProcedure(name: []const u8, timeout_ms: usize) !void {
    var out: [256]u8 = undefined;
    var len: usize = 0;
    var waited: usize = 0;
    while (waited < timeout_ms) : (waited += 25) {
        // Generous per-probe timeout: an absent procedure answers `no_procedure` at once,
        // so this only ever costs time against a responder that is slow on purpose.
        if (qnnt.request(name, "ping", 2000, &out, &len) == .ok) return;
        qnnt.sleepMs(25);
    }
    return error.ProcedureNeverAppeared;
}

test "a request reaches the responder and the reply comes back" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/echo", &echoHandler, null));
    try waitForProcedure("test/rpc/echo", 3000);

    var out: [256]u8 = undefined;
    var len: usize = 0;
    try testing.expectEqual(qnnt.RpcStatus.ok, qnnt.request("test/rpc/echo", "hello", 2000, &out, &len));
    try testing.expectEqualStrings("hello", out[0..len]);
}

test "an empty request and an empty reply are carried, not confused with failure" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/echo2", &echoHandler, null));
    try waitForProcedure("test/rpc/echo2", 3000);

    var out: [64]u8 = undefined;
    var len: usize = 1;
    // Zero bytes in, zero bytes out, and still `ok` -- the status byte is what carries the
    // difference between "nothing" and "no answer", which a bare length cannot.
    try testing.expectEqual(qnnt.RpcStatus.ok, qnnt.request("test/rpc/echo2", "", 2000, &out, &len));
    try testing.expectEqual(@as(usize, 0), len);
}

test "a handler that declines is reported as refused, not as an empty reply" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/no", &refusingHandler, null));

    var out: [64]u8 = undefined;
    var len: usize = 0;
    var waited: usize = 0;
    while (waited < 3000) : (waited += 25) {
        if (qnnt.request("test/rpc/no", "x", 500, &out, &len) == .refused) break;
        qnnt.sleepMs(25);
    } else return error.ProcedureNeverAppeared;

    try testing.expectEqual(qnnt.RpcStatus.refused, qnnt.request("test/rpc/no", "x", 2000, &out, &len));
    try testing.expectEqual(@as(usize, 0), len);
}

test "an unknown procedure fails fast instead of waiting out the timeout" {
    try startNode();
    defer qnnt.deinit();

    var out: [64]u8 = undefined;
    var len: usize = 0;
    const began = qnnt.nowMicros();
    // A 10s timeout that must NOT be waited out: an unresolvable name is known immediately.
    try testing.expectEqual(
        qnnt.RpcStatus.no_procedure,
        qnnt.request("test/rpc/nobody", "x", 10_000, &out, &len),
    );
    const elapsed_us = qnnt.nowMicros() - began;
    try testing.expect(elapsed_us < 2_000_000);
}

test "a topic is not a procedure, and a procedure is not a topic" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/rpc/stream", &source, 1000, null));
    try testing.expect(qnnt.addResponder("test/rpc/proc", &echoHandler, null));
    try waitForProcedure("test/rpc/proc", 3000);

    // Calling a topic is refused rather than connecting to a publisher and waiting for a
    // reply that stream will never send.
    var out: [64]u8 = undefined;
    var len: usize = 0;
    try testing.expectEqual(
        qnnt.RpcStatus.no_procedure,
        qnnt.request("test/rpc/stream", "x", 1000, &out, &len),
    );

    // And the mirror: resolving a procedure as a topic is an error, not an endpoint.
    var buf: [256]u8 = undefined;
    const reply = try qnnt.registryCommand("sub test/rpc/proc", &buf);
    try testing.expect(std.mem.indexOf(u8, reply, "not a topic") != null);
}

test "requestBegin returns immediately and the reply is drained later" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/async", &echoHandler, null));
    try waitForProcedure("test/rpc/async", 3000);

    const began = qnnt.nowMicros();
    const id = qnnt.requestBegin("test/rpc/async", "deferred", 3000);
    const call_us = qnnt.nowMicros() - began;

    try testing.expect(id != 0);
    // The whole point: the call returns without waiting for the round trip.
    try testing.expect(call_us < 500_000);

    var out: [8]qnnt.QueuedReply = undefined;
    const replies = qnnt.pollReplies(&out, 5000);
    try testing.expectEqual(@as(usize, 1), replies.len);
    try testing.expectEqual(id, replies[0].id);
    try testing.expectEqual(qnnt.RpcStatus.ok, replies[0].status);
    try testing.expectEqualStrings("deferred", replies[0].data);
    try testing.expectEqualStrings("test/rpc/async", replies[0].procedure);
}

test "a non-blocking request to nowhere completes with a status rather than hanging" {
    try startNode();
    defer qnnt.deinit();

    const id = qnnt.requestBegin("test/rpc/missing", "x", 1000);
    try testing.expect(id != 0);

    var out: [4]qnnt.QueuedReply = undefined;
    const replies = qnnt.pollReplies(&out, 5000);
    try testing.expectEqual(@as(usize, 1), replies.len);
    try testing.expectEqual(id, replies[0].id);
    try testing.expectEqual(qnnt.RpcStatus.no_procedure, replies[0].status);
}

test "several requests in flight all come back, each matched by its own ticket" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/many", &echoHandler, null));
    try waitForProcedure("test/rpc/many", 3000);

    var ids: [8]u64 = undefined;
    var payloads: [8][2]u8 = undefined;
    for (0..8) |i| {
        payloads[i] = .{ 'a' + @as(u8, @intCast(i)), 0 };
        ids[i] = qnnt.requestBegin("test/rpc/many", payloads[i][0..1], 5000);
        try testing.expect(ids[i] != 0);
    }

    var seen: usize = 0;
    var matched: [8]bool = @splat(false);
    var waited: usize = 0;
    while (seen < 8 and waited < 10000) : (waited += 50) {
        var out: [8]qnnt.QueuedReply = undefined;
        for (qnnt.pollReplies(&out, 50)) |reply| {
            for (ids, 0..) |id, i| {
                if (id != reply.id) continue;
                try testing.expectEqual(qnnt.RpcStatus.ok, reply.status);
                // The ticket identifies WHICH call, so the payload must be that call's.
                try testing.expectEqualStrings(payloads[i][0..1], reply.data);
                matched[i] = true;
                seen += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 8), seen);
    for (matched) |m| try testing.expect(m);
}

test "removeResponder stops it answering and drops the registration" {
    var calls: usize = 0;
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/gone", &rpcCountingHandler, &calls));
    try waitForProcedure("test/rpc/gone", 3000);
    const answered = calls;
    try testing.expect(answered > 0);

    try testing.expect(qnnt.removeResponder("test/rpc/gone"));
    try testing.expect(!qnnt.removeResponder("test/rpc/gone"));

    var out: [64]u8 = undefined;
    var len: usize = 0;
    var waited: usize = 0;
    while (waited < 3000) : (waited += 25) {
        if (qnnt.request("test/rpc/gone", "x", 500, &out, &len) == .no_procedure) break;
        qnnt.sleepMs(25);
    } else return error.StillRegistered;

    // The handler is not merely unreachable, it is not running: nothing more arrives.
    const after = calls;
    qnnt.sleepMs(200);
    try testing.expectEqual(after, calls);
}

test "a responder can be removed and the name served again" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/cycle", &echoHandler, null));
    try waitForProcedure("test/rpc/cycle", 3000);
    try testing.expect(qnnt.removeResponder("test/rpc/cycle"));

    try testing.expect(qnnt.addResponder("test/rpc/cycle", &echoHandler, null));
    try waitForProcedure("test/rpc/cycle", 5000);
}

test "a reply larger than the caller's buffer is reported, not truncated" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/big", &echoHandler, null));
    try waitForProcedure("test/rpc/big", 3000);

    const payload = "0123456789" ** 4; // 40 bytes
    var small: [8]u8 = undefined;
    var len: usize = 99;
    try testing.expectEqual(
        qnnt.RpcStatus.too_large,
        qnnt.request("test/rpc/big", payload, 2000, &small, &len),
    );
    // Nothing was written, and the length says so rather than leaving a stale value.
    try testing.expectEqual(@as(usize, 0), len);
}

test "request and removeResponder after deinit are refused, not a crash" {
    try startNode();
    try testing.expect(qnnt.addResponder("test/rpc/after", &echoHandler, null));
    qnnt.sleepMs(200);
    qnnt.deinit();

    try testing.expect(!qnnt.removeResponder("test/rpc/after"));
    try testing.expectEqual(@as(u64, 0), qnnt.requestBegin("test/rpc/after", "x", 100));
}

fn slowHandler(_: []const u8, _: []const u8, _: ?*anyopaque) ?[]const u8 {
    qnnt.sleepMs(800);
    return "slow";
}

test "requestBegin does not wait for a slow responder" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/slow", &slowHandler, null));
    try waitForProcedure("test/rpc/slow", 5000);

    // The handler takes 800 ms. A blocking call cannot return in less than that, so the
    // margin below is what separates "started the work" from "did the work" -- an echo
    // responder could not tell them apart, which is why this one sleeps.
    const began = qnnt.nowMicros();
    const id = qnnt.requestBegin("test/rpc/slow", "x", 5000);
    const call_us = qnnt.nowMicros() - began;

    try testing.expect(id != 0);
    try testing.expect(call_us < 200_000);

    // And the reply still arrives, so returning early did not mean dropping the work.
    var out: [4]qnnt.QueuedReply = undefined;
    var waited: usize = 0;
    while (waited < 5000) : (waited += 50) {
        const replies = qnnt.pollReplies(&out, 50);
        if (replies.len == 0) continue;
        try testing.expectEqual(id, replies[0].id);
        try testing.expectEqual(qnnt.RpcStatus.ok, replies[0].status);
        try testing.expectEqualStrings("slow", replies[0].data);
        return;
    }
    return error.ReplyNeverArrived;
}

test "a completing request wakes a caller parked in poll" {
    // The Qt poller -- and any C program written the same way -- drains messages and
    // replies from one loop: it blocks in `poll` and only looks at replies when that
    // returns. If a completion did not wake `poll`, every reply would wait out that
    // timeout. This pins the wake, because the cost of losing it is invisible in any test
    // that polls with a short timeout.
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/rpc/wake", &echoHandler, null));
    try waitForProcedure("test/rpc/wake", 5000);

    // Nothing is published, so the message queue stays empty for the whole test: `poll`
    // below can only return early because the reply woke it.
    try testing.expect(qnnt.reserveQueue(64));

    const id = qnnt.requestBegin("test/rpc/wake", "wake-up", 3000);
    try testing.expect(id != 0);

    const began = qnnt.nowMicros();
    var msgs: [8]QueuedMessage = undefined;
    const batch = qnnt.poll(&msgs, 10_000); // ten seconds it must NOT wait out
    const waited_us = qnnt.nowMicros() - began;

    try testing.expectEqual(@as(usize, 0), batch.len); // no messages, as expected
    try testing.expect(waited_us < 3_000_000);

    // And the reply really is there to be drained, which is what the wake was for.
    var out: [4]qnnt.QueuedReply = undefined;
    const replies = qnnt.pollReplies(&out, 2000);
    try testing.expectEqual(@as(usize, 1), replies.len);
    try testing.expectEqual(id, replies[0].id);
}

// -- local sockets ------------------------------------------------------------------------

/// What each side of one topic named as its peer: "unix" over a Unix socket, an address over
/// TCP. The publisher and the subscriber are the same process here, so both events land in
/// one handler.
const PeerLog = struct {
    var topic_buf: [48]u8 = undefined;
    var topic_len: usize = 0;
    var seen_by_subscriber: [96]u8 = undefined;
    var subscriber_len = std.atomic.Value(usize).init(0);
    var seen_by_publisher: [96]u8 = undefined;
    var publisher_len = std.atomic.Value(usize).init(0);
    var messages = std.atomic.Value(usize).init(0);

    fn watch(topic: []const u8) void {
        @memcpy(topic_buf[0..topic.len], topic);
        topic_len = topic.len;
        subscriber_len.store(0, .monotonic);
        publisher_len.store(0, .monotonic);
        messages.store(0, .monotonic);
    }

    fn record(event: qnnt.Event, topic: []const u8, peer: []const u8, _: usize, _: ?*anyopaque) void {
        if (!std.mem.eql(u8, topic, topic_buf[0..topic_len])) return;
        switch (event) {
            .publisher_connected => store(&seen_by_subscriber, &subscriber_len, peer),
            .subscriber_connected => store(&seen_by_publisher, &publisher_len, peer),
            else => {},
        }
    }

    fn store(buf: *[96]u8, len: *std.atomic.Value(usize), peer: []const u8) void {
        const n = @min(peer.len, buf.len);
        @memcpy(buf[0..n], peer[0..n]);
        len.store(n, .release);
    }

    fn onMessage(_: []const u8, _: []const u8, _: ?*anyopaque) void {
        _ = messages.fetchAdd(1, .monotonic);
    }

    /// Both ends attached and at least one message through.
    fn waitConnected(timeout_ms: usize) bool {
        var waited: usize = 0;
        while (waited < timeout_ms) : (waited += 20) {
            if (subscriber_len.load(.acquire) > 0 and publisher_len.load(.acquire) > 0 and
                messages.load(.monotonic) > 0) return true;
            qnnt.sleepMs(20);
        }
        return false;
    }

    fn subscriberSaw() []const u8 {
        return seen_by_subscriber[0..subscriber_len.load(.acquire)];
    }

    fn publisherSaw() []const u8 {
        return seen_by_publisher[0..publisher_len.load(.acquire)];
    }
};

test "a subscriber on this host is served over the Unix socket" {
    try startNode();
    defer qnnt.deinit();
    try testing.expect(qnnt.socketDir().len > 0);

    PeerLog.watch("test/local/unix");
    qnnt.setEventHandler(PeerLog.record, null);
    defer qnnt.setEventHandler(null, null);

    try testing.expect(qnnt.runPublisher("test/local/unix", source, 10_000, null));
    try testing.expect(qnnt.subscribe("test/local/unix", PeerLog.onMessage, null));
    try testing.expect(PeerLog.waitConnected(5000));

    try testing.expectEqualStrings("unix", PeerLog.subscriberSaw());
    try testing.expectEqualStrings("unix", PeerLog.publisherSaw());
}

test "with local sockets off, a subscriber on this host uses TCP" {
    // The path every remote subscriber takes, so it has to keep working locally too: with
    // local sockets on by default, nothing else in this file goes over TCP any more.
    try testing.expect(qnnt.setLocalSockets(false));
    defer _ = qnnt.setLocalSockets(true);
    try startNode();
    defer qnnt.deinit();
    try testing.expectEqualStrings("", qnnt.socketDir());

    PeerLog.watch("test/local/tcp");
    qnnt.setEventHandler(PeerLog.record, null);
    defer qnnt.setEventHandler(null, null);

    try testing.expect(qnnt.runPublisher("test/local/tcp", source, 10_000, null));
    try testing.expect(qnnt.subscribe("test/local/tcp", PeerLog.onMessage, null));
    try testing.expect(PeerLog.waitConnected(5000));

    try testing.expect(std.mem.startsWith(u8, PeerLog.subscriberSaw(), "127.0.0.1:"));
    try testing.expect(std.mem.startsWith(u8, PeerLog.publisherSaw(), "127.0.0.1:"));

    // And refused while running, like every other pre-start knob.
    try testing.expect(!qnnt.setLocalSockets(true));
}

/// The `unix://` line the registry hands out for `topic`, once the publisher has registered.
fn waitForLocalPath(topic: []const u8, out: []u8, timeout_ms: usize) ![]const u8 {
    var cmd: [128]u8 = undefined;
    const command = try std.fmt.bufPrint(&cmd, "sub {s}", .{topic});
    var reply: [512]u8 = undefined;
    var waited: usize = 0;
    while (waited < timeout_ms) : (waited += 25) {
        const text = qnnt.registryCommand(command, &reply) catch "";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "unix://")) {
                const path = std.mem.trimEnd(u8, line["unix://".len..], "\r");
                @memcpy(out[0..path.len], path);
                return out[0..path.len];
            }
        }
        qnnt.sleepMs(25);
    }
    return error.NoLocalPath;
}

test "a socket path that no longer answers falls back to TCP" {
    // What a subscriber meets when the publisher's socket file is gone -- a cleaned /tmp,
    // or a container that shares the network but not the filesystem. It must still connect.
    try startNode();
    defer qnnt.deinit();

    PeerLog.watch("test/local/gone");
    qnnt.setEventHandler(PeerLog.record, null);
    defer qnnt.setEventHandler(null, null);

    try testing.expect(qnnt.runPublisher("test/local/gone", source, 10_000, null));
    var path_buf: [128]u8 = undefined;
    const path = try waitForLocalPath("test/local/gone", &path_buf, 3000);
    var zbuf: [129]u8 = undefined;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    try testing.expectEqual(@as(c_int, 0), std.c.unlink(zbuf[0..path.len :0]));

    try testing.expect(qnnt.subscribe("test/local/gone", PeerLog.onMessage, null));
    try testing.expect(PeerLog.waitConnected(5000));
    try testing.expect(std.mem.startsWith(u8, PeerLog.subscriberSaw(), "127.0.0.1:"));
}

test "a request goes over TCP when local sockets are off" {
    try testing.expect(qnnt.setLocalSockets(false));
    defer _ = qnnt.setLocalSockets(true);
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.addResponder("test/local/rpc", &echoHandler, null));
    try waitForProcedure("test/local/rpc", 3000);

    var out: [64]u8 = undefined;
    var len: usize = 0;
    try testing.expectEqual(qnnt.RpcStatus.ok, qnnt.request("test/local/rpc", "over tcp", 2000, &out, &len));
    try testing.expectEqualStrings("over tcp", out[0..len]);
}

test "the registry hands out a path only for a registration that carried one" {
    try startNode();
    defer qnnt.deinit();

    var reply: [512]u8 = undefined;
    _ = try qnnt.registryCommand("pub test/local/p1 tcp://127.0.0.1:5001 unix:///tmp/somewhere.sock", &reply);
    var text = try qnnt.registryCommand("sub test/local/p1", &reply);
    try testing.expect(std.mem.indexOf(u8, text, "tcp://127.0.0.1:5001\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "unix:///tmp/somewhere.sock\n") != null);

    // An older publisher, registering TCP alone: no path, exactly as before.
    _ = try qnnt.registryCommand("pub test/local/p2 tcp://127.0.0.1:5002", &reply);
    text = try qnnt.registryCommand("sub test/local/p2", &reply);
    try testing.expect(std.mem.indexOf(u8, text, "tcp://127.0.0.1:5002\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "unix://") == null);

    // A path that is not absolute is ignored rather than handed to subscribers.
    _ = try qnnt.registryCommand("pub test/local/p3 tcp://127.0.0.1:5003 unix://relative.sock", &reply);
    text = try qnnt.registryCommand("sub test/local/p3", &reply);
    try testing.expect(std.mem.indexOf(u8, text, "unix://") == null);
}

/// A socket file with nothing listening on it: what a node that died leaves behind.
fn leaveStaleSocket(path: [:0]const u8, keep_listening: bool) !std.c.fd_t {
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.NoSocket;
    var addr = std.mem.zeroes(std.c.sockaddr.un);
    if (@hasField(std.c.sockaddr.un, "len")) addr.len = @sizeOf(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) return error.BindFailed;
    if (keep_listening) {
        if (std.c.listen(fd, 4) != 0) return error.ListenFailed;
        return fd;
    }
    _ = std.c.close(fd);
    return -1;
}

fn exists(path: [:0]const u8) bool {
    var dir = std.Io.Dir.cwd();
    _ = &dir;
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY });
    if (fd >= 0) {
        _ = std.c.close(fd);
        return true;
    }
    // A socket cannot be opened, but the error says whether it is there.
    return std.posix.errno(fd) != .NOENT;
}

test "a dead node's socket file is swept at start, and a live one is left alone" {
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&dir_buf, "/tmp/qnnt-sweep-{d}", .{std.c.getpid()});
    _ = std.c.mkdir(dir, 0o700);
    defer _ = std.c.rmdir(dir);

    var dead_buf: [96]u8 = undefined;
    const dead = try std.fmt.bufPrintZ(&dead_buf, "{s}/0000000000000000-0.sock", .{dir});
    var live_buf: [96]u8 = undefined;
    const live = try std.fmt.bufPrintZ(&live_buf, "{s}/0000000000000000-1.sock", .{dir});
    defer _ = std.c.unlink(dead);
    defer _ = std.c.unlink(live);

    _ = try leaveStaleSocket(dead, false);
    const live_fd = try leaveStaleSocket(live, true);
    defer _ = std.c.close(live_fd);
    try testing.expect(exists(dead) and exists(live));

    try testing.expect(qnnt.setSocketDir(dir));
    defer _ = qnnt.setSocketDir("");
    try startNode();
    defer qnnt.deinit();

    try testing.expectEqualStrings(dir, qnnt.socketDir());
    try testing.expect(!exists(dead));
    try testing.expect(exists(live));
}

test "a socket directory that could be someone else's turns local sockets off" {
    var real_buf: [64]u8 = undefined;
    const real = try std.fmt.bufPrintZ(&real_buf, "/tmp/qnnt-real-{d}", .{std.c.getpid()});
    var link_buf: [64]u8 = undefined;
    const link = try std.fmt.bufPrintZ(&link_buf, "/tmp/qnnt-link-{d}", .{std.c.getpid()});
    _ = std.c.mkdir(real, 0o700);
    defer _ = std.c.rmdir(real);
    _ = std.c.unlink(link);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(real, link));
    defer _ = std.c.unlink(link);

    // A symlink is refused even when it points somewhere fine: whoever made the link
    // decides where the sockets go, and that need not be this user.
    try testing.expect(qnnt.setSocketDir(link));
    defer _ = qnnt.setSocketDir("");
    try startNode();
    try testing.expectEqualStrings("", qnnt.socketDir());
    qnnt.deinit();

    // A real directory of ours that others could write to is tightened, then used.
    _ = std.c.chmod(real, 0o777);
    try testing.expect(qnnt.setSocketDir(real));
    try startNode();
    defer qnnt.deinit();
    try testing.expectEqualStrings(real, qnnt.socketDir());
}

test "the socket directory must be absolute and short enough for the names under it" {
    defer _ = qnnt.setSocketDir("");
    try testing.expect(!qnnt.setSocketDir("relative/dir"));
    try testing.expect(!qnnt.setSocketDir("/"));
    try testing.expect(!qnnt.setSocketDir("/" ++ "x" ** 64));
    try testing.expect(qnnt.setSocketDir("/tmp/somewhere/"));
    try testing.expect(qnnt.setSocketDir(""));
}

// -- coalescing ---------------------------------------------------------------------------

/// A numbered line per call, so a subscriber can tell a gap, a repeat or a swap from the
/// numbers alone. Text topic: lines delimit themselves, batched or not.
const Counted = struct {
    var next: u64 = 0;
    var line: [32]u8 = undefined;
    var first = std.atomic.Value(u64).init(0);
    var last = std.atomic.Value(u64).init(0);
    var received = std.atomic.Value(u64).init(0);
    var out_of_order = std.atomic.Value(u64).init(0);
    /// For a stream of an exact length: nothing until armed, then `limit` messages.
    var gated = false;
    var armed = std.atomic.Value(bool).init(false);
    var limit: u64 = 0;

    fn reset() void {
        next = 0;
        gated = false;
        armed.store(false, .monotonic);
        limit = 0;
        first.store(0, .monotonic);
        last.store(0, .monotonic);
        received.store(0, .monotonic);
        out_of_order.store(0, .monotonic);
    }

    fn source(_: []const u8, _: ?*anyopaque) ?[]const u8 {
        if (gated and !armed.load(.acquire)) return null;
        if (limit != 0 and next >= limit) return null;
        next += 1;
        return std.fmt.bufPrint(&line, "{d}\n", .{next}) catch null;
    }

    fn sink(_: []const u8, msg: []const u8, _: ?*anyopaque) void {
        const n = std.fmt.parseInt(u64, std.mem.trimEnd(u8, msg, "\n"), 10) catch {
            _ = out_of_order.fetchAdd(1, .monotonic);
            return;
        };
        // The subscriber joins mid-stream, so it starts wherever it lands; from there every
        // number must follow the one before it.
        if (first.load(.monotonic) == 0) first.store(n, .monotonic) else if (n != last.load(.monotonic) + 1) _ = out_of_order.fetchAdd(1, .monotonic);
        last.store(n, .monotonic);
        _ = received.fetchAdd(1, .monotonic);
    }

    fn waitFor(count: u64, timeout_ms: usize) bool {
        var waited: usize = 0;
        while (waited < timeout_ms) : (waited += 10) {
            if (received.load(.monotonic) >= count) return true;
            qnnt.sleepMs(10);
        }
        return false;
    }
};

fn coalescedStreamIsWhole(topic: []const u8) !void {
    Counted.reset();
    try testing.expect(qnnt.runPublisher(topic, Counted.source, 0, null)); // unpaced
    try testing.expect(qnnt.subscribe(topic, Counted.sink, null));
    try testing.expect(Counted.waitFor(20_000, 10_000));
    try testing.expectEqual(@as(u64, 0), Counted.out_of_order.load(.monotonic));
}

test "coalesced messages arrive whole, once each and in order" {
    // Unpaced, so batches fill to their limit: the shape most likely to split or merge a
    // message at a batch boundary.
    try startNode();
    defer qnnt.deinit();
    try testing.expect(qnnt.coalesce());
    try coalescedStreamIsWhole("test/coalesce/on");
    // A pre-start knob, refused while running.
    try testing.expect(!qnnt.setCoalesce(false));
}

test "with coalescing off the stream is just as whole" {
    try testing.expect(qnnt.setCoalesce(false));
    defer _ = qnnt.setCoalesce(true);
    try startNode();
    defer qnnt.deinit();
    try coalescedStreamIsWhole("test/coalesce/off");
}

test "a paced publisher is never held back waiting for a batch to fill" {
    // Ten messages a second against a batch of 32: were the flush-before-sleep missing, the
    // first message would wait over three seconds for 31 more.
    try startNode();
    defer qnnt.deinit();
    Counted.reset();
    try testing.expect(qnnt.runPublisher("test/coalesce/paced", Counted.source, 100_000, null));
    try testing.expect(qnnt.subscribe("test/coalesce/paced", Counted.sink, null));
    try testing.expect(Counted.waitFor(1, 5000));
    const at_first = Counted.received.load(.monotonic);
    qnnt.sleepMs(650);
    try testing.expect(Counted.received.load(.monotonic) >= at_first + 4);
}

test "the registry counts coalesced messages, not the writes that carried them" {
    // Exactly 10,000 messages, all sent once the subscriber is attached, so the publisher's
    // count for it must be exactly that. Counting writes would report about 313.
    try startNode();
    defer qnnt.deinit();
    Counted.reset();
    Counted.gated = true;
    Counted.limit = 10_000;
    try testing.expect(qnnt.runPublisher("test/coalesce/count", Counted.source, 0, null));
    try testing.expect(qnnt.subscribe("test/coalesce/count", Counted.sink, null));
    try testing.expect(qnnt.waitForSubscriber("test/coalesce/count", 5000));
    Counted.armed.store(true, .release);
    try testing.expect(Counted.waitFor(10_000, 10_000));

    // The publisher reports every couple of seconds; wait for a report that has seen all of
    // it, then read its msgs column.
    var reply: [2048]u8 = undefined;
    var msgs: u64 = 0;
    var waited: usize = 0;
    while (waited < 8000 and msgs < 10_000) : (waited += 250) {
        qnnt.sleepMs(250);
        const text = qnnt.registryCommand("subs test/coalesce/count", &reply) catch continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var it = std.mem.tokenizeAny(u8, line, " \t\r");
            var last_field: []const u8 = "";
            while (it.next()) |f| last_field = f;
            msgs = std.fmt.parseInt(u64, last_field, 10) catch 0;
        }
    }
    try testing.expectEqual(@as(u64, 10_000), msgs);
}

// ---------------------------------------------------------------- stream handshake
//
// proposals/adaptive-local-transport.md, rollout step 1: a current subscriber says `hello`
// and gets numbered items; an old one, which says nothing, still gets the bare bytes.

const lib = @import("./qnnt.zig");
const wire = @import("./proto/stream.zig");

/// The TCP endpoint the registry gives for `topic`, and whether it advertised `v=2`.
fn publisherEndpoint(topic: []const u8) !struct { addr: std.Io.net.IpAddress, v2: bool } {
    var cmd_buf: [128]u8 = undefined;
    var reply_buf: [512]u8 = undefined;
    const reply = try qnnt.registryCommand(try std.fmt.bufPrint(&cmd_buf, "sub {s}", .{topic}), &reply_buf);
    var lines = std.mem.splitScalar(u8, reply, '\n');
    const first = lines.next() orelse return error.NoReply;
    const uri = std.mem.trim(u8, first, " \r");
    if (!std.mem.startsWith(u8, uri, "tcp://")) return error.NotFound;
    const hp = uri["tcp://".len..];
    const colon = std.mem.lastIndexOfScalar(u8, hp, ':') orelse return error.NotFound;
    const port = try std.fmt.parseInt(u16, hp[colon + 1 ..], 10);
    var v2 = false;
    while (lines.next()) |l| {
        if (std.mem.eql(u8, std.mem.trim(u8, l, " \r"), wire.advert_token)) v2 = true;
    }
    return .{ .addr = try std.Io.net.IpAddress.parse("127.0.0.1", port), .v2 = v2 };
}

fn readExact(stream: std.Io.net.Stream, dest: []u8) !void {
    var filled: usize = 0;
    while (filled < dest.len) {
        const got = try stream.socket.receiveTimeout(lib.io, dest[filled..], .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(3000),
            .clock = .awake,
        } });
        if (got.data.len == 0) return error.Closed;
        filled += got.data.len;
    }
}

fn readLine(stream: std.Io.net.Stream, buf: []u8) ![]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        try readExact(stream, buf[n .. n + 1]);
        n += 1;
        if (buf[n - 1] == '\n') return buf[0..n];
    }
    return error.LineTooLong;
}

fn waitForCount(topic: []const u8, want: usize) !void {
    var waited: usize = 0;
    while (qnnt.subscriberCount(topic) < want) : (waited += 10) {
        if (waited > 5000) return error.NoSubscriber;
        qnnt.sleepMs(10);
    }
}

const Lines = struct {
    mutex: std.Io.Mutex = .init,
    text: [256]u8 = undefined,
    len: usize = 0,
    count: std.atomic.Value(u32) = .init(0),

    fn handler(_: []const u8, msg: []const u8, context: ?*anyopaque) void {
        const self: *Lines = @ptrCast(@alignCast(context.?));
        self.mutex.lockUncancelable(lib.io);
        defer self.mutex.unlock(lib.io);
        // Each message bracketed, so where one ends is checked as well as what it holds.
        const piece = std.fmt.bufPrint(self.text[self.len..], "[{s}]", .{msg}) catch return;
        self.len += piece.len;
        _ = self.count.fetchAdd(1, .monotonic);
    }
};

test "a current subscriber is welcomed, and lines arrive exactly as on a bare stream" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/stream/lines", null, null, null));
    try waitForTopic("test/stream/lines", true, 3000);
    try testing.expect((try publisherEndpoint("test/stream/lines")).v2);

    var lines: Lines = .{};
    try testing.expect(qnnt.subscribe("test/stream/lines", &Lines.handler, &lines));
    try waitForCount("test/stream/lines", 1);
    try testing.expectEqual(@as(usize, 1), lib.framedSubscriberCountFn("test/stream/lines"));

    // Two lines in one message, and one line split over two: the items are not lines, and
    // the subscriber must not mistake them for them.
    try qnnt.publish("test/stream/lines", "a\nb\n");
    try qnnt.publish("test/stream/lines", "c");
    try qnnt.publish("test/stream/lines", "d\n");
    var waited: usize = 0;
    while (lines.count.load(.monotonic) < 3 and waited < 3000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expectEqualStrings("[a\n][b\n][cd\n]", lines.text[0..lines.len]);
}

test "a subscriber that says nothing gets the bare stream, after the legacy wait" {
    try startNode();
    defer qnnt.deinit();

    try testing.expect(qnnt.runPublisher("test/stream/old", null, null, null));
    try waitForTopic("test/stream/old", true, 3000);
    const ep = try publisherEndpoint("test/stream/old");

    var old = try ep.addr.connect(lib.io, .{ .mode = .stream });
    defer old.close(lib.io);
    try waitForCount("test/stream/old", 1);
    try testing.expectEqual(@as(usize, 0), lib.framedSubscriberCountFn("test/stream/old"));

    try qnnt.publish("test/stream/old", "plain\n");
    var buf: [6]u8 = undefined;
    try readExact(old, &buf);
    try testing.expectEqualStrings("plain\n", &buf);
}

fn tickSource(_: []const u8, _: ?*anyopaque) ?[]const u8 {
    return "tick\n";
}

test "after hello, every write is one numbered item, coalesced batches included" {
    try startNode();
    defer qnnt.deinit();

    // Unpaced, so the scheduler coalesces: items of many messages, numbered by message.
    try testing.expect(qnnt.runPublisher("test/stream/seq", &tickSource, 0, null));
    try waitForTopic("test/stream/seq", true, 3000);
    const ep = try publisherEndpoint("test/stream/seq");

    var raw = try ep.addr.connect(lib.io, .{ .mode = .stream });
    defer raw.close(lib.io);
    var hello_buf: [wire.max_line]u8 = undefined;
    var w = raw.writer(lib.io, &.{});
    try w.interface.writeAll((wire.Hello{}).format(&hello_buf));

    var line_buf: [wire.max_line]u8 = undefined;
    const answer = wire.Answer.parse(try readLine(raw, &line_buf)) orelse return error.NotAnAnswer;
    try testing.expect(answer == .welcome);

    var next: ?u64 = null;
    var batched = false;
    var payload: [64 * 1024]u8 = undefined;
    for (0..200) |_| {
        var hb: [wire.header_len]u8 = undefined;
        try readExact(raw, &hb);
        const h = wire.Header.decode(&hb);
        try testing.expectEqual(wire.Kind.data, h.kind);
        try testing.expect(h.count >= 1);
        try testing.expectEqual(@as(usize, h.count) * 5, h.len); // whole "tick\n"s, no more
        try readExact(raw, payload[0..h.len]);
        try testing.expect(std.mem.startsWith(u8, payload[0..h.len], "tick\n"));
        if (next) |want| try testing.expectEqual(want, h.seq); // no gap, no repeat
        next = h.seq + h.count;
        if (h.count > 1) batched = true;
    }
    try testing.expect(batched);
}

test "a publisher advertised as v=2 that does not answer hello is read as a bare stream" {
    try startNode();
    defer qnnt.deinit();

    // A stand-in for an old publisher behind a stale advertisement: it ignores what the
    // subscriber sends and writes its lines.
    const any: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try any.listen(lib.io, .{ .reuse_address = true });
    defer server.deinit(lib.io);
    var cmd_buf: [128]u8 = undefined;
    var reply_buf: [256]u8 = undefined;
    _ = try qnnt.registryCommand(try std.fmt.bufPrint(&cmd_buf, "pub test/stream/stale tcp://127.0.0.1:{d} v=2", .{server.socket.address.getPort()}), &reply_buf);

    var lines: Lines = .{};
    try testing.expect(qnnt.subscribe("test/stream/stale", &Lines.handler, &lines));
    var conn = try server.accept(lib.io);
    defer conn.close(lib.io);
    var w = conn.writer(lib.io, &.{});
    try w.interface.writeAll("plain\n");

    var waited: usize = 0;
    while (lines.count.load(.monotonic) < 1 and waited < 3000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expectEqualStrings("[plain\n]", lines.text[0..lines.len]);
}

// ---------------------------------------------------------------- keep_last delivery
//
// proposals/adaptive-local-transport.md, rollout step 2: a subscriber that asks for only the
// newest messages never slows its publisher, and what it misses is counted exactly.

/// Publishes `n` messages of `size` bytes ('x' then a newline) on its own thread, so a
/// test can tell a publisher that blocks from one that does not without hanging itself.
const Burst = struct {
    topic: []const u8,
    n: usize,
    size: usize = 1000,
    done: std.atomic.Value(bool) = .init(false),

    var line_buf: [64 * 1024]u8 = undefined;

    fn run(b: *Burst) void {
        const line = line_buf[0..b.size];
        @memset(line, 'x');
        line[line.len - 1] = '\n';
        for (0..b.n) |_| qnnt.publish(b.topic, line) catch {};
        b.done.store(true, .release);
    }

    /// Whether it finished within `ms`.
    fn finishedWithin(b: *Burst, ms: usize) bool {
        var waited: usize = 0;
        while (!b.done.load(.acquire)) : (waited += 10) {
            if (waited >= ms) return false;
            qnnt.sleepMs(10);
        }
        return true;
    }
};

/// A raw subscriber that says `hello` with the given delivery and checks the answer.
fn rawSubscriber(topic: []const u8, hello: wire.Hello) !std.Io.net.Stream {
    const ep = try publisherEndpoint(topic);
    var conn = try ep.addr.connect(lib.io, .{ .mode = .stream });
    errdefer conn.close(lib.io);
    var hello_buf: [wire.max_line]u8 = undefined;
    var w = conn.writer(lib.io, &.{});
    try w.interface.writeAll(hello.format(&hello_buf));
    var line_buf: [wire.max_line]u8 = undefined;
    const answer = wire.Answer.parse(try readLine(conn, &line_buf)) orelse return error.NotAnAnswer;
    if (answer != .welcome) return error.Refused;
    try testing.expectEqual(hello.delivery, answer.welcome.delivery);
    return conn;
}

const Tally = struct {
    lines: std.atomic.Value(u64) = .init(0),

    fn handler(_: []const u8, _: []const u8, context: ?*anyopaque) void {
        const self: *Tally = @ptrCast(@alignCast(context.?));
        _ = self.lines.fetchAdd(1, .monotonic);
    }

    fn waitFor(self: *Tally, want: u64, ms: usize) bool {
        var waited: usize = 0;
        while (self.lines.load(.monotonic) < want) : (waited += 10) {
            if (waited >= ms) return false;
            qnnt.sleepMs(10);
        }
        return true;
    }
};

test "a stalled keep_last subscriber slows neither the publisher nor a strict one, and its skips add up" {
    try startNode();
    defer qnnt.deinit();

    const topic = "test/keep/stalled";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);

    var strict_conn = try rawSubscriber(topic, .{ .delivery = .strict });
    defer strict_conn.close(lib.io);
    // Asks for the newest message only, then reads nothing until the burst is over.
    var lossy = try rawSubscriber(topic, .{ .delivery = .keep_last, .keep = 1 });
    defer lossy.close(lib.io);
    try waitForCount(topic, 2);

    // 19 MB, far more than the socket buffers of a subscriber that does not read, in
    // messages large enough that a send can take part of one: on Darwin a non-blocking
    // stream send below the 2 KiB low-water mark is all or nothing, and would never test
    // that a write once begun is finished.
    const n = 400;
    const size = 48 * 1024;
    var burst: Burst = .{ .topic = topic, .n = n, .size = size };
    var strict: StrictDrain = .{ .conn = strict_conn, .size = size, .n = n };
    const drain = try std.Thread.spawn(.{}, StrictDrain.run, .{&strict});
    defer drain.join();
    const thread = try std.Thread.spawn(.{}, Burst.run, .{&burst});
    const finished = burst.finishedWithin(10_000);
    if (!finished) lossy.shutdown(lib.io, .both) catch {}; // unblock it, then fail
    thread.join();
    try testing.expect(finished);
    // The strict one, read all along, got every message, in order, none skipped.
    var waited: usize = 0;
    while (!strict.done.load(.acquire) and waited < 10_000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expectEqual(@as(u64, n), strict.received.load(.acquire));

    // Now drain the lossy one: what it got and the gaps it saw add up to every message,
    // and the last one it got is the newest.
    var received: u64 = 0;
    var gaps: u64 = 0;
    var next: u64 = 1; // the topic's first message
    var body: [size]u8 = undefined;
    while (next <= n) {
        var hb: [wire.header_len]u8 = undefined;
        try readExact(lossy, &hb);
        // A write cut short and not finished would put message bytes where a header goes.
        const h = wire.Header.decode(&hb);
        try testing.expectEqual(wire.Kind.data, h.kind);
        try testing.expectEqual(@as(usize, h.count) * size, h.len);
        for (0..h.count) |_| {
            try readExact(lossy, &body);
            try testing.expectEqual(@as(usize, size - 1), std.mem.count(u8, &body, "x"));
            try testing.expectEqual(@as(u8, '\n'), body[size - 1]);
        }
        try testing.expect(h.seq >= next);
        gaps += h.seq - next;
        received += h.count;
        next = h.seq + h.count;
    }
    try testing.expectEqual(@as(u64, n + 1), next);
    try testing.expectEqual(@as(u64, n), received + gaps);
    try testing.expect(gaps > 0); // it did fall behind, so something was skipped
}

/// Reads a strict raw subscriber's stream on its own thread: `n` messages of `size`, each a
/// header and a body, numbered from 1 with no gap.
const StrictDrain = struct {
    conn: std.Io.net.Stream,
    size: usize,
    n: u64,
    received: std.atomic.Value(u64) = .init(0),
    done: std.atomic.Value(bool) = .init(false),

    fn run(d: *StrictDrain) void {
        defer d.done.store(true, .release);
        var body: [64 * 1024]u8 = undefined;
        var next: u64 = 1;
        while (next <= d.n) {
            var hb: [wire.header_len]u8 = undefined;
            readExact(d.conn, &hb) catch return;
            const h = wire.Header.decode(&hb);
            if (h.seq != next or h.len != h.count * d.size) return;
            for (0..h.count) |_| readExact(d.conn, body[0..d.size]) catch return;
            next += h.count;
            d.received.store(next - 1, .release);
        }
    }
};

const SkipTotal = struct {
    var skipped: std.atomic.Value(u64) = .init(0);
    var refused: std.atomic.Value(u32) = .init(0);
    var reason: [160]u8 = undefined;
    var reason_len: usize = 0;

    fn reset() void {
        skipped.store(0, .monotonic);
        refused.store(0, .monotonic);
        reason_len = 0;
    }

    fn handler(event: lib.Event, _: []const u8, peer: []const u8, count: usize, _: ?*anyopaque) void {
        switch (event) {
            .messages_skipped => _ = skipped.fetchAdd(count, .monotonic),
            .subscription_refused => {
                reason_len = @min(peer.len, reason.len);
                @memcpy(reason[0..reason_len], peer[0..reason_len]);
                _ = refused.fetchAdd(1, .release);
            },
            else => {},
        }
    }
};

const SlowTally = struct {
    lines: std.atomic.Value(u64) = .init(0),

    fn handler(_: []const u8, _: []const u8, context: ?*anyopaque) void {
        const self: *SlowTally = @ptrCast(@alignCast(context.?));
        _ = self.lines.fetchAdd(1, .monotonic);
        qnnt.sleepMs(1); // a consumer slower than its publisher
    }
};

test "a keep_last subscription reports exactly what it skipped" {
    SkipTotal.reset();
    try testing.expect(qnnt.setKeepLast("test/keep/slow=2"));
    defer _ = qnnt.setKeepLast("");
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(SkipTotal.handler, null);
    defer qnnt.setEventHandler(null, null);

    const topic = "test/keep/slow";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    var slow: SlowTally = .{};
    try testing.expect(qnnt.subscribe(topic, &SlowTally.handler, &slow));
    try waitForCount(topic, 1);
    try testing.expectEqual(@as(usize, 1), lib.framedSubscriberCountFn(topic));

    // Two bursts, the second inside the one-second spacing of skip reports, so its skips
    // are only reported when the stream ends: a count that leaned on the periodic report
    // alone would come up short.
    const n = 3000;
    for (0..2) |round| {
        var burst: Burst = .{ .topic = topic, .n = n / 2 };
        const thread = try std.Thread.spawn(.{}, Burst.run, .{&burst});
        const finished = burst.finishedWithin(10_000);
        thread.join();
        try testing.expect(finished);
        if (round == 0) qnnt.sleepMs(300);
    }

    // Let it drain what it was left, then end the subscription: the last skip report comes
    // with the end of the stream.
    var settled: u64 = 0;
    var waited: usize = 0;
    while (waited < 5000) : (waited += 200) {
        qnnt.sleepMs(200);
        const now = slow.lines.load(.monotonic);
        if (now == settled and now > 0) break;
        settled = now;
    }
    try testing.expect(qnnt.removeSubscriber(topic));
    const got = slow.lines.load(.monotonic);
    try testing.expect(got < n); // it was too slow to have everything
    try testing.expectEqual(@as(u64, n), got + SkipTotal.skipped.load(.monotonic));
}

test "a publisher that never blocks refuses a strict subscriber, with the reason, and serves keep_last" {
    SkipTotal.reset();
    try testing.expect(qnnt.setNeverBlock("test/never/**"));
    defer _ = qnnt.setNeverBlock("");
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(SkipTotal.handler, null);
    defer qnnt.setEventHandler(null, null);

    const topic = "test/never/imu";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);

    var reply_buf: [512]u8 = undefined;
    const reply = try qnnt.registryCommand("sub test/never/imu", &reply_buf);
    try testing.expect(std.mem.indexOf(u8, reply, "block=never\n") != null);

    var tally: Tally = .{};
    try testing.expect(qnnt.subscribe(topic, &Tally.handler, &tally));
    var waited: usize = 0;
    while (SkipTotal.refused.load(.acquire) == 0 and waited < 5000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expectEqual(@as(u32, 1), SkipTotal.refused.load(.acquire));
    try testing.expect(std.mem.indexOf(u8, SkipTotal.reason[0..SkipTotal.reason_len], "keep_last") != null);
    try testing.expectEqual(@as(usize, 0), qnnt.subscriberCount(topic));

    var lossy = try rawSubscriber(topic, .{ .delivery = .keep_last, .keep = 4 });
    defer lossy.close(lib.io);
    try waitForCount(topic, 1);

    // Retrying quietly: still one event after the subscription's next attempts.
    qnnt.sleepMs(4500);
    try testing.expectEqual(@as(u32, 1), SkipTotal.refused.load(.acquire));
}

test "a subscriber that predates the handshake cannot stall a publisher that never blocks" {
    try testing.expect(qnnt.setNeverBlock("test/never/**"));
    defer _ = qnnt.setNeverBlock("");
    try startNode();
    defer qnnt.deinit();

    const topic = "test/never/old";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    const ep = try publisherEndpoint(topic);
    var old = try ep.addr.connect(lib.io, .{ .mode = .stream });
    defer old.close(lib.io);
    try waitForCount(topic, 1);

    var burst: Burst = .{ .topic = topic, .n = 4000 };
    const thread = try std.Thread.spawn(.{}, Burst.run, .{&burst});
    const finished = burst.finishedWithin(10_000);
    if (!finished) old.shutdown(lib.io, .both) catch {};
    thread.join();
    try testing.expect(finished);
}

// ---------------------------------------------------------------- shared-memory rings
//
// proposals/adaptive-local-transport.md, rollout step 3. A topic moves to a ring at its
// first message of at least the threshold; local frame subscribers then read it there, in
// place, and everyone else stays on a socket. Every frame carries its index and a pattern
// derived from it, so order, loss and corruption all show.

const ring_threshold = 16 * 1024;

/// A TOLD buffer frame of `size` payload bytes: the index, then the index's low byte.
fn encodeIndexed(out: *std.ArrayList(u8), index: u64, size: usize) ![]const u8 {
    out.clearRetainingCapacity();
    const payload = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(payload);
    @memset(payload, @truncate(index));
    std.mem.writeInt(u64, payload[0..8], index, .little);
    var e = told.Encoder.init(testing.allocator, out);
    try e.writeBuffer(payload);
    return out.items;
}

fn publishIndexed(topic: []const u8, out: *std.ArrayList(u8), index: u64, size: usize) !void {
    try qnnt.publish(topic, try encodeIndexed(out, index, size));
}

/// Checks a frame subscription: indices consecutive from the first it sees, every payload
/// byte as published.
const FrameCheck = struct {
    next: ?u64 = null,
    got: std.atomic.Value(u64) = .init(0),
    bad: std.atomic.Value(u64) = .init(0),
    last: std.atomic.Value(u64) = .init(0),

    fn handler(_: []const u8, frame: told.Frame, context: ?*anyopaque) void {
        const self: *FrameCheck = @ptrCast(@alignCast(context.?));
        const b = frame.asBuffer() catch {
            _ = self.bad.fetchAdd(1, .monotonic);
            return;
        };
        if (b.len < 8) {
            _ = self.bad.fetchAdd(1, .monotonic);
            return;
        }
        const index = std.mem.readInt(u64, b[0..8], .little);
        if (self.next) |want| {
            if (index != want) _ = self.bad.fetchAdd(1, .monotonic);
        }
        self.next = index + 1;
        for (b[8..]) |byte| {
            if (byte != @as(u8, @truncate(index))) {
                _ = self.bad.fetchAdd(1, .monotonic);
                break;
            }
        }
        self.last.store(index, .monotonic);
        _ = self.got.fetchAdd(1, .release);
    }

    fn waitFor(self: *FrameCheck, n: u64, ms: usize) bool {
        var waited: usize = 0;
        while (self.got.load(.acquire) < n) : (waited += 10) {
            if (waited >= ms) return false;
            qnnt.sleepMs(10);
        }
        return true;
    }
};

fn waitForRingReaders(topic: []const u8, n: usize, ms: usize) bool {
    var waited: usize = 0;
    while (lib.ringInfoFn(topic).readers != n) : (waited += 10) {
        if (waited >= ms) return false;
        qnnt.sleepMs(10);
    }
    return true;
}

/// A raw strict subscriber over TCP that said `ring=1`: reads items on its own thread and
/// checks their numbers run on with no gap. Over TCP it must never be offered a ring.
const TcpDrain = struct {
    conn: std.Io.net.Stream,
    messages: std.atomic.Value(u64) = .init(0),
    offered: std.atomic.Value(bool) = .init(false),
    broken: std.atomic.Value(bool) = .init(false),

    fn run(d: *TcpDrain) void {
        var next: ?u64 = null;
        const body = std.heap.page_allocator.alloc(u8, 4 << 20) catch return;
        defer std.heap.page_allocator.free(body);
        while (true) {
            var hb: [wire.header_len]u8 = undefined;
            readExact(d.conn, &hb) catch return;
            const h = wire.Header.decode(&hb);
            if (h.len > body.len) return d.broken.store(true, .release);
            readExact(d.conn, body[0..h.len]) catch return;
            switch (h.kind) {
                .data => {
                    if (next) |want| if (h.seq != want) d.broken.store(true, .release);
                    next = h.seq + h.count;
                    _ = d.messages.fetchAdd(h.count, .release);
                },
                .to_ring => d.offered.store(true, .release),
                else => {},
            }
        }
    }
};

test "large frames move a topic to a ring, grow it, and every reader gets every frame in order" {
    try testing.expect(qnnt.setRingThreshold(ring_threshold));
    defer _ = qnnt.setRingThreshold(0);
    try startNode();
    defer qnnt.deinit();

    const topic = "test/ring/move";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);

    var a: FrameCheck = .{};
    var b: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &a));
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &b));
    // A strict subscriber that offers to read a ring, over TCP: it stays on its socket.
    var tcp_conn = try rawSubscriber(topic, .{ .delivery = .strict, .ring = true });
    var tcp: TcpDrain = .{ .conn = tcp_conn };
    const drain = try std.Thread.spawn(.{}, TcpDrain.run, .{&tcp});
    defer {
        // Shut down, join, and only then close: closing a socket another thread is reading
        // is a bad descriptor on Linux, which Zig treats as a bug and panics on.
        tcp_conn.shutdown(lib.io, .both) catch {};
        drain.join();
        tcp_conn.close(lib.io);
    }
    try waitForCount(topic, 3);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var index: u64 = 0;
    // Small: sockets.
    while (index < 50) : (index += 1) try publishIndexed(topic, &out, index, 100);
    try testing.expectEqual(@as(u32, 0), lib.ringInfoFn(topic).capacity);
    // The first large one moves the topic; the small ones after it stay on the ring.
    while (index < 250) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    const moved = lib.ringInfoFn(topic);
    try testing.expectEqual(@as(usize, 2), moved.readers);
    try testing.expectEqual(@as(u32, 4 << 20), moved.capacity);
    while (index < 300) : (index += 1) try publishIndexed(topic, &out, index, 100);
    // Over half of a 4 MiB ring: hand back, and a bigger one.
    try publishIndexed(topic, &out, index, 3 << 20);
    index += 1;
    while (index < 321) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    const grown = lib.ringInfoFn(topic);
    try testing.expectEqual(@as(u32, 32 << 20), grown.capacity);
    try testing.expectEqual(@as(u64, 2), grown.upgrades);
    try testing.expectEqual(@as(u64, 1), grown.handbacks);

    try testing.expect(a.waitFor(321, 10_000));
    try testing.expect(b.waitFor(321, 10_000));
    for ([_]*FrameCheck{ &a, &b }) |check| {
        try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
        try testing.expectEqual(@as(u64, 320), check.last.load(.monotonic));
    }
    var waited: usize = 0;
    while (tcp.messages.load(.acquire) < 321 and waited < 10_000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expectEqual(@as(u64, 321), tcp.messages.load(.acquire));
    try testing.expect(!tcp.offered.load(.acquire));
    try testing.expect(!tcp.broken.load(.acquire));

    // The ring handed back from is gone once both have read past its end.
    try publishIndexed(topic, &out, index, 64 * 1024);
    try testing.expectEqual(@as(usize, 0), lib.ringInfoFn(topic).retired);
}

test "a quiet ring hands back to sockets, and the next large frame moves the topic again" {
    try testing.expect(qnnt.setRingThreshold(ring_threshold));
    defer _ = qnnt.setRingThreshold(0);
    try testing.expect(qnnt.setRingQuietMs(150));
    defer _ = qnnt.setRingQuietMs(60_000);
    try startNode();
    defer qnnt.deinit();

    const topic = "test/ring/quiet";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    var check: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &check));
    try waitForCount(topic, 1);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var index: u64 = 0;
    while (index < 20) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    try testing.expectEqual(@as(usize, 1), lib.ringInfoFn(topic).readers);
    try testing.expect(check.waitFor(20, 5000));

    qnnt.sleepMs(300);
    while (index < 30) : (index += 1) try publishIndexed(topic, &out, index, 100);
    const back = lib.ringInfoFn(topic);
    try testing.expectEqual(@as(u32, 0), back.capacity);
    try testing.expectEqual(@as(u64, 1), back.handbacks);
    try testing.expect(check.waitFor(30, 5000));
    try publishIndexed(topic, &out, index, 100); // retires what the reader has finished
    index += 1;
    try testing.expectEqual(@as(usize, 0), lib.ringInfoFn(topic).retired);

    while (index < 51) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    const again = lib.ringInfoFn(topic);
    try testing.expectEqual(@as(u64, 2), again.upgrades);
    try testing.expectEqual(@as(usize, 1), again.readers);
    try testing.expect(check.waitFor(51, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    try testing.expectEqual(@as(u64, 50), check.last.load(.monotonic));
}

test "a subscriber that joins a topic already on a ring is moved to it, and readers that leave free it" {
    try testing.expect(qnnt.setRingThreshold(ring_threshold));
    defer _ = qnnt.setRingThreshold(0);
    try startNode();
    defer qnnt.deinit();

    const topic = "test/ring/join";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    var first: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &first));
    try waitForCount(topic, 1);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var index: u64 = 0;
    while (index < 10) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    try testing.expect(waitForRingReaders(topic, 1, 3000));

    var late: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &late));
    try waitForCount(topic, 2);
    try testing.expect(waitForRingReaders(topic, 2, 3000));
    while (index < 40) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    try testing.expect(first.waitFor(40, 5000));
    try testing.expect(late.waitFor(30, 5000));
    try testing.expectEqual(@as(u64, 0), first.bad.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), late.bad.load(.monotonic));
    try testing.expectEqual(@as(u64, 39), late.last.load(.monotonic));

    // Both leave. Their slots stop holding the ring at once, so 20 MB through a 4 MiB ring
    // with nobody reading does not wait for anyone.
    try testing.expect(qnnt.removeSubscriber(topic));
    const start = qnnt.nowMicros();
    while (index < 340) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    try testing.expect(qnnt.nowMicros() - start < 5_000_000);
    // And they are no longer counted, as a socket subscriber that left is not.
    try testing.expectEqual(@as(usize, 0), qnnt.subscriberCount(topic));
    try testing.expectEqual(@as(usize, 0), lib.ringInfoFn(topic).readers);
}

/// The path of a publisher's Unix socket, from the registry.
fn publisherUnixPath(topic: []const u8, buf: []u8) ![]const u8 {
    var cmd_buf: [128]u8 = undefined;
    var reply_buf: [512]u8 = undefined;
    const reply = try qnnt.registryCommand(try std.fmt.bufPrint(&cmd_buf, "sub {s}", .{topic}), &reply_buf);
    var lines = std.mem.splitScalar(u8, reply, '\n');
    while (lines.next()) |l| {
        const line = std.mem.trim(u8, l, " \r");
        if (std.mem.startsWith(u8, line, "unix://")) {
            const path = line["unix://".len..];
            @memcpy(buf[0..path.len], path);
            return buf[0..path.len];
        }
    }
    return error.NoUnixSocket;
}

fn connectUnix(path: []const u8) !std.c.fd_t {
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = std.c.close(fd);
    var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) return error.ConnectFailed;
    return fd;
}

const PublishBurst = struct {
    topic: []const u8,
    from: u64,
    to: u64,
    done: std.atomic.Value(bool) = .init(false),

    fn run(b: *PublishBurst) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var i = b.from;
        while (i < b.to) : (i += 1) publishIndexed(b.topic, &out, i, 64 * 1024) catch {};
        b.done.store(true, .release);
    }
};

test "a ring reader whose socket closes stops holding the ring full; until then it holds it" {
    try testing.expect(qnnt.setRingThreshold(ring_threshold));
    defer _ = qnnt.setRingThreshold(0);
    try startNode();
    defer qnnt.deinit();

    const topic = "test/ring/gone";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    var check: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &check));
    try waitForCount(topic, 1);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try publishIndexed(topic, &out, 0, 64 * 1024); // on the ring now

    // A raw subscriber that takes the ring, then never reads it.
    var path_buf: [128]u8 = undefined;
    const fd = try connectUnix(try publisherUnixPath(topic, &path_buf));
    var closed = false;
    defer if (!closed) {
        _ = std.c.close(fd);
    };
    var hello_buf: [wire.max_line]u8 = undefined;
    const hello = (wire.Hello{ .delivery = .strict, .ring = true }).format(&hello_buf);
    try testing.expectEqual(@as(isize, @intCast(hello.len)), std.c.write(fd, hello.ptr, hello.len));
    var got_buf: [512]u8 = undefined;
    var got: usize = 0;
    var fds: lib.ring.Fds = .{};
    defer fds.closeAll();
    const want = "QNNT/2 welcome delivery=strict\n".len + 1 + wire.header_len + wire.RingOffer.len;
    while (got < want) {
        // With a deadline: if the topic never moves, no offer comes, and the test must
        // fail rather than wait for it forever.
        var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&pfd, 1, 3000) != 1) return error.NoRingOffer;
        const n = try lib.ring.recvWithFds(fd, got_buf[got..], &fds);
        if (n == 0) return error.Closed;
        got += n;
    }
    try testing.expectEqual(@as(usize, 1), fds.len); // the descriptor came with the offer
    try testing.expect(waitForRingReaders(topic, 2, 3000));

    // 20 MB through a 4 MiB ring: it fills, and the publisher waits for the raw reader.
    var burst: PublishBurst = .{ .topic = topic, .from = 1, .to = 321 };
    const thread = try std.Thread.spawn(.{}, PublishBurst.run, .{&burst});
    qnnt.sleepMs(500);
    const held = !burst.done.load(.acquire);
    // Gone: the publisher drops it and goes on.
    _ = std.c.close(fd);
    closed = true;
    var waited: usize = 0;
    while (!burst.done.load(.acquire) and waited < 10_000) : (waited += 10) qnnt.sleepMs(10);
    const finished = burst.done.load(.acquire);
    thread.join();
    try testing.expect(held);
    try testing.expect(finished);
    try testing.expect(check.waitFor(321, 10_000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), lib.ringInfoFn(topic).readers);
}

test "a subscription with rings turned off stays on its socket" {
    try testing.expect(qnnt.setRingThreshold(ring_threshold));
    defer _ = qnnt.setRingThreshold(0);
    try testing.expect(qnnt.setRing(false));
    defer _ = qnnt.setRing(true);
    try startNode();
    defer qnnt.deinit();

    const topic = "test/ring/off";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    var check: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &check));
    try waitForCount(topic, 1);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var index: u64 = 0;
    while (index < 30) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    try testing.expect(check.waitFor(30, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), lib.ringInfoFn(topic).readers);
    try testing.expectEqual(@as(u64, 0), lib.ringInfoFn(topic).upgrades); // nobody to move
}

// ---------------------------------------------------------------- ring failures
//
// proposals/adaptive-local-transport.md, "Failure modes": every failure ends on the socket
// path or in a clean disconnect. A misbehaving publisher is played by hand here -- a Unix
// socket registered as a v=2 publisher that speaks the stream protocol directly -- so the
// subscriber's real code meets a segment it cannot map, or a publisher that dies mid-ring.

const FakePublisher = struct {
    topic: []const u8,
    listen_fd: std.c.fd_t,
    path_buf: [96]u8 = undefined,
    path_len: usize = 0,

    fn path(f: *const FakePublisher) []const u8 {
        return f.path_buf[0..f.path_len];
    }

    fn start(topic: []const u8, name: []const u8) !FakePublisher {
        var f: FakePublisher = .{ .topic = topic, .listen_fd = -1 };
        const p = try std.fmt.bufPrintZ(&f.path_buf, "/tmp/qnnt-fake-{d}-{s}.sock", .{ std.c.getpid(), name });
        f.path_len = p.len;
        _ = std.c.unlink(p);
        const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);
        var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(addr.path[0..p.len], p);
        if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) return error.BindFailed;
        if (std.c.listen(fd, 4) != 0) return error.ListenFailed;
        f.listen_fd = fd;
        // The TCP endpoint is never dialled: a local subscriber takes the Unix socket.
        var cmd_buf: [256]u8 = undefined;
        var reply_buf: [256]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&cmd_buf, "pub {s} tcp://127.0.0.1:9 unix://{s} v=2", .{ topic, f.path() });
        _ = try qnnt.registryCommand(cmd, &reply_buf);
        return f;
    }

    fn stop(f: *FakePublisher) void {
        _ = std.c.close(f.listen_fd);
        f.path_buf[f.path_len] = 0;
        _ = std.c.unlink(@ptrCast(&f.path_buf));
        var cmd_buf: [256]u8 = undefined;
        var reply_buf: [256]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "unpub {s}", .{f.topic}) catch return;
        _ = qnnt.registryCommand(cmd, &reply_buf) catch {};
    }

    /// The next subscriber, within `ms`.
    fn accept(f: *FakePublisher, ms: i32) !std.c.fd_t {
        var pfd = [_]std.c.pollfd{.{ .fd = f.listen_fd, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&pfd, 1, ms) != 1) return error.NobodyCame;
        const fd = std.c.accept(f.listen_fd, null, null);
        if (fd < 0) return error.AcceptFailed;
        return fd;
    }

    /// Its `hello`, within 3 s.
    fn readHello(fd: std.c.fd_t, buf: []u8) ![]const u8 {
        var got: usize = 0;
        while (std.mem.indexOfScalar(u8, buf[0..got], '\n') == null) {
            var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&pfd, 1, 3000) != 1) return error.NoHello;
            const n = std.c.read(fd, buf[got..].ptr, buf.len - got);
            if (n <= 0) return error.Closed;
            got += @intCast(n);
        }
        return buf[0..got];
    }

    fn send(fd: std.c.fd_t, bytes: []const u8) !void {
        var at: usize = 0;
        while (at < bytes.len) {
            const n = std.c.write(fd, bytes[at..].ptr, bytes.len - at);
            if (n <= 0) return error.WriteFailed;
            at += @intCast(n);
        }
    }

    fn welcome(fd: std.c.fd_t) !void {
        var buf: [wire.max_line]u8 = undefined;
        try send(fd, (wire.Answer{ .welcome = .{ .delivery = .strict } }).format(&buf));
    }

    /// One frame as a data item on the socket.
    fn sendFrame(fd: std.c.fd_t, out: *std.ArrayList(u8), index: u64, size: usize) !void {
        const frame = try encodeIndexed(out, index, size);
        const h = wire.Header.encode(.{ .len = @intCast(frame.len), .seq = index + 1 });
        try send(fd, &h);
        try send(fd, frame);
    }

    /// A `to_ring` item with `segment` attached.
    fn offer(fd: std.c.fd_t, segment: std.c.fd_t, o: wire.RingOffer) !void {
        var item: [wire.header_len + wire.RingOffer.len]u8 = undefined;
        item[0..wire.header_len].* = wire.Header.encode(.{ .len = wire.RingOffer.len, .kind = .to_ring, .count = 0, .seq = 0 });
        item[wire.header_len..].* = o.encode();
        try lib.ring.sendWithFd(fd, &item, segment);
    }
};

test "a subscriber that cannot map the ring it is offered reconnects without rings, and is served on its socket" {
    try startNode();
    defer qnnt.deinit();
    const topic = "test/ring/unmappable";
    var fake = try FakePublisher.start(topic, "unmappable");
    defer fake.stop();

    var check: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &check));
    defer _ = qnnt.removeSubscriber(topic);

    // First connection: it offers to read a ring, and is offered one it cannot map -- a
    // pipe, not a segment.
    var hello_buf: [256]u8 = undefined;
    const first = try fake.accept(5000);
    defer _ = std.c.close(first);
    try testing.expect(std.mem.indexOf(u8, try FakePublisher.readHello(first, &hello_buf), "ring=1") != null);
    try FakePublisher.welcome(first);
    var pipe_fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&pipe_fds));
    defer for (pipe_fds) |p| {
        _ = std.c.close(p);
    };
    try FakePublisher.offer(first, pipe_fds[0], .{ .capacity = 4 << 20, .control_bytes = @intCast(std.heap.pageSize()), .slot = 0 });

    // It hangs up, and comes back without offering.
    var b: [1]u8 = undefined;
    var pfd = [_]std.c.pollfd{.{ .fd = first, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), std.c.poll(&pfd, 1, 3000));
    try testing.expectEqual(@as(isize, 0), std.c.read(first, &b, 1));
    const second = try fake.accept(6000);
    defer _ = std.c.close(second);
    try testing.expect(std.mem.indexOf(u8, try FakePublisher.readHello(second, &hello_buf), "ring=0") != null);
    try FakePublisher.welcome(second);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (0..5) |i| try FakePublisher.sendFrame(second, &out, i, 64 * 1024);
    try testing.expect(check.waitFor(5, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
}

test "a publisher that dies mid-ring: what it wrote is read, then the subscriber reconnects" {
    try startNode();
    defer qnnt.deinit();
    const topic = "test/ring/crash";
    var fake = try FakePublisher.start(topic, "crash");
    defer fake.stop();

    var check: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &check));
    defer _ = qnnt.removeSubscriber(topic);

    var hello_buf: [256]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    {
        const conn = try fake.accept(5000);
        try testing.expect(std.mem.indexOf(u8, try FakePublisher.readHello(conn, &hello_buf), "ring=1") != null);
        try FakePublisher.welcome(conn);
        var w = try lib.ring.Writer.create(lib.ring.min_capacity);
        const slot = w.claim(1).?;
        try FakePublisher.offer(conn, w.fd, .{ .capacity = w.capacity, .control_bytes = w.control_bytes, .slot = slot });
        for (0..10) |i| {
            w.write(i + 1, 1, 0, &.{try encodeIndexed(&out, i, 64 * 1024)});
        }
        const bell = wire.Header.encode(.{ .len = 0, .kind = .bell, .count = 0, .seq = 0 });
        try FakePublisher.send(conn, &bell);
        // The crash: socket gone, mapping gone, segment descriptor gone, no hand-back
        // record. Only the subscriber's own mapping keeps the memory.
        _ = std.c.close(conn);
        w.destroy();
    }
    // Everything written before the crash is read, from the ring.
    try testing.expect(check.waitFor(10, 5000));
    try testing.expectEqual(@as(u64, 9), check.last.load(.monotonic));

    // Then it comes back, still offering to read a ring: the crash was not its failure.
    const conn = try fake.accept(6000);
    defer _ = std.c.close(conn);
    try testing.expect(std.mem.indexOf(u8, try FakePublisher.readHello(conn, &hello_buf), "ring=1") != null);
    try FakePublisher.welcome(conn);
    for (10..15) |i| try FakePublisher.sendFrame(conn, &out, i, 64 * 1024);
    try testing.expect(check.waitFor(15, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    try testing.expectEqual(@as(u64, 14), check.last.load(.monotonic));
}

test "a message over the ring cap goes over the socket, and the topic returns to a ring after" {
    try testing.expect(qnnt.setRingThreshold(ring_threshold));
    defer _ = qnnt.setRingThreshold(0);
    try testing.expect(qnnt.setRingMaxBytes(4 << 20));
    defer _ = qnnt.setRingMaxBytes(64 << 20);
    try startNode();
    defer qnnt.deinit();

    const topic = "test/ring/cap";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    var check: FrameCheck = .{};
    try testing.expect(qnnt.subscribeFrames(topic, &FrameCheck.handler, &check));
    try waitForCount(topic, 1);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var index: u64 = 0;
    while (index < 10) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    try testing.expectEqual(@as(u32, 4 << 20), lib.ringInfoFn(topic).capacity);
    // 3 MiB needs a 32 MiB ring; the cap is 4. Hand back, and send it on the socket.
    try publishIndexed(topic, &out, index, 3 << 20);
    index += 1;
    const over = lib.ringInfoFn(topic);
    try testing.expectEqual(@as(u32, 0), over.capacity);
    try testing.expectEqual(@as(u64, 1), over.handbacks);
    // The next one that fits moves the topic to a ring again.
    while (index < 20) : (index += 1) try publishIndexed(topic, &out, index, 64 * 1024);
    const back = lib.ringInfoFn(topic);
    try testing.expectEqual(@as(u32, 4 << 20), back.capacity);
    try testing.expectEqual(@as(u64, 2), back.upgrades);
    try testing.expectEqual(@as(usize, 1), back.readers);

    try testing.expect(check.waitFor(20, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    try testing.expectEqual(@as(u64, 19), check.last.load(.monotonic));
}

// ---------------------------------------------------------------- receive / transmit
//
// proposals/receive-transmit.md, phase 1. Every frame carries its index, as in the ring
// tests, so a message lost, reordered or damaged shows; the receiver's checker also checks
// each connection's sequence numbers start at 1 and have no gap.

const RxCheck = struct {
    got: std.atomic.Value(u64) = .init(0),
    bad: std.atomic.Value(u64) = .init(0),
    /// While false the handler holds the receiver's thread, consuming nothing.
    open: std.atomic.Value(bool) = .init(true),
    delay_us: u64 = 0,
    // Written only on the receiver's thread; read by the test after `waitFor`.
    ids: [8]u64 = @splat(0),
    next_index: [8]u64 = @splat(0),
    next_seq: [8]u64 = @splat(0),
    order: [2048]u8 = undefined,
    order_len: usize = 0,

    fn handler(_: []const u8, frame: told.Frame, from: *const qnnt.TransmitterInfo, context: ?*anyopaque) void {
        const self: *RxCheck = @ptrCast(@alignCast(context.?));
        while (!self.open.load(.acquire)) qnnt.sleepMs(1);
        if (self.delay_us != 0) qnnt.sleepUs(self.delay_us);
        const slot = for (&self.ids, 0..) |*id, i| {
            if (id.* == from.id) break i;
            if (id.* == 0) {
                id.* = from.id;
                self.next_seq[i] = 1;
                self.next_index[i] = std.math.maxInt(u64);
                break i;
            }
        } else {
            _ = self.bad.fetchAdd(1, .monotonic);
            return;
        };
        if (from.seq != self.next_seq[slot]) _ = self.bad.fetchAdd(1, .monotonic);
        self.next_seq[slot] = from.seq + 1;
        const b = frame.asBuffer() catch {
            _ = self.bad.fetchAdd(1, .monotonic);
            return;
        };
        if (b.len < 8) {
            _ = self.bad.fetchAdd(1, .monotonic);
            return;
        }
        const index = std.mem.readInt(u64, b[0..8], .little);
        const want = self.next_index[slot];
        if (want != std.math.maxInt(u64) and index != want) _ = self.bad.fetchAdd(1, .monotonic);
        self.next_index[slot] = index + 1;
        for (b[8..]) |byte| if (byte != @as(u8, @truncate(index))) {
            _ = self.bad.fetchAdd(1, .monotonic);
            break;
        };
        if (self.order_len < self.order.len) {
            self.order[self.order_len] = @intCast(slot);
            self.order_len += 1;
        }
        _ = self.got.fetchAdd(1, .release);
    }

    fn waitFor(self: *RxCheck, n: u64, ms: usize) bool {
        var waited: usize = 0;
        while (self.got.load(.acquire) < n) : (waited += 10) {
            if (waited >= ms) return false;
            qnnt.sleepMs(10);
        }
        return true;
    }
};

fn waitForReceiver(name: []const u8, ms: usize) !void {
    var cmd_buf: [128]u8 = undefined;
    var reply_buf: [512]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cmd_buf, "rx-find {s}", .{name});
    var waited: usize = 0;
    while (waited < ms) : (waited += 20) {
        const reply = qnnt.registryCommand(cmd, &reply_buf) catch "";
        if (std.mem.startsWith(u8, reply, "tcp://")) return;
        qnnt.sleepMs(20);
    }
    return error.NoReceiver;
}

fn waitConnected(tx: *qnnt.Transmitter, ms: usize) !void {
    var waited: usize = 0;
    while (!tx.connected()) : (waited += 10) {
        if (waited >= ms) return error.NotConnected;
        qnnt.sleepMs(10);
    }
}

/// The receiver's TCP endpoint, from `rx-find`.
fn receiverEndpoint(name: []const u8) !std.Io.net.IpAddress {
    var cmd_buf: [128]u8 = undefined;
    var reply_buf: [512]u8 = undefined;
    const reply = try qnnt.registryCommand(try std.fmt.bufPrint(&cmd_buf, "rx-find {s}", .{name}), &reply_buf);
    var lines = std.mem.splitScalar(u8, reply, '\n');
    const first = std.mem.trim(u8, lines.first(), " \r");
    if (!std.mem.startsWith(u8, first, "tcp://")) return error.NoReceiver;
    const text = first["tcp://".len..];
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.BadEndpoint;
    return std.Io.net.IpAddress.parse(text[0..colon], try std.fmt.parseInt(u16, text[colon + 1 ..], 10));
}

/// A transmitter played by hand: connect, send `line`, read the answer.
fn rawTransmitter(addr: std.Io.net.IpAddress, line: []const u8, answer_buf: []u8) !struct { conn: std.Io.net.Stream, answer: wire.Answer } {
    var conn = try addr.connect(lib.io, .{ .mode = .stream });
    errdefer conn.close(lib.io);
    var w = conn.writer(lib.io, &.{});
    try w.interface.writeAll(line);
    const answer = wire.Answer.parse(try readLine(conn, answer_buf)) orelse return error.NotAnAnswer;
    return .{ .conn = conn, .answer = answer };
}

/// True once the peer has closed `conn`, within `ms`.
fn closedByPeer(conn: std.Io.net.Stream, ms: i32) bool {
    var buf: [256]u8 = undefined;
    const deadline = qnnt.nowMicros() + @as(i64, ms) * 1000;
    while (qnnt.nowMicros() < deadline) {
        var pfd = [_]std.c.pollfd{.{ .fd = conn.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&pfd, 1, 100) != 1) continue;
        const n = std.c.read(conn.socket.handle, &buf, buf.len);
        if (n <= 0) return true;
    }
    return false;
}

test "a transmitter's frames reach the receiver in order, numbered from 1, and both sides hear of it" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    const name = "test/rx/basic";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{}, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // More than one window (32), so credit has to come back for it to finish.
    for (0..200) |i| try tx.transmit(try encodeIndexed(&out, i, 1000), 3000);
    try testing.expect(check.waitFor(200, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    try testing.expect(EventLog.seen(.receiver_attached, name));
    try testing.expect(EventLog.seen(.transmitter_attached, name));

    // The directory knows it as a receiver, with its contract, and no other verb takes it.
    var buf: [512]u8 = undefined;
    const found = try qnnt.registryCommand("rx-find " ++ name, &buf);
    try testing.expect(std.mem.indexOf(u8, found, "credit=32") != null);
    try testing.expect(std.mem.indexOf(u8, found, "framing=told") != null);
    try testing.expect(std.mem.indexOf(u8, found, "v=2") != null);
    try testing.expect(std.mem.indexOf(u8, try qnnt.registryCommand("sub " ++ name, &buf), "is a receiver, not a topic") != null);
    try testing.expect(std.mem.indexOf(u8, try qnnt.registryCommand("rpc-find " ++ name, &buf), "is a receiver, not a procedure") != null);
}

test "a transmitter never has more in flight than its credit, and waits or would block without it" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    const name = "test/rx/credit";
    var check: RxCheck = .{};
    check.open.store(false, .release);
    // Opened on the way out too, or a failed check below leaves the receiver's thread in
    // the handler and the node's deinit waiting on it for ever.
    defer check.open.store(true, .release);
    try testing.expect(qnnt.addReceiver(name, .{ .credit = 4 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();
    try waitConnected(tx, 3000);
    try testing.expectEqual(@as(u32, 4), tx.availableCredit());

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // The handler holds the first message, so nothing is consumed and no credit returns:
    // exactly the window goes out.
    for (0..4) |i| try testing.expectEqual(qnnt.TryTransmit.ok, tx.tryTransmit(try encodeIndexed(&out, i, 100)));
    try testing.expectEqual(qnnt.TryTransmit.would_block, tx.tryTransmit(try encodeIndexed(&out, 4, 100)));
    try testing.expectError(error.TimedOut, tx.transmit(try encodeIndexed(&out, 4, 100), 200));
    try testing.expectEqual(@as(u64, 0), check.got.load(.monotonic));

    // Consuming returns credit, and the transmitter that found none is told.
    check.open.store(true, .release);
    try tx.transmit(try encodeIndexed(&out, 4, 100), 3000);
    for (5..40) |i| try tx.transmit(try encodeIndexed(&out, i, 100), 3000);
    try testing.expect(check.waitFor(40, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    var waited: usize = 0;
    while (!EventLog.seen(.credit_available, name) and waited < 2000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expect(EventLog.seen(.credit_available, name));
}

const Blaster = struct {
    tx: *qnnt.Transmitter,
    first: u64,
    count: u64,
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Blaster) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        for (0..self.count) |i| {
            const frame = encodeIndexed(&out, self.first + i, 200) catch {
                self.failed.store(true, .release);
                return;
            };
            self.tx.transmit(frame, 5000) catch {
                self.failed.store(true, .release);
                return;
            };
        }
    }
};

test "two busy transmitters take turns at the receiver" {
    try startNode();
    defer qnnt.deinit();

    const name = "test/rx/fair";
    var check: RxCheck = .{ .delay_us = 300 };
    try testing.expect(qnnt.addReceiver(name, .{ .credit = 16 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    const a = qnnt.openTransmitter(name, .{}).?;
    defer a.close();
    const b = qnnt.openTransmitter(name, .{}).?;
    defer b.close();
    try waitConnected(a, 3000);
    try waitConnected(b, 3000);

    var ba: Blaster = .{ .tx = a, .first = 0, .count = 400 };
    var bb: Blaster = .{ .tx = b, .first = 0, .count = 400 };
    const ta = try std.Thread.spawn(.{}, Blaster.run, .{&ba});
    const tb = try std.Thread.spawn(.{}, Blaster.run, .{&bb});
    ta.join();
    tb.join();
    try testing.expect(!ba.failed.load(.acquire) and !bb.failed.load(.acquire));
    try testing.expect(check.waitFor(800, 5000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));

    // While both have messages waiting, neither is served many times in a row. The window
    // checked is the middle, where both are surely backlogged.
    const order = check.order[200..600];
    var longest: usize = 1;
    var run: usize = 1;
    for (order[1..], 0..) |slot, i| {
        run = if (slot == order[i]) run + 1 else 1;
        longest = @max(longest, run);
    }
    try testing.expect(longest <= 6);
}

test "a receiver drops a transmitter that breaks the rules, and serves the others" {
    try startNode();
    defer qnnt.deinit();

    const name = "test/rx/rules";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{ .credit = 4, .max_bytes = 4096 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    const addr = try receiverEndpoint(name);
    var line_buf: [wire.max_line]u8 = undefined;
    const line = (wire.Transmit{ .name = name }).format(&line_buf).?;
    var answer_buf: [wire.max_line]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    const Case = struct { count: u16, seq: u64, garbage: bool };
    for ([_]Case{
        .{ .count = 5, .seq = 1, .garbage = false }, // more messages than its credit
        .{ .count = 1, .seq = 7, .garbage = false }, // a gap in its numbers
        .{ .count = 1, .seq = 1, .garbage = true }, // not a TOLD frame
    }) |case| {
        const raw = try rawTransmitter(addr, line, &answer_buf);
        defer raw.conn.close(lib.io);
        try testing.expectEqual(@as(u32, 4), raw.answer.welcome.credit);
        try testing.expectEqual(@as(u32, 4096), raw.answer.welcome.max);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        for (0..case.count) |i| {
            if (case.garbage) {
                try body.appendSlice(testing.allocator, &.{ 0xF0, 1, 2, 3 });
            } else {
                try body.appendSlice(testing.allocator, try encodeIndexed(&out, i, 100));
            }
        }
        const h = (wire.Header{ .len = @intCast(body.items.len), .count = case.count, .seq = case.seq }).encode();
        var w = raw.conn.writer(lib.io, &.{});
        try w.interface.writeAll(&h);
        try w.interface.writeAll(body.items);
        try testing.expect(closedByPeer(raw.conn, 3000));
    }
    try testing.expectEqual(@as(u64, 0), check.got.load(.monotonic));

    // Several messages in one item, within the window, as a coalescing transmitter sends
    // them: each reaches the handler with its own number.
    {
        const raw = try rawTransmitter(addr, line, &answer_buf);
        defer raw.conn.close(lib.io);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        for (0..3) |i| try body.appendSlice(testing.allocator, try encodeIndexed(&out, i, 100));
        const h = (wire.Header{ .len = @intCast(body.items.len), .count = 3, .seq = 1 }).encode();
        var w = raw.conn.writer(lib.io, &.{});
        try w.interface.writeAll(&h);
        try w.interface.writeAll(body.items);
        try testing.expect(check.waitFor(3, 3000));
        try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    }

    // A transmitter that keeps to the rules is still served.
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();
    for (0..10) |i| try tx.transmit(try encodeIndexed(&out, i, 100), 3000);
    try testing.expect(check.waitFor(13, 3000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    // And one over the receiver's limit never leaves.
    try testing.expectError(error.TooLarge, tx.transmit(try encodeIndexed(&out, 10, 8000), 1000));
    try testing.expectError(error.NotAFrame, tx.transmit("not a frame", 1000));
}

test "a subscriber that reaches a receiver, and a transmitter that reaches a publisher, are refused by name" {
    try startNode();
    defer qnnt.deinit();

    const name = "test/rx/misdirected";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{}, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var line_buf: [wire.max_line]u8 = undefined;
    var answer_buf: [wire.max_line]u8 = undefined;

    {
        const raw = try rawTransmitter(try receiverEndpoint(name), (wire.Hello{}).format(&line_buf), &answer_buf);
        defer raw.conn.close(lib.io);
        try testing.expect(raw.answer == .refuse);
        try testing.expect(std.mem.startsWith(u8, raw.answer.refuse, wire.refuse_not_a_topic));
    }

    const topic = "test/rx/a-topic";
    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    {
        const ep = try publisherEndpoint(topic);
        const raw = try rawTransmitter(ep.addr, (wire.Transmit{ .name = topic }).format(&line_buf).?, &answer_buf);
        defer raw.conn.close(lib.io);
        try testing.expect(raw.answer == .refuse);
        try testing.expect(std.mem.startsWith(u8, raw.answer.refuse, wire.refuse_not_a_receiver));
    }
    // rx-find will not hand a transmitter a publisher.
    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try qnnt.registryCommand("rx-find " ++ topic, &buf), "is a topic, not a receiver") != null);
}

test "a transmitter whose receiver is something else, or wants another schema, is refused and says why once" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // Another schema.
    const name = "test/rx/schema";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{ .schema = "arm/2" }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    {
        const tx = qnnt.openTransmitter(name, .{ .schema = "arm/1" }).?;
        defer tx.close();
        try testing.expectError(error.TimedOut, tx.transmit(try encodeIndexed(&out, 0, 100), 500));
        try testing.expect(EventLog.seen(.transmit_refused, name));
    }
    {
        const tx = qnnt.openTransmitter(name, .{ .schema = "arm/2" }).?;
        defer tx.close();
        try tx.transmit(try encodeIndexed(&out, 0, 100), 3000);
        try testing.expect(check.waitFor(1, 3000));
    }

    // A directory entry that says receiver, in front of something that answers with data,
    // as a publisher older than the refusal would.
    const odd = "test/rx/odd";
    var fake = try FakePublisher.start(odd, "rx-odd");
    defer fake.stop();
    var cmd_buf: [256]u8 = undefined;
    var reply_buf: [256]u8 = undefined;
    _ = try qnnt.registryCommand(try std.fmt.bufPrint(&cmd_buf, "rx {s} tcp://127.0.0.1:9 unix://{s} v=2", .{ odd, fake.path() }), &reply_buf);
    const tx = qnnt.openTransmitter(odd, .{}).?;
    defer tx.close();
    const conn = try fake.accept(5000);
    defer _ = std.c.close(conn);
    var hello_buf: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try FakePublisher.readHello(conn, &hello_buf), "transmit " ++ odd) != null);
    var data_out: std.ArrayList(u8) = .empty;
    defer data_out.deinit(testing.allocator);
    try FakePublisher.send(conn, try encodeIndexed(&data_out, 0, 100));
    var waited: usize = 0;
    while (!EventLog.seen(.transmit_refused, odd) and waited < 3000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expect(EventLog.seen(.transmit_refused, odd));
    try testing.expect(!tx.connected());
}

test "a transmitter follows its receiver through a restart, numbering from 1 again" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    const name = "test/rx/restart";
    var first: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{}, &RxCheck.handler, &first));
    try waitForReceiver(name, 3000);
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (0..5) |i| try tx.transmit(try encodeIndexed(&out, i, 100), 3000);
    try testing.expect(first.waitFor(5, 3000));

    try testing.expect(qnnt.removeReceiver(name));
    var waited: usize = 0;
    while (!EventLog.seen(.receiver_detached, name) and waited < 3000) : (waited += 10) qnnt.sleepMs(10);
    try testing.expect(EventLog.seen(.receiver_detached, name));
    try testing.expect(EventLog.seen(.transmitter_detached, name));
    try testing.expectError(error.TimedOut, tx.transmit(try encodeIndexed(&out, 5, 100), 100));

    var second: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{}, &RxCheck.handler, &second));
    for (5..10) |i| try tx.transmit(try encodeIndexed(&out, i, 100), 8000);
    try testing.expect(second.waitFor(5, 3000));
    // RxCheck starts each new connection at seq 1 and counts anything else as bad.
    try testing.expectEqual(@as(u64, 0), second.bad.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), first.bad.load(.monotonic));
}

const BlockedTransmit = struct {
    tx: *qnnt.Transmitter,
    result: ?qnnt.TransmitError = null,
    returned_us: i64 = 0,

    fn run(self: *BlockedTransmit) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        const frame = encodeIndexed(&out, 0, 100) catch return;
        self.tx.transmit(frame, 10_000) catch |err| {
            self.result = err;
        };
        self.returned_us = qnnt.nowMicros();
    }
};

test "closing a transmitter releases a caller waiting for credit, and one closed after deinit is only freed" {
    try startNode();
    const tx = qnnt.openTransmitter("test/rx/nobody", .{}).?;
    var blocked: BlockedTransmit = .{ .tx = tx };
    const t = try std.Thread.spawn(.{}, BlockedTransmit.run, .{&blocked});
    qnnt.sleepMs(100);
    const closed_us = qnnt.nowMicros();
    tx.close();
    t.join();
    try testing.expectEqual(@as(?qnnt.TransmitError, error.Closed), blocked.result);
    try testing.expect(blocked.returned_us - closed_us < 1_000_000);

    const late = qnnt.openTransmitter("test/rx/nobody", .{}).?;
    qnnt.deinit();
    late.close();
    try testing.expect(qnnt.openTransmitter("test/rx/nobody", .{}) == null);
}

// ---------------------------------------------------------------- departed subscribers
//
// A subscriber never writes after its handshake, so a publisher that does not publish has
// no write to fail and, before these, never learned that one had gone: a topic published
// rarely kept every departed subscriber's socket, one per reconnect, until the process ran
// out of descriptors (seen on a Raspberry Pi with an event topic, 384 of them in 22 hours).

const ConnectCount = struct {
    var connected = std.atomic.Value(u64).init(0);
    var disconnected = std.atomic.Value(u64).init(0);
    var topic_buf: [64]u8 = undefined;
    var topic_len: usize = 0;

    fn watch(topic: []const u8) void {
        @memcpy(topic_buf[0..topic.len], topic);
        topic_len = topic.len;
        connected.store(0, .monotonic);
        disconnected.store(0, .monotonic);
    }

    fn record(event: qnnt.Event, topic: []const u8, _: []const u8, _: usize, _: ?*anyopaque) void {
        if (!std.mem.eql(u8, topic, topic_buf[0..topic_len])) return;
        switch (event) {
            .subscriber_connected => _ = connected.fetchAdd(1, .release),
            .subscriber_disconnected => _ = disconnected.fetchAdd(1, .release),
            else => {},
        }
    }

    fn waitConnected(n: u64, ms: usize) bool {
        var waited: usize = 0;
        while (connected.load(.acquire) < n) : (waited += 10) {
            if (waited >= ms) return false;
            qnnt.sleepMs(10);
        }
        return true;
    }
};

test "subscribers that come and go on a topic never published do not pile up" {
    try startNode();
    defer qnnt.deinit();
    const topic = "test/leak/quiet";
    ConnectCount.watch(topic);
    qnnt.setEventHandler(ConnectCount.record, null);
    defer qnnt.setEventHandler(null, null);

    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);

    // One cycle first, so whatever the library opens once and keeps is in the baseline.
    try testing.expect(qnnt.subscribe(topic, &onMessage, null));
    try testing.expect(ConnectCount.waitConnected(1, 5000));
    try testing.expect(qnnt.removeSubscriber(topic));
    const before = openDescriptors();

    // Nothing is ever published: the departures can only be found by looking.
    const cycles = 20;
    for (0..cycles) |i| {
        try testing.expect(qnnt.subscribe(topic, &onMessage, null));
        try testing.expect(ConnectCount.waitConnected(i + 2, 5000));
        try testing.expect(qnnt.removeSubscriber(topic));
    }
    // Each arrival clears out those that left before it, so at most the last is counted.
    try testing.expect(qnnt.subscriberCount(topic) <= 1);
    const after = openDescriptors();
    if (after > before + 2) {
        std.debug.print("descriptors: {d} before {d} cycles, {d} after\n", .{ before, cycles, after });
        return error.DescriptorLeak;
    }
}

test "a publisher notices a subscriber has gone without publishing, and says so" {
    try startNode();
    defer qnnt.deinit();
    const topic = "test/leak/sweep";
    ConnectCount.watch(topic);
    qnnt.setEventHandler(ConnectCount.record, null);
    defer qnnt.setEventHandler(null, null);

    try testing.expect(qnnt.runPublisher(topic, null, null, null));
    try waitForTopic(topic, true, 3000);
    try testing.expect(qnnt.subscribe(topic, &onMessage, null));
    try testing.expect(ConnectCount.waitConnected(1, 5000));
    try testing.expect(qnnt.removeSubscriber(topic));

    // No one else arrives either: the publisher's own periodic look finds it.
    var waited: usize = 0;
    while (qnnt.subscriberCount(topic) != 0) : (waited += 50) {
        if (waited > 6000) return error.SubscriberNeverDropped;
        qnnt.sleepMs(50);
    }
    try testing.expectEqual(@as(u64, 1), ConnectCount.disconnected.load(.acquire));
}

// -- exclusive receivers (phase 2) -------------------------------------------------------

fn waitEvent(event: qnnt.Event, topic: []const u8, ms: usize) bool {
    var waited: usize = 0;
    while (!EventLog.seen(event, topic)) : (waited += 10) {
        if (waited >= ms) return false;
        qnnt.sleepMs(10);
    }
    return true;
}

/// Reads one item from a hand-played transmitter's connection: its header and body.
fn readItem(conn: std.Io.net.Stream, body: []u8) !struct { header: wire.Header, body: []const u8 } {
    var h: [wire.header_len]u8 = undefined;
    try readExact(conn, &h);
    const header = wire.Header.decode(&h);
    if (header.len > body.len) return error.TooLarge;
    try readExact(conn, body[0..header.len]);
    return .{ .header = header, .body = body[0..header.len] };
}

test "an exclusive receiver has one holder: the same priority is refused, a higher one takes over" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    const name = "test/rx/exclusive";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{ .mode = .exclusive, .lease_ms = 5000 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try qnnt.registryCommand("rx-find " ++ name, &buf), "mode=exclusive") != null);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const first = qnnt.openTransmitter(name, .{ .priority = 3 }).?;
    defer first.close();
    try first.transmit(try encodeIndexed(&out, 0, 100), 3000);
    try testing.expectEqual(@as(u32, 5000), first.lease());

    // A peer of the same priority never takes it.
    const peer = qnnt.openTransmitter(name, .{ .priority = 3 }).?;
    try testing.expectError(error.TimedOut, peer.transmit(try encodeIndexed(&out, 0, 100), 500));
    try testing.expect(EventLog.seen(.transmit_refused, name));
    peer.close();
    try first.transmit(try encodeIndexed(&out, 1, 100), 3000);

    // A higher one does, and the holder is told why.
    const boss = qnnt.openTransmitter(name, .{ .priority = 9 }).?;
    defer boss.close();
    try boss.transmit(try encodeIndexed(&out, 100, 100), 3000);
    try testing.expect(waitEvent(.lease_lost, name, 3000));
    try testing.expect(waitEvent(.receiver_detached, name, 3000));
    for (101..110) |i| try boss.transmit(try encodeIndexed(&out, i, 100), 3000);
    try testing.expect(check.waitFor(12, 3000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    // The one it took over from cannot take it back: it is refused while the boss holds it.
    // The boss renews its lease first: on a loaded machine the steps above can take long
    // enough for it to expire, and then the input is free and taking it back is right.
    try testing.expectEqual(qnnt.TryTransmit.ok, boss.heartbeat());
    try testing.expectError(error.TimedOut, first.transmit(try encodeIndexed(&out, 2, 100), 2500));
}

test "a holder that falls silent loses the input: the receiver hears lease_expired, the holder lease_lost" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    const name = "test/rx/lease";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{ .mode = .exclusive, .lease_ms = 200 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // On the wire first: a hand-played holder that says nothing is sent `lease_lost
    // expired`, then closed.
    {
        var line_buf: [wire.max_line]u8 = undefined;
        var answer_buf: [wire.max_line]u8 = undefined;
        const raw = try rawTransmitter(try receiverEndpoint(name), (wire.Transmit{ .name = name }).format(&line_buf).?, &answer_buf);
        defer raw.conn.close(lib.io);
        try testing.expectEqual(@as(u32, 200), raw.answer.welcome.lease_ms);
        const t0 = qnnt.nowMicros();
        var body: [64]u8 = undefined;
        const item = try readItem(raw.conn, &body);
        const silent_ms = @divTrunc(qnnt.nowMicros() - t0, 1000);
        try testing.expectEqual(wire.Kind.lease_lost, item.header.kind);
        try testing.expectEqualStrings(wire.lease_expired, item.body);
        try testing.expect(silent_ms >= 150 and silent_ms < 1000);
        try testing.expect(closedByPeer(raw.conn, 2000));
        try testing.expect(waitEvent(.lease_expired, name, 1000));
    }

    // With heartbeats, a second of saying nothing else keeps it.
    EventLog.reset();
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();
    try tx.transmit(try encodeIndexed(&out, 0, 100), 3000);
    for (0..20) |_| {
        try testing.expectEqual(qnnt.TryTransmit.ok, tx.heartbeat());
        qnnt.sleepMs(50);
    }
    try testing.expect(!EventLog.seen(.lease_expired, name));
    try tx.transmit(try encodeIndexed(&out, 1, 100), 3000);

    // Without them it goes, and the transmitter is told.
    qnnt.sleepMs(600);
    try testing.expect(waitEvent(.lease_expired, name, 1000));
    try testing.expect(waitEvent(.lease_lost, name, 1000));
    try testing.expect(check.waitFor(2, 1000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
}

test "a holder waiting for credit keeps its lease, and one that closes frees the input at once" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);

    const name = "test/rx/lease-credit";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{ .mode = .exclusive, .lease_ms = 200, .credit = 1 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const tx = qnnt.openTransmitter(name, .{}).?;
    var closed = false;
    defer if (!closed) tx.close();

    // The handler holds the only message it has credit for, so the next transmit waits,
    // for longer than the lease, sending heartbeats as it does.
    check.open.store(false, .release);
    defer check.open.store(true, .release);
    try tx.transmit(try encodeIndexed(&out, 0, 100), 3000);
    try testing.expectError(error.TimedOut, tx.transmit(try encodeIndexed(&out, 1, 100), 800));
    check.open.store(true, .release);
    try tx.transmit(try encodeIndexed(&out, 1, 100), 3000);
    try testing.expect(check.waitFor(2, 3000));
    try testing.expect(!EventLog.seen(.lease_expired, name));

    // Closing frees it without waiting out the lease: the next transmitter is welcomed.
    tx.close();
    closed = true;
    try testing.expect(waitEvent(.transmitter_detached, name, 2000));
    var line_buf: [wire.max_line]u8 = undefined;
    var answer_buf: [wire.max_line]u8 = undefined;
    const raw = try rawTransmitter(try receiverEndpoint(name), (wire.Transmit{ .name = name }).format(&line_buf).?, &answer_buf);
    defer raw.conn.close(lib.io);
    try testing.expect(raw.answer == .welcome);
}

// -- keep_last receivers (phase 3) -------------------------------------------------------

/// A `keep_last` receiver's checker: indices only ever increase (a skip is allowed, going
/// back or repeating is not), and every payload byte is as sent.
const LossyCheck = struct {
    got: std.atomic.Value(u64) = .init(0),
    bad: std.atomic.Value(u64) = .init(0),
    last: std.atomic.Value(u64) = .init(0),
    first: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    open: std.atomic.Value(bool) = .init(true),
    next: u64 = 0,

    fn handler(_: []const u8, frame: told.Frame, _: *const qnnt.TransmitterInfo, context: ?*anyopaque) void {
        const self: *LossyCheck = @ptrCast(@alignCast(context.?));
        while (!self.open.load(.acquire)) qnnt.sleepMs(1);
        const b = frame.asBuffer() catch {
            _ = self.bad.fetchAdd(1, .monotonic);
            return;
        };
        const index = std.mem.readInt(u64, b[0..8], .little);
        if (index < self.next) _ = self.bad.fetchAdd(1, .monotonic);
        self.next = index + 1;
        for (b[8..]) |byte| if (byte != @as(u8, @truncate(index))) {
            _ = self.bad.fetchAdd(1, .monotonic);
            break;
        };
        if (self.first.load(.monotonic) == std.math.maxInt(u64)) self.first.store(index, .monotonic);
        self.last.store(index, .monotonic);
        _ = self.got.fetchAdd(1, .release);
    }

    fn waitLast(self: *LossyCheck, index: u64, ms: usize) bool {
        var waited: usize = 0;
        while (self.got.load(.acquire) == 0 or self.last.load(.monotonic) != index) : (waited += 10) {
            if (waited >= ms) return false;
            qnnt.sleepMs(10);
        }
        return true;
    }
};

/// Sums what `messages_skipped` reports for one name, and passes every event to EventLog.
const SkipLog = struct {
    var total = std.atomic.Value(u64).init(0);
    var name_buf: [64]u8 = undefined;
    var name_len: usize = 0;

    fn watch(name: []const u8) void {
        @memcpy(name_buf[0..name.len], name);
        name_len = name.len;
        total.store(0, .monotonic);
        EventLog.reset();
    }

    fn record(event: qnnt.Event, topic: []const u8, peer: []const u8, n: usize, ctx: ?*anyopaque) void {
        EventLog.record(event, topic, peer, n, ctx);
        if (event == .messages_skipped and std.mem.eql(u8, topic, name_buf[0..name_len])) _ = total.fetchAdd(n, .release);
    }

    fn waitTotal(want: u64, ms: usize) bool {
        var waited: usize = 0;
        while (total.load(.acquire) < want) : (waited += 10) {
            if (waited >= ms) return false;
            qnnt.sleepMs(10);
        }
        return true;
    }
};

test "a keep_last receiver gets the newest value: the transmitter never waits, and both count what was skipped" {
    try startNode();
    defer qnnt.deinit();
    const name = "test/rx/setpoint";
    SkipLog.watch(name);
    qnnt.setEventHandler(SkipLog.record, null);
    defer qnnt.setEventHandler(null, null);

    var check: LossyCheck = .{};
    check.open.store(false, .release);
    defer check.open.store(true, .release);
    try testing.expect(qnnt.addReceiver(name, .{ .delivery = .keep_last, .keep = 1, .credit = 1 }, &LossyCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try qnnt.registryCommand("rx-find " ++ name, &buf), "delivery=keep_last") != null);

    // The transmitter states nothing and follows the receiver.
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();
    try waitConnected(tx, 3000);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const t0 = qnnt.nowMicros();
    // The handler holds the first, so there is no credit for the rest: a strict transmit
    // would wait out its timeout on the second.
    for (0..100) |i| try tx.transmit(try encodeIndexed(&out, i, 200), 5000);
    try testing.expect(qnnt.nowMicros() - t0 < 1_000_000);
    try testing.expectEqual(@as(u64, 98), tx.dropped());

    // Released, the receiver gets the newest, sent by the transmitter's own thread when
    // credit comes back: nobody calls transmit again.
    check.open.store(true, .release);
    try testing.expect(check.waitLast(99, 3000));
    try testing.expectEqual(@as(u64, 2), check.got.load(.acquire));
    try testing.expectEqual(@as(u64, 0), check.first.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
    try testing.expect(SkipLog.waitTotal(98, 3000));
}

test "keep_last with room for several: what arrives and what was skipped add up to what was sent" {
    try startNode();
    defer qnnt.deinit();
    const name = "test/rx/keep4";
    SkipLog.watch(name);
    qnnt.setEventHandler(SkipLog.record, null);
    defer qnnt.setEventHandler(null, null);

    var check: LossyCheck = .{};
    check.open.store(false, .release);
    defer check.open.store(true, .release);
    try testing.expect(qnnt.addReceiver(name, .{ .delivery = .keep_last, .keep = 4, .credit = 2 }, &LossyCheck.handler, &check));
    try waitForReceiver(name, 3000);
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();
    try waitConnected(tx, 3000);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (0..50) |i| try tx.transmit(try encodeIndexed(&out, i, 200), 5000);
    check.open.store(true, .release);
    try testing.expect(check.waitLast(49, 3000));
    const got = check.got.load(.acquire);
    try testing.expect(SkipLog.waitTotal(50 - got, 3000));
    try testing.expectEqual(@as(u64, 50), got + SkipLog.total.load(.acquire));
    try testing.expectEqual(tx.dropped(), SkipLog.total.load(.acquire));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
}

test "a transmitter that insists on the other delivery is refused; one held before a receiver exists is sent when one does" {
    try startNode();
    defer qnnt.deinit();
    SkipLog.watch("test/rx/held");
    qnnt.setEventHandler(SkipLog.record, null);
    defer qnnt.setEventHandler(null, null);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    var strict_check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver("test/rx/strict-only", .{}, &RxCheck.handler, &strict_check));
    var lossy_check: LossyCheck = .{};
    try testing.expect(qnnt.addReceiver("test/rx/lossy-only", .{ .delivery = .keep_last }, &LossyCheck.handler, &lossy_check));
    try waitForReceiver("test/rx/strict-only", 3000);
    try waitForReceiver("test/rx/lossy-only", 3000);
    {
        const tx = qnnt.openTransmitter("test/rx/strict-only", .{ .delivery = .keep_last }).?;
        defer tx.close();
        var waited: usize = 0;
        while (!EventLog.seen(.transmit_refused, "test/rx/strict-only") and waited < 3000) : (waited += 10) qnnt.sleepMs(10);
        try testing.expect(EventLog.seen(.transmit_refused, "test/rx/strict-only"));
    }
    {
        const tx = qnnt.openTransmitter("test/rx/lossy-only", .{ .delivery = .strict }).?;
        defer tx.close();
        try testing.expectError(error.TimedOut, tx.transmit(try encodeIndexed(&out, 0, 100), 500));
        try testing.expect(EventLog.seen(.transmit_refused, "test/rx/lossy-only"));
    }

    // Asking for keep_last before there is a receiver: transmit holds the newest and
    // returns, and the receiver that appears later gets it.
    const tx = qnnt.openTransmitter("test/rx/held", .{ .delivery = .keep_last }).?;
    defer tx.close();
    for (0..10) |i| try tx.transmit(try encodeIndexed(&out, i, 100), 0);
    try testing.expectEqual(@as(u64, 9), tx.dropped());
    var held_check: LossyCheck = .{};
    try testing.expect(qnnt.addReceiver("test/rx/held", .{ .delivery = .keep_last }, &LossyCheck.handler, &held_check));
    try testing.expect(held_check.waitLast(9, 6000));
    try testing.expectEqual(@as(u64, 1), held_check.got.load(.acquire));
}

test "a keep_last receiver counts a gap, and drops a transmitter whose numbers go back" {
    try startNode();
    defer qnnt.deinit();
    const name = "test/rx/gaps";
    SkipLog.watch(name);
    qnnt.setEventHandler(SkipLog.record, null);
    defer qnnt.setEventHandler(null, null);

    var check: LossyCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{ .delivery = .keep_last, .keep = 2 }, &LossyCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var line_buf: [wire.max_line]u8 = undefined;
    var answer_buf: [wire.max_line]u8 = undefined;
    const raw = try rawTransmitter(try receiverEndpoint(name), (wire.Transmit{ .name = name }).format(&line_buf).?, &answer_buf);
    defer raw.conn.close(lib.io);
    try testing.expectEqual(wire.Delivery.keep_last, raw.answer.welcome.delivery);
    try testing.expectEqual(@as(u16, 2), raw.answer.welcome.keep);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var w = raw.conn.writer(lib.io, &.{});
    // 5 first, whatever it is; then 9, three skipped; then 7, which goes back.
    for ([_]u64{ 5, 9, 7 }, 0..) |seq, i| {
        const frame = try encodeIndexed(&out, i, 100);
        const h = (wire.Header{ .len = @intCast(frame.len), .seq = seq }).encode();
        try w.interface.writeAll(&h);
        try w.interface.writeAll(frame);
    }
    try testing.expect(closedByPeer(raw.conn, 3000));
    try testing.expectEqual(@as(u64, 2), check.got.load(.acquire));
    try testing.expect(SkipLog.waitTotal(3, 2000));
    try testing.expectEqual(@as(u64, 3), SkipLog.total.load(.acquire));
}

// -- queued receivers (phase 4) ----------------------------------------------------------

test "a queued receiver drops nothing when its queue is full: the transmitters wait instead" {
    try startNode();
    defer qnnt.deinit();
    try testing.expect(qnnt.reserveQueue(4));
    const name = "test/rx/queued";
    try testing.expect(qnnt.addReceiverQueue(name, .{ .credit = 8 }));
    try waitForReceiver(name, 3000);
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();

    const Sender = struct {
        fn run(t: *qnnt.Transmitter, failed: *std.atomic.Value(bool)) void {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            for (0..200) |i| t.transmit(encodeIndexed(&out, i, 300) catch unreachable, 10_000) catch {
                failed.store(true, .release);
                return;
            };
        }
    };
    var failed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Sender.run, .{ tx, &failed });

    var batch: [3]QueuedMessage = undefined;
    var next: u64 = 0;
    var waited: usize = 0;
    while (next < 200 and waited < 10_000) {
        // A slow drainer: two at a time, every few ms.
        const got = qnnt.poll(batch[0..2], 50);
        if (got.len == 0) waited += 50;
        for (got) |m| {
            try testing.expectEqualStrings(name, m.topic);
            const frame = try told.decode(m.data);
            const b = try frame.asBuffer();
            try testing.expectEqual(next, std.mem.readInt(u64, b[0..8], .little));
            next += 1;
        }
        qnnt.sleepMs(1);
    }
    thread.join();
    try testing.expect(!failed.load(.acquire));
    try testing.expectEqual(@as(u64, 200), next);
    try testing.expectEqual(@as(u64, 0), qnnt.queueDropped());

    // A receiver waiting for room still stops when asked.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (0..10) |i| try tx.transmit(try encodeIndexed(&out, i, 100), 3000);
    qnnt.sleepMs(100);
    const t0 = qnnt.nowMicros();
    try testing.expect(qnnt.removeReceiver(name));
    try testing.expect(qnnt.nowMicros() - t0 < 2_000_000);
}

test "a transmitter that closes straight after its last transmit loses nothing" {
    try startNode();
    defer qnnt.deinit();
    const name = "test/rx/close-tail";
    var check: RxCheck = .{};
    check.delay_us = 2000;
    try testing.expect(qnnt.addReceiver(name, .{ .credit = 16 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // A slow handler, so the last window is still buffered at the receiver when the
    // transmitter closes.
    for (0..5) |round| {
        const tx = qnnt.openTransmitter(name, .{}).?;
        for (0..40) |i| try tx.transmit(try encodeIndexed(&out, round * 40 + i, 200), 5000);
        tx.close();
    }
    try testing.expect(check.waitFor(200, 10_000));
    try testing.expectEqual(@as(u64, 0), check.bad.load(.monotonic));
}

test "a closing transmitter does not dial again on its way out" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    qnnt.setEventHandler(EventLog.record, null);
    defer qnnt.setEventHandler(null, null);
    const name = "test/rx/close-once";
    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{}, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // `close` ends the connection by letting the receiver hang up. A transmitter that
    // took that for a lost receiver attached again for an instant, and at a high priority
    // would take an exclusive input from its holder on the way out.
    for (0..3) |i| {
        const tx = qnnt.openTransmitter(name, .{ .priority = 9 }).?;
        try tx.transmit(try encodeIndexed(&out, i, 100), 3000);
        tx.close();
    }
    try testing.expect(check.waitFor(3, 3000));
    qnnt.sleepMs(300);
    try testing.expectEqual(@as(usize, 3), EventLog.countOf(.transmitter_attached, name));
    try testing.expectEqual(@as(usize, 3), EventLog.countOf(.transmitter_detached, name));
}

test "a transmitter whose lease expired stays away until its caller is active again" {
    EventLog.reset();
    try startNode();
    defer qnnt.deinit();
    const name = "test/rx/dormant";
    var lease_count = std.atomic.Value(u64).init(0);
    const Count = struct {
        var counter: *std.atomic.Value(u64) = undefined;
        fn record(event: qnnt.Event, topic: []const u8, peer: []const u8, n: usize, ctx: ?*anyopaque) void {
            EventLog.record(event, topic, peer, n, ctx);
            if (event == .lease_expired and std.mem.eql(u8, topic, "test/rx/dormant")) _ = counter.fetchAdd(1, .release);
        }
    };
    Count.counter = &lease_count;
    qnnt.setEventHandler(Count.record, null);
    defer qnnt.setEventHandler(null, null);

    var check: RxCheck = .{};
    try testing.expect(qnnt.addReceiver(name, .{ .mode = .exclusive, .lease_ms = 100 }, &RxCheck.handler, &check));
    try waitForReceiver(name, 3000);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const tx = qnnt.openTransmitter(name, .{}).?;
    defer tx.close();
    try tx.transmit(try encodeIndexed(&out, 0, 100), 3000);

    // Silent for ten leases: it loses the input once, and does not come back for more.
    qnnt.sleepMs(1000);
    try testing.expectEqual(@as(u64, 1), lease_count.load(.acquire));
    try testing.expect(!tx.connected());
    // Active again: it reconnects, and the message goes.
    try tx.transmit(try encodeIndexed(&out, 1, 100), 3000);
    try testing.expect(check.waitFor(2, 3000));
}
