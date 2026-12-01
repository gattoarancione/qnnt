//! qnnet's TCP: enough of RFC 9293 for a few connections on a LAN, in static memory.
//!
//!   * active and passive open, with the MSS option; graceful close with FIN both ways
//!   * retransmission timer per RFC 6298 (Karn's rule, exponential backoff)
//!   * slow start, congestion avoidance and fast retransmit on three duplicate ACKs
//!   * zero-window probes, keepalive, RST in both directions, ISNs per RFC 6528
//!   * Nagle off: what the application hands over goes out at once, in MSS-sized segments
//!
//! Not here: SACK, window scaling, timestamps, urgent data, simultaneous open, and
//! reassembly. A segment that does not start at the next expected byte is dropped and
//! answered with a duplicate ACK, which the sender's fast retransmit repairs; on a LAN that
//! costs little and saves a reassembly queue.
//!
//! The interface is the microcontroller core's transport, shape for shape: listen, connect,
//! send, close going down; accepted, connected, data, writable, closed coming up. Received
//! data is handed up as it arrives, so the advertised window is constant -- the core
//! consumes everything synchronously. Each connection has its own send buffer.

const std = @import("std");
const stack_mod = @import("stack.zig");
const checksum = @import("checksum.zig");
const Ip4 = stack_mod.Ip4;

pub const Handle = u16;

pub const Config = struct {
    /// Listeners and connections together.
    connections: u8 = 8,
    /// Per-connection send buffer; a power of two.
    tx_bytes: u32 = 2048,
    /// Advertised receive window.
    rcv_wnd: u16 = 4096,
    mss: u16 = 1460,
    initial_rto_us: u64 = 1_000_000,
    min_rto_us: u64 = 200_000,
    max_rto_us: u64 = 60_000_000,
    max_retries: u8 = 8,
    max_syn_retries: u8 = 4,
    keepalive_idle_us: u64 = 30_000_000,
    keepalive_interval_us: u64 = 5_000_000,
    keepalive_probes: u8 = 4,
    time_wait_us: u64 = 2_000_000,
    /// How long a connection the application has closed may take to deliver its last
    /// bytes and FIN before it is reset.
    linger_us: u64 = 10_000_000,
};

/// Where events go: the microcontroller node, through `eventsFor`.
pub const Events = struct {
    ctx: *anyopaque,
    accepted: *const fn (ctx: *anyopaque, listener: Handle, conn: Handle) void,
    connected: *const fn (ctx: *anyopaque, conn: Handle, ok: bool) void,
    data: *const fn (ctx: *anyopaque, conn: Handle, bytes: []const u8) void,
    writable: *const fn (ctx: *anyopaque, conn: Handle) void,
    closed: *const fn (ctx: *anyopaque, conn: Handle) void,
};

/// Events delivered to anything with the node's `on*` methods.
pub fn eventsFor(target: anytype) Events {
    const T = @typeInfo(@TypeOf(target)).pointer.child;
    const W = struct {
        fn accepted(ctx: *anyopaque, l: Handle, c: Handle) void {
            @as(*T, @ptrCast(@alignCast(ctx))).onAccepted(l, c);
        }
        fn connected(ctx: *anyopaque, c: Handle, ok: bool) void {
            @as(*T, @ptrCast(@alignCast(ctx))).onConnected(c, ok);
        }
        fn data(ctx: *anyopaque, c: Handle, b: []const u8) void {
            @as(*T, @ptrCast(@alignCast(ctx))).onData(c, b);
        }
        fn writable(ctx: *anyopaque, c: Handle) void {
            @as(*T, @ptrCast(@alignCast(ctx))).onWritable(c);
        }
        fn closed(ctx: *anyopaque, c: Handle) void {
            @as(*T, @ptrCast(@alignCast(ctx))).onClosed(c);
        }
    };
    return .{ .ctx = target, .accepted = W.accepted, .connected = W.connected, .data = W.data, .writable = W.writable, .closed = W.closed };
}

const FIN: u8 = 0x01;
const SYN: u8 = 0x02;
const RST: u8 = 0x04;
const PSH: u8 = 0x08;
const ACK: u8 = 0x10;

const tcp_header = 20;

fn seqLt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}
fn seqLe(a: u32, b: u32) bool {
    return a == b or seqLt(a, b);
}

pub const Counters = struct {
    segments_in: u32 = 0,
    segments_out: u32 = 0,
    retransmits: u32 = 0,
    fast_retransmits: u32 = 0,
    out_of_order: u32 = 0,
    bad_checksum: u32 = 0,
    resets_sent: u32 = 0,
    resets_received: u32 = 0,
    aborted: u32 = 0,
    no_slot: u32 = 0,
};

pub fn Tcp(comptime cfg: Config, comptime StackType: type) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(cfg.tx_bytes));

    return struct {
        const Self = @This();

        const State = enum(u8) { free, listen, syn_sent, syn_rcvd, established, fin_wait1, fin_wait2, close_wait, closing, last_ack, time_wait };

        const Pcb = struct {
            state: State = .free,
            gen: u8 = 0,
            /// Closed by the application: no more events, and it goes once its FIN is through.
            detached: bool = false,
            local_port: u16 = 0,
            remote_ip: Ip4 = @splat(0),
            remote_port: u16 = 0,
            listener: Handle = 0,

            iss: u32 = 0,
            snd_una: u32 = 0,
            snd_nxt: u32 = 0,
            snd_wnd: u32 = 0,
            rcv_nxt: u32 = 0,
            peer_mss: u16 = 536,

            /// Bytes in the send buffer: from `snd_una`'s data byte onwards, sent or not.
            tx_head: u32 = 0,
            tx_len: u32 = 0,
            fin_queued: bool = false,
            want_writable: bool = false,

            rto_us: u64 = cfg.initial_rto_us,
            srtt_us: u64 = 0,
            rttvar_us: u64 = 0,
            timing: bool = false,
            rtt_seq: u32 = 0,
            rtt_start_us: u64 = 0,
            retx_at_us: u64 = 0,
            retries: u8 = 0,
            dupacks: u8 = 0,
            cwnd: u32 = 0,
            ssthresh: u32 = 65535,

            last_heard_us: u64 = 0,
            probes: u8 = 0,
            deadline_us: u64 = 0,
        };

        stack: *StackType = undefined,
        pcbs: [cfg.connections]Pcb = @splat(.{}),
        tx: [cfg.connections][cfg.tx_bytes]u8 = undefined,
        events: ?Events = null,
        secret: u64 = 0,
        next_ephemeral: u16 = 49152,
        now_us: u64 = 0,
        counters: Counters = .{},

        pub fn init(self: *Self, stack: *StackType, secret: u64) void {
            for (&self.pcbs) |*p| p.state = .free;
            self.stack = stack;
            self.secret = secret;
            self.events = null;
            self.counters = .{};
            self.next_ephemeral = 49152 + @as(u16, @truncate(secret % 8192));
            stack.upper = .{ .ctx = self, .handle = upperHandle };
        }

        pub fn attach(self: *Self, events: Events) void {
            self.events = events;
        }

        // ------------------------------------------------------------- handles

        fn handleOf(self: *const Self, p: *const Pcb) Handle {
            const i: u16 = @intCast((@intFromPtr(p) - @intFromPtr(&self.pcbs)) / @sizeOf(Pcb));
            return (@as(u16, p.gen) << 8) | i;
        }

        fn pcbOf(self: *Self, h: Handle) ?*Pcb {
            const i = h & 0xff;
            if (i >= cfg.connections) return null;
            const p = &self.pcbs[i];
            if (p.state == .free or p.gen != @as(u8, @truncate(h >> 8))) return null;
            return p;
        }

        fn indexOf(self: *const Self, p: *const Pcb) usize {
            return (@intFromPtr(p) - @intFromPtr(&self.pcbs)) / @sizeOf(Pcb);
        }

        fn claim(self: *Self) ?*Pcb {
            for (&self.pcbs) |*p| {
                if (p.state != .free) continue;
                const gen = p.gen +% 1;
                p.* = .{ .gen = gen, .last_heard_us = self.now_us };
                return p;
            }
            self.counters.no_slot += 1;
            return null;
        }

        fn release(self: *Self, p: *Pcb) void {
            _ = self;
            p.state = .free;
        }

        fn isn(self: *Self, local_port: u16, ip: Ip4, port: u16) u32 {
            // RFC 6528: a keyed hash of the connection, plus a clock ticking every 4 µs.
            var h = std.hash.Wyhash.init(self.secret);
            h.update(std.mem.asBytes(&local_port));
            h.update(&ip);
            h.update(std.mem.asBytes(&port));
            return @as(u32, @truncate(h.final())) +% @as(u32, @truncate(self.now_us / 4));
        }

        // ------------------------------------------------------------- the transport interface

        pub fn listen(self: *Self, port: u16) ?Handle {
            const p = self.claim() orelse return null;
            p.state = .listen;
            p.local_port = if (port == 0) self.ephemeral() else port;
            return self.handleOf(p);
        }

        pub fn localPort(self: *Self, h: Handle) u16 {
            const p = self.pcbOf(h) orelse return 0;
            return p.local_port;
        }

        /// The latest time either layer has seen: calls from the application come between
        /// polls, and a timer armed from a stale clock would fire at once.
        fn sync(self: *Self) void {
            self.now_us = @max(self.now_us, self.stack.now_us);
        }

        pub fn connect(self: *Self, ip: Ip4, port: u16) ?Handle {
            self.sync();
            const p = self.claim() orelse return null;
            p.state = .syn_sent;
            p.local_port = self.ephemeral();
            p.remote_ip = ip;
            p.remote_port = port;
            self.startSequence(p);
            _ = self.output(p);
            return self.handleOf(p);
        }

        /// Copy what fits of `bytes` into the connection's send buffer and send what the
        /// windows allow. Returns how much was taken.
        pub fn send(self: *Self, h: Handle, bytes: []const u8) usize {
            self.sync();
            const p = self.pcbOf(h) orelse return 0;
            if (p.detached or p.fin_queued) return 0;
            switch (p.state) {
                .established, .close_wait => {},
                else => return 0,
            }
            const room = cfg.tx_bytes - p.tx_len;
            const n: u32 = @intCast(@min(room, bytes.len));
            const buf = &self.tx[self.indexOf(p)];
            for (bytes[0..n], 0..) |b, i| buf[(p.tx_head + p.tx_len + @as(u32, @intCast(i))) & (cfg.tx_bytes - 1)] = b;
            p.tx_len += n;
            if (n < bytes.len) p.want_writable = true;
            _ = self.output(p);
            return n;
        }

        /// The application is done with `h`. A listener or half-open connection goes at
        /// once; an open one finishes sending, says FIN, and goes when that is acknowledged.
        pub fn close(self: *Self, h: Handle) void {
            self.sync();
            const p = self.pcbOf(h) orelse return;
            p.detached = true;
            switch (p.state) {
                .listen => self.release(p),
                .syn_sent => self.release(p),
                .syn_rcvd => self.abort(p, false),
                .established, .close_wait => {
                    p.fin_queued = true;
                    p.state = if (p.state == .established) .fin_wait1 else .last_ack;
                    p.deadline_us = self.now_us + cfg.linger_us;
                    _ = self.output(p);
                },
                else => {},
            }
        }

        fn ephemeral(self: *Self) u16 {
            while (true) {
                const port = self.next_ephemeral;
                self.next_ephemeral = if (port >= 65535) 49152 else port + 1;
                var used = false;
                for (self.pcbs) |q| used = used or (q.state != .free and q.local_port == port);
                if (!used) return port;
            }
        }

        // ------------------------------------------------------------- output

        fn startSequence(self: *Self, p: *Pcb) void {
            p.iss = self.isn(p.local_port, p.remote_ip, p.remote_port);
            p.snd_una = p.iss;
            p.snd_nxt = p.iss;
            p.cwnd = 2 * @as(u32, cfg.mss);
            p.rto_us = cfg.initial_rto_us;
        }

        fn synPending(p: *const Pcb) bool {
            return (p.state == .syn_sent or p.state == .syn_rcvd) and p.snd_una == p.iss;
        }

        /// The sequence number of the first byte in the send buffer.
        fn dataBase(p: *const Pcb) u32 {
            return if (synPending(p)) p.iss +% 1 else p.snd_una;
        }

        fn mss(p: *const Pcb) u32 {
            return @min(cfg.mss, p.peer_mss);
        }

        /// Send whatever is due: SYN, data within the windows, FIN. True if anything went.
        fn output(self: *Self, p: *Pcb) bool {
            var sent = false;
            if (synPending(p)) {
                if (p.snd_nxt == p.iss) {
                    const flags: u8 = if (p.state == .syn_sent) SYN else SYN | ACK;
                    if (p.retries == 0) p.rtt_start_us = self.now_us; // the handshake's sample
                    _ = self.segment(p, p.iss, flags, 0, true);
                    p.snd_nxt = p.iss +% 1;
                    self.armRetransmit(p);
                    sent = true;
                }
                return sent;
            }

            const base = dataBase(p);
            const window = @min(p.snd_wnd, p.cwnd);
            while (true) {
                const offset = p.snd_nxt -% base;
                if (offset > p.tx_len) break; // FIN already sent
                const unsent = p.tx_len - offset;
                const in_flight = p.snd_nxt -% p.snd_una;
                const can = window -| in_flight;
                if (unsent > 0) {
                    if (can == 0) {
                        // Zero window: the persist timer probes with one byte.
                        if (p.snd_wnd == 0) self.armRetransmit(p);
                        break;
                    }
                    const len = @min(unsent, @min(can, mss(p)));
                    _ = self.timingStart(p);
                    _ = self.segment(p, p.snd_nxt, ACK | PSH, len, false);
                    p.snd_nxt +%= len;
                    sent = true;
                    continue;
                }
                if (p.fin_queued and offset == p.tx_len) {
                    _ = self.segment(p, p.snd_nxt, FIN | ACK, 0, false);
                    p.snd_nxt +%= 1;
                    sent = true;
                }
                break;
            }
            if (p.snd_nxt != p.snd_una and p.retx_at_us == 0) self.armRetransmit(p);
            return sent;
        }

        fn timingStart(self: *Self, p: *Pcb) bool {
            if (p.timing) return false;
            p.timing = true;
            p.rtt_seq = p.snd_nxt;
            p.rtt_start_us = self.now_us;
            return true;
        }

        fn armRetransmit(self: *Self, p: *Pcb) void {
            p.retx_at_us = self.now_us + p.rto_us;
        }

        /// One segment of `p`. Data, when `len` > 0, comes from the send buffer at `seq`.
        fn segment(self: *Self, p: *Pcb, seq: u32, flags: u8, len: u32, with_mss: bool) bool {
            const out = self.stack.payloadBuffer();
            const opt: usize = if (with_mss) 4 else 0;
            const hdr = tcp_header + opt;
            if (len > 0) {
                const buf = &self.tx[self.indexOf(p)];
                const start = p.tx_head + (seq -% dataBase(p));
                for (0..len) |i| out[hdr + i] = buf[(start + @as(u32, @intCast(i))) & (cfg.tx_bytes - 1)];
            }
            if (with_mss) {
                out[tcp_header] = 2;
                out[tcp_header + 1] = 4;
                std.mem.writeInt(u16, out[tcp_header + 2 ..][0..2], cfg.mss, .big);
            }
            const ack_no = if (flags & ACK != 0) p.rcv_nxt else 0;
            return self.emit(p.remote_ip, p.local_port, p.remote_port, seq, ack_no, flags, cfg.rcv_wnd, hdr, hdr + len);
        }

        /// Write the header in front of what is already in the payload buffer, checksum it,
        /// and hand it to IP.
        fn emit(self: *Self, ip: Ip4, sport: u16, dport: u16, seq: u32, ack_no: u32, flags: u8, window: u16, hdr: usize, total: usize) bool {
            const out = self.stack.payloadBuffer()[0..total];
            std.mem.writeInt(u16, out[0..2], sport, .big);
            std.mem.writeInt(u16, out[2..4], dport, .big);
            std.mem.writeInt(u32, out[4..8], seq, .big);
            std.mem.writeInt(u32, out[8..12], ack_no, .big);
            out[12] = @intCast((hdr / 4) << 4);
            out[13] = flags;
            std.mem.writeInt(u16, out[14..16], window, .big);
            std.mem.writeInt(u16, out[16..18], 0, .big);
            std.mem.writeInt(u16, out[18..20], 0, .big);
            var sum: checksum.Sum = .{};
            sum.add(&self.stack.ip);
            sum.add(&ip);
            sum.addU16(stack_mod.proto_tcp);
            sum.addU16(@intCast(total));
            sum.add(out);
            std.mem.writeInt(u16, out[16..18], sum.finish(), .big);
            const ok = self.stack.sendIp(ip, stack_mod.proto_tcp, total);
            if (ok) self.counters.segments_out += 1;
            return ok;
        }

        fn sendAck(self: *Self, p: *Pcb) void {
            _ = self.segment(p, p.snd_nxt, ACK, 0, false);
        }

        fn resetFor(self: *Self, ip: Ip4, sport: u16, dport: u16, seq: u32, ack_no: u32, with_ack: bool) void {
            self.counters.resets_sent += 1;
            _ = self.emit(ip, sport, dport, seq, ack_no, if (with_ack) RST | ACK else RST, 0, tcp_header, tcp_header);
        }

        /// Reset `p` and let it go, telling the application if it still listens.
        fn abort(self: *Self, p: *Pcb, notify: bool) void {
            self.counters.aborted += 1;
            if (p.state != .syn_sent and p.state != .listen) self.resetFor(p.remote_ip, p.local_port, p.remote_port, p.snd_nxt, p.rcv_nxt, true);
            self.drop(p, notify);
        }

        /// Free `p`, reporting it to the application unless it already let go.
        fn drop(self: *Self, p: *Pcb, notify: bool) void {
            const h = self.handleOf(p);
            const was = p.state;
            const tell = notify and !p.detached;
            self.release(p);
            if (!tell) return;
            const e = self.events orelse return;
            switch (was) {
                .syn_sent => e.connected(e.ctx, h, false),
                .syn_rcvd => {}, // never announced
                else => e.closed(e.ctx, h),
            }
        }

        // ------------------------------------------------------------- input

        fn upperHandle(ctx: *anyopaque, d: stack_mod.Datagram) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (d.protocol != stack_mod.proto_tcp) return;
            self.input(d);
        }

        const Segment = struct {
            sport: u16,
            dport: u16,
            seq: u32,
            ack: u32,
            flags: u8,
            window: u16,
            mss: ?u16,
            data: []const u8,

            fn seqLen(s: Segment) u32 {
                return @as(u32, @intCast(s.data.len)) + @intFromBool(s.flags & SYN != 0) + @intFromBool(s.flags & FIN != 0);
            }
        };

        fn parse(self: *Self, d: stack_mod.Datagram) ?Segment {
            const b = d.payload;
            if (b.len < tcp_header) return null;
            const off: usize = @as(usize, b[12] >> 4) * 4;
            if (off < tcp_header or off > b.len) return null;
            var sum: checksum.Sum = .{};
            sum.add(&d.src);
            sum.add(&d.dst);
            sum.addU16(stack_mod.proto_tcp);
            sum.addU16(@intCast(b.len));
            sum.add(b);
            if (sum.finish() != 0) {
                self.counters.bad_checksum += 1;
                return null;
            }
            var seg_mss: ?u16 = null;
            var opts = b[tcp_header..off];
            while (opts.len > 0) {
                switch (opts[0]) {
                    0 => break,
                    1 => opts = opts[1..],
                    else => {
                        if (opts.len < 2 or opts[1] < 2 or opts[1] > opts.len) break;
                        if (opts[0] == 2 and opts[1] == 4) seg_mss = std.mem.readInt(u16, opts[2..4], .big);
                        opts = opts[opts[1]..];
                    },
                }
            }
            return .{
                .sport = std.mem.readInt(u16, b[0..2], .big),
                .dport = std.mem.readInt(u16, b[2..4], .big),
                .seq = std.mem.readInt(u32, b[4..8], .big),
                .ack = std.mem.readInt(u32, b[8..12], .big),
                .flags = b[13],
                .window = std.mem.readInt(u16, b[14..16], .big),
                .mss = seg_mss,
                .data = b[off..],
            };
        }

        fn input(self: *Self, d: stack_mod.Datagram) void {
            self.now_us = self.stack.now_us;
            const s = self.parse(d) orelse return;
            self.counters.segments_in += 1;

            var listener: ?*Pcb = null;
            for (&self.pcbs) |*p| {
                if (p.state == .free or p.local_port != s.dport) continue;
                if (p.state == .listen) {
                    listener = p;
                    continue;
                }
                if (p.remote_port == s.sport and std.mem.eql(u8, &p.remote_ip, &d.src)) return self.onSegment(p, s);
            }
            if (listener) |l| return self.onListen(l, d.src, s);

            // Nobody here: refuse, as RFC 9293 3.10.7.1 says, unless it is itself a reset.
            if (s.flags & RST != 0) return;
            if (s.flags & ACK != 0) {
                self.resetFor(d.src, s.dport, s.sport, s.ack, 0, false);
            } else {
                self.resetFor(d.src, s.dport, s.sport, 0, s.seq +% s.seqLen(), true);
            }
        }

        fn onListen(self: *Self, l: *Pcb, src: Ip4, s: Segment) void {
            if (s.flags & RST != 0) return;
            if (s.flags & ACK != 0) return self.resetFor(src, s.dport, s.sport, s.ack, 0, false);
            if (s.flags & SYN == 0) return;
            const p = self.claim() orelse return; // full: the peer retries its SYN
            p.state = .syn_rcvd;
            p.local_port = s.dport;
            p.remote_ip = src;
            p.remote_port = s.sport;
            p.listener = self.handleOf(l);
            p.rcv_nxt = s.seq +% 1;
            p.snd_wnd = s.window;
            p.peer_mss = s.mss orelse 536;
            self.startSequence(p);
            _ = self.output(p);
        }

        fn onSegment(self: *Self, p: *Pcb, s: Segment) void {
            p.last_heard_us = self.now_us;
            p.probes = 0;

            if (p.state == .syn_sent) return self.onSynSent(p, s);

            // Exactly the next byte, or nothing: no reassembly. A keepalive probe (one byte
            // before rcv_nxt) lands here too, and is answered by the ACK below.
            if (s.seq != p.rcv_nxt) {
                if (s.flags & RST != 0) return; // RFC 5961: only an exact reset counts
                if (s.seqLen() > 0 or seqLt(s.seq, p.rcv_nxt)) {
                    if (s.seqLen() > 0) self.counters.out_of_order += 1;
                    self.sendAck(p);
                }
                return;
            }
            if (s.flags & RST != 0) {
                self.counters.resets_received += 1;
                return self.drop(p, true);
            }
            if (s.flags & SYN != 0) return self.sendAck(p); // challenge ACK, RFC 5961
            if (s.flags & ACK == 0) return;

            const h = self.handleOf(p);
            if (p.state == .syn_rcvd) {
                if (!seqLt(p.snd_una, s.ack) or seqLt(p.snd_nxt, s.ack)) {
                    return self.resetFor(p.remote_ip, p.local_port, p.remote_port, s.ack, 0, false);
                }
                p.state = .established;
                p.snd_una = s.ack;
                p.snd_wnd = s.window;
                p.retx_at_us = 0;
                p.retries = 0;
                if (self.events) |e| e.accepted(e.ctx, p.listener, h);
                if (self.pcbOf(h) == null) return;
            }

            self.onAck(p, s);
            if (self.pcbOf(h) == null) return;

            var need_ack = false;
            if (s.data.len > 0) {
                switch (p.state) {
                    .established, .fin_wait1, .fin_wait2 => {
                        p.rcv_nxt +%= @intCast(s.data.len);
                        need_ack = true;
                        if (!p.detached) if (self.events) |e| e.data(e.ctx, h, s.data);
                        if (self.pcbOf(h) == null) return;
                    },
                    else => {},
                }
            }
            if (s.flags & FIN != 0) {
                p.rcv_nxt +%= 1;
                need_ack = true;
                switch (p.state) {
                    .established => {
                        p.state = .close_wait;
                        // The application sees the end now, and is done with the
                        // connection: it no longer exists for it. Our FIN follows.
                        const tell = !p.detached;
                        p.detached = true;
                        p.fin_queued = true;
                        p.state = .last_ack;
                        p.deadline_us = self.now_us + cfg.linger_us;
                        if (tell) if (self.events) |e| e.closed(e.ctx, h);
                        if (self.pcbOf(h) == null) return;
                    },
                    .fin_wait1 => p.state = if (p.snd_una == p.snd_nxt) .time_wait else .closing,
                    .fin_wait2 => p.state = .time_wait,
                    else => {},
                }
                if (p.state == .time_wait) p.deadline_us = self.now_us + cfg.time_wait_us;
            }
            const sent = self.output(p);
            if (need_ack and !sent) self.sendAck(p);
        }

        fn onSynSent(self: *Self, p: *Pcb, s: Segment) void {
            const acceptable = s.flags & ACK != 0 and seqLt(p.iss, s.ack) and seqLe(s.ack, p.snd_nxt);
            if (s.flags & ACK != 0 and !acceptable) {
                if (s.flags & RST == 0) self.resetFor(p.remote_ip, p.local_port, p.remote_port, s.ack, 0, false);
                return;
            }
            if (s.flags & RST != 0) {
                if (acceptable) {
                    self.counters.resets_received += 1;
                    self.drop(p, true); // refused
                }
                return;
            }
            if (s.flags & SYN == 0 or !acceptable) return;
            p.rcv_nxt = s.seq +% 1;
            p.snd_una = s.ack;
            p.snd_wnd = s.window;
            p.peer_mss = s.mss orelse 536;
            p.state = .established;
            p.retx_at_us = 0;
            // Karn: a SYN that was retransmitted gives no sample.
            if (p.retries == 0) self.rttSample(p, self.now_us -| p.rtt_start_us, true);
            p.retries = 0;
            self.sendAck(p);
            const h = self.handleOf(p);
            if (self.events) |e| e.connected(e.ctx, h, true);
            if (self.pcbOf(h)) |still| _ = self.output(still);
        }

        fn onAck(self: *Self, p: *Pcb, s: Segment) void {
            if (seqLt(p.snd_nxt, s.ack)) return self.sendAck(p); // acks what we never sent
            const in_flight = p.snd_nxt -% p.snd_una;
            if (seqLe(s.ack, p.snd_una)) {
                // Duplicate. Three in a row, with data outstanding, means a lost segment.
                if (s.ack == p.snd_una and s.data.len == 0 and s.flags & FIN == 0 and in_flight > 0 and s.window == p.snd_wnd) {
                    p.dupacks += 1;
                    if (p.dupacks == 3) self.fastRetransmit(p);
                }
                p.snd_wnd = s.window;
                return;
            }

            var acked = s.ack -% p.snd_una;
            const fin_seq_end = dataBase(p) +% p.tx_len +% 1; // one past our FIN, if sent
            const fin_acked = p.fin_queued and s.ack == fin_seq_end;
            if (fin_acked) acked -= 1;
            const data_acked = @min(acked, p.tx_len);
            p.tx_head = (p.tx_head + data_acked) & (cfg.tx_bytes - 1);
            p.tx_len -= data_acked;
            p.snd_una = s.ack;
            p.snd_wnd = s.window;
            p.dupacks = 0;
            p.retries = 0;

            if (p.timing and seqLt(p.rtt_seq, s.ack)) {
                p.timing = false;
                self.rttSample(p, self.now_us -| p.rtt_start_us, false);
            }
            // Slow start, then congestion avoidance.
            const m = mss(p);
            if (p.cwnd < p.ssthresh) p.cwnd += m else p.cwnd += @max(1, m * m / p.cwnd);

            p.retx_at_us = if (p.snd_nxt != p.snd_una) self.now_us + p.rto_us else 0;

            if (fin_acked) switch (p.state) {
                .fin_wait1 => p.state = .fin_wait2,
                .closing => {
                    p.state = .time_wait;
                    p.deadline_us = self.now_us + cfg.time_wait_us;
                },
                .last_ack => return self.drop(p, false),
                else => {},
            };

            if (p.want_writable and p.tx_len < cfg.tx_bytes and !p.detached) {
                p.want_writable = false;
                const h = self.handleOf(p);
                if (self.events) |e| e.writable(e.ctx, h);
            }
        }

        fn rttSample(self: *Self, p: *Pcb, r: u64, first: bool) void {
            _ = self;
            // RFC 6298 2.2 and 2.3.
            if (first or p.srtt_us == 0) {
                p.srtt_us = @max(r, 1);
                p.rttvar_us = r / 2;
            } else {
                const diff = if (p.srtt_us > r) p.srtt_us - r else r - p.srtt_us;
                p.rttvar_us = (3 * p.rttvar_us + diff) / 4;
                p.srtt_us = (7 * p.srtt_us + r) / 8;
            }
            p.rto_us = std.math.clamp(p.srtt_us + @max(1000, 4 * p.rttvar_us), cfg.min_rto_us, cfg.max_rto_us);
        }

        fn fastRetransmit(self: *Self, p: *Pcb) void {
            self.counters.fast_retransmits += 1;
            const in_flight = p.snd_nxt -% p.snd_una;
            p.ssthresh = @max(in_flight / 2, 2 * mss(p));
            p.cwnd = p.ssthresh + 3 * mss(p);
            self.resend(p);
        }

        /// Go back to the oldest unacknowledged byte and send from there.
        fn resend(self: *Self, p: *Pcb) void {
            p.timing = false; // Karn: no sample from a retransmitted segment
            p.snd_nxt = p.snd_una;
            p.retx_at_us = 0;
            _ = self.output(p);
            if (p.snd_nxt == p.snd_una and p.snd_wnd == 0 and p.tx_len > 0) {
                // Zero window: probe with one byte, which the peer must answer.
                const saved = p.snd_wnd;
                p.snd_wnd = 1;
                _ = self.output(p);
                p.snd_wnd = saved;
            }
            if (p.retx_at_us == 0) self.armRetransmit(p);
        }

        // ------------------------------------------------------------- timers

        /// Retransmissions, probes, keepalives and closing connections. Call from the main
        /// loop with the current time.
        pub fn poll(self: *Self, now_us: u64) void {
            self.stack.poll(now_us);
            self.now_us = now_us;
            for (&self.pcbs) |*p| {
                switch (p.state) {
                    .free, .listen => continue,
                    .time_wait => {
                        if (now_us >= p.deadline_us) self.release(p);
                        continue;
                    },
                    else => {},
                }
                if (p.detached and p.deadline_us != 0 and now_us >= p.deadline_us) {
                    self.abort(p, false);
                    continue;
                }
                if (p.retx_at_us != 0 and now_us >= p.retx_at_us) {
                    p.retries += 1;
                    const limit = if (p.state == .syn_sent or p.state == .syn_rcvd) cfg.max_syn_retries else cfg.max_retries;
                    if (p.retries > limit) {
                        self.abort(p, true);
                        continue;
                    }
                    self.counters.retransmits += 1;
                    p.ssthresh = @max((p.snd_nxt -% p.snd_una) / 2, 2 * mss(p));
                    p.cwnd = mss(p);
                    p.rto_us = @min(p.rto_us * 2, cfg.max_rto_us);
                    self.resend(p);
                    continue;
                }
                if (p.state == .established and p.snd_nxt == p.snd_una and now_us -| p.last_heard_us >= cfg.keepalive_idle_us + @as(u64, p.probes) * cfg.keepalive_interval_us) {
                    if (p.probes >= cfg.keepalive_probes) {
                        self.abort(p, true);
                        continue;
                    }
                    p.probes += 1;
                    // A segment one byte behind, with no data: the peer must ACK it.
                    _ = self.segment(p, p.snd_una -% 1, ACK, 0, false);
                }
            }
        }

        /// The earliest time `poll` has something to do, for a main loop that sleeps.
        pub fn nextDeadline(self: *const Self) u64 {
            var next: u64 = std.math.maxInt(u64);
            for (self.pcbs) |p| {
                if (p.state == .free or p.state == .listen) continue;
                if (p.retx_at_us != 0) next = @min(next, p.retx_at_us);
                if (p.deadline_us != 0) next = @min(next, p.deadline_us);
                if (p.state == .established) next = @min(next, p.last_heard_us + cfg.keepalive_idle_us);
            }
            return next;
        }

        pub fn stateOf(self: *Self, h: Handle) ?State {
            const p = self.pcbOf(h) orelse return null;
            return p.state;
        }

        pub fn openCount(self: *const Self) usize {
            var n: usize = 0;
            for (self.pcbs) |p| n += @intFromBool(p.state != .free);
            return n;
        }
    };
}
