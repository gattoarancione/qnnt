//! The microcontroller core against the real host library, over real sockets, in one
//! process: a qnnt node holding the registry and acting as federation gateway, and an MCU
//! node on the POSIX port that joins through it.
//!
//! What it proves end to end: the leaf authenticates and takes the gateway's signed time;
//! its topic federates into the host's directory and a host subscriber receives every
//! message in order; a host topic federates back and the MCU subscriber receives it.

const std = @import("std");
const testing = std.testing;
const qnnt = @import("qnnt.zig");
const Q = qnnt.Qnnt;
const Told = qnnt.Told;
const federation = @import("federation.zig");
const mcu = @import("mcu.zig");
const PosixPort = @import("mcu/ports/posix.zig").PosixPort;

fn monoUs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

const mcu_id: mcu.proto.NodeId = .{ 0x6d, 0x63, 0x75, 0x2d, 0x69, 0x6e, 0x74, 0x65, 0x72, 0x6f, 0x70, 0, 0, 0, 0, 1 };
const key = "mcu-interop-key";

// Host side: frames from the MCU, checked for order.
var host_frames = std.atomic.Value(u32).init(0);
var host_gaps = std.atomic.Value(u32).init(0);
var host_last_seq: u64 = 0;

fn onHostFrame(_: []const u8, frame: Told.Frame, _: ?*anyopaque) void {
    var it = frame.objectIterator() catch return;
    const seq = while (it.next() catch return) |kv| {
        if (std.mem.eql(u8, kv.key, "seq")) break kv.value.asUint() catch return;
    } else return;
    if (host_last_seq != 0 and seq != host_last_seq + 1) _ = host_gaps.fetchAdd(1, .monotonic);
    host_last_seq = seq;
    _ = host_frames.fetchAdd(1, .monotonic);
}

// Host side: a text topic for the MCU to receive.
var host_cmd_seq: u32 = 0;
var host_cmd_buf: [32]u8 = undefined;
fn hostCmdSource(_: []const u8, _: ?*anyopaque) ?[]const u8 {
    host_cmd_seq += 1;
    return std.fmt.bufPrint(&host_cmd_buf, "cmd {d}\n", .{host_cmd_seq}) catch null;
}

// MCU side: the host's commands, checked for order.
var mcu_cmds: u32 = 0;
var mcu_cmd_gaps: u32 = 0;
var mcu_last_cmd: u32 = 0;
fn onMcuCmd(_: ?*anyopaque, topic: []const u8, msg: []const u8) void {
    std.debug.assert(std.mem.eql(u8, topic, "host/cmd"));
    const text = std.mem.trimEnd(u8, msg, "\n");
    if (!std.mem.startsWith(u8, text, "cmd ") or msg[msg.len - 1] != '\n') return;
    const n = std.fmt.parseInt(u32, text[4..], 10) catch return;
    if (mcu_last_cmd != 0 and n != mcu_last_cmd + 1) mcu_cmd_gaps += 1;
    mcu_last_cmd = n;
    mcu_cmds += 1;
}

test "an MCU leaf federates through a host gateway, both ways, with signed time" {
    try testing.expect(Q.setClusterKey(key));
    try testing.expect(Q.setFederationPort(22331));
    defer federation.resetForTests();
    try testing.expect(Q.setRegistryPort(22330));
    try testing.expect(Q.run());
    defer Q.deinit();

    try testing.expect(Q.runPublisher("host/cmd", hostCmdSource, 20_000, null));
    try testing.expect(Q.subscribeFrames("mcu/imu", onHostFrame, null));

    const Node = mcu.Node(.{ .max_frame_bytes = 256, .ring_bytes = 4096 });
    var port: PosixPort(16) = .{};
    defer port.deinit();
    var node: Node = undefined;
    try node.init(.{
        .node_id = mcu_id,
        .gateway_host = "127.0.0.1",
        .gateway_port = 22331,
        .cluster_key = key,
        .now_us = monoUs,
    }, port.transport());
    const imu = try node.publisher("mcu/imu", .latest);
    try node.subscribe("host/cmd", .text, onMcuCmd, null);

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    var enc = Told.Encoder.init(testing.allocator, &frame);
    var seq: u64 = 0;
    var next_publish = monoUs();

    const deadline = monoUs() + 15_000_000;
    while (monoUs() < deadline) {
        const t = monoUs();
        // Publish at 100 Hz once the host's subscriber is attached, so every message
        // published can be counted as received.
        if (node.subscriberCount(imu) > 0 and t >= next_publish) {
            next_publish = t + 10_000;
            seq += 1;
            frame.clearRetainingCapacity();
            const o = try enc.beginObject();
            try enc.writeKey("seq");
            try enc.writeUint(seq);
            try enc.writeKey("t");
            try enc.writeUint(node.busNowUs());
            try enc.end(o);
            try node.publish(imu, frame.items);
        }
        const next = node.poll();
        const wait_us = @min(next -| monoUs(), 5_000);
        port.pump(&node, @intCast(wait_us / 1000));
        if (host_frames.load(.monotonic) >= 100 and mcu_cmds >= 20) break;
    }

    // The leaf: up, proven, synchronised to the gateway's clock.
    try testing.expect(node.gatewayUp());
    try testing.expect(node.gatewayProved());
    const status = node.timeStatus();
    try testing.expect(status.synced);
    // One machine, so the gateway's clock and bus time agree to within the bound plus
    // the few microseconds between the two reads.
    const bus: i64 = @intCast(node.busNowUs());
    const host_now = Q.nowMicros();
    try testing.expect(@abs(bus - host_now) <= status.error_bound_us + 2_000);

    // MCU -> host: every message, in order.
    try testing.expect(host_frames.load(.monotonic) >= 100);
    try testing.expectEqual(@as(u32, 0), host_gaps.load(.monotonic));

    // Host -> MCU: the host's topic, in order.
    try testing.expect(mcu_cmds >= 20);
    try testing.expectEqual(@as(u32, 0), mcu_cmd_gaps);

    // The host's directory holds the MCU's topic under the MCU's own node id.
    {
        qnnt.directory_mutex.lockUncancelable(qnnt.io);
        defer qnnt.directory_mutex.unlock(qnnt.io);
        const entry = qnnt.directory.getPtr("mcu/imu") orelse return error.TestUnexpectedResult;
        try testing.expectEqualSlices(u8, &mcu_id, &entry.origin);
        try testing.expect(!entry.local);
    }
}
