//! Microcontroller nodes on a junction: two nodes in junction mode, each with a transport
//! that hands its bytes to a real junction core (lib/junction/core.zig) in the same test,
//! and the core's answers back. Nothing is mocked above the transport: the handshake, the
//! records, the declarations and the data are the ones a board would exchange.

const std = @import("std");
const testing = std.testing;
const node_mod = @import("node.zig");
const jlink = @import("junction_link.zig");
const noise = @import("../proto/noise.zig");
const jproto = @import("../proto/junction.zig");
const core_mod = @import("../junction/core.zig");
const rules = @import("../junction/rules.zig");
const Handle = node_mod.Handle;
const Core = core_mod.Core;

const junction_secret: [32]u8 = @splat(0x10);
const secret_a: [32]u8 = @splat(0xa1);
const secret_b: [32]u8 = @splat(0xb2);

var clock_us: u64 = 1_000_000;
fn now() u64 {
    return clock_us;
}

var rng_state: u64 = 0x1234;
fn random(out: []u8) void {
    for (out) |*b| {
        rng_state = rng_state *% 6364136223846793005 +% 1442695040888963407;
        b.* = @truncate(rng_state >> 33);
    }
}

/// A transport whose one outgoing connection is a junction core's connection.
const Wire = struct {
    core: *Core,
    id: ?core_mod.ConnId = null,
    handle: Handle = 0,
    next: Handle = 1,
    /// Make `send` take only this many bytes per call, to cut records in pieces.
    chunk: ?usize = null,

    fn listen(ctx: *anyopaque, _: u16) ?Handle {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        w.next += 1;
        return w.next;
    }
    fn localPort(_: *anyopaque, h: Handle) u16 {
        return 40000 + h;
    }
    fn connect(ctx: *anyopaque, _: []const u8, _: u16) ?Handle {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        w.id = w.core.accept() catch return null;
        w.next += 1;
        w.handle = w.next;
        return w.handle;
    }
    fn send(ctx: *anyopaque, h: Handle, bytes: []const u8) usize {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        if (h != w.handle or w.id == null) return 0;
        const n = if (w.chunk) |c| @min(c, bytes.len) else bytes.len;
        w.core.receive(w.id.?, bytes[0..n]);
        return n;
    }
    fn close(ctx: *anyopaque, h: Handle) void {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        if (h != w.handle) return;
        if (w.id) |id| w.core.disconnected(id);
        w.id = null;
    }
    const vtable: node_mod.Transport.VTable = .{ .listen = listen, .local_port = localPort, .connect = connect, .send = send, .close = close };
    fn transport(w: *Wire) node_mod.Transport {
        return .{ .ctx = w, .vtable = &vtable };
    }
};

const Recorder = struct {
    events: std.ArrayList(node_mod.Event) = .empty,
    messages: std.ArrayList([]u8) = .empty,
    refused_why: [32]u8 = undefined,
    refused_len: usize = 0,

    fn deinit(r: *Recorder) void {
        for (r.messages.items) |m| testing.allocator.free(m);
        r.messages.deinit(testing.allocator);
        r.events.deinit(testing.allocator);
    }
    fn onEvent(ctx: ?*anyopaque, e: node_mod.Event, topic: []const u8) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx.?));
        r.events.append(testing.allocator, e) catch unreachable;
        if (e == .gateway_refused) {
            r.refused_len = @min(topic.len, r.refused_why.len);
            @memcpy(r.refused_why[0..r.refused_len], topic[0..r.refused_len]);
        }
    }
    fn onMessage(ctx: ?*anyopaque, _: []const u8, msg: []const u8) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx.?));
        r.messages.append(testing.allocator, testing.allocator.dupe(u8, msg) catch unreachable) catch unreachable;
    }
    fn count(r: *const Recorder, e: node_mod.Event) usize {
        var n: usize = 0;
        for (r.events.items) |x| n += @intFromBool(x == e);
        return n;
    }
};

const Mcu = node_mod.Node(.{ .junction = true, .max_frame_bytes = 256, .ring_bytes = 4096, .max_publishers = 2, .max_subscriptions = 2 });

const Side = struct {
    node: Mcu = undefined,
    wire: Wire,
    rec: Recorder = .{},

    fn init(s: *Side, secret: [32]u8, junction_key: [32]u8, id_byte: u8) !void {
        try s.node.init(.{
            .node_id = @splat(id_byte),
            .gateway_host = "",
            .cluster_key = "",
            .now_us = now,
            .random = random,
            .on_event = Recorder.onEvent,
            .event_ctx = &s.rec,
            .junction = .{ .host = "203.0.113.7", .junction_key = junction_key, .secret = secret },
        }, s.wire.transport());
    }

    /// Run the node, and carry what the junction wrote back to it.
    fn step(s: *Side) void {
        _ = s.node.poll();
        if (s.wire.id == null) return;
        if (s.wire.handle != 0 and s.node.link.state == .connecting) s.node.onConnected(s.wire.handle, true);
        const id = s.wire.id orelse return;
        if (s.wire.core.shouldDrop(id)) {
            s.wire.core.disconnected(id);
            s.wire.id = null;
            s.node.onClosed(s.wire.handle);
            return;
        }
        const out = s.wire.core.pending(id);
        if (out.len == 0) return;
        const copy = testing.allocator.dupe(u8, out) catch unreachable;
        defer testing.allocator.free(copy);
        s.wire.core.sent(id, out.len);
        // In pieces, as a TCP stack would hand them over.
        var rest: []const u8 = copy;
        while (rest.len != 0) {
            const n = @min(rest.len, 97);
            s.node.onData(s.wire.handle, rest[0..n]);
            rest = rest[n..];
            if (s.wire.id == null) return;
        }
    }

    fn deinit(s: *Side) void {
        s.rec.deinit();
    }
};

fn pumpAll(core: *Core, sides: []const *Side, rounds: usize) void {
    for (0..rounds) |_| {
        core.tick();
        for (sides) |s| s.step();
    }
}

fn publicOf(secret: [32]u8) [32]u8 {
    return (noise.KeyPair.fromSecret(secret) catch unreachable).public;
}

var core_prng: std.Random.DefaultPrng = undefined;

fn newCore(keys_buf: []u8) !Core {
    const text = try std.fmt.bufPrint(keys_buf,
        \\mcu-a {x} mcu-a/* *
        \\mcu-b {x} mcu-b/* *
        \\
    , .{ &publicOf(secret_a), &publicOf(secret_b) });
    var bad: usize = 0;
    const table = try rules.parse(testing.allocator, text, &bad);
    // The core keeps the generator, so it must outlive this call.
    core_prng = .init(7);
    var c = Core.init(testing.allocator, .{}, table, try .fromSecret(junction_secret), core_prng.random());
    c.now_us = 50_000_000_000;
    return c;
}

test "two microcontrollers on a junction: handshake, time, declarations, data both ways" {
    var keys: [512]u8 = undefined;
    var core = try newCore(&keys);
    defer core.deinit();
    const jkey = publicOf(junction_secret);
    var a: Side = .{ .wire = .{ .core = &core } };
    var b: Side = .{ .wire = .{ .core = &core } };
    defer a.deinit();
    defer b.deinit();
    try a.init(secret_a, jkey, 0xaa);
    try b.init(secret_b, jkey, 0xbb);
    // B's transport takes 50 bytes a call: records go out in pieces.
    b.wire.chunk = 50;

    const imu = try a.node.publisher("mcu-a/imu", .latest);
    try a.node.subscribe("mcu-b/cmd", .text, Recorder.onMessage, &a.rec);
    const cmd = try b.node.publisher("mcu-b/cmd", .latest);
    try b.node.subscribe("mcu-a/imu", .text, Recorder.onMessage, &b.rec);

    pumpAll(&core, &.{ &a, &b }, 20);
    try testing.expect(a.node.gatewayUp() and b.node.gatewayUp());
    try testing.expect(a.node.gatewayProved());
    try testing.expectEqual(@as(usize, 1), a.rec.count(.gateway_up));
    // The junction's clock, from jct-ok: bus time is now the junction's, within the
    // (zero) round trip of this test.
    try testing.expect(a.node.timeStatus().synced);
    try testing.expectEqual(core.now_us, a.node.busNowUs());
    // Each side's subscription met the other's publisher, and each publisher is wanted.
    try testing.expect(a.node.publishers[imu].jct_want and b.node.publishers[cmd].jct_want);
    // ...which is what an application asks before it bothers to publish.
    try testing.expectEqual(@as(u32, 1), a.node.subscriberCount(imu));

    for (0..20) |i| {
        var buf: [16]u8 = undefined;
        try a.node.publish(imu, try std.fmt.bufPrint(&buf, "imu {d}\n", .{i}));
        try b.node.publish(cmd, try std.fmt.bufPrint(&buf, "cmd {d}\n", .{i}));
    }
    pumpAll(&core, &.{ &a, &b }, 20);
    try testing.expectEqual(@as(usize, 20), b.rec.messages.items.len);
    try testing.expectEqual(@as(usize, 20), a.rec.messages.items.len);
    for (b.rec.messages.items, 0..) |m, i| {
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "imu {d}\n", .{i}), m);
    }
    try testing.expectEqualStrings("cmd 19\n", a.rec.messages.items[19]);

    // A ping a sync interval later brings a time sample with its pong: the clock follows
    // the junction's, which ran 2 ms faster.
    clock_us += node_mod.sync_interval_us;
    core.now_us += node_mod.sync_interval_us + 2_000;
    pumpAll(&core, &.{ &a, &b }, 5);
    try testing.expect(a.node.jct.ping_t1_us == null);
    try testing.expect(a.node.timeStatus().last_sample_age_us == 0);

    // The link drops: both notice, come back by themselves, declare again, and data flows.
    a.wire.core.disconnected(a.wire.id.?);
    a.wire.id = null;
    a.node.onClosed(a.wire.handle);
    try testing.expect(!a.node.gatewayUp());
    try testing.expectEqual(@as(usize, 1), a.rec.count(.gateway_down));
    clock_us += 1_000_000;
    pumpAll(&core, &.{ &a, &b }, 20);
    try testing.expect(a.node.gatewayUp());
    try a.node.publish(imu, "imu again\n");
    pumpAll(&core, &.{ &a, &b }, 10);
    try testing.expectEqualStrings("imu again\n", b.rec.messages.items[b.rec.messages.items.len - 1]);
}

test "a junction that proves another key is refused before this node says who it is" {
    var keys: [512]u8 = undefined;
    var core = try newCore(&keys);
    defer core.deinit();
    var a: Side = .{ .wire = .{ .core = &core } };
    defer a.deinit();
    try a.init(secret_a, publicOf(@splat(0x77)), 0xaa);
    pumpAll(&core, &.{&a}, 5);
    try testing.expect(!a.node.gatewayUp());
    try testing.expect(a.rec.count(.gateway_refused) >= 1);
    try testing.expectEqualStrings("WrongJunction", a.rec.refused_why[0..a.rec.refused_len]);
    // The junction never saw this node's identity: no connection reached `ready`.
    var it = core.conns.valueIterator();
    while (it.next()) |c| try testing.expect(c.*.state != .ready);
}

test "a key the junction does not know gets no answer, and the node backs off" {
    var keys: [512]u8 = undefined;
    var core = try newCore(&keys);
    defer core.deinit();
    var a: Side = .{ .wire = .{ .core = &core } };
    defer a.deinit();
    try a.init(@splat(0x99), publicOf(junction_secret), 0xaa);
    pumpAll(&core, &.{&a}, 5);
    try testing.expect(!a.node.gatewayUp());
    // The junction closes it after its delay, and the node retries later, not at once.
    core.now_us += core.opts.auth_fail_delay_us + 1;
    pumpAll(&core, &.{&a}, 3);
    try testing.expect(a.node.link.state == .idle);
    try testing.expect(a.node.jct.next_us > clock_us);
}

test "a slow junction link: latest skips whole messages from the ring, never tears one" {
    var keys: [512]u8 = undefined;
    var core = try newCore(&keys);
    defer core.deinit();
    const jkey = publicOf(junction_secret);
    var a: Side = .{ .wire = .{ .core = &core } };
    var b: Side = .{ .wire = .{ .core = &core } };
    defer a.deinit();
    defer b.deinit();
    try a.init(secret_a, jkey, 0xaa);
    try b.init(secret_b, jkey, 0xbb);
    const imu = try a.node.publisher("mcu-a/imu", .latest);
    try b.node.subscribe("mcu-a/imu", .text, Recorder.onMessage, &b.rec);
    pumpAll(&core, &.{ &a, &b }, 20);
    try testing.expect(a.node.publishers[imu].jct_want);

    // A publishes far more than its ring holds without polling: the junction's reader is
    // skipped forward, and what does arrive is whole and in order.
    for (0..400) |i| {
        var buf: [32]u8 = undefined;
        try a.node.publish(imu, try std.fmt.bufPrint(&buf, "imu {d:0>8}\n", .{i}));
    }
    try testing.expect(a.node.counters.skipped > 0);
    pumpAll(&core, &.{ &a, &b }, 20);
    const got = b.rec.messages.items;
    try testing.expect(got.len > 0 and got.len < 400);
    var last: i64 = -1;
    for (got) |m| {
        // Whole lines: never a piece of one, never two run together.
        try testing.expectEqual(@as(usize, 13), m.len);
        const n = try std.fmt.parseInt(i64, m[4..12], 10);
        try testing.expect(n > last);
        last = n;
    }
    try testing.expectEqual(@as(i64, 399), last);
}
