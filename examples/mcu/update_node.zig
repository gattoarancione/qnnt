//! A simulated board on this machine, for trying the live update with the real tools: a
//! microcontroller node on the POSIX port whose flash is a file. Each "boot" runs the
//! loader's choice on the file and announces the version it picked; a reset from the update
//! service is a new boot. The image's payload is never run -- the version is the firmware.
//!
//!     qnnt-update-node <flash-file> <public-key-hex> <cluster-key> [gateway-port] [--factory image.slot]
//!
//! --factory writes an image into slot A first, as a board leaves the factory. Then, in
//! another terminal:
//!
//!     qnnt-flash dev v2.slot --key <cluster-key> --federation-port 2223
//!
//! With `--junction host:port --junction-key <hex> --identity <file>` it joins that junction
//! instead of a gateway (proposals/junction.md, phase 4), as a board alone on its network
//! would; the cluster key is then unused. qnnt-flash reaches it with QNNT_JUNCTION set.

const std = @import("std");
const mcu = @import("qnnt").mcu;
const PosixPort = mcu.PosixPort;
const update = mcu.update;

const S = update.flash.sector_size;
/// The Teensy layout, smaller: table copies, then two 1 MiB slots.
const slot_capacity = 256 * S;
const layout: update.Layout = .{
    .table = .{ .copy0 = 0, .copy1 = S },
    .slots = .{ 2 * S, 2 * S + slot_capacity },
    .slot_capacity = slot_capacity,
};
const flash_size = 2 * S + 2 * slot_capacity;

const Node = mcu.Node(.{ .max_frame_bytes = 2048, .ring_bytes = 8192, .max_publishers = 1, .max_subscriptions = 1, .junction = true });

extern "c" fn getentropy(buf: [*]u8, len: usize) c_int;
fn random(out: []u8) void {
    var rest = out;
    while (rest.len != 0) {
        const n = @min(rest.len, 256);
        if (getentropy(rest.ptr, n) != 0) @panic("getentropy failed");
        rest = rest[n..];
    }
}
const U = update.Updater(32);
const Service = mcu.UpdateService(Node, U);

var node: Node = undefined;
var updater: U = undefined;
var service: Service = undefined;

fn monoUs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print("qnnt-update-node: " ++ fmt ++ "\n", args);
    return 1;
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    var pos: [4][]const u8 = undefined;
    var npos: usize = 0;
    var factory: ?[]const u8 = null;
    var junction_spec: ?[]const u8 = null;
    var junction_key: ?[32]u8 = null;
    var identity_path: ?[]const u8 = null;
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--factory")) {
            factory = it.next() orelse return fail("--factory needs an image", .{});
        } else if (std.mem.eql(u8, a, "--junction")) {
            junction_spec = it.next() orelse return fail("--junction needs host:port", .{});
        } else if (std.mem.eql(u8, a, "--junction-key")) {
            junction_key = @import("qnnt").junction.noise.parseKey(it.next() orelse "") orelse return fail("--junction-key needs 64 hex digits", .{});
        } else if (std.mem.eql(u8, a, "--identity")) {
            identity_path = it.next() orelse return fail("--identity needs a file", .{});
        } else if (npos < pos.len) {
            pos[npos] = a;
            npos += 1;
        }
    }
    if (npos < 3) return fail("usage: qnnt-update-node <flash-file> <public-key-hex> <cluster-key> [gateway-port] [--factory image.slot]", .{});
    var public_key: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&public_key, pos[1]) catch return fail("bad public key", .{});
    const port_no: u16 = if (npos > 3) std.fmt.parseInt(u16, pos[3], 10) catch return fail("bad port", .{}) else 2223;

    var junction: ?mcu.JunctionOptions = null;
    if (junction_spec) |spec| {
        const colon = std.mem.lastIndexOfScalar(u8, spec, ':');
        const me = @import("qnnt").junction.identity.load(identity_path orelse return fail("--junction needs --identity", .{}), "qnnt-update-node") catch
            return fail("cannot read the identity file", .{});
        junction = .{
            .host = if (colon) |c| spec[0..c] else spec,
            .port = if (colon) |c| std.fmt.parseInt(u16, spec[c + 1 ..], 10) catch return fail("bad junction port", .{}) else 2224,
            .junction_key = junction_key orelse return fail("--junction needs --junction-key", .{}),
            .secret = me.secret,
        };
    }

    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}", .{pos[0]}) catch return fail("path too long", .{});
    var ff = mcu.FileFlash.open(path, flash_size) catch return fail("cannot open {s}", .{pos[0]});
    defer ff.close();

    if (factory) |fpath| {
        var img_buf: [slot_capacity]u8 = undefined;
        var fbuf: [512]u8 = undefined;
        const fz = std.fmt.bufPrintZ(&fbuf, "{s}", .{fpath}) catch return fail("path too long", .{});
        const fd = std.c.open(fz, .{ .ACCMODE = .RDONLY });
        if (fd < 0) return fail("cannot open {s}", .{fpath});
        var n: usize = 0;
        while (n < img_buf.len) {
            const r = std.c.read(fd, img_buf[n..].ptr, img_buf.len - n);
            if (r <= 0) break;
            n += @intCast(r);
        }
        _ = std.c.close(fd);
        // A factory programmer erases the whole part, the table included.
        var a: u32 = 0;
        while (a < layout.slots[0]) : (a += S) try ff.flash().erase(a);
        try ff.flash().write(layout.slots[0], img_buf[0..n]);
        std.debug.print("qnnt-update-node: factory image written to slot A\n", .{});
    }

    var boots: u32 = 0;
    while (true) {
        boots += 1;
        const choice = update.boot.choose(ff.flash(), layout) catch return fail("nothing bootable in {s}", .{pos[0]});
        std.debug.print("qnnt-update-node: boot {d}: v{d} from slot {c}{s}{s}\n", .{
            boots,                                  choice.header.version, @as(u8, 'A') + choice.slot,
            if (choice.trial) " (on trial)" else "", if (choice.rolled_back_from != 0) " -- rolled back" else "",
        });
        var port: PosixPort(16) = .{};
        defer port.deinit();
        try node.init(.{
            .node_id = .{ 'u', 'p', 'd', 'a', 't', 'e', '-', 'n', 'o', 'd', 'e', 0, 0, 0, 0, 1 },
            .gateway_host = "127.0.0.1",
            .gateway_port = port_no,
            .cluster_key = pos[2],
            .now_us = monoUs,
            .random = random,
            .junction = junction,
        }, port.transport());
        updater = U.init(ff.asyncFlash(), .{
            .public_key = public_key,
            .board = "teensy41",
            .layout = layout,
            .running_slot = choice.slot,
            .running_version = choice.header.version,
        });
        try service.init(&node, &updater, .{ .name = "dev", .booted = choice }, monoUs());
        var was_trial = service.onTrial();
        while (true) {
            if (service.poll() == .reset) break;
            if (was_trial and !service.onTrial()) {
                was_trial = false;
                std.debug.print("qnnt-update-node: v{d} healthy, confirmed\n", .{choice.header.version});
            }
            const next = node.poll();
            const busy = updater.phase == .receiving or updater.phase == .verifying;
            port.pump(&node, if (busy) 0 else @intCast(@min(next -| monoUs(), 5_000) / 1000));
        }
        std.debug.print("qnnt-update-node: reset\n", .{});
    }
}
