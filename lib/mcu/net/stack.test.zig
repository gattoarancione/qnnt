//! The lower layers against frames built by hand, byte for byte as they appear on a wire.

const std = @import("std");
const testing = std.testing;
const stack_mod = @import("stack.zig");
const checksum = @import("checksum.zig");
const Mac = stack_mod.Mac;
const Ip4 = stack_mod.Ip4;

const our_mac: Mac = .{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 };
const our_ip: Ip4 = .{ 192, 168, 77, 2 };
const host_mac: Mac = .{ 0x02, 0x42, 0xac, 0x11, 0x00, 0x02 };
const host_ip: Ip4 = .{ 192, 168, 77, 1 };

const Wire = struct {
    frames: [8][stack_mod.max_frame]u8 = undefined,
    lens: [8]usize = @splat(0),
    count: usize = 0,
    full: bool = false,

    fn transmit(ctx: *anyopaque, frame: []const u8) bool {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        if (w.full or w.count == w.frames.len) return false;
        @memcpy(w.frames[w.count][0..frame.len], frame);
        w.lens[w.count] = frame.len;
        w.count += 1;
        return true;
    }

    fn last(w: *Wire) []const u8 {
        return w.frames[w.count - 1][0..w.lens[w.count - 1]];
    }
};

const S = stack_mod.Stack(.{});

fn setup(s: *S, w: *Wire) void {
    s.init(.{ .ctx = w, .transmit = Wire.transmit, .mac = our_mac });
    s.configure(our_ip, .{ 255, 255, 255, 0 }, host_ip);
}

fn eth(buf: []u8, dst: Mac, src: Mac, ethertype: u16) []u8 {
    @memcpy(buf[0..6], &dst);
    @memcpy(buf[6..12], &src);
    std.mem.writeInt(u16, buf[12..14], ethertype, .big);
    return buf[14..];
}

fn arpRequest(buf: []u8, target: Ip4) []const u8 {
    const p = eth(buf, stack_mod.broadcast_mac, host_mac, stack_mod.ethertype_arp);
    @memcpy(p[0..8], &[_]u8{ 0, 1, 8, 0, 6, 4, 0, 1 });
    @memcpy(p[8..14], &host_mac);
    @memcpy(p[14..18], &host_ip);
    @memset(p[18..24], 0);
    @memcpy(p[24..28], &target);
    return buf[0 .. 14 + 28];
}

fn ipPacket(buf: []u8, src: Ip4, dst: Ip4, protocol: u8, payload: []const u8) []u8 {
    const p = eth(buf, our_mac, host_mac, stack_mod.ethertype_ipv4);
    p[0] = 0x45;
    p[1] = 0;
    std.mem.writeInt(u16, p[2..4], @intCast(20 + payload.len), .big);
    std.mem.writeInt(u16, p[4..6], 0x1234, .big);
    std.mem.writeInt(u16, p[6..8], 0x4000, .big);
    p[8] = 64;
    p[9] = protocol;
    std.mem.writeInt(u16, p[10..12], 0, .big);
    @memcpy(p[12..16], &src);
    @memcpy(p[16..20], &dst);
    std.mem.writeInt(u16, p[10..12], checksum.of(p[0..20]), .big);
    @memcpy(p[20 .. 20 + payload.len], payload);
    return buf[0 .. 14 + 20 + payload.len];
}

fn echoRequest(buf: []u8) []const u8 {
    var icmp: [16]u8 = .{ 8, 0, 0, 0, 0x00, 0x2a, 0x00, 0x01, 'q', 'n', 'n', 'e', 't', '!', '!', '!' };
    std.mem.writeInt(u16, icmp[2..4], checksum.of(&icmp), .big);
    return ipPacket(buf, host_ip, our_ip, stack_mod.proto_icmp, &icmp);
}

test "configuring announces the address with a gratuitous ARP" {
    var w: Wire = .{};
    var s: S = undefined;
    setup(&s, &w);
    try testing.expectEqual(@as(usize, 1), w.count);
    const f = w.last();
    try testing.expectEqualSlices(u8, &stack_mod.broadcast_mac, f[0..6]);
    try testing.expectEqualSlices(u8, &our_mac, f[6..12]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x08, 0x06 }, f[12..14]);
    try testing.expectEqualSlices(u8, &our_ip, f[14 + 14 .. 14 + 18]); // sender ip
    try testing.expectEqualSlices(u8, &our_ip, f[14 + 24 .. 14 + 28]); // target ip: ours
}

test "an ARP request for us is answered, and one for someone else is not" {
    var w: Wire = .{};
    var s: S = undefined;
    setup(&s, &w);
    w.count = 0;
    var buf: [64]u8 = undefined;
    s.input(arpRequest(&buf, .{ 192, 168, 77, 99 }), 0);
    try testing.expectEqual(@as(usize, 0), w.count);
    s.input(arpRequest(&buf, our_ip), 0);
    try testing.expectEqual(@as(usize, 1), w.count);
    const f = w.last();
    try testing.expectEqual(@as(usize, 42), f.len);
    try testing.expectEqualSlices(u8, &host_mac, f[0..6]);
    const p = f[14..];
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, p[6..8], .big)); // reply
    try testing.expectEqualSlices(u8, &our_mac, p[8..14]);
    try testing.expectEqualSlices(u8, &our_ip, p[14..18]);
    try testing.expectEqualSlices(u8, &host_mac, p[18..24]);
    try testing.expectEqualSlices(u8, &host_ip, p[24..28]);
    // And the asker is now known, so replying to it needs no ARP of our own.
    try testing.expectEqualSlices(u8, &host_mac, &s.resolve(host_ip).?);
}

test "a ping is answered with the same identifier, sequence and data" {
    var w: Wire = .{};
    var s: S = undefined;
    setup(&s, &w);
    var buf: [128]u8 = undefined;
    // As on a real segment, the pinging host has asked for our address first, and that
    // taught us its own. (Learning from arbitrary IP packets would let any frame repoint
    // our ARP table; RFC 826 learns from ARP.)
    s.input(arpRequest(&buf, our_ip), 0);
    w.count = 0;
    const req = echoRequest(&buf);
    s.input(req, 0);
    try testing.expectEqual(@as(usize, 1), w.count);
    const f = w.last();
    try testing.expectEqual(req.len, f.len);
    try testing.expectEqualSlices(u8, &host_mac, f[0..6]); // learned from the request
    const ip = f[14..34];
    try testing.expect(checksum.valid(ip));
    try testing.expectEqualSlices(u8, &our_ip, ip[12..16]);
    try testing.expectEqualSlices(u8, &host_ip, ip[16..20]);
    const icmp = f[34..];
    try testing.expectEqual(@as(u8, 0), icmp[0]);
    try testing.expect(checksum.valid(icmp));
    try testing.expectEqualSlices(u8, req[34 + 4 ..], icmp[4..]);
    try testing.expectEqual(@as(u32, 1), s.counters.echo_replies);
}

test "damaged, fragmented and foreign packets are dropped and counted" {
    var w: Wire = .{};
    var s: S = undefined;
    setup(&s, &w);
    w.count = 0;
    var buf: [128]u8 = undefined;

    var bad = echoRequest(&buf);
    var copy: [128]u8 = undefined;
    @memcpy(copy[0..bad.len], bad);
    copy[14 + 10] ^= 0xff; // IP checksum
    s.input(copy[0..bad.len], 0);
    try testing.expectEqual(@as(u32, 1), s.counters.ip_bad_checksum);

    bad = echoRequest(&buf);
    @memcpy(copy[0..bad.len], bad);
    std.mem.writeInt(u16, copy[14 + 6 ..][0..2], 0x2000, .big); // more fragments
    std.mem.writeInt(u16, copy[14 + 10 ..][0..2], 0, .big);
    std.mem.writeInt(u16, copy[14 + 10 ..][0..2], checksum.of(copy[14..34]), .big);
    s.input(copy[0..bad.len], 0);
    try testing.expectEqual(@as(u32, 1), s.counters.ip_fragments_dropped);

    const other = ipPacket(&buf, host_ip, .{ 192, 168, 77, 50 }, stack_mod.proto_icmp, &.{ 8, 0, 0xf7, 0xff, 0, 0, 0, 0 });
    s.input(other, 0);
    try testing.expectEqual(@as(u32, 1), s.counters.ip_not_for_us);

    s.input(buf[0..10], 0);
    try testing.expectEqual(@as(u32, 1), s.counters.malformed);
    try testing.expectEqual(@as(usize, 0), w.count);
}

test "an off-link address resolves through the gateway, asking once per retry interval" {
    var w: Wire = .{};
    var s: S = undefined;
    setup(&s, &w);
    w.count = 0;
    const far: Ip4 = .{ 10, 1, 2, 3 };
    try testing.expect(s.resolve(far) == null);
    try testing.expectEqual(@as(usize, 1), w.count);
    try testing.expectEqualSlices(u8, &host_ip, w.last()[14 + 24 .. 14 + 28]); // asks for the gateway
    try testing.expect(s.resolve(far) == null);
    try testing.expectEqual(@as(usize, 1), w.count); // not again so soon
    s.now_us += 1_000_000;
    try testing.expect(s.resolve(far) == null);
    try testing.expectEqual(@as(usize, 2), w.count);

    // The gateway answers; now the far address resolves to the gateway's MAC.
    var buf: [64]u8 = undefined;
    const reply = arpRequest(&buf, our_ip);
    s.input(reply, s.now_us);
    try testing.expectEqualSlices(u8, &host_mac, &s.resolve(far).?);
}

test "datagrams other than ICMP go to the upper layer" {
    var w: Wire = .{};
    var s: S = undefined;
    setup(&s, &w);
    const Up = struct {
        var got: ?stack_mod.Datagram = null;
        var payload: [16]u8 = undefined;
        fn handle(_: *anyopaque, d: stack_mod.Datagram) void {
            @memcpy(payload[0..d.payload.len], d.payload);
            got = d;
        }
    };
    var dummy: u8 = 0;
    s.upper = .{ .ctx = &dummy, .handle = Up.handle };
    var buf: [128]u8 = undefined;
    s.input(ipPacket(&buf, host_ip, our_ip, stack_mod.proto_tcp, "segment"), 0);
    try testing.expectEqual(stack_mod.proto_tcp, Up.got.?.protocol);
    try testing.expectEqualStrings("segment", Up.payload[0..7]);
}

test "fuzz: arbitrary and mutated frames never crash the stack" {
    var w: Wire = .{};
    var s: S = undefined;
    setup(&s, &w);
    var prng = std.Random.DefaultPrng.init(0x51ce);
    const rand = prng.random();
    var buf: [stack_mod.max_frame]u8 = undefined;
    for (0..5000) |i| {
        w.count = 0;
        const n = rand.intRangeAtMost(usize, 0, 200);
        if (i % 2 == 0) {
            rand.bytes(buf[0..n]);
        } else {
            // A valid ping or ARP with a few bytes flipped: reaches deeper than noise does.
            var tmp: [128]u8 = undefined;
            const base = if (i % 4 == 1) echoRequest(&tmp) else arpRequest(&tmp, our_ip);
            @memcpy(buf[0..base.len], base);
            for (0..rand.intRangeAtMost(usize, 1, 4)) |_| buf[rand.uintLessThan(usize, base.len)] ^= rand.int(u8);
            s.input(buf[0..base.len], 0);
            continue;
        }
        s.input(buf[0..n], 0);
    }
}
