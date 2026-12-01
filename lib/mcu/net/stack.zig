//! qnnet's lower layers: Ethernet II, ARP and IPv4, with ICMP echo. TCP and DHCP sit on
//! top of `sendIp` and `IpHandler` (lib/mcu/net/tcp.zig, dhcp.zig).
//!
//! Sans-I/O like the rest of the microcontroller core. The NIC driver hands every received
//! frame to `input`; frames go out through the driver's `transmit`, built in one buffer
//! here and copied by the driver into its hardware. Nothing blocks and nothing allocates.
//!
//! Deliberately narrow, as proposals/mcu-main-loop.md scopes it: one IPv4 address, a
//! netmask and a default gateway; fragments are dropped and counted, not reassembled; IP
//! options are skipped; ICMP answers echo and nothing else.

const std = @import("std");
const checksum = @import("checksum.zig");

pub const Mac = [6]u8;
pub const Ip4 = [4]u8;

pub const broadcast_mac: Mac = @splat(0xff);
pub const zero_ip: Ip4 = @splat(0);

pub const ethertype_ipv4: u16 = 0x0800;
pub const ethertype_arp: u16 = 0x0806;
pub const proto_icmp: u8 = 1;
pub const proto_tcp: u8 = 6;
pub const proto_udp: u8 = 17;

pub const eth_header = 14;
pub const ip_header = 20;
pub const max_frame = 1514;
/// The most an IP datagram can carry here: a full frame less the two headers.
pub const max_ip_payload = max_frame - eth_header - ip_header;

/// What the stack needs from the hardware.
pub const Nic = struct {
    ctx: *anyopaque,
    /// Send one whole frame, without its FCS. False when the hardware has no room; the
    /// caller decides whether that matters (TCP retransmits, ARP asks again).
    transmit: *const fn (ctx: *anyopaque, frame: []const u8) bool,
    mac: Mac,
};

pub const Counters = struct {
    frames_in: u32 = 0,
    frames_out: u32 = 0,
    transmit_full: u32 = 0,
    arp_replies: u32 = 0,
    arp_requests: u32 = 0,
    echo_replies: u32 = 0,
    ip_bad_checksum: u32 = 0,
    ip_fragments_dropped: u32 = 0,
    ip_not_for_us: u32 = 0,
    no_route: u32 = 0,
    unhandled_proto: u32 = 0,
    malformed: u32 = 0,
};

/// One received datagram handed up to TCP or UDP. `payload` points into the frame.
pub const Datagram = struct {
    src: Ip4,
    dst: Ip4,
    protocol: u8,
    payload: []const u8,
};

pub const Upper = struct {
    ctx: *anyopaque,
    handle: *const fn (ctx: *anyopaque, d: Datagram) void,
};

pub const Config = struct {
    arp_entries: u8 = 8,
    /// How long a resolved address is trusted, and how often an unanswered one is asked.
    arp_ttl_us: u64 = 300_000_000,
    arp_retry_us: u64 = 1_000_000,
};

pub fn Stack(comptime cfg: Config) type {
    return struct {
        const Self = @This();

        const ArpEntry = struct {
            ip: Ip4 = zero_ip,
            mac: Mac = @splat(0),
            /// When it was learned, or for a pending one, last asked.
            at_us: u64 = 0,
            state: enum { free, pending, resolved } = .free,
        };

        nic: Nic = undefined,
        ip: Ip4 = zero_ip,
        mask: Ip4 = zero_ip,
        gateway: Ip4 = zero_ip,
        arp: [cfg.arp_entries]ArpEntry = @splat(.{}),
        tx: [max_frame]u8 align(4) = undefined,
        /// One datagram waiting for its next hop to answer ARP, sent the moment it does.
        /// Without it the first packet to any new host -- a SYN, typically -- would be lost
        /// and cost a full retransmission timeout.
        pending: [max_frame]u8 = undefined,
        pending_len: usize = 0,
        pending_hop: Ip4 = zero_ip,
        now_us: u64 = 0,
        counters: Counters = .{},
        /// Called with every datagram for us that is not ICMP or UDP: TCP lives there.
        upper: ?Upper = null,
        /// Called with every UDP datagram for us: DHCP lives there.
        udp: ?Upper = null,

        pub fn init(self: *Self, nic: Nic) void {
            for (&self.arp) |*e| e.state = .free;
            self.nic = nic;
            self.ip = zero_ip;
            self.mask = zero_ip;
            self.gateway = zero_ip;
            self.counters = .{};
            self.upper = null;
            self.udp = null;
            self.pending_len = 0;
        }

        /// Set the address (static, or from DHCP), and announce it.
        pub fn configure(self: *Self, ip: Ip4, mask: Ip4, gateway: Ip4) void {
            self.ip = ip;
            self.mask = mask;
            self.gateway = gateway;
            self.announce();
        }

        /// Advance the clock, and ask again for a held datagram's next hop when its retry
        /// interval has passed. Call from the main loop; `Tcp.poll` does.
        pub fn poll(self: *Self, now_us: u64) void {
            self.now_us = @max(self.now_us, now_us);
            if (self.pending_len > 0) _ = self.resolve(self.pending_hop);
        }

        /// Forget the address: a lease that ran out.
        pub fn unconfigure(self: *Self) void {
            self.ip = zero_ip;
            self.mask = zero_ip;
            self.gateway = zero_ip;
        }

        pub fn configured(self: *const Self) bool {
            return !std.mem.eql(u8, &self.ip, &zero_ip);
        }

        // ------------------------------------------------------------- input

        pub fn input(self: *Self, frame: []const u8, now_us: u64) void {
            self.now_us = now_us;
            self.counters.frames_in += 1;
            if (frame.len < eth_header) return self.malformed();
            const dst: Mac = frame[0..6].*;
            if (!std.mem.eql(u8, &dst, &self.nic.mac) and !std.mem.eql(u8, &dst, &broadcast_mac)) return;
            const ethertype = std.mem.readInt(u16, frame[12..14], .big);
            const body = frame[eth_header..];
            switch (ethertype) {
                ethertype_arp => self.arpInput(body),
                ethertype_ipv4 => self.ipInput(frame[6..12].*, body),
                else => {},
            }
        }

        fn malformed(self: *Self) void {
            self.counters.malformed += 1;
        }

        // ------------------------------------------------------------- ARP

        fn arpInput(self: *Self, p: []const u8) void {
            // Ethernet/IPv4 ARP only: htype 1, ptype 0x0800, hlen 6, plen 4.
            if (p.len < 28) return self.malformed();
            if (!std.mem.eql(u8, p[0..6], &.{ 0, 1, 8, 0, 6, 4 })) return;
            const op = std.mem.readInt(u16, p[6..8], .big);
            const sender_mac: Mac = p[8..14].*;
            const sender_ip: Ip4 = p[14..18].*;
            const target_ip: Ip4 = p[24..28].*;

            // Learn the sender, as RFC 826 says: update if known, add if the request was
            // for us -- so a host that asked for us can be answered without asking back.
            const for_us = self.configured() and std.mem.eql(u8, &target_ip, &self.ip);
            if (!self.arpUpdate(sender_ip, sender_mac) and for_us) self.arpInsert(sender_ip, sender_mac);

            if (op == 1 and for_us) {
                self.counters.arp_replies += 1;
                self.arpSend(2, sender_mac, sender_ip);
            }
        }

        fn arpUpdate(self: *Self, ip: Ip4, mac: Mac) bool {
            for (&self.arp) |*e| {
                if (e.state == .free or !std.mem.eql(u8, &e.ip, &ip)) continue;
                e.mac = mac;
                e.state = .resolved;
                e.at_us = self.now_us;
                self.flushPending(ip, mac);
                return true;
            }
            return false;
        }

        fn arpInsert(self: *Self, ip: Ip4, mac: Mac) void {
            const e = self.arpSlot();
            e.* = .{ .ip = ip, .mac = mac, .at_us = self.now_us, .state = .resolved };
            self.flushPending(ip, mac);
        }

        fn flushPending(self: *Self, ip: Ip4, mac: Mac) void {
            if (self.pending_len == 0 or !std.mem.eql(u8, &self.pending_hop, &ip)) return;
            @memcpy(self.pending[0..6], &mac);
            const len = self.pending_len;
            self.pending_len = 0;
            self.transmit(self.pending[0..len]);
        }

        /// A free entry, or else the oldest.
        fn arpSlot(self: *Self) *ArpEntry {
            var pick = &self.arp[0];
            for (&self.arp) |*e| {
                if (e.state == .free) return e;
                if (e.at_us < pick.at_us) pick = e;
            }
            return pick;
        }

        fn arpSend(self: *Self, op: u16, target_mac: Mac, target_ip: Ip4) void {
            const f = self.tx[0 .. eth_header + 28];
            const dst = if (op == 1) broadcast_mac else target_mac;
            self.ethHeader(dst, ethertype_arp);
            const p = f[eth_header..];
            @memcpy(p[0..6], &[_]u8{ 0, 1, 8, 0, 6, 4 });
            std.mem.writeInt(u16, p[6..8], op, .big);
            @memcpy(p[8..14], &self.nic.mac);
            @memcpy(p[14..18], &self.ip);
            @memcpy(p[18..24], if (op == 1) &@as(Mac, @splat(0)) else &target_mac);
            @memcpy(p[24..28], &target_ip);
            self.transmit(f);
        }

        /// A gratuitous ARP: tells the segment our address, and refreshes switches' tables.
        pub fn announce(self: *Self) void {
            if (!self.configured()) return;
            self.arpSend(1, broadcast_mac, self.ip);
        }

        /// The MAC to send to for `ip`, or null while it is being resolved -- in which case
        /// a request has gone out and the caller retries, as TCP's retransmission will.
        pub fn resolve(self: *Self, ip: Ip4) ?Mac {
            if (std.mem.eql(u8, &ip, &broadcast_ip)) return broadcast_mac;
            const hop = self.nextHop(ip) orelse return null;
            for (&self.arp) |*e| {
                if (e.state == .free or !std.mem.eql(u8, &e.ip, &hop)) continue;
                if (e.state == .resolved and self.now_us -| e.at_us < cfg.arp_ttl_us) return e.mac;
                if (self.now_us -| e.at_us >= cfg.arp_retry_us or e.state == .resolved) {
                    e.state = .pending;
                    e.at_us = self.now_us;
                    self.counters.arp_requests += 1;
                    self.arpSend(1, broadcast_mac, hop);
                }
                return null;
            }
            const e = self.arpSlot();
            e.* = .{ .ip = hop, .at_us = self.now_us, .state = .pending };
            self.counters.arp_requests += 1;
            self.arpSend(1, broadcast_mac, hop);
            return null;
        }

        pub const broadcast_ip: Ip4 = @splat(0xff);

        fn nextHop(self: *Self, ip: Ip4) ?Ip4 {
            const hop = if (self.onLink(ip)) ip else self.gateway;
            if (std.mem.eql(u8, &hop, &zero_ip)) {
                self.counters.no_route += 1;
                return null;
            }
            return hop;
        }

        /// The MAC for `hop` if known and fresh, with no side effects.
        fn lookup(self: *const Self, hop: Ip4) ?Mac {
            for (self.arp) |e| {
                if (e.state != .resolved or !std.mem.eql(u8, &e.ip, &hop)) continue;
                if (self.now_us -| e.at_us < cfg.arp_ttl_us) return e.mac;
            }
            return null;
        }

        fn onLink(self: *const Self, ip: Ip4) bool {
            for (ip, self.ip, self.mask) |a, b, m| if (a & m != b & m) return false;
            return true;
        }

        // ------------------------------------------------------------- IPv4

        fn ipInput(self: *Self, src_mac: Mac, p: []const u8) void {
            if (p.len < ip_header) return self.malformed();
            if (p[0] >> 4 != 4) return self.malformed();
            const ihl: usize = @as(usize, p[0] & 0x0f) * 4;
            if (ihl < ip_header or p.len < ihl) return self.malformed();
            const total = std.mem.readInt(u16, p[2..4], .big);
            if (total < ihl or total > p.len) return self.malformed();
            if (!checksum.valid(p[0..ihl])) {
                self.counters.ip_bad_checksum += 1;
                return;
            }
            // More-fragments set, or a nonzero offset: a piece of something larger.
            const frag = std.mem.readInt(u16, p[6..8], .big);
            if (frag & 0x2000 != 0 or frag & 0x1fff != 0) {
                self.counters.ip_fragments_dropped += 1;
                return;
            }
            const src: Ip4 = p[12..16].*;
            const dst: Ip4 = p[16..20].*;
            const for_us = std.mem.eql(u8, &dst, &self.ip) or std.mem.eql(u8, &dst, &broadcast_ip) or
                (!self.configured() and p[9] == proto_udp); // DHCP, before we have an address
            if (!for_us) {
                self.counters.ip_not_for_us += 1;
                return;
            }
            // A host on the segment just talked to us: remember where it is.
            if (self.onLink(src)) _ = self.arpUpdate(src, src_mac);

            const d: Datagram = .{ .src = src, .dst = dst, .protocol = p[9], .payload = p[ihl..total] };
            if (d.protocol == proto_icmp) return self.icmpInput(d);
            if (d.protocol == proto_udp) {
                if (self.udp) |u| return u.handle(u.ctx, d);
                self.counters.unhandled_proto += 1;
                return;
            }
            if (self.upper) |u| return u.handle(u.ctx, d);
            self.counters.unhandled_proto += 1;
        }

        /// Room for an IP payload in the transmit buffer, to be filled and then sent with
        /// `sendIp`. Valid until the next send.
        pub fn payloadBuffer(self: *Self) []u8 {
            return self.tx[eth_header + ip_header ..];
        }

        /// Send `len` bytes already written at `payloadBuffer()`. False when the next hop
        /// is still being resolved or the hardware had no room.
        pub fn sendIp(self: *Self, dst: Ip4, protocol: u8, len: usize) bool {
            return self.sendIpFrom(self.ip, dst, protocol, len);
        }

        /// As `sendIp`, from an explicit source address: DHCP sends from 0.0.0.0.
        pub fn sendIpFrom(self: *Self, src: Ip4, dst: Ip4, protocol: u8, len: usize) bool {
            std.debug.assert(len <= max_ip_payload);
            const broadcast = std.mem.eql(u8, &dst, &broadcast_ip);
            const hop = if (broadcast) dst else self.nextHop(dst) orelse return false;
            const known = if (broadcast) broadcast_mac else self.lookup(hop);
            self.ethHeader(known orelse broadcast_mac, ethertype_ipv4);
            const h = self.tx[eth_header .. eth_header + ip_header];
            h[0] = 0x45;
            h[1] = 0;
            std.mem.writeInt(u16, h[2..4], @intCast(ip_header + len), .big);
            std.mem.writeInt(u16, h[4..6], 0, .big);
            std.mem.writeInt(u16, h[6..8], 0x4000, .big); // don't fragment
            h[8] = 64;
            h[9] = protocol;
            std.mem.writeInt(u16, h[10..12], 0, .big);
            @memcpy(h[12..16], &src);
            @memcpy(h[16..20], &dst);
            std.mem.writeInt(u16, h[10..12], checksum.of(h), .big);
            const frame = self.tx[0 .. eth_header + ip_header + len];
            if (known == null) {
                // Hold it for the ARP reply; a newer datagram replaces an older one, which
                // its sender will retransmit if it matters.
                @memcpy(self.pending[0..frame.len], frame);
                self.pending_len = frame.len;
                self.pending_hop = hop;
                _ = self.resolve(dst); // asks, at most once per retry interval
                return true;
            }
            const before = self.counters.frames_out;
            self.transmit(frame);
            return self.counters.frames_out != before;
        }

        // ------------------------------------------------------------- ICMP

        fn icmpInput(self: *Self, d: Datagram) void {
            const p = d.payload;
            if (p.len < 8) return self.malformed();
            if (!checksum.valid(p)) {
                self.counters.ip_bad_checksum += 1;
                return;
            }
            if (p[0] != 8 or p[1] != 0) return; // echo request only
            if (std.mem.eql(u8, &d.dst, &broadcast_ip)) return; // not to broadcast pings
            if (p.len > max_ip_payload) return;
            // The request lives in the frame being read, not in `tx`, so building the
            // reply cannot overwrite it.
            const out = self.payloadBuffer()[0..p.len];
            @memcpy(out, p);
            out[0] = 0; // echo reply
            std.mem.writeInt(u16, out[2..4], 0, .big);
            std.mem.writeInt(u16, out[2..4], checksum.of(out), .big);
            if (self.sendIp(d.src, proto_icmp, p.len)) self.counters.echo_replies += 1;
        }

        // ------------------------------------------------------------- Ethernet

        fn ethHeader(self: *Self, dst: Mac, ethertype: u16) void {
            @memcpy(self.tx[0..6], &dst);
            @memcpy(self.tx[6..12], &self.nic.mac);
            std.mem.writeInt(u16, self.tx[12..14], ethertype, .big);
        }

        fn transmit(self: *Self, frame: []const u8) void {
            if (self.nic.transmit(self.nic.ctx, frame)) {
                self.counters.frames_out += 1;
            } else {
                self.counters.transmit_full += 1;
            }
        }
    };
}
