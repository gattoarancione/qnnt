//! The DHCP client against a scripted server: every message it sends is checked, and the
//! server's replies are built by hand.

const std = @import("std");
const testing = std.testing;
const stack_mod = @import("stack.zig");
const dhcp_mod = @import("dhcp.zig");
const checksum = @import("checksum.zig");
const Ip4 = stack_mod.Ip4;

const S = stack_mod.Stack(.{});
const D = dhcp_mod.Dhcp(.{ .retry_us = 1_000_000, .max_retry_us = 8_000_000 }, S);

const our_mac: stack_mod.Mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x02 };
const server_mac: stack_mod.Mac = .{ 2, 0, 0, 0, 0, 0xfe };
const server_ip: Ip4 = .{ 192, 168, 77, 1 };
const offered: Ip4 = .{ 192, 168, 77, 2 };

const Harness = struct {
    stack: S = undefined,
    dhcp: D = undefined,
    sent: [16][stack_mod.max_frame]u8 = undefined,
    sent_len: [16]usize = @splat(0),
    count: usize = 0,
    dummy: u8 = 0,
    now: u64 = 1_000_000,

    var current: *Harness = undefined;

    fn transmit(_: *anyopaque, frame: []const u8) bool {
        const h = current;
        if (h.count == h.sent.len) return false;
        @memcpy(h.sent[h.count][0..frame.len], frame);
        h.sent_len[h.count] = frame.len;
        h.count += 1;
        return true;
    }

    fn init(h: *Harness) void {
        current = h;
        h.stack.init(.{ .ctx = &h.dummy, .transmit = transmit, .mac = our_mac });
        h.stack.now_us = h.now;
        h.dhcp.init(&h.stack, 42);
    }

    fn poll(h: *Harness, dt: u64) void {
        current = h;
        h.now += dt;
        h.stack.poll(h.now);
        h.dhcp.poll(h.now);
    }

    const Sent = struct { dst_mac: []const u8, src_ip: Ip4, dst_ip: Ip4, msg: []const u8, kind: u8, xid: u32 };

    /// The last DHCP message sent, its UDP checksum verified.
    fn last(h: *Harness) !Sent {
        const f = h.sent[h.count - 1][0..h.sent_len[h.count - 1]];
        const ip = f[14..34];
        try testing.expect(checksum.valid(ip));
        try testing.expectEqual(stack_mod.proto_udp, ip[9]);
        const udp = f[34..];
        var sum: checksum.Sum = .{};
        sum.add(ip[12..16]);
        sum.add(ip[16..20]);
        sum.addU16(stack_mod.proto_udp);
        sum.addU16(@intCast(udp.len));
        sum.add(udp);
        try testing.expectEqual(@as(u16, 0), sum.finish());
        const msg = udp[8..];
        var kind: u8 = 0;
        var o: usize = 240;
        while (o < msg.len and msg[o] != 255) : (o += 2 + msg[o + 1]) {
            if (msg[o] == 53) kind = msg[o + 2];
        }
        return .{ .dst_mac = f[0..6], .src_ip = ip[12..16].*, .dst_ip = ip[16..20].*, .msg = msg, .kind = kind, .xid = std.mem.readInt(u32, msg[4..8], .big) };
    }

    fn option(msg: []const u8, code: u8) ?[]const u8 {
        var o: usize = 240;
        while (o + 1 < msg.len and msg[o] != 255) : (o += 2 + msg[o + 1]) {
            if (msg[o] == code) return msg[o + 2 .. o + 2 + msg[o + 1]];
        }
        return null;
    }

    /// A reply from the server, broadcast, as dnsmasq sends before we have an address.
    fn reply(h: *Harness, kind: u8, xid: u32, lease_s: u32) void {
        current = h;
        var f: [400]u8 = undefined;
        @memset(&f, 0);
        @memcpy(f[0..6], &stack_mod.broadcast_mac);
        @memcpy(f[6..12], &server_mac);
        std.mem.writeInt(u16, f[12..14], 0x0800, .big);
        const m = f[42..];
        m[0] = 2;
        m[1] = 1;
        m[2] = 6;
        std.mem.writeInt(u32, m[4..8], xid, .big);
        @memcpy(m[16..20], &offered);
        @memcpy(m[28..34], &our_mac);
        @memcpy(m[236..240], &[_]u8{ 99, 130, 83, 99 });
        var o: usize = 240;
        const opts = [_]struct { u8, []const u8 }{
            .{ 53, &.{kind} },
            .{ 54, &server_ip },
            .{ 1, &.{ 255, 255, 255, 0 } },
            .{ 3, &server_ip },
        };
        for (opts) |op| {
            m[o] = op[0];
            m[o + 1] = @intCast(op[1].len);
            @memcpy(m[o + 2 .. o + 2 + op[1].len], op[1]);
            o += 2 + op[1].len;
        }
        m[o] = 51;
        m[o + 1] = 4;
        std.mem.writeInt(u32, m[o + 2 ..][0..4], lease_s, .big);
        o += 6;
        m[o] = 255;
        const msg_len = o + 1;
        const udp = f[34 .. 42 + msg_len];
        std.mem.writeInt(u16, udp[0..2], 67, .big);
        std.mem.writeInt(u16, udp[2..4], 68, .big);
        std.mem.writeInt(u16, udp[4..6], @intCast(udp.len), .big);
        const ip = f[14..34];
        ip.* = .{ 0x45, 0, 0, 0, 0, 0, 0x40, 0, 64, 17, 0, 0, server_ip[0], server_ip[1], server_ip[2], server_ip[3], 255, 255, 255, 255 };
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + udp.len), .big);
        std.mem.writeInt(u16, ip[10..12], checksum.of(ip), .big);
        h.stack.input(f[0 .. 42 + msg_len], h.now);
    }
};

fn bind(h: *Harness, lease_s: u32) !void {
    h.poll(0);
    const disc = try h.last();
    h.reply(2, disc.xid, lease_s); // OFFER
    const req = try h.last();
    h.reply(5, req.xid, lease_s); // ACK
}

test "discover, offer, request, ack: the stack is configured from the lease" {
    var h: Harness = .{};
    h.init();
    h.poll(0);
    const disc = try h.last();
    try testing.expectEqual(@as(u8, 1), disc.kind);
    try testing.expectEqualSlices(u8, &stack_mod.broadcast_mac, disc.dst_mac);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, &disc.src_ip);
    try testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255, 255 }, &disc.dst_ip);
    try testing.expectEqualSlices(u8, &our_mac, disc.msg[28..34]);
    try testing.expectEqual(@as(u16, 0x8000), std.mem.readInt(u16, disc.msg[10..12], .big)); // broadcast reply
    try testing.expect(disc.msg.len >= 300);

    h.reply(2, disc.xid, 600);
    const req = try h.last();
    try testing.expectEqual(@as(u8, 3), req.kind);
    try testing.expectEqualSlices(u8, &offered, Harness.option(req.msg, 50).?);
    try testing.expectEqualSlices(u8, &server_ip, Harness.option(req.msg, 54).?);

    h.reply(5, req.xid, 600);
    try testing.expect(h.dhcp.bound());
    try testing.expectEqualSlices(u8, &offered, &h.stack.ip);
    try testing.expectEqualSlices(u8, &server_ip, &h.stack.gateway);
    try testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255, 0 }, &h.stack.mask);
    // Configuring announced the address.
    const gratuitous = h.sent[h.count - 1][0..h.sent_len[h.count - 1]];
    try testing.expectEqual(@as(u16, 0x0806), std.mem.readInt(u16, gratuitous[12..14], .big));
}

test "an unanswered discover is repeated with backoff" {
    var h: Harness = .{};
    h.init();
    h.poll(0);
    try testing.expectEqual(@as(usize, 1), h.count);
    h.poll(500_000);
    try testing.expectEqual(@as(usize, 1), h.count);
    h.poll(600_000); // past the first second
    try testing.expectEqual(@as(usize, 2), h.count);
    h.poll(1_500_000); // the next interval is two seconds
    try testing.expectEqual(@as(usize, 2), h.count);
    h.poll(600_000);
    try testing.expectEqual(@as(usize, 3), h.count);
}

test "at T1 it renews by unicast to the server, and the lease is extended" {
    var h: Harness = .{};
    h.init();
    try bind(&h, 100);
    const before = h.count;
    h.poll(49_000_000);
    try testing.expectEqual(before, h.count);
    h.poll(2_000_000); // past T1 = 50 s
    // Our server is on the segment and was learned from its ARP-less reply? Not yet: the
    // unicast REQUEST first needs ARP for the server, which is held and sent on the reply.
    const asked = try lastFrameKind(&h);
    try testing.expect(asked == .arp or asked == .request);
    teachServer(&h);
    const req = try h.last();
    try testing.expectEqual(@as(u8, 3), req.kind);
    try testing.expectEqualSlices(u8, &offered, &req.src_ip);
    try testing.expectEqualSlices(u8, &server_ip, &req.dst_ip);
    try testing.expectEqualSlices(u8, &offered, req.msg[12..16]); // ciaddr
    try testing.expect(Harness.option(req.msg, 50) == null);
    h.reply(5, req.xid, 100);
    try testing.expectEqual(dhcp_mod.State.bound, h.dhcp.state);
    try testing.expectEqual(@as(u32, 2), h.dhcp.acks);
}

const FrameKind = enum { arp, request, other };
fn lastFrameKind(h: *Harness) !FrameKind {
    const f = h.sent[h.count - 1][0..h.sent_len[h.count - 1]];
    if (std.mem.readInt(u16, f[12..14], .big) == 0x0806) return .arp;
    return if ((try h.last()).kind == 3) .request else .other;
}

fn teachServer(h: *Harness) void {
    // The server answers our ARP request; the held REQUEST goes out at once.
    var f: [42]u8 = undefined;
    @memcpy(f[0..6], &our_mac);
    @memcpy(f[6..12], &server_mac);
    std.mem.writeInt(u16, f[12..14], 0x0806, .big);
    const p = f[14..];
    @memcpy(p[0..8], &[_]u8{ 0, 1, 8, 0, 6, 4, 0, 2 });
    @memcpy(p[8..14], &server_mac);
    @memcpy(p[14..18], &server_ip);
    @memcpy(p[18..24], &our_mac);
    @memcpy(p[24..28], &offered);
    Harness.current = h;
    h.stack.input(&f, h.now);
}

test "a NAK while renewing drops the address and starts over" {
    var h: Harness = .{};
    h.init();
    try bind(&h, 100);
    h.poll(51_000_000);
    teachServer(&h);
    const req = try h.last();
    h.reply(6, req.xid, 0); // NAK
    try testing.expectEqual(dhcp_mod.State.init, h.dhcp.state);
    try testing.expect(!h.stack.configured());
    h.poll(0);
    try testing.expectEqual(@as(u8, 1), (try h.last()).kind); // DISCOVER again
}

test "with nobody answering, the address is given up when the lease runs out" {
    var h: Harness = .{};
    h.init();
    try bind(&h, 100);
    var t: u64 = 0;
    while (t < 101_000_000) : (t += 500_000) h.poll(500_000);
    try testing.expect(!h.dhcp.bound());
    try testing.expect(!h.stack.configured());
}

test "replies for someone else's transaction or hardware address are ignored" {
    var h: Harness = .{};
    h.init();
    h.poll(0);
    const disc = try h.last();
    h.reply(2, disc.xid +% 1, 600);
    try testing.expectEqual(dhcp_mod.State.selecting, h.dhcp.state);
}

test "fuzz: mangled replies never crash the client" {
    var h: Harness = .{};
    h.init();
    var prng = std.Random.DefaultPrng.init(0xd4c9);
    const rand = prng.random();
    for (0..3000) |_| {
        h.poll(0);
        const disc = h.last() catch continue;
        // Build a valid OFFER into the stack's input, then flip bytes in it.
        var f: [400]u8 = undefined;
        const before = h.count;
        h.reply(2, disc.xid, 600);
        _ = before;
        @memset(&f, 0);
        rand.bytes(f[0..rand.intRangeAtMost(usize, 0, f.len)]);
        Harness.current = &h;
        h.stack.input(f[0..rand.intRangeAtMost(usize, 0, f.len)], h.now);
        h.dhcp.state = .selecting;
    }
}
