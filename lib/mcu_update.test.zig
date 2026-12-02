//! The live update end to end, in one process over real sockets: a qnnt host as registry
//! and federation gateway runs the sender (what `qnnt-flash` does) and an MCU node on the
//! POSIX port runs the update service over a file standing in for flash. Boots are
//! simulated: the "loader" is `boot.choose` on the file, and the running version is the
//! header it picked.
//!
//! The story: v1 boots on a fresh board and writes the first table; v2 arrives over the
//! bus while the node runs, is applied, boots on trial, proves healthy and confirms; v3
//! arrives the same way but never confirms, so after three boots the loader goes back to
//! v2 by itself.

const std = @import("std");
const testing = std.testing;
const qnnt = @import("qnnt.zig");
const Q = qnnt.Qnnt;
const Told = qnnt.Told;
const federation = @import("federation.zig");
const mcu = @import("mcu.zig");
const PosixPort = @import("mcu/ports/posix.zig").PosixPort;
const update = mcu.update;
const image = update.image;
const wire = mcu.update_wire;

fn monoUs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

const key = "mcu-update-key";
const node_id: mcu.proto.NodeId = .{ 0x75, 0x70, 0x64, 0x61, 0x74, 0x65, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 };
const S = update.flash.sector_size;
const slot_capacity = 32 * S;
const layout: update.Layout = .{
    .table = .{ .copy0 = 0, .copy1 = S },
    .slots = .{ 2 * S, 2 * S + slot_capacity },
    .slot_capacity = slot_capacity,
};
const flash_size = 2 * S + 2 * slot_capacity;

const Node = mcu.Node(.{ .max_frame_bytes = 2048, .ring_bytes = 8192, .max_publishers = 1, .max_subscriptions = 1 });
const U = update.Updater(32); // 8 KiB staged: the sender's window
const Service = mcu.UpdateService(Node, U);

// The node's latest state, as the host saw it.
var state_lock = std.atomic.Value(bool).init(false);
var state: ?update.updater.Status = null;
var states_seen = std.atomic.Value(u32).init(0);
/// When the host first saw the transfer under way, and when it saw it written.
var receiving_at = std.atomic.Value(u64).init(0);
var ready_at = std.atomic.Value(u64).init(0);

fn onState(_: []const u8, frame: Told.Frame, _: ?*anyopaque) void {
    const s = wire.statusFromFrame(frame) catch return;
    while (state_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    state = s;
    state_lock.store(false, .release);
    if (s.phase == .receiving and receiving_at.load(.monotonic) == 0) receiving_at.store(monoUs(), .monotonic);
    if ((s.phase == .ready or s.phase == .applying) and ready_at.load(.monotonic) == 0) ready_at.store(monoUs(), .monotonic);
    _ = states_seen.fetchAdd(1, .monotonic);
}

fn latestState() ?update.updater.Status {
    while (state_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    defer state_lock.store(false, .release);
    return state;
}

fn makeImage(buf: []u8, version: u64, len: usize) []u8 {
    var prng = std.Random.DefaultPrng.init(version);
    const payload = buf[image.header_size .. image.header_size + len];
    prng.random().bytes(payload);
    var h = image.testHeader(version, payload);
    image.sign(&h, image.testKey()) catch unreachable;
    h.encode(buf[0..image.header_size]);
    return buf[0 .. image.header_size + len];
}

var node: Node = undefined;
var updater_state: U = undefined;
var service: Service = undefined;

/// A board that resets says nothing to its peers: its connections are left open here, as a
/// rebooted microcontroller leaves them half-open on the host, and freed only at the end.
var dead_ports: [8]PosixPort(16) = undefined;
var dead_count: usize = 0;

const BootResult = struct { version: u64, trial: bool, reset: bool, confirmed: bool };

/// One boot of the simulated board: choose, run the node and the update service, and the
/// sender for `img` if given, until the service asks for a reset, `until` holds, or time
/// runs out.
fn runBoot(ff: *mcu.FileFlash, img: ?[]const u8, auto_confirm: bool, seconds: u64, until: *const fn () bool) !BootResult {
    const choice = try update.boot.choose(ff.flash(), layout);
    const port = &dead_ports[dead_count];
    port.* = .{};
    dead_count += 1;
    try node.init(.{
        .node_id = node_id,
        .gateway_host = "127.0.0.1",
        .gateway_port = 22341,
        .cluster_key = key,
        .now_us = monoUs,
    }, port.transport());
    updater_state = U.init(ff.asyncFlash(), .{
        .public_key = image.testKey().public_key.toBytes(),
        .board = "teensy41",
        .layout = layout,
        .running_slot = choice.slot,
        .running_version = choice.header.version,
    });
    try service.init(&node, &updater_state, .{
        .name = "dev",
        .booted = choice,
        .auto_confirm = auto_confirm,
        .confirm_deadline_us = 2_000_000,
        .apply_grace_us = 200_000,
    }, monoUs());

    var sender: ?mcu.UpdateSender = if (img) |i| try mcu.UpdateSender.init(i, true) else null;
    var out: [wire.max_message]u8 = undefined;
    var sender_done = false;
    const deadline = monoUs() + seconds * 1_000_000;
    while (monoUs() < deadline) {
        if (sender) |*snd| if (!sender_done) {
            var budget: u32 = 16;
            while (budget > 0) : (budget -= 1) {
                switch (snd.step(latestState(), monoUs(), &out)) {
                    .send => |bytes| Q.publish("dev/update", bytes) catch {},
                    .wait => break,
                    .done => {
                        sender_done = true;
                        break;
                    },
                    .failed => |f| {
                        std.debug.print("update refused: {s}\n", .{@tagName(f)});
                        return error.TestUnexpectedResult;
                    },
                }
            }
        };
        if (service.poll() == .reset) {
            if (sender) |snd| std.debug.print("boot v{d}: sender restarts {d}, chunks refused {d}\n", .{ choice.header.version, snd.restarts, service.chunks_refused });
            return .{ .version = choice.header.version, .trial = choice.trial, .reset = true, .confirmed = !service.onTrial() };
        }
        const next = node.poll();
        // Flash work pending: keep the loop turning; otherwise wait on the sockets.
        const busy = updater_state.phase == .receiving or updater_state.phase == .verifying;
        const wait_us: u64 = if (busy) 0 else @min(next -| monoUs(), 2_000);
        port.pump(&node, @intCast(wait_us / 1000));
        if (until()) break;
    }
    return .{ .version = choice.header.version, .trial = choice.trial, .reset = false, .confirmed = !service.onTrial() };
}

fn never() bool {
    return false;
}
fn confirmedAndReported() bool {
    const s = latestState() orelse return false;
    return !s.trial and s.running_version == updater_state.cfg.running_version and s.phase == .idle;
}

var v1_buf: [image.header_size + 60_000]u8 = undefined;
var v2_buf: [image.header_size + 100_000]u8 = undefined;
var v3_buf: [image.header_size + 80_000]u8 = undefined;

test "an MCU node takes an update over the bus, confirms it, and rolls back one that never confirms" {
    try testing.expect(Q.setClusterKey(key));
    try testing.expect(Q.setFederationPort(22341));
    defer federation.resetForTests();
    try testing.expect(Q.setRegistryPort(22340));
    try testing.expect(Q.run());
    defer Q.deinit();
    try testing.expect(Q.runPublisher("dev/update", null, null, null));
    try testing.expect(Q.subscribeFrames("dev/update/state", onState, null));
    defer for (dead_ports[0..dead_count]) |*p| p.deinit();

    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "/tmp/qnnt-update-test-{d}.flash", .{std.c.getpid()});
    _ = std.c.unlink(path);
    defer _ = std.c.unlink(path);
    var ff = try mcu.FileFlash.open(path, flash_size);
    defer ff.close();

    // The factory image in slot A.
    const v1 = makeImage(&v1_buf, 1, 60_000);
    try ff.flash().write(layout.slots[0], v1);

    // Boot 1: v1, untried board. v2 goes in over the bus and is applied.
    const v2 = makeImage(&v2_buf, 2, 100_000);
    const t0 = monoUs();
    const b1 = try runBoot(&ff, v2, true, 30, never);
    try testing.expectEqual(@as(u64, 1), b1.version);
    try testing.expect(b1.reset);
    const boot_ms = (receiving_at.load(.monotonic) - t0) / 1000;
    const transfer_ms = (ready_at.load(.monotonic) - receiving_at.load(.monotonic)) / 1000;

    // Boot 2: v2 on trial; it comes up healthy and confirms.
    const b2 = try runBoot(&ff, null, true, 20, confirmedAndReported);
    try testing.expectEqual(@as(u64, 2), b2.version);
    try testing.expect(b2.trial);
    try testing.expect(b2.confirmed);
    {
        const t = (try update.table.load(ff.flash(), layout.table)).?.table;
        try testing.expectEqual(update.table.State.confirmed, t.slots[1].state);
        try testing.expectEqual(@as(u1, 1), t.boot);
    }

    // v3 goes into slot A the same way.
    const v3 = makeImage(&v3_buf, 3, 80_000);
    const b3 = try runBoot(&ff, v3, true, 30, never);
    try testing.expectEqual(@as(u64, 2), b3.version);
    try testing.expect(b3.reset);

    // v3 never confirms: each trial boot runs out its deadline and resets.
    for (0..update.boot.max_attempts) |_| {
        const b = try runBoot(&ff, null, false, 10, never);
        try testing.expectEqual(@as(u64, 3), b.version);
        try testing.expect(b.trial and b.reset and !b.confirmed);
    }
    // And the loader goes back to v2, confirmed, by itself.
    const back = try update.boot.choose(ff.flash(), layout);
    try testing.expectEqual(@as(u64, 2), back.header.version);
    try testing.expect(!back.trial);
    try testing.expectEqual(@as(u64, 3), back.rolled_back_from);
    std.debug.print("live update over the bus: joined and began in {d} ms, then 100 kB written and verified in {d} ms; {d} state messages\n", .{ boot_ms, transfer_ms, states_seen.load(.monotonic) });
}
