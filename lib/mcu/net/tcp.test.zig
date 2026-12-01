//! TCP between two complete qnnet endpoints -- stack and TCP each -- over a simulated wire
//! that can drop, duplicate, reorder and delay frames, plus scripted segments for what the
//! wire cannot provoke on demand.

const std = @import("std");
const testing = std.testing;
const stack_mod = @import("stack.zig");
const tcp_mod = @import("tcp.zig");
const checksum = @import("checksum.zig");
const Ip4 = stack_mod.Ip4;
const Handle = tcp_mod.Handle;

const cfg: tcp_mod.Config = .{
    .connections = 6,
    .tx_bytes = 4096,
    .rcv_wnd = 8192,
    .keepalive_idle_us = 2_000_000,
    .keepalive_interval_us = 500_000,
    .keepalive_probes = 3,
};
const S = stack_mod.Stack(.{});
const T = tcp_mod.Tcp(cfg, S);

/// What an application sees: the node's events, recorded.
const App = struct {
    received: std.ArrayList(u8) = .empty,
    accepted: ?Handle = null,
    connected: ?bool = null,
    closed: u32 = 0,
    writable: u32 = 0,

    fn deinit(a: *App) void {
        a.received.deinit(testing.allocator);
    }
    pub fn onAccepted(a: *App, _: Handle, c: Handle) void {
        a.accepted = c;
    }
    pub fn onConnected(a: *App, _: Handle, ok: bool) void {
        a.connected = ok;
    }
    pub fn onData(a: *App, _: Handle, b: []const u8) void {
        a.received.appendSlice(testing.allocator, b) catch unreachable;
    }
    pub fn onWritable(a: *App, _: Handle) void {
        a.writable += 1;
    }
    pub fn onClosed(a: *App, _: Handle) void {
        a.closed += 1;
    }
};

const Frame = struct { to: u1, at_us: u64, len: usize, data: [stack_mod.max_frame]u8 };

/// Two hosts on one wire. Frames sent by one arrive at the other after `delay_us`, unless
/// the dice say otherwise.
pub const NetPub = Net;
const Net = struct {
    stacks: [2]S = undefined,
    tcps: [2]T = undefined,
    apps: [2]App = .{ .{}, .{} },
    in_flight: std.ArrayList(Frame) = .empty,
    now_us: u64 = 1_000_000,
    prng: std.Random.DefaultPrng = .init(1),
    loss_pct: u8 = 0,
    dup_pct: u8 = 0,
    reorder_pct: u8 = 0,
    delay_us: u64 = 200,
    cut: bool = false,
    ctxs: [2]u1 = .{ 0, 1 },
    net_self: *Net = undefined,

    pub const ips = [2]Ip4{ .{ 10, 0, 0, 1 }, .{ 10, 0, 0, 2 } };
    const macs = [2]stack_mod.Mac{ .{ 2, 0, 0, 0, 0, 1 }, .{ 2, 0, 0, 0, 0, 2 } };

    var current: *Net = undefined;

    fn transmitFrom(comptime side: u1) fn (*anyopaque, []const u8) bool {
        return struct {
            fn f(_: *anyopaque, frame: []const u8) bool {
                const n = current;
                if (n.cut) return true;
                const r = n.prng.random();
                if (r.uintLessThan(u8, 100) < n.loss_pct) return true; // lost on the wire
                var copies: usize = if (r.uintLessThan(u8, 100) < n.dup_pct) 2 else 1;
                while (copies > 0) : (copies -= 1) {
                    var fr: Frame = .{ .to = ~side, .at_us = n.now_us + n.delay_us, .len = frame.len, .data = undefined };
                    if (r.uintLessThan(u8, 100) < n.reorder_pct) fr.at_us += 3 * n.delay_us;
                    @memcpy(fr.data[0..frame.len], frame);
                    n.in_flight.append(testing.allocator, fr) catch unreachable;
                }
                return true;
            }
        }.f;
    }

    fn init(n: *Net) void {
        current = n;
        inline for (0..2) |i| {
            n.stacks[i].init(.{ .ctx = &n.ctxs[i], .transmit = transmitFrom(i), .mac = macs[i] });
            n.stacks[i].configure(ips[i], .{ 255, 255, 255, 0 }, @splat(0));
            n.stacks[i].now_us = n.now_us;
            n.tcps[i].init(&n.stacks[i], 0x1234_5678 + i);
            n.tcps[i].attach(tcp_mod.eventsFor(&n.apps[i]));
        }
    }

    fn deinit(n: *Net) void {
        n.in_flight.deinit(testing.allocator);
        n.apps[0].deinit();
        n.apps[1].deinit();
    }

    /// Advance time by `dt_us`, delivering what has arrived and running the timers.
    fn step(n: *Net, dt_us: u64) void {
        current = n;
        n.now_us += dt_us;
        var i: usize = 0;
        while (i < n.in_flight.items.len) {
            if (n.in_flight.items[i].at_us > n.now_us) {
                i += 1;
                continue;
            }
            const fr = n.in_flight.orderedRemove(i);
            n.stacks[fr.to].input(fr.data[0..fr.len], n.now_us);
        }
        n.tcps[0].poll(n.now_us);
        n.tcps[1].poll(n.now_us);
    }

    fn runFor(n: *Net, us: u64) void {
        var t: u64 = 0;
        while (t < us) : (t += 100) n.step(100);
    }

    /// A listener on B, a connection from A to it, both sides established.
    fn connect(n: *Net, port: u16) struct { a: Handle, b: Handle } {
        const l = n.tcps[1].listen(port).?;
        _ = l;
        const a = n.tcps[0].connect(ips[1], port).?;
        var t: u32 = 0;
        // A minute of simulated time: on a lossy wire the SYN may need its backoff.
        while ((n.apps[0].connected == null or n.apps[1].accepted == null) and t < 600_000) : (t += 1) n.step(100);
        return .{ .a = a, .b = n.apps[1].accepted.? };
    }
};

test "handshake, data both ways, and a graceful close that frees both ends" {
    var n: Net = .{};
    n.init();
    defer n.deinit();
    const c = n.connect(7000);
    try testing.expectEqual(true, n.apps[0].connected.?);

    try testing.expectEqual(@as(usize, 5), n.tcps[0].send(c.a, "hello"));
    try testing.expectEqual(@as(usize, 5), n.tcps[1].send(c.b, "world"));
    n.runFor(10_000);
    try testing.expectEqualStrings("world", n.apps[0].received.items);
    try testing.expectEqualStrings("hello", n.apps[1].received.items);

    // A closes: B is told, both sides exchange FINs, and everything is freed in time.
    n.tcps[0].close(c.a);
    n.runFor(10_000);
    try testing.expectEqual(@as(u32, 1), n.apps[1].closed);
    try testing.expectEqual(@as(u32, 0), n.apps[0].closed); // A let go itself: no event
    n.runFor(cfg.time_wait_us + 100_000);
    try testing.expectEqual(@as(usize, 0), n.tcps[0].openCount());
    try testing.expectEqual(@as(usize, 1), n.tcps[1].openCount()); // the listener
}

fn pattern(buf: []u8, offset: usize) void {
    for (buf, 0..) |*b, i| b.* = @truncate((offset + i) *% 2654435761 >> 13);
}

fn bulk(n: *Net, total: usize) !void {
    const c = n.connect(7001);
    var sent: usize = 0;
    var chunk: [3000]u8 = undefined;
    var guard: u32 = 0;
    while (n.apps[1].received.items.len < total and guard < 2_000_000) : (guard += 1) {
        if (sent < total) {
            const want = @min(chunk.len, total - sent);
            pattern(chunk[0..want], sent);
            sent += n.tcps[0].send(c.a, chunk[0..want]);
        }
        n.step(100);
    }
    try testing.expectEqual(total, n.apps[1].received.items.len);
    var expect: [3000]u8 = undefined;
    var off: usize = 0;
    while (off < total) : (off += expect.len) {
        const len = @min(expect.len, total - off);
        pattern(expect[0..len], off);
        try testing.expectEqualSlices(u8, expect[0..len], n.apps[1].received.items[off .. off + len]);
    }
}

test "a bulk transfer arrives intact over a clean wire" {
    var n: Net = .{};
    n.init();
    defer n.deinit();
    try bulk(&n, 200_000);
    try testing.expectEqual(@as(u32, 0), n.tcps[0].counters.retransmits);
}

test "a bulk transfer arrives intact despite loss, duplication and reordering" {
    var n: Net = .{ .loss_pct = 5, .dup_pct = 3, .reorder_pct = 10 };
    n.init();
    defer n.deinit();
    try bulk(&n, 200_000);
    const c = n.tcps[0].counters;
    try testing.expect(c.retransmits + c.fast_retransmits > 0);
    try testing.expect(n.tcps[1].counters.out_of_order > 0);
}

test "fuzz: many seeds of a lossy wire all deliver every byte in order" {
    for (0..20) |seed| {
        var n: Net = .{ .loss_pct = 8, .dup_pct = 4, .reorder_pct = 15, .prng = .init(seed + 100) };
        n.init();
        defer n.deinit();
        try bulk(&n, 30_000);
    }
}

test "connecting to a port nobody listens on is refused at once" {
    var n: Net = .{};
    n.init();
    defer n.deinit();
    _ = n.tcps[0].connect(Net.ips[1], 9999).?;
    n.runFor(10_000);
    try testing.expectEqual(false, n.apps[0].connected.?);
    try testing.expectEqual(@as(usize, 0), n.tcps[0].openCount());
}

test "connecting into silence gives up after the SYN retries" {
    var n: Net = .{ .cut = true };
    n.init();
    defer n.deinit();
    _ = n.tcps[0].connect(Net.ips[1], 7002).?;
    n.runFor(20_000_000);
    try testing.expect(n.apps[0].connected == null);
    n.runFor(20_000_000); // 1+2+4+8+16 s of backoff, then the fifth retry fails
    try testing.expectEqual(false, n.apps[0].connected.?);
}

test "a peer that vanishes is detected by keepalive" {
    var n: Net = .{};
    n.init();
    defer n.deinit();
    _ = n.connect(7003);
    n.cut = true;
    n.runFor(cfg.keepalive_idle_us + 4 * cfg.keepalive_interval_us + 100_000);
    try testing.expectEqual(@as(u32, 1), n.apps[0].closed);
    try testing.expectEqual(@as(u32, 1), n.apps[1].closed);
}

test "a full send buffer takes what fits and says when there is room again" {
    var n: Net = .{};
    n.init();
    defer n.deinit();
    const c = n.connect(7004);
    n.cut = true; // nothing is acknowledged, so the buffer fills
    var big: [cfg.tx_bytes + 500]u8 = undefined;
    @memset(&big, 'x');
    try testing.expectEqual(@as(usize, cfg.tx_bytes), n.tcps[0].send(c.a, &big));
    try testing.expectEqual(@as(usize, 0), n.tcps[0].send(c.a, "more"));
    n.cut = false;
    n.runFor(3_000_000); // the retransmission gets through
    try testing.expect(n.apps[0].writable > 0);
    try testing.expectEqual(@as(usize, cfg.tx_bytes), n.apps[1].received.items.len);
}

test "a reset from the peer closes the connection" {
    var n: Net = .{};
    n.init();
    defer n.deinit();
    const c = n.connect(7005);
    // B forgets the connection without a word (a reboot), and A then sends to it.
    n.tcps[1].pcbs[c.b & 0xff].state = .free;
    _ = n.tcps[0].send(c.a, "anyone?");
    n.runFor(10_000);
    try testing.expectEqual(@as(u32, 1), n.apps[0].closed);
    try testing.expect(n.tcps[1].counters.resets_sent > 0);
}

// ---------------------------------------------------------------- scripted

/// One endpoint, with the test writing the peer's segments by hand.
const Scripted = struct {
    stack: S = undefined,
    tcp: T = undefined,
    app: App = .{},
    out: [8][stack_mod.max_frame]u8 = undefined,
    out_len: [8]usize = @splat(0),
    count: usize = 0,
    dummy: u8 = 0,

    var current: *Scripted = undefined;
    const us: Ip4 = .{ 10, 0, 0, 1 };
    const peer: Ip4 = .{ 10, 0, 0, 2 };
    const peer_mac: stack_mod.Mac = .{ 2, 0, 0, 0, 0, 2 };

    fn transmit(_: *anyopaque, frame: []const u8) bool {
        const s = current;
        if (s.count == s.out.len) return false;
        @memcpy(s.out[s.count][0..frame.len], frame);
        s.out_len[s.count] = frame.len;
        s.count += 1;
        return true;
    }

    fn init(s: *Scripted) void {
        current = s;
        s.stack.init(.{ .ctx = &s.dummy, .transmit = transmit, .mac = .{ 2, 0, 0, 0, 0, 1 } });
        s.stack.configure(us, .{ 255, 255, 255, 0 }, @splat(0));
        s.tcp.init(&s.stack, 99);
        s.tcp.attach(tcp_mod.eventsFor(&s.app));
        // Teach ARP the peer, as its first frame would.
        s.stack.arp[0] = .{ .ip = peer, .mac = peer_mac, .at_us = 0, .state = .resolved };
        s.count = 0;
    }

    /// The last TCP segment we sent.
    fn last(s: *Scripted) struct { seq: u32, ack: u32, flags: u8, window: u16, data: []const u8 } {
        const f = s.out[s.count - 1][0..s.out_len[s.count - 1]];
        const t = f[34..];
        const off: usize = @as(usize, t[12] >> 4) * 4;
        return .{
            .seq = std.mem.readInt(u32, t[4..8], .big),
            .ack = std.mem.readInt(u32, t[8..12], .big),
            .flags = t[13],
            .window = std.mem.readInt(u16, t[14..16], .big),
            .data = t[off..],
        };
    }

    fn deliver(s: *Scripted, sport: u16, dport: u16, seq: u32, ack: u32, flags: u8, window: u16, data: []const u8, now: u64) void {
        current = s;
        var f: [200]u8 = undefined;
        @memcpy(f[0..6], &s.stack.nic.mac);
        @memcpy(f[6..12], &peer_mac);
        std.mem.writeInt(u16, f[12..14], 0x0800, .big);
        const ip = f[14..34];
        const t = f[34 .. 54 + data.len];
        @memcpy(t[20..], data);
        std.mem.writeInt(u16, t[0..2], sport, .big);
        std.mem.writeInt(u16, t[2..4], dport, .big);
        std.mem.writeInt(u32, t[4..8], seq, .big);
        std.mem.writeInt(u32, t[8..12], ack, .big);
        t[12] = 5 << 4;
        t[13] = flags;
        std.mem.writeInt(u16, t[14..16], window, .big);
        std.mem.writeInt(u16, t[16..18], 0, .big);
        std.mem.writeInt(u16, t[18..20], 0, .big);
        var sum: checksum.Sum = .{};
        sum.add(&peer);
        sum.add(&us);
        sum.addU16(6);
        sum.addU16(@intCast(t.len));
        sum.add(t);
        std.mem.writeInt(u16, t[16..18], sum.finish(), .big);
        ip.* = .{ 0x45, 0, 0, 0, 0, 0, 0x40, 0, 64, 6, 0, 0, peer[0], peer[1], peer[2], peer[3], us[0], us[1], us[2], us[3] };
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + t.len), .big);
        std.mem.writeInt(u16, ip[10..12], checksum.of(ip), .big);
        s.stack.input(f[0 .. 54 + data.len], now);
    }
};

test "a SYN to a listener is answered SYN-ACK with our MSS, then accepted on the ACK" {
    var s: Scripted = .{};
    s.init();
    defer s.app.deinit();
    _ = s.tcp.listen(80).?;
    s.deliver(40000, 80, 1000, 0, 0x02, 8192, "", 1);
    const synack = s.last();
    try testing.expectEqual(@as(u8, 0x12), synack.flags);
    try testing.expectEqual(@as(u32, 1001), synack.ack);
    try testing.expect(s.app.accepted == null);
    s.deliver(40000, 80, 1001, synack.seq +% 1, 0x10, 8192, "", 2);
    try testing.expect(s.app.accepted != null);
    s.deliver(40000, 80, 1001, synack.seq +% 1, 0x18, 8192, "GET", 3);
    try testing.expectEqualStrings("GET", s.app.received.items);
    try testing.expectEqual(@as(u32, 1004), s.last().ack);
}

test "a segment to a closed port is answered with RST" {
    var s: Scripted = .{};
    s.init();
    defer s.app.deinit();
    s.deliver(40000, 81, 5000, 0, 0x02, 8192, "", 1);
    const r = s.last();
    try testing.expectEqual(@as(u8, 0x14), r.flags); // RST|ACK
    try testing.expectEqual(@as(u32, 5001), r.ack);
}

test "a zero window holds data back until the persist timer probes with one byte" {
    var s: Scripted = .{};
    s.init();
    defer s.app.deinit();
    _ = s.tcp.listen(80).?;
    s.deliver(40000, 80, 1000, 0, 0x02, 8192, "", 1);
    const iss = s.last().seq;
    s.deliver(40000, 80, 1001, iss +% 1, 0x10, 0, "", 2); // ACK, window 0
    const h = s.app.accepted.?;
    const before = s.count;
    try testing.expectEqual(@as(usize, 4), s.tcp.send(h, "data"));
    try testing.expectEqual(before, s.count); // nothing may go into a closed window
    s.tcp.poll(2 + cfg.initial_rto_us + 1);
    const probe = s.last();
    try testing.expectEqual(@as(usize, 1), probe.data.len);
    try testing.expectEqual(@as(u8, 'd'), probe.data[0]);
    // The window opens: the rest follows.
    s.deliver(40000, 80, 1001, iss +% 2, 0x10, 8192, "", 3 + cfg.initial_rto_us);
    try testing.expectEqualStrings("ata", s.last().data);
}

test "an out-of-order segment is not delivered, and is answered with a duplicate ACK" {
    var s: Scripted = .{};
    s.init();
    defer s.app.deinit();
    _ = s.tcp.listen(80).?;
    s.deliver(40000, 80, 1000, 0, 0x02, 8192, "", 1);
    const iss = s.last().seq;
    s.deliver(40000, 80, 1001, iss +% 1, 0x10, 8192, "", 2);
    s.deliver(40000, 80, 1011, iss +% 1, 0x18, 8192, "later", 3); // 10 bytes are missing
    try testing.expectEqual(@as(usize, 0), s.app.received.items.len);
    try testing.expectEqual(@as(u32, 1001), s.last().ack);
    try testing.expectEqual(@as(u32, 1), s.tcp.counters.out_of_order);
}
