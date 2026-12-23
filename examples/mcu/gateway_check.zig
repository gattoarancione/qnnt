//! The Linux side of the QEMU leaf scenario: a qnnt node that is the registry and the
//! federation gateway, publishes `host/cmd`, subscribes to the leaf's `mcu/imu`, and
//! passes once enough frames have arrived in order.
//!
//!     qnnt-gateway-check [frames] [seconds]      defaults: 300 60
//!
//! Built for Linux by `zig build qemu-gateway`, run inside the QEMU container by
//! docker/qemu/run.sh. Exit status 0 is a pass.

const std = @import("std");
const qnnt = @import("qnnt");
const Q = qnnt.Qnnt;
const Told = qnnt.Told;

var frames = std.atomic.Value(u32).init(0);
var gaps = std.atomic.Value(u32).init(0);
var last_seq: u64 = 0;

fn onFrame(_: []const u8, frame: Told.Frame, _: ?*anyopaque) void {
    var it = frame.objectIterator() catch return;
    const seq = while (it.next() catch return) |kv| {
        if (std.mem.eql(u8, kv.key, "seq")) break kv.value.asUint() catch return;
    } else return;
    if (last_seq != 0 and seq != last_seq + 1) _ = gaps.fetchAdd(1, .monotonic);
    last_seq = seq;
    _ = frames.fetchAdd(1, .monotonic);
}

var cmd_seq: u32 = 0;
var cmd_buf: [32]u8 = undefined;
fn cmdSource(_: []const u8, _: ?*anyopaque) ?[]const u8 {
    cmd_seq += 1;
    return std.fmt.bufPrint(&cmd_buf, "cmd {d}\n", .{cmd_seq}) catch null;
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const want: u32 = if (args.next()) |a| std.fmt.parseInt(u32, a, 10) catch 300 else 300;
    const seconds: u64 = if (args.next()) |a| std.fmt.parseInt(u64, a, 10) catch 60 else 60;

    // QNNT_JUNCTION and its two companions, in the junction scenario: the leaf is then
    // reached through the junction, and this node's uplink relays it here.
    Q.configureFromEnvironment();
    if (!Q.setClusterKey("qemu-federation-key") or !Q.setFederationPort(2223)) return 2;
    if (!Q.run()) return 2;
    defer Q.deinit();
    if (!Q.runPublisher("host/cmd", cmdSource, 20_000, null)) return 2;
    if (!Q.subscribeFrames("mcu/imu", onFrame, null)) return 2;
    std.debug.print("gateway: federation on 2223, publishing host/cmd, waiting for {d} mcu/imu frames\n", .{want});

    const start = Q.nowMicros();
    var reported: u32 = 0;
    while (Q.nowMicros() - start < @as(i64, @intCast(seconds * 1_000_000))) {
        const n = frames.load(.monotonic);
        if (n / 100 != reported / 100) {
            reported = n;
            std.debug.print("gateway: {d} mcu/imu frames, {d} gaps\n", .{ n, gaps.load(.monotonic) });
        }
        if (n >= want) break;
        _ = Q.sleepMs(50);
    }
    const n = frames.load(.monotonic);
    const g = gaps.load(.monotonic);
    std.debug.print("gateway: done, {d} mcu/imu frames, {d} gaps\n", .{ n, g });
    return if (n >= want and g == 0) 0 else 1;
}
