//! The microcontroller node: publishers, subscriptions and the federation leaf, in static
//! memory sized by a compile-time `Config`, advanced only by the application's main loop.
//!
//! Nothing here blocks, allocates or spawns. The application calls `poll` in its loop; the
//! network port calls the `on*` methods as things happen; callbacks run from inside those
//! calls and nowhere else, so they need no locks. See proposals/mcu-main-loop.md.

const std = @import("std");
const proto = @import("../proto/proto.zig");
const fed_time = proto.fed_time;
const transport_mod = @import("transport.zig");
const ring_mod = @import("ring.zig");
const parser_mod = @import("parser.zig");
const clock_mod = @import("clock.zig");

pub const Transport = transport_mod.Transport;
pub const Handle = transport_mod.Handle;
pub const Kind = parser_mod.Kind;
pub const NodeId = proto.NodeId;

pub const Config = struct {
    max_publishers: u8 = 2,
    max_subscribers_per_topic: u8 = 2,
    max_subscriptions: u8 = 2,
    /// Per published topic; a power of two, at least twice `max_frame_bytes` plus headers.
    ring_bytes: u32 = 4096,
    /// The largest message published or received.
    max_frame_bytes: u32 = 1024,
    max_topic_len: u8 = 64,
    /// The longest federation line kept; longer ones are skipped.
    line_bytes: u16 = 256,
    /// Outgoing federation lines waiting for the transport.
    fed_out_bytes: u16 = 1024,
};

/// What a publisher does when a subscriber is too far behind for the next message.
pub const Policy = enum {
    /// Move that subscriber forward to the newest message, skipping whole messages and
    /// counting them. The publisher is never slowed.
    latest,
    /// Refuse the publish with `error.WouldBlock`, and let the application decide.
    strict,
};

pub const Event = enum {
    gateway_up,
    gateway_down,
    gateway_refused,
    time_synced,
    subscriber_joined,
    subscriber_left,
    subscriber_dropped_slow,
    subscriber_refused_full,
    publisher_connected,
    publisher_lost,
    skipped,
    frame_too_large,
};

pub const EventHandler = *const fn (ctx: ?*anyopaque, event: Event, topic: []const u8) void;
pub const MessageHandler = *const fn (ctx: ?*anyopaque, topic: []const u8, message: []const u8) void;

pub const Options = struct {
    node_id: NodeId,
    /// The gateway's federation endpoint, as a numeric address.
    gateway_host: []const u8,
    gateway_port: u16 = 2223,
    cluster_key: []const u8,
    /// Publisher listeners take ports from this range; `.{ 0, 0 }` lets the stack choose.
    publisher_ports: [2]u16 = .{ 0, 0 },
    /// Free-running microseconds. Need not be wall time: the gateway supplies that.
    now_us: *const fn () u64,
    /// Fresh random bytes for nonces. Null derives them from the key, the node id, the
    /// boot counter and a sequence number instead, which is unique but predictable.
    random: ?*const fn (out: []u8) void = null,
    /// Incremented by the application on every boot, from storage that survives a reset.
    /// Only used when no gateway time is available, to keep versions rising across boots.
    boot_counter: u32 = 0,
    /// Refuse a gateway that cannot sign its time, i.e. one older than 0.4 or an impostor.
    require_gateway_proof: bool = false,
    on_event: ?EventHandler = null,
    event_ctx: ?*anyopaque = null,
};

pub const PublishError = error{ TooLarge, WouldBlock, BadHandle };
pub const SetupError = error{ NoSlot, TopicTooLong, ListenFailed, BadTopic };

pub const Counters = struct {
    published: u64 = 0,
    delivered_bytes: u64 = 0,
    skipped: u64 = 0,
    dropped_slow: u64 = 0,
    refused_full: u64 = 0,
    received: u64 = 0,
    oversized: u64 = 0,
    gateway_connects: u64 = 0,
    gateway_refusals: u64 = 0,
    entries_pushed: u64 = 0,
    entries_learned: u64 = 0,
    long_lines: u64 = 0,
};

/// Round interval and backoff, as hosts use.
pub const sync_interval_us: u64 = 5_000_000;
const backoff_min_us: u64 = 500_000;
const backoff_max_us: u64 = 30_000_000;
const redial_min_us: u64 = 2_000_000;

pub fn Node(comptime cfg: Config) type {
    comptime {
        if (cfg.ring_bytes < 2 * (cfg.max_frame_bytes + ring_mod.header_bytes))
            @compileError("ring_bytes must hold at least two of the largest message");
    }

    const Ring = ring_mod.Ring(cfg.ring_bytes);
    const Parser = parser_mod.Parser(cfg.max_frame_bytes);

    return struct {
        const Self = @This();
        pub const config = cfg;

        const TopicName = struct {
            buf: [cfg.max_topic_len]u8 = undefined,
            len: u8 = 0,
            fn slice(t: *const TopicName) []const u8 {
                return t.buf[0..t.len];
            }
            fn set(t: *TopicName, s: []const u8) SetupError!void {
                if (s.len == 0 or std.mem.indexOfAny(u8, s, " \t\r\n") != null) return error.BadTopic;
                if (s.len > t.buf.len) return error.TopicTooLong;
                @memcpy(t.buf[0..s.len], s);
                t.len = @intCast(s.len);
            }
        };

        const Cursor = struct {
            conn: ?Handle = null,
            pos: u32 = 0,
            /// Bytes left of the message being sent; 0 means `pos` is on a record boundary.
            remaining: u32 = 0,
            skipped: u32 = 0,
        };

        const Publisher = struct {
            used: bool = false,
            topic: TopicName = .{},
            policy: Policy = .latest,
            listener: Handle = 0,
            port: u16 = 0,
            ring: Ring = .{},
            subs: [cfg.max_subscribers_per_topic]Cursor = @splat(.{}),

            fn active(p: *const Publisher) u32 {
                var n: u32 = 0;
                for (p.subs) |c| n += @intFromBool(c.conn != null);
                return n;
            }
        };

        const SubState = enum { unresolved, waiting, connecting, connected };

        const Subscription = struct {
            used: bool = false,
            topic: TopicName = .{},
            handler: MessageHandler = undefined,
            ctx: ?*anyopaque = null,
            parser: Parser = Parser.init(.text),
            state: SubState = .unresolved,
            host: [46]u8 = undefined,
            host_len: u8 = 0,
            port: u16 = 0,
            conn: ?Handle = null,
            next_dial_us: u64 = 0,
            backoff_us: u64 = redial_min_us,
        };

        const FedState = enum {
            idle,
            connecting,
            await_nonce,
            await_auth,
            await_push,
            await_sync,
            await_time,
            between_rounds,
        };

        const Fed = struct {
            state: FedState = .idle,
            conn: ?Handle = null,
            next_us: u64 = 0,
            backoff_us: u64 = backoff_min_us,
            line_len: u16 = 0,
            line_overflow: bool = false,
            out_len: u16 = 0,
            server_nonce: ?fed_time.Nonce = null,
            client_nonce: fed_time.Nonce = undefined,
            t1_us: u64 = 0,
            /// Replies (terminators) still expected for the pushes just sent.
            pending_ends: u16 = 0,
            /// Whether the reply being read has shown its first line yet.
            reply_seen: bool = false,
            reply_ok: bool = false,
            sync_for: enum { unknown, yes, no } = .unknown,
            time_capable: bool = false,
            gateway_proved: bool = false,
            change: bool = false,
        };

        opts: Options = undefined,
        gateway_host: [46]u8 = undefined,
        gateway_host_len: u8 = 0,
        key: [64]u8 = undefined,
        key_len: u8 = 0,
        transport: Transport = undefined,
        publishers: [cfg.max_publishers]Publisher = @splat(.{}),
        subscriptions: [cfg.max_subscriptions]Subscription = @splat(.{}),
        fed: Fed = .{},
        // The federation buffers, kept out of `Fed` so resetting it does not mean a
        // kilobyte-sized template of it in flash.
        fed_line: [cfg.line_bytes]u8 = undefined,
        fed_out: [cfg.fed_out_bytes]u8 = undefined,
        clock: clock_mod.Clock = .{},
        last_version: u64 = 0,
        nonce_seq: u64 = 0,
        next_port: u16 = 0,
        counters: Counters = .{},
        initialised: bool = false,

        pub fn init(self: *Self, options: Options, transport: Transport) error{BadOptions}!void {
            // Field by field, never `self.* = .{}`: that would put a copy of the whole node,
            // rings and all, in flash as the template to copy from. Buffers need no clearing.
            for (&self.publishers) |*p| p.used = false;
            for (&self.subscriptions) |*sub| {
                sub.used = false;
                sub.conn = null;
            }
            self.fed = .{};
            self.clock = .{};
            self.last_version = 0;
            self.nonce_seq = 0;
            self.counters = .{};
            self.initialised = false;
            if (options.gateway_host.len == 0 or options.gateway_host.len > self.gateway_host.len) return error.BadOptions;
            if (options.cluster_key.len == 0 or options.cluster_key.len > self.key.len) return error.BadOptions;
            self.opts = options;
            @memcpy(self.gateway_host[0..options.gateway_host.len], options.gateway_host);
            self.gateway_host_len = @intCast(options.gateway_host.len);
            @memcpy(self.key[0..options.cluster_key.len], options.cluster_key);
            self.key_len = @intCast(options.cluster_key.len);
            self.opts.gateway_host = self.gateway_host[0..self.gateway_host_len];
            self.opts.cluster_key = self.key[0..self.key_len];
            self.transport = transport;
            self.next_port = options.publisher_ports[0];
            self.initialised = true;
        }

        fn now(self: *const Self) u64 {
            return self.opts.now_us();
        }

        fn emit(self: *Self, event: Event, topic: []const u8) void {
            if (self.opts.on_event) |h| h(self.opts.event_ctx, event, topic);
        }

        // ------------------------------------------------------------- publishing

        pub const PubHandle = u8;

        /// Start publishing `topic`: a listener, and an entry for the gateway at the next
        /// round, which comes at once.
        pub fn publisher(self: *Self, topic: []const u8, policy: Policy) SetupError!PubHandle {
            for (&self.publishers, 0..) |*p, i| {
                if (p.used) continue;
                try p.topic.set(topic);
                p.ring.head = 0;
                p.subs = @splat(.{});
                p.listener = self.listenNext() orelse return error.ListenFailed;
                p.port = self.transport.localPort(p.listener);
                p.policy = policy;
                p.used = true;
                self.fed.change = true;
                return @intCast(i);
            }
            return error.NoSlot;
        }

        fn listenNext(self: *Self) ?Handle {
            const lo = self.opts.publisher_ports[0];
            const hi = self.opts.publisher_ports[1];
            if (lo == 0) return self.transport.listen(0);
            var tries: u32 = @as(u32, hi - lo) + 1;
            while (tries > 0) : (tries -= 1) {
                const port = self.next_port;
                self.next_port = if (port >= hi) lo else port + 1;
                if (self.transport.listen(port)) |h| return h;
            }
            return null;
        }

        /// Queue one message for every subscriber of `h`. Copies it into the topic's ring
        /// and returns; it goes out from `poll`, coalesced with whatever else is queued.
        pub fn publish(self: *Self, h: PubHandle, msg: []const u8) PublishError!void {
            if (h >= self.publishers.len or !self.publishers[h].used) return error.BadHandle;
            if (msg.len > cfg.max_frame_bytes) return error.TooLarge;
            const p = &self.publishers[h];
            self.counters.published += 1;
            if (p.active() == 0) {
                // Nobody to hold it for: keep every reader position at the write position.
                return;
            }

            const need: u32 = @intCast(ring_mod.header_bytes + msg.len);
            if (cfg.ring_bytes - self.oldestPending(p) < need) {
                if (p.policy == .strict) return error.WouldBlock;
                self.skipLaggards(p);
                // A subscriber stalled mid-message still pins what it has not sent. It
                // cannot be moved without breaking its framing, so it is let go: it will
                // reconnect, as a host subscriber does after any broken connection.
                while (cfg.ring_bytes - self.oldestPending(p) < need) self.dropOldest(p);
            }
            p.ring.append(msg);
        }

        /// How many subscribers `h` has right now.
        pub fn subscriberCount(self: *const Self, h: PubHandle) u32 {
            if (h >= self.publishers.len or !self.publishers[h].used) return 0;
            return self.publishers[h].active();
        }

        fn oldestPending(self: *Self, p: *Publisher) u32 {
            _ = self;
            var most: u32 = 0;
            for (p.subs) |c| {
                if (c.conn == null) continue;
                most = @max(most, p.ring.pending(c.pos));
            }
            return most;
        }

        fn skipLaggards(self: *Self, p: *Publisher) void {
            for (&p.subs) |*c| {
                if (c.conn == null or c.remaining != 0 or c.pos == p.ring.head) continue;
                const n = p.ring.recordsFrom(c.pos);
                c.skipped +%= n;
                self.counters.skipped += n;
                c.pos = p.ring.head;
                self.emit(.skipped, p.topic.slice());
            }
        }

        fn dropOldest(self: *Self, p: *Publisher) void {
            var victim: ?*Cursor = null;
            var most: u32 = 0;
            for (&p.subs) |*c| {
                if (c.conn == null) continue;
                const pend = p.ring.pending(c.pos);
                if (victim == null or pend > most) {
                    victim = c;
                    most = pend;
                }
            }
            const c = victim orelse return;
            self.transport.close(c.conn.?);
            c.* = .{};
            self.counters.dropped_slow += 1;
            self.emit(.subscriber_dropped_slow, p.topic.slice());
        }

        fn flushSubscriber(self: *Self, p: *Publisher, c: *Cursor) void {
            const conn = c.conn orelse return;
            while (c.pos != p.ring.head) {
                // At a boundary the header is only looked at, and committed once at least
                // one byte of the message has gone: a link that takes nothing must leave
                // the subscriber ON the boundary, where it can still be skipped forward.
                const at_boundary = c.remaining == 0;
                const remaining = if (at_boundary) p.ring.lengthAt(c.pos) else c.remaining;
                const start = if (at_boundary) c.pos +% ring_mod.header_bytes else c.pos;
                if (remaining == 0) {
                    c.pos = start;
                    continue;
                }
                const piece = p.ring.contiguous(start, remaining);
                const n: u32 = @intCast(self.transport.send(conn, piece));
                if (n == 0) return;
                c.pos = start +% n;
                c.remaining = remaining - n;
                self.counters.delivered_bytes += n;
                if (n < piece.len) return;
            }
        }

        // ------------------------------------------------------------- subscribing

        /// Receive `topic`, text or TOLD frames. `handler` runs from inside `poll` and the
        /// port's calls, with a message valid only for the call.
        pub fn subscribe(self: *Self, topic: []const u8, kind: Kind, handler: MessageHandler, ctx: ?*anyopaque) SetupError!void {
            for (&self.subscriptions) |*s| {
                if (s.used) continue;
                try s.topic.set(topic);
                s.parser.kind = kind;
                s.parser.reset();
                s.parser.oversized = 0;
                s.state = .unresolved;
                s.host_len = 0;
                s.port = 0;
                s.conn = null;
                s.next_dial_us = 0;
                s.backoff_us = redial_min_us;
                s.handler = handler;
                s.ctx = ctx;
                s.used = true;
                self.fed.change = true;
                return;
            }
            return error.NoSlot;
        }

        fn learnEndpoint(self: *Self, e: proto.FedEntry) void {
            if (e.kind != .topic) return;
            for (&self.subscriptions) |*s| {
                if (!s.used or !std.mem.eql(u8, s.topic.slice(), e.topic)) continue;
                // No host means "where you reached me": the gateway, for its own topics.
                const host = if (e.host.len == 0) self.opts.gateway_host else e.host;
                if (host.len > s.host.len) return;
                const same = s.state != .unresolved and s.port == e.port and std.mem.eql(u8, s.host[0..s.host_len], host);
                if (same) return;
                @memcpy(s.host[0..host.len], host);
                s.host_len = @intCast(host.len);
                s.port = e.port;
                self.counters.entries_learned += 1;
                if (s.conn) |c| {
                    self.transport.close(c);
                    s.conn = null;
                }
                s.state = .waiting;
                s.next_dial_us = 0;
                s.backoff_us = redial_min_us;
            }
        }

        fn dial(self: *Self, s: *Subscription) void {
            s.parser.reset();
            if (self.transport.connect(s.host[0..s.host_len], s.port)) |h| {
                s.conn = h;
                s.state = .connecting;
            } else {
                self.redialLater(s);
            }
        }

        fn redialLater(self: *Self, s: *Subscription) void {
            s.state = .waiting;
            s.next_dial_us = self.now() + s.backoff_us;
            s.backoff_us = @min(s.backoff_us * 2, backoff_max_us);
        }

        const Delivery = struct { node: *Self, sub: *Subscription };

        fn deliver(d: Delivery, msg: []const u8) void {
            d.node.counters.received += 1;
            d.sub.handler(d.sub.ctx, d.sub.topic.slice(), msg);
        }

        // ------------------------------------------------------------- the main loop

        /// Do whatever is due: flush queued messages, dial what needs dialling, run the
        /// federation round. Returns the local time by which it wants to be called again;
        /// a network event may come sooner.
        pub fn poll(self: *Self) u64 {
            const t = self.now();
            for (&self.publishers) |*p| {
                if (!p.used) continue;
                for (&p.subs) |*c| self.flushSubscriber(p, c);
            }

            var next = t + sync_interval_us;
            for (&self.subscriptions) |*s| {
                if (!s.used or s.state != .waiting) continue;
                if (t >= s.next_dial_us) self.dial(s) else next = @min(next, s.next_dial_us);
            }

            self.fedPoll(t);
            if (self.fed.state == .idle or self.fed.state == .between_rounds) next = @min(next, self.fed.next_us);
            return @max(next, t);
        }

        // ------------------------------------------------------------- port events

        pub fn onAccepted(self: *Self, listener: Handle, conn: Handle) void {
            for (&self.publishers) |*p| {
                if (!p.used or p.listener != listener) continue;
                for (&p.subs) |*c| {
                    if (c.conn != null) continue;
                    c.* = .{ .conn = conn, .pos = p.ring.head };
                    self.fed.change = true;
                    self.emit(.subscriber_joined, p.topic.slice());
                    return;
                }
                self.transport.close(conn);
                self.counters.refused_full += 1;
                self.emit(.subscriber_refused_full, p.topic.slice());
                return;
            }
            self.transport.close(conn);
        }

        pub fn onConnected(self: *Self, conn: Handle, ok: bool) void {
            if (self.fed.conn == conn) {
                if (!ok) return self.fedLost();
                self.fed.state = .await_nonce;
                self.fed.server_nonce = null;
                self.fed.line_len = 0;
                self.fed.out_len = 0;
                self.counters.gateway_connects += 1;
                return;
            }
            for (&self.subscriptions) |*s| {
                if (s.conn != conn) continue;
                if (!ok) {
                    s.conn = null;
                    self.redialLater(s);
                    return;
                }
                s.state = .connected;
                s.backoff_us = redial_min_us;
                self.emit(.publisher_connected, s.topic.slice());
                return;
            }
        }

        pub fn onData(self: *Self, conn: Handle, bytes: []const u8) void {
            if (self.fed.conn == conn) return self.fedData(bytes);
            for (&self.subscriptions) |*s| {
                if (s.conn != conn) continue;
                const before = s.parser.oversized;
                s.parser.feed(bytes, Delivery{ .node = self, .sub = s }, deliver) catch {
                    // A stream that cannot be framed cannot be resynchronised either.
                    self.transport.close(conn);
                    s.conn = null;
                    self.emit(.publisher_lost, s.topic.slice());
                    self.redialLater(s);
                    return;
                };
                if (s.parser.oversized != before) {
                    self.counters.oversized += s.parser.oversized - before;
                    self.emit(.frame_too_large, s.topic.slice());
                }
                return;
            }
            // Bytes from a subscriber of ours: nothing to say to us, as on a host.
        }

        pub fn onWritable(self: *Self, conn: Handle) void {
            if (self.fed.conn == conn) return self.fedFlush();
            for (&self.publishers) |*p| {
                if (!p.used) continue;
                for (&p.subs) |*c| if (c.conn == conn) return self.flushSubscriber(p, c);
            }
        }

        pub fn onClosed(self: *Self, conn: Handle) void {
            if (self.fed.conn == conn) return self.fedLost();
            for (&self.publishers) |*p| {
                if (!p.used) continue;
                for (&p.subs) |*c| {
                    if (c.conn != conn) continue;
                    c.* = .{};
                    self.fed.change = true;
                    self.emit(.subscriber_left, p.topic.slice());
                    return;
                }
            }
            for (&self.subscriptions) |*s| {
                if (s.conn != conn) continue;
                s.conn = null;
                self.emit(.publisher_lost, s.topic.slice());
                self.redialLater(s);
                return;
            }
        }

        // ------------------------------------------------------------- time

        /// Gateway-referenced microseconds, monotonic. Before the first sample this is the
        /// local clock, which is not wall time.
        pub fn busNowUs(self: *Self) u64 {
            return self.clock.busNow(self.now());
        }

        pub fn timeStatus(self: *const Self) clock_mod.Status {
            return self.clock.status(self.now());
        }

        /// A version for our own entries: rising across rounds and, with gateway time,
        /// across reboots too. Without it, the boot counter keeps a reboot above the last
        /// boot's versions, provided it is incremented.
        pub fn nextVersion(self: *Self) u64 {
            const t = self.now();
            const base: u64 = if (self.clock.synced)
                self.clock.busNow(t)
            else
                (@as(u64, self.opts.boot_counter) << 40) | (t & ((1 << 40) - 1));
            self.last_version = @max(self.last_version + 1, base);
            return self.last_version;
        }

        fn freshNonce(self: *Self) fed_time.Nonce {
            var n: fed_time.Nonce = undefined;
            if (self.opts.random) |r| {
                r(&n);
                return n;
            }
            self.nonce_seq += 1;
            var mac = fed_time.Hmac.init(self.opts.cluster_key);
            mac.update("qnnt-nonce-v1");
            mac.update(&self.opts.node_id);
            var tail: [12]u8 = undefined;
            std.mem.writeInt(u32, tail[0..4], self.opts.boot_counter, .big);
            std.mem.writeInt(u64, tail[4..12], self.nonce_seq, .big);
            mac.update(&tail);
            var full: fed_time.Signature = undefined;
            mac.final(&full);
            @memcpy(&n, full[0..n.len]);
            return n;
        }

        // ------------------------------------------------------------- federation leaf

        fn fedPoll(self: *Self, t: u64) void {
            const f = &self.fed;
            switch (f.state) {
                .idle => if (t >= f.next_us) {
                    if (self.transport.connect(self.opts.gateway_host, self.opts.gateway_port)) |h| {
                        f.conn = h;
                        f.state = .connecting;
                    } else self.fedRetryLater();
                },
                .between_rounds => if (t >= f.next_us or f.change) self.fedStartRound(),
                else => {},
            }
            self.fedFlush();
        }

        fn fedRetryLater(self: *Self) void {
            const f = &self.fed;
            f.state = .idle;
            f.next_us = self.now() + f.backoff_us;
            f.backoff_us = @min(f.backoff_us * 2, backoff_max_us);
        }

        fn fedLost(self: *Self) void {
            const f = &self.fed;
            const was_up = f.state != .connecting and f.state != .idle;
            if (f.conn) |c| self.transport.close(c);
            f.conn = null;
            f.server_nonce = null;
            if (was_up) self.emit(.gateway_down, "");
            self.fedRetryLater();
        }

        fn fedSend(self: *Self, comptime fmt: []const u8, args: anytype) bool {
            const f = &self.fed;
            const line = std.fmt.bufPrint(self.fed_out[f.out_len..], fmt, args) catch return false;
            f.out_len += @intCast(line.len);
            return true;
        }

        fn fedFlush(self: *Self) void {
            const f = &self.fed;
            const conn = f.conn orelse return;
            if (f.out_len == 0) return;
            const n = self.transport.send(conn, self.fed_out[0..f.out_len]);
            std.mem.copyForwards(u8, self.fed_out[0 .. f.out_len - n], self.fed_out[n..f.out_len]);
            f.out_len -= @intCast(n);
        }

        fn fedData(self: *Self, bytes: []const u8) void {
            const f = &self.fed;
            var rest = bytes;
            while (rest.len > 0) {
                const nl = std.mem.indexOfScalar(u8, rest, '\n');
                const take = if (nl) |i| i + 1 else rest.len;
                if (!f.line_overflow and f.line_len + take <= self.fed_line.len) {
                    @memcpy(self.fed_line[f.line_len .. f.line_len + take], rest[0..take]);
                    f.line_len += @intCast(take);
                } else {
                    f.line_overflow = true;
                }
                rest = rest[take..];
                if (nl == null) return;
                if (f.line_overflow) {
                    // Too long to be anything we need: an entry for a topic name longer
                    // than ours could be. Skipped, but it was a line, so it counts.
                    self.counters.long_lines += 1;
                } else {
                    const line = std.mem.trimEnd(u8, self.fed_line[0..f.line_len], "\r\n");
                    self.fedLine(line);
                    if (f.conn == null) return; // the line closed the link
                }
                f.line_len = 0;
                f.line_overflow = false;
            }
        }

        fn isEnd(line: []const u8) bool {
            return std.mem.startsWith(u8, line, "# end");
        }

        fn fedLine(self: *Self, line: []const u8) void {
            const f = &self.fed;
            const is_end = isEnd(line);
            if (!is_end and std.mem.startsWith(u8, line, proto.comment_prefix)) return;

            switch (f.state) {
                .await_nonce => {
                    if (is_end) {
                        const sn = f.server_nonce orelse return self.fedLost();
                        var mac: [fed_time.Hmac.mac_length]u8 = undefined;
                        fed_time.Hmac.create(&mac, &sn, self.opts.cluster_key);
                        f.client_nonce = self.freshNonce();
                        _ = self.fedSend("fed-auth {x} cn={x}\n", .{ mac, f.client_nonce });
                        f.t1_us = self.now();
                        self.fedFlush();
                        f.state = .await_auth;
                        f.reply_seen = false;
                        return;
                    }
                    var it = std.mem.tokenizeAny(u8, line, " \t");
                    if (!std.ascii.eqlIgnoreCase(it.next() orelse "", "fed-nonce")) return;
                    f.server_nonce = fed_time.parseNonceHex(it.next() orelse "");
                },
                .await_auth => {
                    if (!f.reply_seen and !is_end) {
                        f.reply_seen = true;
                        const t4 = self.now();
                        var it = std.mem.tokenizeAny(u8, line, " \t");
                        if (!std.mem.eql(u8, it.next() orelse "", "ok")) {
                            self.counters.gateway_refusals += 1;
                            self.emit(.gateway_refused, "");
                            return self.fedLost();
                        }
                        if (fed_time.Reply.parseFields(&it)) |r| {
                            if (!fed_time.verify(self.opts.cluster_key, f.server_nonce.?, f.client_nonce, r)) {
                                self.counters.gateway_refusals += 1;
                                self.emit(.gateway_refused, "");
                                return self.fedLost();
                            }
                            f.time_capable = true;
                            f.gateway_proved = true;
                            self.takeSample(fed_time.sample(f.t1_us, r, t4), t4);
                        } else {
                            f.time_capable = false;
                            f.gateway_proved = false;
                            if (self.opts.require_gateway_proof) {
                                self.counters.gateway_refusals += 1;
                                self.emit(.gateway_refused, "");
                                return self.fedLost();
                            }
                        }
                        return;
                    }
                    if (is_end) {
                        f.backoff_us = backoff_min_us;
                        self.emit(.gateway_up, "");
                        self.fedStartRound();
                    }
                },
                .await_push => if (is_end) {
                    f.pending_ends -|= 1;
                    if (f.pending_ends == 0) self.fedSync();
                },
                .await_sync => {
                    if (is_end) {
                        if (f.sync_for == .no and !f.reply_ok) {
                            // The gateway refused fed-sync-for: ask again the old way.
                            f.reply_ok = true;
                            _ = self.fedSend("fed-sync\n", .{});
                            self.fedFlush();
                            return;
                        }
                        return self.fedTime();
                    }
                    if (std.mem.startsWith(u8, line, "error:")) {
                        if (f.sync_for != .no and std.mem.indexOf(u8, line, "fed-sync-for") != null) {
                            f.sync_for = .no;
                            f.reply_ok = false;
                        }
                        return;
                    }
                    if (proto.FedEntry.parseLine(line)) |e| {
                        if (f.sync_for == .unknown) f.sync_for = .yes;
                        self.learnEndpoint(e);
                    }
                },
                .await_time => {
                    if (is_end) return self.fedEndRound();
                    const t4 = self.now();
                    var it = std.mem.tokenizeAny(u8, line, " \t");
                    if (!std.mem.eql(u8, it.next() orelse "", fed_time.refresh_verb)) {
                        f.time_capable = false;
                        return;
                    }
                    const r = fed_time.Reply.parseFields(&it) orelse return;
                    if (!fed_time.verify(self.opts.cluster_key, f.server_nonce.?, f.client_nonce, r)) return;
                    self.takeSample(fed_time.sample(f.t1_us, r, t4), t4);
                },
                else => {},
            }
        }

        fn takeSample(self: *Self, s: fed_time.Sample, t4: u64) void {
            const was = self.clock.synced;
            self.clock.addSample(s, t4);
            if (!was and self.clock.synced) self.emit(.time_synced, "");
        }

        fn fedStartRound(self: *Self) void {
            const f = &self.fed;
            f.change = false;
            f.pending_ends = 0;
            for (&self.publishers) |*p| {
                if (!p.used) continue;
                const entry: proto.FedEntry = .{
                    .origin = self.opts.node_id,
                    .version = self.nextVersion(),
                    .topic = p.topic.slice(),
                    .host = "",
                    .port = p.port,
                    .subs = p.active(),
                };
                if (!self.fedSend("{f}\n", .{entry})) break;
                f.pending_ends += 1;
                self.counters.entries_pushed += 1;
            }
            self.fedFlush();
            if (f.pending_ends == 0) return self.fedSync();
            f.state = .await_push;
        }

        fn fedSync(self: *Self) void {
            const f = &self.fed;
            var any = false;
            for (self.subscriptions) |s| any = any or s.used;
            if (!any) return self.fedTime();
            f.reply_ok = false;
            if (f.sync_for == .no) {
                f.reply_ok = true;
                _ = self.fedSend("fed-sync\n", .{});
            } else {
                var ok = self.fedSend("fed-sync-for", .{});
                for (&self.subscriptions) |*s| {
                    if (s.used) ok = ok and self.fedSend(" {s}", .{s.topic.slice()});
                }
                ok = ok and self.fedSend("\n", .{});
                if (!ok) {
                    // Too many names for one line: fall back to the whole directory.
                    f.out_len = 0;
                    f.reply_ok = true;
                    f.sync_for = .no;
                    _ = self.fedSend("fed-sync\n", .{});
                }
            }
            self.fedFlush();
            f.state = .await_sync;
        }

        fn fedTime(self: *Self) void {
            const f = &self.fed;
            if (!f.time_capable) return self.fedEndRound();
            f.client_nonce = self.freshNonce();
            _ = self.fedSend("{s} {x}\n", .{ fed_time.refresh_verb, f.client_nonce });
            f.t1_us = self.now();
            self.fedFlush();
            f.state = .await_time;
        }

        fn fedEndRound(self: *Self) void {
            const f = &self.fed;
            f.state = .between_rounds;
            f.next_us = self.now() + sync_interval_us;
        }

        pub fn gatewayUp(self: *const Self) bool {
            return switch (self.fed.state) {
                .await_push, .await_sync, .await_time, .between_rounds => true,
                else => false,
            };
        }

        pub fn gatewayProved(self: *const Self) bool {
            return self.fed.gateway_proved;
        }
    };
}
