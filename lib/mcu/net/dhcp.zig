//! qnnet's DHCP client (RFC 2131): an address, a netmask and a router, kept renewed.
//!
//!   init ──DISCOVER──▶ selecting ──OFFER/REQUEST──▶ requesting ──ACK──▶ bound
//!    ▲                                                                   │ T1: REQUEST to
//!    │                         NAK, or the lease runs out                │ the server
//!    └──────────────────────────────────────────── renewing ◀────────────┘
//!                                                     │ T2: REQUEST broadcast
//!                                                  rebinding
//!
//! Only what a leaf needs: options 1 (mask), 3 (router), 51 (lease), 53 (type), 54 (server),
//! 58/59 (T1/T2); no relay agents, no INFORM, no DECLINE after an address conflict check.
//! Requests back off from `retry_us`, doubling up to 64 s, as RFC 2131 4.1 suggests.

const std = @import("std");
const stack_mod = @import("stack.zig");
const checksum = @import("checksum.zig");
const Ip4 = stack_mod.Ip4;

pub const client_port: u16 = 68;
pub const server_port: u16 = 67;
const magic = [4]u8{ 99, 130, 83, 99 };
const broadcast: Ip4 = @splat(0xff);
const udp_header = 8;
const bootp_fixed = 236;
/// BOOTP's minimum message, which some servers still insist on.
const min_message = 300;

const discover: u8 = 1;
const offer: u8 = 2;
const request: u8 = 3;
const ack: u8 = 5;
const nak: u8 = 6;

pub const Config = struct {
    retry_us: u64 = 4_000_000,
    max_retry_us: u64 = 64_000_000,
};

pub const State = enum { init, selecting, requesting, bound, renewing, rebinding };

pub const Lease = struct {
    address: Ip4,
    mask: Ip4,
    router: Ip4,
    server: Ip4,
    lease_us: u64,
};

pub fn Dhcp(comptime cfg: Config, comptime StackType: type) type {
    return struct {
        const Self = @This();

        stack: *StackType = undefined,
        state: State = .init,
        xid: u32 = 0,
        offered: Ip4 = @splat(0),
        server: Ip4 = @splat(0),
        lease: ?Lease = null,
        bound_at_us: u64 = 0,
        t1_us: u64 = 0,
        t2_us: u64 = 0,
        next_send_us: u64 = 0,
        backoff_us: u64 = cfg.retry_us,
        seed: u64 = 0,
        acks: u32 = 0,
        naks: u32 = 0,

        /// `seed` varies the transaction ids; a TRNG value on a real board.
        pub fn init(self: *Self, stack: *StackType, seed: u64) void {
            self.* = .{ .stack = stack, .seed = seed };
            stack.udp = .{ .ctx = self, .handle = handle };
        }

        pub fn bound(self: *const Self) bool {
            return self.state == .bound or self.state == .renewing or self.state == .rebinding;
        }

        fn newXid(self: *Self) void {
            self.seed = self.seed *% 6364136223846793005 +% 1442695040888963407;
            self.xid = @truncate(self.seed >> 32);
        }

        /// Send what is due and run out the lease. Call from the main loop.
        pub fn poll(self: *Self, now_us: u64) void {
            switch (self.state) {
                .init => {
                    self.newXid();
                    self.backoff_us = cfg.retry_us;
                    self.state = .selecting;
                    self.sendDiscover(now_us);
                },
                .selecting => if (now_us >= self.next_send_us) self.sendDiscover(now_us),
                .requesting => if (now_us >= self.next_send_us) {
                    // An OFFER whose REQUEST goes unanswered is given up after a while.
                    if (self.backoff_us >= cfg.max_retry_us) {
                        self.state = .init;
                        return;
                    }
                    self.sendRequest(now_us, false);
                },
                .bound => if (now_us >= self.bound_at_us + self.t1_us) {
                    self.state = .renewing;
                    self.backoff_us = cfg.retry_us;
                    self.newXid();
                    self.sendRequest(now_us, true);
                },
                .renewing, .rebinding => {
                    const l = self.lease.?;
                    if (now_us >= self.bound_at_us + l.lease_us) {
                        // Out of time: the address is no longer ours.
                        self.stack.unconfigure();
                        self.lease = null;
                        self.state = .init;
                        return;
                    }
                    if (self.state == .renewing and now_us >= self.bound_at_us + self.t2_us) {
                        self.state = .rebinding;
                        self.next_send_us = 0;
                    }
                    if (now_us >= self.next_send_us) self.sendRequest(now_us, self.state == .renewing);
                },
            }
        }

        fn backoff(self: *Self, now_us: u64) void {
            self.next_send_us = now_us + self.backoff_us;
            self.backoff_us = @min(self.backoff_us * 2, cfg.max_retry_us);
        }

        // ------------------------------------------------------------- building

        fn begin(self: *Self, ciaddr: Ip4) []u8 {
            const out = self.stack.payloadBuffer();
            const m = out[udp_header..];
            @memset(m[0..min_message], 0);
            m[0] = 1; // BOOTREQUEST
            m[1] = 1; // Ethernet
            m[2] = 6;
            std.mem.writeInt(u32, m[4..8], self.xid, .big);
            // Ask for broadcast replies: until bound we have no address to unicast to.
            if (!self.bound()) std.mem.writeInt(u16, m[10..12], 0x8000, .big);
            @memcpy(m[12..16], &ciaddr);
            @memcpy(m[28..34], &self.stack.nic.mac);
            @memcpy(m[bootp_fixed .. bootp_fixed + 4], &magic);
            return m;
        }

        fn sendDiscover(self: *Self, now_us: u64) void {
            const m = self.begin(@splat(0));
            var o: usize = bootp_fixed + 4;
            o = putOption(m, o, 53, &.{discover});
            o = putOption(m, o, 55, &.{ 1, 3, 51, 54, 58, 59 }); // what we want back
            m[o] = 255;
            self.send(@splat(0), broadcast, @max(o + 1, min_message));
            self.backoff(now_us);
        }

        fn sendRequest(self: *Self, now_us: u64, unicast: bool) void {
            // Selecting/requesting: name the offer and its server. Renewing/rebinding: the
            // address goes in ciaddr instead, as RFC 2131 4.3.2 says.
            const renewing = self.bound();
            const addr = if (renewing) self.lease.?.address else self.offered;
            const m = self.begin(if (renewing) addr else @splat(0));
            var o: usize = bootp_fixed + 4;
            o = putOption(m, o, 53, &.{request});
            if (!renewing) {
                o = putOption(m, o, 50, &self.offered);
                o = putOption(m, o, 54, &self.server);
            }
            o = putOption(m, o, 55, &.{ 1, 3, 51, 54, 58, 59 });
            m[o] = 255;
            const src = if (renewing) addr else @as(Ip4, @splat(0));
            const dst = if (unicast) self.lease.?.server else broadcast;
            self.send(src, dst, @max(o + 1, min_message));
            self.backoff(now_us);
        }

        fn putOption(m: []u8, at: usize, code: u8, value: []const u8) usize {
            m[at] = code;
            m[at + 1] = @intCast(value.len);
            @memcpy(m[at + 2 .. at + 2 + value.len], value);
            return at + 2 + value.len;
        }

        fn send(self: *Self, src: Ip4, dst: Ip4, len: usize) void {
            const out = self.stack.payloadBuffer()[0 .. udp_header + len];
            std.mem.writeInt(u16, out[0..2], client_port, .big);
            std.mem.writeInt(u16, out[2..4], server_port, .big);
            std.mem.writeInt(u16, out[4..6], @intCast(out.len), .big);
            std.mem.writeInt(u16, out[6..8], 0, .big);
            var sum: checksum.Sum = .{};
            sum.add(&src);
            sum.add(&dst);
            sum.addU16(stack_mod.proto_udp);
            sum.addU16(@intCast(out.len));
            sum.add(out);
            const c = sum.finish();
            std.mem.writeInt(u16, out[6..8], if (c == 0) 0xffff else c, .big);
            _ = self.stack.sendIpFrom(src, dst, stack_mod.proto_udp, out.len);
        }

        // ------------------------------------------------------------- receiving

        const Reply = struct {
            kind: u8 = 0,
            yiaddr: Ip4 = @splat(0),
            mask: ?Ip4 = null,
            router: ?Ip4 = null,
            server: ?Ip4 = null,
            lease_s: ?u32 = null,
            t1_s: ?u32 = null,
            t2_s: ?u32 = null,
        };

        fn parse(self: *Self, d: stack_mod.Datagram) ?Reply {
            const u = d.payload;
            if (u.len < udp_header) return null;
            if (std.mem.readInt(u16, u[0..2], .big) != server_port) return null;
            if (std.mem.readInt(u16, u[2..4], .big) != client_port) return null;
            const ulen = std.mem.readInt(u16, u[4..6], .big);
            if (ulen < udp_header or ulen > u.len) return null;
            const m = u[udp_header..ulen];
            if (m.len < bootp_fixed + 4) return null;
            if (m[0] != 2) return null; // BOOTREPLY
            if (std.mem.readInt(u32, m[4..8], .big) != self.xid) return null;
            if (!std.mem.eql(u8, m[28..34], &self.stack.nic.mac)) return null;
            if (!std.mem.eql(u8, m[bootp_fixed .. bootp_fixed + 4], &magic)) return null;

            var r: Reply = .{ .yiaddr = m[16..20].* };
            var o: usize = bootp_fixed + 4;
            while (o < m.len) {
                const code = m[o];
                if (code == 255) break;
                if (code == 0) {
                    o += 1;
                    continue;
                }
                if (o + 1 >= m.len) return null;
                const len = m[o + 1];
                if (o + 2 + len > m.len) return null;
                const v = m[o + 2 .. o + 2 + len];
                switch (code) {
                    53 => if (len == 1) {
                        r.kind = v[0];
                    },
                    1 => if (len == 4) {
                        r.mask = v[0..4].*;
                    },
                    3 => if (len >= 4) {
                        r.router = v[0..4].*;
                    },
                    54 => if (len == 4) {
                        r.server = v[0..4].*;
                    },
                    51 => if (len == 4) {
                        r.lease_s = std.mem.readInt(u32, v[0..4], .big);
                    },
                    58 => if (len == 4) {
                        r.t1_s = std.mem.readInt(u32, v[0..4], .big);
                    },
                    59 => if (len == 4) {
                        r.t2_s = std.mem.readInt(u32, v[0..4], .big);
                    },
                    else => {},
                }
                o += 2 + len;
            }
            return r;
        }

        fn handle(ctx: *anyopaque, d: stack_mod.Datagram) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const r = self.parse(d) orelse return;
            const now = self.stack.now_us;
            switch (r.kind) {
                offer => if (self.state == .selecting) {
                    self.offered = r.yiaddr;
                    self.server = r.server orelse return;
                    self.state = .requesting;
                    self.backoff_us = cfg.retry_us;
                    self.sendRequest(now, false);
                },
                ack => switch (self.state) {
                    .requesting, .renewing, .rebinding => {
                        const lease_s: u64 = r.lease_s orelse 3600;
                        const l: Lease = .{
                            .address = r.yiaddr,
                            .mask = r.mask orelse .{ 255, 255, 255, 0 },
                            .router = r.router orelse @splat(0),
                            .server = r.server orelse self.server,
                            .lease_us = lease_s * 1_000_000,
                        };
                        const changed = self.lease == null or !std.mem.eql(u8, &self.lease.?.address, &l.address);
                        self.lease = l;
                        self.bound_at_us = now;
                        self.t1_us = @as(u64, r.t1_s orelse @intCast(lease_s / 2)) * 1_000_000;
                        self.t2_us = @as(u64, r.t2_s orelse @intCast(lease_s * 7 / 8)) * 1_000_000;
                        self.state = .bound;
                        self.acks += 1;
                        if (changed) self.stack.configure(l.address, l.mask, l.router);
                    },
                    else => {},
                },
                nak => switch (self.state) {
                    .requesting, .renewing, .rebinding => {
                        self.naks += 1;
                        if (self.bound()) self.stack.unconfigure();
                        self.lease = null;
                        self.state = .init;
                    },
                    else => {},
                },
                else => {},
            }
        }
    };
}
