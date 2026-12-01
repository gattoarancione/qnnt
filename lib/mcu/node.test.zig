//! The node against a mock transport: every byte it sends is recorded per connection, and
//! the test plays the network's side -- a scripted gateway, subscribers, publishers.

const std = @import("std");
const testing = std.testing;
const node_mod = @import("node.zig");
const proto = @import("../proto/proto.zig");
const fed_time = proto.fed_time;
const Handle = node_mod.Handle;

const Mock = struct {
    const max = 32;
    sent: [max]std.ArrayList(u8) = @splat(.empty),
    open: [max]bool = @splat(false),
    listening_port: [max]u16 = @splat(0),
    connect_host: [max][46]u8 = undefined,
    connect_port: [max]u16 = @splat(0),
    next: Handle = 1,
    /// How many bytes each send may take; null takes everything.
    budget: ?usize = null,
    clock_us: u64 = 1_000_000,

    fn deinit(m: *Mock) void {
        for (&m.sent) |*s| s.deinit(testing.allocator);
    }

    fn alloc(m: *Mock) Handle {
        const h = m.next;
        m.next += 1;
        m.open[h] = true;
        return h;
    }

    fn listen(ctx: *anyopaque, port: u16) ?Handle {
        const m: *Mock = @ptrCast(@alignCast(ctx));
        const h = m.alloc();
        m.listening_port[h] = if (port == 0) 40000 + h else port;
        return h;
    }
    fn localPort(ctx: *anyopaque, h: Handle) u16 {
        const m: *Mock = @ptrCast(@alignCast(ctx));
        return m.listening_port[h];
    }
    fn connect(ctx: *anyopaque, host: []const u8, port: u16) ?Handle {
        const m: *Mock = @ptrCast(@alignCast(ctx));
        const h = m.alloc();
        @memcpy(m.connect_host[h][0..host.len], host);
        m.connect_port[h] = port;
        return h;
    }
    fn send(ctx: *anyopaque, h: Handle, bytes: []const u8) usize {
        const m: *Mock = @ptrCast(@alignCast(ctx));
        if (!m.open[h]) return 0;
        const n = if (m.budget) |b| @min(b, bytes.len) else bytes.len;
        m.sent[h].appendSlice(testing.allocator, bytes[0..n]) catch return 0;
        if (m.budget) |*b| b.* -= n;
        return n;
    }
    fn close(ctx: *anyopaque, h: Handle) void {
        const m: *Mock = @ptrCast(@alignCast(ctx));
        m.open[h] = false;
    }

    const vtable: node_mod.Transport.VTable = .{
        .listen = listen,
        .local_port = localPort,
        .connect = connect,
        .send = send,
        .close = close,
    };

    fn transport(m: *Mock) node_mod.Transport {
        return .{ .ctx = m, .vtable = &vtable };
    }

    fn take(m: *Mock, h: Handle) []u8 {
        defer m.sent[h].clearRetainingCapacity();
        return testing.allocator.dupe(u8, m.sent[h].items) catch unreachable;
    }
};

var mock_clock: *u64 = undefined;
fn mockNow() u64 {
    return mock_clock.*;
}

const key = "mcu-test-key";
const node_id: proto.NodeId = @splat(0x4d);

const Small = node_mod.Node(.{ .ring_bytes = 256, .max_frame_bytes = 64, .max_subscribers_per_topic = 2 });

fn setup(n: anytype, m: *Mock, options: node_mod.Options) !void {
    mock_clock = &m.clock_us;
    var o = options;
    o.now_us = mockNow;
    try n.init(o, m.transport());
}

fn defaults() node_mod.Options {
    return .{ .node_id = node_id, .gateway_host = "10.0.0.1", .cluster_key = key, .now_us = mockNow };
}

// ---------------------------------------------------------------- publishing

test "a publish reaches every subscriber, coalesced into one write per poll" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const h = try n.publisher("robot/imu", .latest);
    const listener = n.publishers[h].listener;
    n.onAccepted(listener, 20);
    n.onAccepted(listener, 21);
    m.open[20] = true;
    m.open[21] = true;

    try n.publish(h, "one\n");
    try n.publish(h, "two\n");
    try n.publish(h, "three\n");
    try testing.expectEqual(@as(usize, 0), m.sent[20].items.len); // nothing until poll
    _ = n.poll();
    try testing.expectEqualStrings("one\ntwo\nthree\n", m.sent[20].items);
    try testing.expectEqualStrings("one\ntwo\nthree\n", m.sent[21].items);
}

test "with nobody subscribed a publish is accepted and kept nowhere" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const h = try n.publisher("t", .strict);
    for (0..100) |_| try n.publish(h, "x" ** 60);
    try testing.expectEqual(@as(u32, 0), n.publishers[h].ring.head);
}

test "latest: a stalled subscriber skips whole messages; the other loses nothing" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const h = try n.publisher("t", .latest);
    n.onAccepted(n.publishers[h].listener, 20);
    n.onAccepted(n.publishers[h].listener, 21);
    m.open[20] = true;
    m.open[21] = false; // 21's sends are refused: a stalled link

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(testing.allocator);
    var buf: [16]u8 = undefined;
    for (0..40) |i| {
        const msg = try std.fmt.bufPrint(&buf, "msg {d:0>3}\n", .{i});
        try n.publish(h, msg);
        try expected.appendSlice(testing.allocator, msg);
        _ = n.poll();
    }
    try testing.expectEqualStrings(expected.items, m.sent[20].items);
    try testing.expect(n.publishers[h].subs[1].skipped > 0);
    try testing.expect(n.counters.skipped > 0);
    try testing.expectEqual(@as(u64, 0), n.counters.dropped_slow);

    // When it recovers it carries on at a message boundary: whole messages only.
    m.open[21] = true;
    try n.publish(h, "after\n");
    _ = n.poll();
    try testing.expect(std.mem.endsWith(u8, m.sent[21].items, "after\n"));
    var lines = std.mem.splitScalar(u8, m.sent[21].items, '\n');
    while (lines.next()) |l| if (l.len > 0) try testing.expect(std.mem.startsWith(u8, l, "msg ") or std.mem.eql(u8, l, "after"));
}

test "latest: a subscriber stuck mid-message is let go rather than torn" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const h = try n.publisher("t", .latest);
    n.onAccepted(n.publishers[h].listener, 20);
    m.open[20] = true;
    m.budget = 10; // it takes ten bytes of the first message and then stalls
    try n.publish(h, "a" ** 60);
    _ = n.poll();
    try testing.expectEqual(@as(u32, 50), n.publishers[h].subs[0].remaining);
    m.budget = 0;
    for (0..8) |_| try n.publish(h, "b" ** 60);
    try testing.expectEqual(@as(u64, 1), n.counters.dropped_slow);
    try testing.expect(!m.open[20]);
}

test "strict: a full ring refuses the publish and loses nothing" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const h = try n.publisher("t", .strict);
    n.onAccepted(n.publishers[h].listener, 20);
    m.open[20] = true;
    m.budget = 0;
    var accepted: usize = 0;
    while (true) : (accepted += 1) n.publish(h, "x" ** 60) catch |err| {
        try testing.expectEqual(error.WouldBlock, err);
        break;
    };
    try testing.expectEqual(@as(usize, 4), accepted); // 4 × 64 fill 256 exactly
    m.budget = null;
    _ = n.poll();
    try testing.expectEqual(@as(usize, 4 * 60), m.sent[20].items.len);
    try n.publish(h, "x" ** 60);
}

test "a full topic refuses the next subscriber, and an oversized publish is refused" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const h = try n.publisher("t", .latest);
    for ([_]Handle{ 20, 21, 22 }) |c| {
        m.open[c] = true;
        n.onAccepted(n.publishers[h].listener, c);
    }
    try testing.expect(!m.open[22]);
    try testing.expectEqual(@as(u64, 1), n.counters.refused_full);
    try testing.expectError(error.TooLarge, n.publish(h, "x" ** 65));
}

// ---------------------------------------------------------------- federation

const Gateway = struct {
    m: *Mock,
    conn: Handle,
    sn: fed_time.Nonce = @splat(0x5a),
    skew_us: u64 = 7_000_000_000,

    fn start(n: anytype, m: *Mock) Gateway {
        _ = n.poll(); // dials
        const conn = m.next - 1;
        n.onConnected(conn, true);
        return .{ .m = m, .conn = conn };
    }

    fn say(g: *Gateway, n: anytype, text: []const u8) void {
        n.onData(g.conn, text);
    }

    fn nonce(g: *Gateway, n: anytype) void {
        var buf: [64]u8 = undefined;
        g.say(n, std.fmt.bufPrint(&buf, "fed-nonce {x}\n# end\n", .{g.sn}) catch unreachable);
    }

    /// Answer the fed-auth the node sent, signing the time with `sign_key`, or bare.
    fn answerAuth(g: *Gateway, n: anytype, sign_key: ?[]const u8) !void {
        const sent = g.m.take(g.conn);
        defer testing.allocator.free(sent);
        var it = std.mem.tokenizeAny(u8, sent, " \n");
        try testing.expectEqualStrings("fed-auth", it.next().?);
        var mac: [32]u8 = undefined;
        fed_time.Hmac.create(&mac, &g.sn, key);
        var mac_hex: [64]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&mac_hex, "{x}", .{mac}), it.next().?);
        const cn_tok = it.next().?;
        try testing.expect(std.mem.startsWith(u8, cn_tok, "cn="));
        const cn = fed_time.parseNonceHex(cn_tok[3..]).?;

        // 300 µs out, 20 µs at the gateway, 300 µs back: t2 and t3 are the gateway's clock,
        // `skew_us` ahead of ours, at the moments the request arrived and the reply left.
        g.m.clock_us += 300;
        const t2 = g.m.clock_us + g.skew_us;
        g.m.clock_us += 20 + 300;
        var buf: [200]u8 = undefined;
        if (sign_key) |k| {
            g.say(n, try std.fmt.bufPrint(&buf, "ok {f}\n# end\n", .{fed_time.reply(k, g.sn, cn, t2, t2 + 20)}));
        } else {
            g.say(n, "ok\n# end\n");
        }
    }
};

test "the leaf authenticates, takes the gateway's time, and pushes its entries" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const h = try n.publisher("mcu/imu", .latest);
    var g = Gateway.start(&n, &m);
    try testing.expectEqualStrings("10.0.0.1", m.connect_host[g.conn][0..8]);
    try testing.expectEqual(@as(u16, 2223), m.connect_port[g.conn]);

    g.nonce(&n);
    try g.answerAuth(&n, key);
    try testing.expect(n.gatewayProved());
    try testing.expect(n.timeStatus().synced);
    // The clock is now the gateway's, give or take the bound.
    const bus = n.busNowUs();
    const expect_bus = m.clock_us + g.skew_us;
    try testing.expect(@abs(@as(i64, @intCast(bus)) - @as(i64, @intCast(expect_bus))) <= @as(i64, @intCast(n.timeStatus().error_bound_us)) + 1);

    // Its one entry, versioned in bus time, host left for the gateway to fill in.
    const pushed = m.take(g.conn);
    defer testing.allocator.free(pushed);
    const e = proto.FedEntry.parseLine(pushed).?;
    try testing.expectEqualStrings("mcu/imu", e.topic);
    try testing.expectEqualStrings("", e.host);
    try testing.expectEqual(n.publishers[h].port, e.port);
    try testing.expectEqualSlices(u8, &node_id, &e.origin);
    try testing.expect(e.version >= g.skew_us);

    // ok for the entry; no subscriptions, so straight to the time refresh.
    g.say(&n, "ok\n# end\n");
    const refresh = m.take(g.conn);
    defer testing.allocator.free(refresh);
    try testing.expect(std.mem.startsWith(u8, refresh, "fed-time "));
}

test "a reply signed with another key, or none when proof is required, is refused" {
    {
        var m: Mock = .{};
        defer m.deinit();
        var n: Small = undefined;
        try setup(&n, &m, defaults());
        var g = Gateway.start(&n, &m);
        g.nonce(&n);
        try g.answerAuth(&n, "an-impostor");
        try testing.expect(!m.open[g.conn]);
        try testing.expectEqual(@as(u64, 1), n.counters.gateway_refusals);
        try testing.expect(!n.timeStatus().synced);
    }
    {
        var m: Mock = .{};
        defer m.deinit();
        var n: Small = undefined;
        var o = defaults();
        o.require_gateway_proof = true;
        try setup(&n, &m, o);
        var g = Gateway.start(&n, &m);
        g.nonce(&n);
        try g.answerAuth(&n, null);
        try testing.expect(!m.open[g.conn]);
    }
}

test "an older gateway: bare ok, no time, and fed-sync when fed-sync-for is unknown" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    const Rx = struct {
        var got: [64]u8 = undefined;
        var len: usize = 0;
        fn handler(_: ?*anyopaque, _: []const u8, msg: []const u8) void {
            @memcpy(got[len .. len + msg.len], msg);
            len += msg.len;
        }
    };
    try n.subscribe("host/cmd", .text, Rx.handler, null);
    var g = Gateway.start(&n, &m);
    g.nonce(&n);
    try g.answerAuth(&n, null);
    try testing.expect(!n.gatewayProved());
    try testing.expect(!n.timeStatus().synced);

    // No publishers, so the sync comes first, by glob.
    const ask = m.take(g.conn);
    defer testing.allocator.free(ask);
    try testing.expectEqualStrings("fed-sync-for host/cmd\n", ask);
    g.say(&n, "error: unknown federation command 'fed-sync-for'\n# end\n");
    const retry = m.take(g.conn);
    defer testing.allocator.free(retry);
    try testing.expectEqualStrings("fed-sync\n", retry);

    // The whole directory comes back; only our topic is kept. No host means the gateway.
    g.say(&n, "fed-entry 11111111111111111111111111111111 5 other/topic 10.0.0.9 6000 0\n" ++
        "fed-entry 22222222222222222222222222222222 6 host/cmd - 6100 0\n# end\n");
    try testing.expectEqual(@as(u64, 1), n.counters.entries_learned);
    try testing.expect(n.gatewayUp());

    // The subscription dials the gateway's address, and frames arrive.
    _ = n.poll();
    const sub_conn = m.next - 1;
    try testing.expectEqualStrings("10.0.0.1", m.connect_host[sub_conn][0..8]);
    try testing.expectEqual(@as(u16, 6100), m.connect_port[sub_conn]);
    n.onConnected(sub_conn, true);
    n.onData(sub_conn, "go le");
    n.onData(sub_conn, "ft\nstop\n");
    try testing.expectEqualStrings("go left\nstop\n", Rx.got[0..Rx.len]);

    // No time from this gateway, so no fed-time: the round simply ends.
    try testing.expectEqual(@as(usize, 0), m.sent[g.conn].items.len);
}

test "versions keep rising across rounds, and a boot counter lifts them above the last boot" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    var o = defaults();
    o.boot_counter = 3;
    try setup(&n, &m, o);
    const v1 = n.nextVersion();
    const v2 = n.nextVersion();
    try testing.expect(v2 > v1);
    try testing.expect(v1 >> 40 == 3);
    m.clock_us = 0; // a local clock that restarted
    try testing.expect(n.nextVersion() > v2);
}

test "the gateway link comes back after it drops" {
    var m: Mock = .{};
    defer m.deinit();
    var n: Small = undefined;
    try setup(&n, &m, defaults());
    var g = Gateway.start(&n, &m);
    g.nonce(&n);
    try g.answerAuth(&n, key);
    n.onClosed(g.conn);
    try testing.expect(!n.gatewayUp());
    const before = m.next;
    _ = n.poll(); // within the backoff: no new dial
    try testing.expectEqual(before, m.next);
    m.clock_us += 600_000;
    _ = n.poll();
    try testing.expectEqual(before + 1, m.next);
}
