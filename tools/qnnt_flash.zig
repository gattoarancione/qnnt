//! qnnt-flash: send a slot image to a microcontroller node over the bus, and apply it.
//!
//!     qnnt-flash <node-name> <image.slot> [--no-apply] [--no-wait] [--timeout <seconds>]
//!                [--key <cluster-key> --federation-port <port>]
//!
//! It publishes `<node-name>/update` and follows `<node-name>/update/state`, keeping no
//! more than 8 KiB in flight beyond what the node reports written, and resending from there
//! when progress stalls. Without --no-apply the node reboots into the image once it is
//! written and verified; it then confirms itself once healthy, or rolls back by itself, and
//! qnnt-flash waits to report which (--no-wait leaves at the reboot). When qnnt-flash is the
//! gateway, the waiting matters: the node proves itself healthy by joining it.
//!
//! On a host that already runs a qnnt registry and federation gateway, it joins as an
//! ordinary node. With --key and --federation-port it is the gateway itself, for a bench
//! with nothing else running.

const std = @import("std");
const qnnt = @import("qnnt");
const mcu = @import("qnnt").mcu;
const Q = qnnt.Qnnt;
const Told = qnnt.Told;
const wire = mcu.update_wire;
const Status = mcu.update.updater.Status;

var lock = std.atomic.Value(bool).init(false);
var latest: ?Status = null;

fn onState(_: []const u8, frame: Told.Frame, _: ?*anyopaque) void {
    const s = wire.statusFromFrame(frame) catch return;
    while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    latest = s;
    lock.store(false, .release);
}

fn current() ?Status {
    while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    defer lock.store(false, .release);
    return latest;
}

/// After the apply: the node reboots, runs the new version on trial, and confirms it -- or
/// comes back on the old one. Reported from its state messages.
fn awaitOutcome(name: []const u8, old: u64, h: mcu.update.image.Header, start: u64, timeout_s: u64) u8 {
    var seen_trial = false;
    while (@as(u64, @intCast(Q.nowMicros())) - start < timeout_s * 1_000_000) {
        if (current()) |s| {
            if (s.running_version == h.version) {
                if (!s.trial) {
                    std.debug.print("qnnt-flash: {s} runs v{d}, confirmed\n", .{ name, h.version });
                    return 0;
                }
                if (!seen_trial) {
                    seen_trial = true;
                    std.debug.print("qnnt-flash: {s} booted v{d} on trial, waiting for it to confirm\n", .{ name, h.version });
                }
            } else if (seen_trial and s.running_version == old) {
                return fail("{s} rolled back to v{d}: v{d} did not confirm", .{ name, old, h.version });
            }
        }
        _ = Q.sleepMs(20);
    }
    return fail("timed out waiting for {s} to {s}", .{ name, if (seen_trial) "confirm" else "come back after the reboot" });
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print("qnnt-flash: " ++ fmt ++ "\n", args);
    return 1;
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    var positional: [2][]const u8 = undefined;
    var npos: usize = 0;
    var apply = true;
    var wait = true;
    var timeout_s: u64 = 300;
    var key: ?[]const u8 = null;
    var fed_port: ?u16 = null;
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--no-apply")) {
            apply = false;
        } else if (std.mem.eql(u8, a, "--no-wait")) {
            wait = false;
        } else if (std.mem.eql(u8, a, "--timeout")) {
            timeout_s = std.fmt.parseInt(u64, it.next() orelse return fail("--timeout needs seconds", .{}), 10) catch return fail("bad --timeout", .{});
        } else if (std.mem.eql(u8, a, "--key")) {
            key = it.next() orelse return fail("--key needs a value", .{});
        } else if (std.mem.eql(u8, a, "--federation-port")) {
            fed_port = std.fmt.parseInt(u16, it.next() orelse return fail("--federation-port needs a port", .{}), 10) catch return fail("bad --federation-port", .{});
        } else {
            if (npos == 2) return fail("unexpected argument {s}", .{a});
            positional[npos] = a;
            npos += 1;
        }
    }
    if (npos != 2) return fail("usage: qnnt-flash <node-name> <image.slot> [--no-apply] [--timeout s] [--key k --federation-port p]", .{});
    const name = positional[0];

    const img = blk: {
        const z = try alloc.dupeZ(u8, positional[1]);
        defer alloc.free(z);
        const fd = std.c.open(z, .{ .ACCMODE = .RDONLY });
        if (fd < 0) return fail("cannot open {s}", .{positional[1]});
        defer _ = std.c.close(fd);
        var list: std.ArrayList(u8) = .empty;
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = std.c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            try list.appendSlice(alloc, buf[0..@intCast(n)]);
        }
        break :blk try list.toOwnedSlice(alloc);
    };
    defer alloc.free(img);
    var sender = mcu.UpdateSender.init(img, apply) catch return fail("{s} is not a whole slot image", .{positional[1]});

    // QNNT_JUNCTION among the rest: a node reached only through a junction is updated
    // through it.
    Q.configureFromEnvironment();
    if (key) |k| if (!Q.setClusterKey(k)) return fail("bad cluster key", .{});
    if (fed_port) |p| if (!Q.setFederationPort(p)) return fail("bad federation port", .{});
    if (!Q.run()) return fail("qnnt did not start", .{});
    defer Q.deinit();

    var topic_buf: [2][128]u8 = undefined;
    const update_topic = std.fmt.bufPrint(&topic_buf[0], "{s}/update", .{name}) catch return fail("node name too long", .{});
    const state_topic = std.fmt.bufPrint(&topic_buf[1], "{s}/update/state", .{name}) catch return fail("node name too long", .{});
    if (!Q.runPublisher(update_topic, null, null, null)) return fail("cannot publish {s}", .{update_topic});
    if (!Q.subscribeFrames(state_topic, onState, null)) return fail("cannot subscribe {s}", .{state_topic});
    std.debug.print("qnnt-flash: {d} bytes for {s}, waiting for {s}\n", .{ img.len, name, state_topic });

    var out: [wire.max_message]u8 = undefined;
    const start: u64 = @intCast(Q.nowMicros());
    var began: ?u64 = null;
    var last_pct: u32 = 101;
    while (@as(u64, @intCast(Q.nowMicros())) - start < timeout_s * 1_000_000) {
        const now: u64 = @intCast(Q.nowMicros());
        const st = current();
        var sent: u32 = 0;
        while (sent < 32) : (sent += 1) {
            switch (sender.step(st, now, &out)) {
                .send => |bytes| Q.publish(update_topic, bytes) catch {},
                .wait => break,
                .done => {
                    const s = st.?;
                    const ms = (now - (began orelse now)) / 1000;
                    if (apply) {
                        std.debug.print("qnnt-flash: written and verified in {d} ms; {s} is rebooting into it (it confirms once healthy, or rolls back)\n", .{ ms, name });
                    } else {
                        std.debug.print("qnnt-flash: written and verified in {d} ms into slot {d}; not applied\n", .{ ms, s.slot });
                    }
                    if (sender.restarts > 0) std.debug.print("qnnt-flash: {d} stalls resent\n", .{sender.restarts});
                    if (!apply or !wait) return 0;
                    return awaitOutcome(name, s.running_version, mcu.update.image.Header.decode(img[0..mcu.update.image.header_size]) catch unreachable, start, timeout_s);
                },
                .failed => |f| return fail("{s} refused the image: {s}", .{ name, @tagName(f) }),
            }
        }
        if (st) |s| if (std.mem.eql(u8, &s.digest, &sender.digest) and s.total > 0) {
            if (began == null) {
                began = now;
                std.debug.print("qnnt-flash: {s} runs v{d}; writing slot {d}\n", .{ name, s.running_version, s.slot });
            }
            const pct: u32 = @intCast(@as(u64, s.written) * 100 / s.total);
            if (pct / 10 != last_pct / 10) {
                last_pct = pct;
                std.debug.print("qnnt-flash: {d}% ({s})\n", .{ pct, @tagName(s.phase) });
            }
        };
        _ = Q.sleepMs(if (sent > 0) 0 else 2);
    }
    return fail("timed out after {d} s{s}", .{ timeout_s, if (current() == null) ": the node never answered" else "" });
}
