//! The junction, without its sockets (proposals/junction.md).
//!
//! Everything the junction decides happens here: the handshake, the route table, the
//! topic rings and their cursors, request calls, access rules and keepalives. The caller
//! owns the sockets and the clock, and moves bytes:
//!
//!     id = core.accept()            a connection arrived; its Noise handshake begins
//!     core.receive(id, bytes)       bytes read from it
//!     core.pending(id)              bytes to write to it; core.sent(id, n) after writing
//!     core.tick()                   now and then, after setting core.now_us
//!     core.shouldDrop(id)           close it, then core.disconnected(id)
//!
//! so the tests drive it with byte streams and no network, and the program around it
//! (tools/qnnt_junction.zig) is a poll loop and nothing else.
//!
//! Every connection is a Noise_XX responder (`proto/noise.zig`) with the junction's static
//! key. The static key the uplink proves is looked up in the key file, and that entry's
//! name and rules are the connection's from then on. Below the records, everything is the
//! plain frame stream of `proto/junction.zig`: the core decrypts as bytes arrive and
//! encrypts as `pending` hands them out.
//!
//! The rules that make it a junction rather than a broker:
//!
//!   * **No store.** A message lives in its topic's ring until every active cursor has
//!     passed it or the ring needs the room. Nothing is replayed to a newcomer.
//!   * **The slowest reader never holds anyone up.** The ring is bounded. When a new message
//!     does not fit and a cursor still needs the oldest one, that cursor's topic policy
//!     decides: `latest` moves it to the newest message and reports the skip, `strict`
//!     closes it (`close <ch> slow`) and starts it again from now. The publisher and every
//!     other subscriber carry on.
//!   * **Nothing travels that nobody wants.** A publisher is told `want` only while an
//!     active cursor exists on its topic.
//!   * **A party never hears itself.** A subscription never matches a topic published on the
//!     same connection, and a request never goes to a procedure served on it: an uplink that
//!     exports and imports overlapping names cannot loop through the junction.
//!
//! Receive/transmit (proposals/receive-transmit.md) goes through it too, with the
//! junction's own twist: a transmitter's message goes to **every** receiver of the name.
//! Each pairing of a transmitter and a receiver is an attachment with its own credit, as
//! a direct connection would have. The transmitter is granted what the most constrained
//! `strict` receiver has room for, so none is overrun; a `keep_last` receiver holds no one
//! back and is kept its newest messages instead. For an exclusive input the junction is
//! where priority, takeover and the lease are decided, once for all its receivers.

const std = @import("std");
const proto = @import("../proto/junction.zig");
const noise = @import("../proto/noise.zig");
const rules = @import("rules.zig");
const topics = @import("../topics.zig");

pub const ConnId = u32;

pub const Options = struct {
    /// The largest message accepted; an uplink may ask for less.
    max_frame: u32 = 1 << 20,
    /// Each topic's ring: bytes and messages. Memory grows with topics, not subscribers.
    ring_bytes: usize = 1 << 20,
    ring_messages: usize = 4096,
    /// Topics across all uplinks, which with `ring_bytes` bounds the junction's memory.
    max_topics: usize = 4096,
    /// Channels one uplink may hold open.
    max_channels: usize = 4096,
    /// What `pending` fills to before it stops taking from cursors.
    out_high_water: usize = 256 * 1024,
    ping_interval_us: u64 = 10 * std.time.us_per_s,
    /// Silence for this long and the connection is dead: three missed pings.
    dead_after_us: u64 = 30 * std.time.us_per_s,
    handshake_timeout_us: u64 = 10 * std.time.us_per_s,
    /// A failed handshake is closed after this, with no reason, so guessing is slow.
    auth_fail_delay_us: u64 = 1 * std.time.us_per_s,
};

pub const LogFn = *const fn (ctx: ?*anyopaque, text: []const u8) void;

const Msg = struct { seq: u64, bytes: []u8 };

const Topic = struct {
    name: []u8,
    framing: proto.Framing,
    policy: proto.Policy,
    conn: *Conn,
    ch: u32,
    msgs: std.ArrayList(Msg) = .empty,
    head: usize = 0,
    bytes: usize = 0,
    next_seq: u64 = 1,
    cursors: std.ArrayList(*Cursor) = .empty,
    wanted: bool = false,

    pub fn count(t: *const Topic) usize {
        return t.msgs.items.len - t.head;
    }

    fn oldestSeq(t: *const Topic) u64 {
        return if (t.count() == 0) t.next_seq else t.msgs.items[t.head].seq;
    }

    fn get(t: *const Topic, seq: u64) ?[]const u8 {
        if (seq < t.oldestSeq() or seq >= t.next_seq) return null;
        return t.msgs.items[t.head + @as(usize, @intCast(seq - t.oldestSeq()))].bytes;
    }
};

const Cursor = struct {
    topic: *Topic,
    sub: *Sub,
    conn: *Conn,
    ch: u32,
    next_seq: u64,
    active: bool,
    skipped: u64 = 0,
};

const Sub = struct { conn: *Conn, ch: u32, glob: []u8, lazy: bool, cursors: std.ArrayList(*Cursor) = .empty };
const Serve = struct { conn: *Conn, ch: u32, name: []u8, share: bool };
/// A `procs` or `receivers` watch, with the names it has been offered, so each offer and
/// withdrawal is sent once and only on a change.
const Watch = struct { conn: *Conn, ch: u32, glob: []u8, offered: std.StringHashMap(void), kind: enum { procs, receivers } = .procs };

/// A receive/transmit name: its receivers, its transmitters, and for an exclusive input
/// the one transmitter holding it. Exists while either list is not empty.
const Input = struct {
    name: []u8,
    receivers: std.ArrayList(*Receiver) = .empty,
    txs: std.ArrayList(*Tx) = .empty,
    holder: ?*Tx = null,

    /// The terms every receiver of the name shares; null while it has none.
    fn contract(in: *const Input) ?proto.Contract {
        return if (in.receivers.items.len == 0) null else in.receivers.items[0].contract;
    }

    fn exclusive(in: *const Input) bool {
        return if (in.contract()) |c| c.mode == .exclusive else false;
    }
};

const Receiver = struct {
    conn: *Conn,
    ch: u32,
    input: *Input,
    /// Its `schema` points into `schema_buf`.
    contract: proto.Contract,
    schema_buf: []u8,
    attaches: std.ArrayList(*Attach) = .empty,
};

const Tx = struct {
    conn: *Conn,
    ch: u32,
    input: *Input,
    priority: u8,
    schema: []u8,
    delivery: ?proto.Delivery,
    /// Credit the transmitter's party holds and has not used.
    granted: u64 = 0,
    attaches: std.ArrayList(*Attach) = .empty,
    /// When it last sent a message or a beat: an exclusive holder keeps its lease by this.
    heard_us: u64,
    overrun_logged: bool = false,
};

/// One transmitter sending to one receiver, on a channel of the receiver's connection.
const Attach = struct {
    tx: *Tx,
    rx: *Receiver,
    ch: u32,
    /// Messages the receiver's party will still take on it.
    credit: u64,
    /// What arrived with no credit for it, oldest first: under `keep_last` the newest
    /// `keep`; under `strict` only what was granted before this receiver came.
    held: std.ArrayList([]u8) = .empty,
    /// `keep_last` messages dropped here, not yet reported.
    dropped: u64 = 0,
};
const PendingReq = struct { target: []u8, mode: ?proto.Mode, timeout_ms: u32 };

const Leg = struct {
    serve: ?*Serve,
    conn: ?*Conn,
    call_ch: u32,
    state: enum { pending, answered, failed } = .pending,
};

const Reply = struct { node: []u8, procedure: []u8, bytes: []u8 };
const Requester = struct { conn: *Conn, ch: u32, deadline_us: u64 };

const Call = struct {
    id: u64,
    hash: u64,
    shareable: bool,
    mode: proto.Mode,
    target: []u8,
    payload: []u8,
    legs: std.ArrayList(Leg) = .empty,
    requesters: std.ArrayList(Requester) = .empty,
    replies: std.ArrayList(Reply) = .empty,
    answered: u32 = 0,

    fn outstanding(c: *const Call) usize {
        var n: usize = 0;
        for (c.legs.items) |l| if (l.state == .pending) {
            n += 1;
        };
        return n;
    }
};

const Chan = union(enum) {
    publish: *Topic,
    sub: *Sub,
    match: *Cursor,
    serve: *Serve,
    procs: *Watch,
    req_pending: *PendingReq,
    req_active: *Call,
    leg: struct { call: *Call, index: usize },
    rx: *Receiver,
    tx: *Tx,
    attach: *Attach,
};

const Conn = struct {
    id: ConnId,
    state: enum { handshake, ready, failed } = .handshake,
    hs: noise.Handshake,
    transport: noise.Transport = .{ .send = .{}, .recv = .{} },
    /// The static key the handshake proved.
    static_key: [noise.key_len]u8 = @splat(0),
    /// Bytes as read, records not yet whole.
    raw: std.ArrayList(u8) = .empty,
    /// Bytes to write, sealed: `out` is moved here by `pending`.
    wire: std.ArrayList(u8) = .empty,
    wire_start: usize = 0,
    node_buf: [64]u8 = undefined,
    node_len: usize = 0,
    key_id_buf: [64]u8 = undefined,
    key_id_len: usize = 0,
    key: ?*const rules.Key = null,
    max_frame: u32 = proto.min_max_frame,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    channels: std.AutoHashMap(u32, Chan),
    cursors: std.ArrayList(*Cursor) = .empty,
    next_ch: u32 = 1,
    rr: usize = 0,
    opened_us: u64,
    last_rx_us: u64,
    last_ping_us: u64,
    close_at_us: ?u64 = null,
    dead: bool = false,
    /// In-process, from `acceptInternal`: frames as they are, no records, no Noise.
    internal: bool = false,

    fn node(c: *const Conn) []const u8 {
        return c.node_buf[0..c.node_len];
    }

    pub fn keyId(c: *const Conn) []const u8 {
        return c.key_id_buf[0..c.key_id_len];
    }

    fn outLen(c: *const Conn) usize {
        return c.out.items.len - c.out_start + c.wire.items.len - c.wire_start;
    }
};

pub const Core = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    table: rules.Table,
    /// The junction's own static key pair: uplinks pin its public half.
    identity: noise.KeyPair,
    rng: std.Random,
    now_us: u64 = 0,
    log_fn: ?LogFn = null,
    log_ctx: ?*anyopaque = null,

    conns: std.AutoHashMap(ConnId, *Conn),
    next_conn: ConnId = 1,
    topics: std.StringHashMap(*Topic),
    subs: std.ArrayList(*Sub) = .empty,
    serves: std.ArrayList(*Serve) = .empty,
    watches: std.ArrayList(*Watch) = .empty,
    calls: std.ArrayList(*Call) = .empty,
    inputs: std.StringHashMap(*Input),
    next_call: u64 = 1,
    rr_first: usize = 0,

    /// Counters, for the status line and the tests.
    stats: struct {
        messages_in: u64 = 0,
        messages_out: u64 = 0,
        skipped: u64 = 0,
        slow_closes: u64 = 0,
        denied: u64 = 0,
        auth_failures: u64 = 0,
        oversized: u64 = 0,
        /// Receive/transmit: messages from transmitters, and copies sent to receivers.
        transmitted: u64 = 0,
        delivered: u64 = 0,
        /// `keep_last` messages a receiver's attachment dropped for newer ones.
        superseded: u64 = 0,
        /// Messages a transmitter sent beyond its credit, dropped.
        overrun: u64 = 0,
    } = .{},

    /// Takes ownership of `table`. `rng` must be a CSPRNG: it makes every handshake's
    /// ephemeral key.
    pub fn init(gpa: std.mem.Allocator, opts: Options, table: rules.Table, identity: noise.KeyPair, rng: std.Random) Core {
        return .{
            .gpa = gpa,
            .opts = opts,
            .table = table,
            .identity = identity,
            .rng = rng,
            .conns = .init(gpa),
            .topics = .init(gpa),
            .inputs = .init(gpa),
        };
    }

    pub fn deinit(core: *Core) void {
        var ids: std.ArrayList(ConnId) = .empty;
        defer ids.deinit(core.gpa);
        var it = core.conns.keyIterator();
        while (it.next()) |id| ids.append(core.gpa, id.*) catch {};
        for (ids.items) |id| core.disconnected(id);
        core.conns.deinit();
        core.topics.deinit();
        core.subs.deinit(core.gpa);
        core.serves.deinit(core.gpa);
        core.watches.deinit(core.gpa);
        core.calls.deinit(core.gpa);
        core.inputs.deinit();
        core.table.deinit();
    }

    fn log(core: *Core, comptime fmt: []const u8, args: anytype) void {
        const f = core.log_fn orelse return;
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        f(core.log_ctx, text);
    }

    // ------------------------------------------------------------ the I/O side's calls

    /// A connection arrived. The uplink speaks first.
    pub fn accept(core: *Core) !ConnId {
        const c = try core.gpa.create(Conn);
        errdefer core.gpa.destroy(c);
        var eph: [noise.key_len]u8 = undefined;
        core.rng.bytes(&eph);
        c.* = .{
            .id = core.next_conn,
            .hs = .init(.responder, proto.prologue, core.identity, try noise.KeyPair.fromSecret(eph)),
            .channels = .init(core.gpa),
            .opened_us = core.now_us,
            .last_rx_us = core.now_us,
            .last_ping_us = core.now_us,
        };
        std.crypto.secureZero(u8, &eph);
        core.next_conn +%= 1;
        if (core.next_conn == 0) core.next_conn = 1;
        try core.conns.put(c.id, c);
        return c.id;
    }

    /// A party in this process -- the link to a parent junction (`bridge.zig`) -- speaking
    /// the frame stream directly, already authenticated as the key-file entry for `public`:
    /// the key its far end proved. Its `jct-ok` is the first thing `pending` gives.
    pub fn acceptInternal(core: *Core, public: [noise.key_len]u8, node_id: []const u8) !ConnId {
        const key = core.table.findByPublic(public) orelse return error.UnknownKey;
        const c = try core.gpa.create(Conn);
        errdefer core.gpa.destroy(c);
        c.* = .{
            .id = core.next_conn,
            .hs = undefined,
            .channels = .init(core.gpa),
            .opened_us = core.now_us,
            .last_rx_us = core.now_us,
            .last_ping_us = core.now_us,
            .internal = true,
            .state = .ready,
            .static_key = public,
            .key = key,
            .max_frame = core.opts.max_frame,
        };
        c.node_len = @min(node_id.len, c.node_buf.len);
        @memcpy(c.node_buf[0..c.node_len], node_id[0..c.node_len]);
        c.key_id_len = @min(key.id.len, c.key_id_buf.len);
        @memcpy(c.key_id_buf[0..c.key_id_len], key.id[0..c.key_id_len]);
        core.next_conn +%= 1;
        if (core.next_conn == 0) core.next_conn = 1;
        try core.conns.put(c.id, c);
        core.sendLine(c, .{ .ok = .{ .max_frame = c.max_frame, .time_us = core.now_us, .name = c.keyId() } });
        core.log("{s}: connected, the link to the parent junction", .{c.keyId()});
        return c.id;
    }

    /// Bytes read from connection `id`.
    pub fn receive(core: *Core, id: ConnId, bytes: []const u8) void {
        const c = core.conns.get(id) orelse return;
        if (c.dead or c.state == .failed) return;
        c.last_rx_us = core.now_us;
        if (c.internal) {
            c.in.appendSlice(core.gpa, bytes) catch {
                c.dead = true;
                return;
            };
            return core.frames(c);
        }
        c.raw.appendSlice(core.gpa, bytes) catch {
            c.dead = true;
            return;
        };
        var off: usize = 0;
        while (!c.dead and c.state != .failed) {
            const cap = if (c.state == .ready) proto.max_record else proto.preauth_max_record;
            const rec = proto.decodeRecord(c.raw.items[off..], cap) catch {
                if (c.state == .ready) {
                    core.log("{s}: a malformed record; dropping the connection", .{core.who(c)});
                    c.dead = true;
                } else core.failAuth(c, "not a version-2 handshake");
                break;
            } orelse break;
            off += rec.size;
            if (c.state == .handshake) core.handshake(c, rec.body) else core.record(c, rec.body);
        }
        const rest = c.raw.items.len - off;
        std.mem.copyForwards(u8, c.raw.items[0..rest], c.raw.items[off..]);
        c.raw.shrinkRetainingCapacity(rest);
    }

    /// One transport record: open it, and read the frames it completes.
    fn record(core: *Core, c: *Conn, body: []const u8) void {
        const at = c.in.items.len;
        c.in.resize(core.gpa, at + body.len) catch {
            c.dead = true;
            return;
        };
        const plain = c.transport.recv.decrypt("", body, c.in.items[at..]) catch {
            // Tampered, replayed or out of step: nothing more from it can be trusted.
            core.log("{s}: a record failed to authenticate; dropping the connection", .{core.who(c)});
            c.dead = true;
            return;
        };
        c.in.shrinkRetainingCapacity(at + plain.len);
        core.frames(c);
    }

    /// Read the whole frames in `c.in`, keeping the partial one.
    fn frames(core: *Core, c: *Conn) void {
        var off: usize = 0;
        while (!c.dead) {
            const f = proto.decode(c.in.items[off..], c.max_frame) catch {
                core.log("{s}: a malformed frame; dropping the connection", .{core.who(c)});
                c.dead = true;
                break;
            } orelse break;
            off += f.size;
            core.frame(c, f);
        }
        // Compact: what is left is a partial frame.
        const rest = c.in.items.len - off;
        std.mem.copyForwards(u8, c.in.items[0..rest], c.in.items[off..]);
        c.in.shrinkRetainingCapacity(rest);
    }

    /// What to write to `id` now. Tops the buffer up from the connection's cursors, then
    /// seals what is new into records.
    pub fn pending(core: *Core, id: ConnId) []const u8 {
        const c = core.conns.get(id) orelse return &.{};
        core.fill(c);
        if (c.internal) return c.out.items[c.out_start..];
        core.seal(c);
        return c.wire.items[c.wire_start..];
    }

    /// `n` bytes of what `pending` returned were written.
    pub fn sent(core: *Core, id: ConnId, n: usize) void {
        const c = core.conns.get(id) orelse return;
        if (c.internal) {
            c.out_start += n;
            if (c.out_start == c.out.items.len) {
                c.out.clearRetainingCapacity();
                c.out_start = 0;
            }
            return;
        }
        c.wire_start += n;
        if (c.wire_start == c.wire.items.len) {
            c.wire.clearRetainingCapacity();
            c.wire_start = 0;
        } else if (c.wire_start > 64 * 1024 and c.wire_start * 2 > c.wire.items.len) {
            const rest = c.wire.items.len - c.wire_start;
            std.mem.copyForwards(u8, c.wire.items[0..rest], c.wire.items[c.wire_start..]);
            c.wire.shrinkRetainingCapacity(rest);
            c.wire_start = 0;
        }
    }

    /// The frame stream waiting in `out`, cut into records and encrypted onto `wire`.
    fn seal(core: *Core, c: *Conn) void {
        if (c.state != .ready) return;
        var plain = c.out.items[c.out_start..];
        while (plain.len != 0) {
            // No record larger than one of this party's frames: a party with small buffers
            // (a microcontroller) must be able to hold a whole record to open it.
            const n = @min(plain.len, recordPlainFor(c.max_frame));
            const at = c.wire.items.len;
            c.wire.resize(core.gpa, at + proto.record_header + n + noise.tag_len) catch {
                c.dead = true;
                return;
            };
            c.wire.items[at..][0..proto.record_header].* = proto.recordHeader(n + noise.tag_len);
            _ = c.transport.send.encrypt("", plain[0..n], c.wire.items[at + proto.record_header ..]) catch {
                c.dead = true;
                return;
            };
            plain = plain[n..];
        }
        c.out.clearRetainingCapacity();
        c.out_start = 0;
    }

    fn recordPlainFor(max_frame: u32) usize {
        return @min(proto.max_record_plain, @as(usize, max_frame) + proto.header_len);
    }

    /// Whether the I/O side should close `id` now (and then call `disconnected`).
    pub fn shouldDrop(core: *Core, id: ConnId) bool {
        const c = core.conns.get(id) orelse return true;
        if (c.dead) return true;
        if (c.close_at_us) |at| return core.now_us >= at;
        return false;
    }

    /// Connection `id` is gone, for whatever reason. Everything it held is released.
    pub fn disconnected(core: *Core, id: ConnId) void {
        const c = core.conns.get(id) orelse return;
        _ = core.conns.remove(id);
        // Every channel it held, by kind. Collected first: closing one can touch others.
        var chans: std.ArrayList(Chan) = .empty;
        defer chans.deinit(core.gpa);
        var it = c.channels.valueIterator();
        while (it.next()) |v| chans.append(core.gpa, v.*) catch {};
        for (chans.items) |ch| switch (ch) {
            .publish => |t| core.removeTopic(t, "gone"),
            .sub => |s| core.removeSub(s),
            .serve => |s| core.removeServe(s),
            .procs => |w| core.removeWatch(w),
            .req_pending => |p| core.freePending(p),
            .req_active => |call| core.detachConn(call, c),
            .leg => |l| core.legFailed(l.call, l.index),
            .rx => |r| core.removeReceiver(r),
            .tx => |t| core.dropTx(t, "gone", false),
            .match => {}, // its sub removes it
            .attach => {}, // its receiver removes it
        };
        c.channels.deinit();
        c.cursors.deinit(core.gpa);
        c.in.deinit(core.gpa);
        c.out.deinit(core.gpa);
        c.raw.deinit(core.gpa);
        c.wire.deinit(core.gpa);
        if (c.state == .ready) core.log("{s}: disconnected", .{core.who(c)});
        core.gpa.destroy(c);
    }

    /// Timeouts and keepalives. Set `now_us` first.
    pub fn tick(core: *Core) void {
        var it = core.conns.valueIterator();
        while (it.next()) |cp| {
            const c = cp.*;
            if (c.state == .handshake and core.now_us -| c.opened_us >= core.opts.handshake_timeout_us) c.dead = true;
            if (c.state != .ready) continue;
            if (core.now_us -| c.last_rx_us >= core.opts.dead_after_us) {
                core.log("{s}: silent for {d} s; dropping it", .{ core.who(c), core.opts.dead_after_us / std.time.us_per_s });
                c.dead = true;
            } else if (core.now_us -| c.last_ping_us >= core.opts.ping_interval_us) {
                c.last_ping_us = core.now_us;
                core.sendLine(c, .ping);
            }
        }
        // Exclusive holders that fell silent lose the input, as at a receiver of their own.
        var expired: std.ArrayList(*Tx) = .empty;
        defer expired.deinit(core.gpa);
        var ins = core.inputs.valueIterator();
        while (ins.next()) |ip| {
            const in = ip.*;
            const h = in.holder orelse continue;
            const c = in.contract() orelse continue;
            // With no credit it is waiting for its receivers, as a `transmit` waiting on a
            // direct connection is, and that costs it nothing: its lease restarts with
            // the next grant.
            if (h.granted == 0 and h.attaches.items.len != 0) continue;
            if (c.mode == .exclusive and core.now_us -| h.heard_us > @as(u64, c.lease_ms) * 1000) expired.append(core.gpa, h) catch {};
        }
        for (expired.items) |h| {
            core.log("{s}: silent for over {d} ms on {s}; it lost the input", .{ h.conn.keyId(), h.input.contract().?.lease_ms, h.input.name });
            core.dropTx(h, "expired", true);
        }
        // Requesters past their deadline get their `end`; a call nobody waits for ends.
        var i: usize = 0;
        while (i < core.calls.items.len) {
            const call = core.calls.items[i];
            var j: usize = 0;
            while (j < call.requesters.items.len) {
                const r = call.requesters.items[j];
                if (core.now_us >= r.deadline_us) {
                    core.endRequester(call, r);
                    _ = call.requesters.swapRemove(j);
                } else j += 1;
            }
            if (call.requesters.items.len == 0) {
                core.finish(call); // removes it from `calls`
            } else i += 1;
        }
    }

    /// Replace the key table, as on SIGHUP. Connections whose key is gone are dropped;
    /// declarations a rule no longer allows are closed with `denied`; subscriptions gain
    /// topics a widened rule now allows.
    pub fn reload(core: *Core, table: rules.Table) void {
        core.table.deinit();
        core.table = table;
        var conns = core.conns.valueIterator();
        while (conns.next()) |cp| {
            const c = cp.*;
            if (c.state != .ready) continue;
            c.key = core.table.findByPublic(c.static_key);
            if (c.key) |k| {
                // Renamed in the file: the same party under its new name.
                c.key_id_len = @min(k.id.len, c.key_id_buf.len);
                @memcpy(c.key_id_buf[0..c.key_id_len], k.id[0..c.key_id_len]);
            } else {
                core.log("{s}: its key is no longer in the key file; dropping it", .{core.who(c)});
                c.dead = true;
            }
        }
        // Topics and serves first: closing a topic closes its cursors.
        var doomed: std.ArrayList(*Topic) = .empty;
        defer doomed.deinit(core.gpa);
        var ti = core.topics.valueIterator();
        while (ti.next()) |tp| {
            const t = tp.*;
            if (t.conn.dead or !t.conn.key.?.allows(.publish, t.name)) doomed.append(core.gpa, t) catch {};
        }
        for (doomed.items) |t| {
            if (!t.conn.dead) core.deny(t.conn, t.ch, "publish", t.name);
            _ = t.conn.channels.remove(t.ch);
            core.removeTopic(t, "gone");
        }
        var si: usize = 0;
        while (si < core.serves.items.len) {
            const s = core.serves.items[si];
            if (!s.conn.dead and !s.conn.key.?.allows(.serve, s.name)) {
                core.deny(s.conn, s.ch, "serve", s.name);
                _ = s.conn.channels.remove(s.ch);
                core.removeServe(s);
            } else si += 1;
        }
        var lost_rx: std.ArrayList(*Receiver) = .empty;
        defer lost_rx.deinit(core.gpa);
        var lost_tx: std.ArrayList(*Tx) = .empty;
        defer lost_tx.deinit(core.gpa);
        var ii = core.inputs.valueIterator();
        while (ii.next()) |ip| {
            for (ip.*.receivers.items) |r| if (!r.conn.dead and !r.conn.key.?.allows(.receive, r.input.name)) lost_rx.append(core.gpa, r) catch {};
            for (ip.*.txs.items) |t| if (!t.conn.dead and !t.conn.key.?.allows(.transmit, t.input.name)) lost_tx.append(core.gpa, t) catch {};
        }
        for (lost_rx.items) |r| {
            core.deny(r.conn, r.ch, "receive", r.input.name);
            core.removeReceiver(r);
        }
        for (lost_tx.items) |t| {
            core.deny(t.conn, t.ch, "transmit", t.input.name);
            core.dropTx(t, "denied", false);
        }
        for (core.subs.items) |s| {
            if (s.conn.dead) continue;
            var ci: usize = 0;
            while (ci < s.cursors.items.len) {
                const cur = s.cursors.items[ci];
                if (!s.conn.key.?.allows(.subscribe, cur.topic.name)) {
                    core.deny(s.conn, cur.ch, "subscribe", cur.topic.name);
                    core.removeCursor(cur); // removes it from s.cursors
                } else ci += 1;
            }
            var tj = core.topics.valueIterator();
            while (tj.next()) |tp| core.matchOne(s, tp.*);
        }
    }

    // ------------------------------------------------------------ frames

    fn who(core: *Core, c: *const Conn) []const u8 {
        _ = core;
        return if (c.key_id_len != 0) c.keyId() else "an unauthenticated connection";
    }

    fn frame(core: *Core, c: *Conn, f: proto.Frame) void {
        if (c.state != .ready) return;
        switch (f.type) {
            .line => if (proto.Line.parse(f.payload)) |line| core.handleLine(c, line) else {
                core.log("{s}: unreadable line '{s}', ignored", .{ core.who(c), f.payload[0..@min(f.payload.len, 80)] });
            },
            .data => core.handleData(c, f.channel, f.payload),
            _ => {}, // a later version's
        }
    }

    /// A handshake message from the uplink: the first gets the junction's answer, the
    /// third names the party.
    fn handshake(core: *Core, c: *Conn, msg: []const u8) void {
        var payload_buf: [proto.preauth_max_record]u8 = undefined;
        const payload = c.hs.readMessage(msg, &payload_buf) catch |err| return core.failAuth(c, switch (err) {
            error.Decrypt => "a handshake message failed to authenticate",
            error.WeakKey => "a low-order public key",
            else => "a malformed handshake message",
        });
        if (!c.hs.finished()) {
            var reply: [proto.record_header + 128]u8 = undefined;
            const m2 = c.hs.writeMessage("", reply[proto.record_header..]) catch return core.failAuth(c, "a low-order public key");
            reply[0..proto.record_header].* = proto.recordHeader(m2.len);
            c.wire.appendSlice(core.gpa, reply[0 .. proto.record_header + m2.len]) catch {
                c.dead = true;
            };
            return;
        }
        const rs = c.hs.remoteStatic().?;
        const line = proto.Line.parse(payload) orelse return core.failAuth(c, "no jct-auth in the handshake");
        if (line != .auth) return core.failAuth(c, "no jct-auth in the handshake");
        const key = core.table.findByPublic(rs) orelse {
            var hex_buf: [16]u8 = undefined;
            const short = std.fmt.bufPrint(&hex_buf, "{x}", .{rs[0..8]}) catch "?";
            core.log("refused a connection: key {s}… is not in the key file", .{short});
            return core.failAuth(c, null);
        };
        const a = line.auth;
        c.transport = c.hs.split();
        c.static_key = rs;
        c.key = key;
        c.node_len = a.node.len;
        @memcpy(c.node_buf[0..a.node.len], a.node);
        c.key_id_len = @min(key.id.len, c.key_id_buf.len);
        @memcpy(c.key_id_buf[0..c.key_id_len], key.id[0..c.key_id_len]);
        c.max_frame = @max(proto.min_max_frame, @min(a.max_frame, core.opts.max_frame));
        c.state = .ready;
        core.sendLine(c, .{ .ok = .{ .max_frame = c.max_frame, .time_us = core.now_us, .name = c.keyId() } });
        core.log("{s}: connected, node {s}, max_frame {d}", .{ c.keyId(), c.node(), c.max_frame });
    }

    /// Refused: no answer, and the connection closed after a delay, so probing is slow.
    fn failAuth(core: *Core, c: *Conn, why: ?[]const u8) void {
        core.stats.auth_failures += 1;
        if (why) |w| core.log("refused a connection: {s}", .{w});
        c.state = .failed;
        c.close_at_us = core.now_us + core.opts.auth_fail_delay_us;
    }

    fn handleLine(core: *Core, c: *Conn, line: proto.Line) void {
        switch (line) {
            .@"pub" => |p| core.declarePub(c, p),
            .sub => |s| core.declareSub(c, s),
            .serve => |s| core.declareServe(c, s),
            .procs => |p| core.declareProcs(c, p, .procs),
            .receivers => |p| core.declareProcs(c, p, .receivers),
            .req => |r| core.declareReq(c, r),
            .rx => |r| core.declareRx(c, r),
            .tx => |t| core.declareTx(c, t),
            .grant => |g| if (c.channels.get(g.ch)) |chan| if (chan == .attach) core.granted(chan.attach, g.n),
            .beat => |ch| if (c.channels.get(ch)) |chan| if (chan == .tx) core.beat(chan.tx),
            .want, .quiet => |ch| {
                const active = line == .want;
                const chan = c.channels.get(ch) orelse return;
                if (chan != .match) return;
                const cur = chan.match;
                if (cur.active == active) return;
                cur.active = active;
                // A cursor waking up starts at the newest message: nothing is replayed.
                if (active) {
                    cur.next_seq = cur.topic.next_seq;
                    cur.skipped = 0;
                }
                core.updateWant(cur.topic);
            },
            .close => |cl| core.closeFromUplink(c, cl.ch, cl.reason),
            .ping => core.sendLine(c, .{ .pong = .{ .time_us = core.now_us } }),
            .pong => {},
            else => core.log("{s}: '{t}' is the junction's line, not an uplink's; ignored", .{ c.keyId(), line }),
        }
    }

    fn handleData(core: *Core, c: *Conn, ch: u32, payload: []const u8) void {
        const chan = c.channels.get(ch) orelse return; // a channel just closed: a race, not an error
        switch (chan) {
            .publish => |t| core.push(t, payload),
            .req_pending => |p| {
                _ = c.channels.remove(ch);
                core.startCall(c, ch, p, payload);
                core.freePending(p);
            },
            .leg => |l| core.legReplied(l.call, l.index, payload),
            .tx => |t| core.transmitted(t, payload),
            else => {},
        }
    }

    // ------------------------------------------------------------ output

    fn sendLine(core: *Core, c: *Conn, line: proto.Line) void {
        var buf: [proto.header_len + 600]u8 = undefined;
        const bytes = proto.encodeLine(&buf, line) orelse return;
        c.out.appendSlice(core.gpa, bytes) catch {
            c.dead = true;
        };
    }

    fn sendData(core: *Core, c: *Conn, ch: u32, payload: []const u8) void {
        const h = proto.header(.data, ch, payload.len);
        c.out.ensureUnusedCapacity(core.gpa, h.len + payload.len) catch {
            c.dead = true;
            return;
        };
        c.out.appendSliceAssumeCapacity(&h);
        c.out.appendSliceAssumeCapacity(payload);
    }

    /// Take from the connection's cursors, round-robin, until the buffer is at its high
    /// water: one span per cursor per pass, so one busy topic cannot starve another.
    fn fill(core: *Core, c: *Conn) void {
        const n = c.cursors.items.len;
        if (n == 0 or c.state != .ready) return;
        var pass_wrote = true;
        while (pass_wrote and c.outLen() < core.opts.out_high_water) {
            pass_wrote = false;
            for (0..n) |i| {
                if (c.outLen() >= core.opts.out_high_water) break;
                const cur = c.cursors.items[(c.rr + i) % n];
                if (!cur.active) continue;
                if (cur.skipped != 0) {
                    core.sendLine(c, .{ .skipped = .{ .ch = cur.ch, .n = cur.skipped } });
                    cur.skipped = 0;
                }
                const t = cur.topic;
                if (cur.next_seq < t.oldestSeq()) cur.next_seq = t.oldestSeq();
                while (cur.next_seq < t.next_seq and c.outLen() < core.opts.out_high_water) {
                    const msg = t.get(cur.next_seq).?;
                    if (msg.len > c.max_frame) {
                        // More than this party said it can take (a microcontroller's
                        // buffers): skipped and counted, as a slow reader's would be. Sent,
                        // it would end the connection at the far end.
                        cur.next_seq += 1;
                        cur.skipped += 1;
                        core.stats.oversized += 1;
                        continue;
                    }
                    core.sendData(c, cur.ch, msg);
                    cur.next_seq += 1;
                    core.stats.messages_out += 1;
                    pass_wrote = true;
                }
            }
            c.rr = (c.rr + 1) % n;
        }
        // Messages every active cursor has passed are freed now rather than at the next push.
        for (c.cursors.items) |cur| core.trimRead(cur.topic);
    }

    // ------------------------------------------------------------ channels

    fn junctionChannel(c: *Conn) u32 {
        while (true) {
            const ch = proto.junction_channel_bit | c.next_ch;
            c.next_ch = (c.next_ch + 1) & ~proto.junction_channel_bit;
            if (c.next_ch == 0) c.next_ch = 1;
            if (!c.channels.contains(ch)) return ch;
        }
    }

    /// Whether `c` may open another channel on `ch`; refuses it on the wire if not.
    fn channelFree(core: *Core, c: *Conn, ch: u32) bool {
        if (ch & proto.junction_channel_bit != 0) {
            core.sendLine(c, .{ .close = .{ .ch = ch, .reason = "reserved" } });
            return false;
        }
        if (c.channels.contains(ch)) {
            core.sendLine(c, .{ .close = .{ .ch = ch, .reason = "busy" } });
            return false;
        }
        if (c.channels.count() >= core.opts.max_channels) {
            core.sendLine(c, .{ .close = .{ .ch = ch, .reason = "limit" } });
            return false;
        }
        return true;
    }

    fn deny(core: *Core, c: *Conn, ch: u32, verb: []const u8, name: []const u8) void {
        core.stats.denied += 1;
        core.log("{s}: {s} {s} denied by its rules", .{ c.keyId(), verb, name });
        core.sendLine(c, .{ .close = .{ .ch = ch, .reason = "denied" } });
    }

    fn closeFromUplink(core: *Core, c: *Conn, ch: u32, reason: []const u8) void {
        const chan = c.channels.get(ch) orelse return;
        _ = c.channels.remove(ch);
        switch (chan) {
            .publish => |t| core.removeTopic(t, "gone"),
            .sub => |s| core.removeSub(s),
            .match => |cur| {
                c.channels.put(ch, chan) catch {}; // removeCursor takes it out itself
                core.removeCursor(cur);
            },
            .serve => |s| core.removeServe(s),
            .procs => |w| core.removeWatch(w),
            .req_pending => |p| core.freePending(p),
            .req_active => |call| core.detach(call, c, ch),
            .leg => |l| {
                if (reason.len != 0 and !std.mem.eql(u8, reason, "refused")) core.log("{s}: call on {s} failed: {s}", .{ c.keyId(), l.call.target, reason });
                c.channels.put(ch, chan) catch {}; // legFailed takes it out itself
                core.legFailed(l.call, l.index);
            },
            .rx => |r| {
                c.channels.put(ch, chan) catch {};
                core.removeReceiver(r);
            },
            .tx => |t| {
                c.channels.put(ch, chan) catch {};
                core.dropTx(t, "gone", false);
            },
            // The receiver's party let this transmitter go (its own receiver preferred a
            // local one, or it is stopping): the others still get its messages. But for an
            // exclusive input, a lease answer from further on -- the receiver is beyond
            // another junction, which refused or ended this one there -- is the
            // transmitter's answer: it holds the input for every receiver or for none.
            .attach => |a| {
                c.channels.put(ch, chan) catch {};
                if (a.tx.input.exclusive() and isLeaseAnswer(reason)) return core.dropTx(a.tx, reason, true);
                core.removeAttach(a);
                core.regrant(a.tx);
                core.gpa.destroy(a);
            },
        }
    }

    // ------------------------------------------------------------ pub/sub

    fn declarePub(core: *Core, c: *Conn, p: proto.Pub) void {
        if (!core.channelFree(c, p.ch)) return;
        if (!c.key.?.allows(.publish, p.topic)) return core.deny(c, p.ch, "publish", p.topic);
        if (core.topics.get(p.topic)) |other| {
            core.log("CONFLICT: {s} publishes {s}, already published by {s}; refused (first wins)", .{ c.keyId(), p.topic, other.conn.keyId() });
            return core.sendLine(c, .{ .close = .{ .ch = p.ch, .reason = "conflict" } });
        }
        if (core.topics.count() >= core.opts.max_topics) return core.sendLine(c, .{ .close = .{ .ch = p.ch, .reason = "limit" } });
        const t = core.gpa.create(Topic) catch return;
        t.* = .{ .name = core.gpa.dupe(u8, p.topic) catch {
            core.gpa.destroy(t);
            return;
        }, .framing = p.framing, .policy = p.policy, .conn = c, .ch = p.ch };
        core.topics.put(t.name, t) catch {
            core.gpa.free(t.name);
            core.gpa.destroy(t);
            return;
        };
        c.channels.put(p.ch, .{ .publish = t }) catch {};
        for (core.subs.items) |s| core.matchOne(s, t);
        core.updateWant(t);
    }

    fn declareSub(core: *Core, c: *Conn, s: proto.Sub) void {
        if (!core.channelFree(c, s.ch)) return;
        if (!c.key.?.any(.subscribe)) return core.deny(c, s.ch, "subscribe", s.glob);
        if (!c.key.?.covers(.subscribe, s.glob)) core.log("{s}: sub {s} narrowed to what its rules allow", .{ c.keyId(), s.glob });
        const sub = core.gpa.create(Sub) catch return;
        sub.* = .{ .conn = c, .ch = s.ch, .glob = core.gpa.dupe(u8, s.glob) catch {
            core.gpa.destroy(sub);
            return;
        }, .lazy = s.lazy };
        core.subs.append(core.gpa, sub) catch {};
        c.channels.put(s.ch, .{ .sub = sub }) catch {};
        var it = core.topics.valueIterator();
        while (it.next()) |tp| core.matchOne(sub, tp.*);
    }

    /// Give `sub` a cursor on `t` if it matches, may have it, and has none yet.
    fn matchOne(core: *Core, sub: *Sub, t: *Topic) void {
        if (sub.conn == t.conn or sub.conn.dead) return;
        if (!topics.globMatch(sub.glob, t.name)) return;
        if (!sub.conn.key.?.allows(.subscribe, t.name)) return;
        for (sub.cursors.items) |cur| if (cur.topic == t) return;
        core.addCursor(sub, t);
    }

    fn addCursor(core: *Core, sub: *Sub, t: *Topic) void {
        const c = sub.conn;
        if (c.channels.count() >= core.opts.max_channels) {
            core.log("{s}: no channel left for {s}", .{ c.keyId(), t.name });
            return;
        }
        const cur = core.gpa.create(Cursor) catch return;
        cur.* = .{ .topic = t, .sub = sub, .conn = c, .ch = junctionChannel(c), .next_seq = t.next_seq, .active = !sub.lazy };
        t.cursors.append(core.gpa, cur) catch {};
        sub.cursors.append(core.gpa, cur) catch {};
        c.cursors.append(core.gpa, cur) catch {};
        c.channels.put(cur.ch, .{ .match = cur }) catch {};
        core.sendLine(c, .{ .match = .{ .sub_ch = sub.ch, .ch = cur.ch, .topic = t.name, .framing = t.framing } });
        core.updateWant(t);
    }

    fn removeCursor(core: *Core, cur: *Cursor) void {
        const t = cur.topic;
        removePtr(*Cursor, &t.cursors, cur);
        removePtr(*Cursor, &cur.sub.cursors, cur);
        removePtr(*Cursor, &cur.conn.cursors, cur);
        _ = cur.conn.channels.remove(cur.ch);
        core.gpa.destroy(cur);
        core.updateWant(t);
    }

    fn removeSub(core: *Core, sub: *Sub) void {
        while (sub.cursors.items.len != 0) core.removeCursor(sub.cursors.items[0]);
        removePtr(*Sub, &core.subs, sub);
        _ = sub.conn.channels.remove(sub.ch);
        sub.cursors.deinit(core.gpa);
        core.gpa.free(sub.glob);
        core.gpa.destroy(sub);
    }

    fn removeTopic(core: *Core, t: *Topic, why: []const u8) void {
        while (t.cursors.items.len != 0) {
            const cur = t.cursors.items[0];
            if (!cur.conn.dead) core.sendLine(cur.conn, .{ .close = .{ .ch = cur.ch, .reason = why } });
            core.removeCursor(cur);
        }
        _ = core.topics.remove(t.name);
        _ = t.conn.channels.remove(t.ch);
        for (t.msgs.items[t.head..]) |m| core.gpa.free(m.bytes);
        t.msgs.deinit(core.gpa);
        t.cursors.deinit(core.gpa);
        core.gpa.free(t.name);
        core.gpa.destroy(t);
    }

    fn updateWant(core: *Core, t: *Topic) void {
        var wanted = false;
        for (t.cursors.items) |cur| if (cur.active) {
            wanted = true;
        };
        if (wanted == t.wanted) return;
        t.wanted = wanted;
        if (!t.conn.dead) core.sendLine(t.conn, if (wanted) .{ .want = t.ch } else .{ .quiet = t.ch });
    }

    /// One message from a topic's publisher, copied once into its ring.
    fn push(core: *Core, t: *Topic, bytes: []const u8) void {
        core.stats.messages_in += 1;
        const seq = t.next_seq;
        // Room first. A cursor that still needs the oldest message is the slowest reader,
        // and the policy decides what happens to it -- never the publisher, never the rest.
        while (t.count() != 0 and (t.bytes + bytes.len > core.opts.ring_bytes or t.count() >= core.opts.ring_messages)) {
            const oldest = t.oldestSeq();
            var i: usize = 0;
            while (i < t.cursors.items.len) {
                const cur = t.cursors.items[i];
                if (cur.active and cur.next_seq <= oldest) {
                    switch (t.policy) {
                        .latest => {
                            cur.skipped += seq - cur.next_seq;
                            core.stats.skipped += seq - cur.next_seq;
                            cur.next_seq = seq;
                        },
                        .strict => {
                            // Never silently lost: told, and started again from now.
                            core.stats.slow_closes += 1;
                            core.log("{s}: too slow for strict {s}; its subscription restarts", .{ cur.conn.keyId(), t.name });
                            const sub = cur.sub;
                            core.sendLine(cur.conn, .{ .close = .{ .ch = cur.ch, .reason = "slow" } });
                            core.removeCursor(cur);
                            core.addCursor(sub, t);
                            // The new cursor was appended at the end; it starts at `seq`.
                            t.cursors.items[t.cursors.items.len - 1].next_seq = seq;
                            continue;
                        },
                    }
                }
                i += 1;
            }
            core.dropOldest(t);
        }
        const copy = core.gpa.dupe(u8, bytes) catch return;
        t.msgs.append(core.gpa, .{ .seq = seq, .bytes = copy }) catch {
            core.gpa.free(copy);
            return;
        };
        t.bytes += copy.len;
        t.next_seq = seq + 1;
        // Nobody reading: kept for no one. The ring only holds what an active cursor needs.
        core.trimRead(t);
    }

    fn dropOldest(core: *Core, t: *Topic) void {
        const m = t.msgs.items[t.head];
        t.bytes -= m.bytes.len;
        core.gpa.free(m.bytes);
        t.head += 1;
        if (t.head == t.msgs.items.len) {
            t.msgs.clearRetainingCapacity();
            t.head = 0;
        } else if (t.head > 64 and t.head * 2 > t.msgs.items.len) {
            const rest = t.msgs.items.len - t.head;
            std.mem.copyForwards(Msg, t.msgs.items[0..rest], t.msgs.items[t.head..]);
            t.msgs.shrinkRetainingCapacity(rest);
            t.head = 0;
        }
    }

    /// Free what every active cursor has already passed.
    fn trimRead(core: *Core, t: *Topic) void {
        var low = t.next_seq;
        for (t.cursors.items) |cur| if (cur.active) {
            low = @min(low, cur.next_seq);
        };
        while (t.count() != 0 and t.oldestSeq() < low) core.dropOldest(t);
    }

    // ------------------------------------------------------------ receive/transmit

    fn inputFor(core: *Core, name: []const u8) ?*Input {
        if (core.inputs.get(name)) |in| return in;
        const in = core.gpa.create(Input) catch return null;
        in.* = .{ .name = core.gpa.dupe(u8, name) catch {
            core.gpa.destroy(in);
            return null;
        } };
        core.inputs.put(in.name, in) catch {
            core.gpa.free(in.name);
            core.gpa.destroy(in);
            return null;
        };
        return in;
    }

    fn releaseInput(core: *Core, in: *Input) void {
        if (in.receivers.items.len != 0 or in.txs.items.len != 0) return;
        _ = core.inputs.remove(in.name);
        in.receivers.deinit(core.gpa);
        in.txs.deinit(core.gpa);
        core.gpa.free(in.name);
        core.gpa.destroy(in);
    }

    fn offerReceivers(core: *Core, name: []const u8) void {
        for (core.watches.items) |w| if (w.kind == .receivers) core.refreshOffer(w, name);
    }

    /// Why `t` may not send to receivers on these terms, or null if it may.
    fn mismatch(t: *const Tx, c: proto.Contract) ?[]const u8 {
        if (c.schema.len != 0 and !std.mem.eql(u8, t.schema, c.schema)) return "schema";
        if (t.delivery) |d| if (d != c.delivery) return "delivery";
        return null;
    }

    fn declareRx(core: *Core, c: *Conn, r: proto.Rx) void {
        if (!core.channelFree(c, r.ch)) return;
        if (!c.key.?.allows(.receive, r.name)) return core.deny(c, r.ch, "receive", r.name);
        const in = core.inputFor(r.name) orelse return;
        if (in.contract()) |terms| if (!terms.sameTerms(r.contract)) {
            // One name, one set of terms: a transmitter is told them once, by the offer.
            core.log("{s}: rx {s} refused: its terms differ from those of the receivers already there", .{ c.keyId(), r.name });
            core.sendLine(c, .{ .close = .{ .ch = r.ch, .reason = "contract" } });
            return core.releaseInput(in);
        };
        const rx = core.gpa.create(Receiver) catch return core.releaseInput(in);
        rx.* = .{ .conn = c, .ch = r.ch, .input = in, .contract = r.contract, .schema_buf = core.gpa.dupe(u8, r.contract.schema) catch {
            core.gpa.destroy(rx);
            return core.releaseInput(in);
        } };
        rx.contract.schema = rx.schema_buf;
        const first = in.receivers.items.len == 0;
        in.receivers.append(core.gpa, rx) catch {};
        c.channels.put(r.ch, .{ .rx = rx }) catch {};

        if (first) {
            // Transmitters that came before any receiver meet the terms only now.
            var i: usize = in.txs.items.len;
            while (i > 0) {
                i -= 1;
                const t = in.txs.items[i];
                if (mismatch(t, rx.contract)) |why| core.dropTx(t, why, true);
            }
            if (rx.contract.mode == .exclusive and in.holder == null and in.txs.items.len != 0) {
                var best = in.txs.items[0];
                for (in.txs.items[1..]) |t| if (t.priority > best.priority) {
                    best = t;
                };
                in.holder = best;
                best.heard_us = core.now_us; // the lease starts now, as at a connect
                var j: usize = in.txs.items.len;
                while (j > 0) {
                    j -= 1;
                    const t = in.txs.items[j];
                    if (t != best) core.dropTx(t, core.busyReason(best), true);
                }
            }
        }
        for (in.txs.items) |t| {
            if (t.conn == c) continue;
            if (in.holder != null and in.holder != t) continue;
            core.attach(t, rx);
            core.regrant(t);
        }
        core.offerReceivers(in.name);
    }

    var busy_buf: [32]u8 = undefined;

    fn isLeaseAnswer(reason: []const u8) bool {
        return std.mem.eql(u8, reason, "preempted") or std.mem.eql(u8, reason, "expired") or std.mem.startsWith(u8, reason, "busy");
    }

    /// `busy <priority>`: the holder's, so the party knows what would take over.
    fn busyReason(core: *Core, holder: *const Tx) []const u8 {
        _ = core;
        return std.fmt.bufPrint(&busy_buf, "busy {d}", .{holder.priority}) catch "busy";
    }

    fn declareTx(core: *Core, c: *Conn, d: proto.Tx) void {
        if (!core.channelFree(c, d.ch)) return;
        if (!c.key.?.allows(.transmit, d.name)) return core.deny(c, d.ch, "transmit", d.name);
        const in = core.inputFor(d.name) orelse return;
        const t = core.gpa.create(Tx) catch return core.releaseInput(in);
        t.* = .{ .conn = c, .ch = d.ch, .input = in, .priority = d.priority, .delivery = d.delivery, .heard_us = core.now_us, .schema = core.gpa.dupe(u8, d.schema) catch {
            core.gpa.destroy(t);
            return core.releaseInput(in);
        } };
        if (in.contract()) |terms| {
            if (mismatch(t, terms)) |why| {
                core.sendLine(c, .{ .close = .{ .ch = d.ch, .reason = why } });
                core.gpa.free(t.schema);
                core.gpa.destroy(t);
                return core.releaseInput(in);
            }
            if (terms.mode == .exclusive) if (in.holder) |h| {
                // As at a receiver: higher takes over, the same or lower is refused, so a
                // holder is never preempted by a peer.
                if (t.priority <= h.priority) {
                    core.sendLine(c, .{ .close = .{ .ch = d.ch, .reason = core.busyReason(h) } });
                    core.gpa.free(t.schema);
                    core.gpa.destroy(t);
                    return;
                }
                core.log("{s} (priority {d}) takes {s} over from {s} (priority {d})", .{ c.keyId(), t.priority, in.name, h.conn.keyId(), h.priority });
                core.dropTx(h, "preempted", true);
            };
        }
        in.txs.append(core.gpa, t) catch {};
        c.channels.put(d.ch, .{ .tx = t }) catch {};
        if (in.exclusive()) in.holder = t;
        for (in.receivers.items) |rx| if (rx.conn != c) core.attach(t, rx);
        core.regrant(t);
    }

    fn attach(core: *Core, t: *Tx, rx: *Receiver) void {
        const rc = rx.conn;
        if (rc.channels.count() >= core.opts.max_channels) {
            core.log("{s}: no channel left to attach a transmitter to {s}", .{ rc.keyId(), rx.input.name });
            return;
        }
        const a = core.gpa.create(Attach) catch return;
        a.* = .{ .tx = t, .rx = rx, .ch = junctionChannel(rc), .credit = rx.contract.credit };
        t.attaches.append(core.gpa, a) catch {
            core.gpa.destroy(a);
            return;
        };
        rx.attaches.append(core.gpa, a) catch {};
        rc.channels.put(a.ch, .{ .attach = a }) catch {};
        core.sendLine(rc, .{ .attach = .{ .rx_ch = rx.ch, .ch = a.ch, .priority = t.priority } });
    }

    /// Take `a` out of both its lists and its channel; frees what it held, not itself.
    fn removeAttach(core: *Core, a: *Attach) void {
        removePtr(*Attach, &a.tx.attaches, a);
        removePtr(*Attach, &a.rx.attaches, a);
        _ = a.rx.conn.channels.remove(a.ch);
        for (a.held.items) |m| core.gpa.free(m);
        a.held.deinit(core.gpa);
    }

    /// Top the transmitter's credit up to what every `strict` receiver has room for, or,
    /// with only `keep_last` receivers, to the largest window: those never hold it back.
    /// Sent once at least half a window is due, so grants stay a fraction of the traffic.
    fn regrant(core: *Core, t: *Tx) void {
        if (t.conn.dead or t.attaches.items.len == 0) return;
        if (t.input.holder) |h| if (h != t) return;
        var strict_room: ?u64 = null;
        var window: u64 = 0;
        for (t.attaches.items) |a| {
            window = @max(window, a.rx.contract.credit);
            if (a.rx.contract.delivery == .strict) {
                const room = if (a.held.items.len == 0) a.credit else 0;
                strict_room = @min(strict_room orelse room, room);
            }
        }
        const target = strict_room orelse window;
        if (target <= t.granted) return;
        const due = target - t.granted;
        if (t.granted != 0 and due < @max(1, window / 2)) return;
        if (t.granted == 0) t.heard_us = core.now_us;
        t.granted += due;
        core.sendLine(t.conn, .{ .grant = .{ .ch = t.ch, .n = due } });
    }

    fn transmitted(core: *Core, t: *Tx, payload: []const u8) void {
        t.heard_us = core.now_us;
        if (t.input.holder) |h| if (h != t) return;
        if (t.granted == 0) {
            // A party that does not keep to its credit; its own receivers would drop it.
            core.stats.overrun += 1;
            if (!t.overrun_logged) core.log("{s}: sent to {s} without credit; dropped", .{ t.conn.keyId(), t.input.name });
            t.overrun_logged = true;
            return;
        }
        t.granted -= 1;
        core.stats.transmitted += 1;
        for (t.attaches.items) |a| {
            const rx = a.rx;
            if ((rx.contract.max != 0 and payload.len > rx.contract.max) or payload.len > rx.conn.max_frame) {
                core.stats.oversized += 1;
                continue;
            }
            if (a.credit != 0 and a.held.items.len == 0) {
                core.sendData(rx.conn, a.ch, payload);
                a.credit -= 1;
                core.stats.delivered += 1;
                continue;
            }
            const copy = core.gpa.dupe(u8, payload) catch continue;
            a.held.append(core.gpa, copy) catch {
                core.gpa.free(copy);
                continue;
            };
            if (rx.contract.delivery == .keep_last and a.held.items.len > rx.contract.keep) {
                core.gpa.free(a.held.orderedRemove(0));
                a.dropped += 1;
                core.stats.superseded += 1;
            }
        }
        core.regrant(t);
    }

    /// The receiver's party took `n` more messages' worth on `a`.
    fn granted(core: *Core, a: *Attach, n: u64) void {
        a.credit = @min(a.credit + n, std.math.maxInt(u32));
        const rc = a.rx.conn;
        if (a.dropped != 0) {
            core.sendLine(rc, .{ .skipped = .{ .ch = a.ch, .n = a.dropped } });
            a.dropped = 0;
        }
        var taken: usize = 0;
        while (a.credit != 0 and taken < a.held.items.len) : (taken += 1) {
            core.sendData(rc, a.ch, a.held.items[taken]);
            core.gpa.free(a.held.items[taken]);
            a.credit -= 1;
            core.stats.delivered += 1;
        }
        const rest = a.held.items.len - taken;
        std.mem.copyForwards([]u8, a.held.items[0..rest], a.held.items[taken..]);
        a.held.shrinkRetainingCapacity(rest);
        core.regrant(a.tx);
    }

    fn beat(core: *Core, t: *Tx) void {
        t.heard_us = core.now_us;
        if (t.input.holder) |h| if (h != t) return;
        for (t.attaches.items) |a| core.sendLine(a.rx.conn, .{ .beat = a.ch });
    }

    /// The transmitter is gone, refused or lost the input: every receiver it was attached
    /// to hears why, and, if `tell` and it is still there, so does it.
    fn dropTx(core: *Core, t: *Tx, why: []const u8, tell: bool) void {
        while (t.attaches.items.len != 0) {
            const a = t.attaches.items[0];
            if (!a.rx.conn.dead) core.sendLine(a.rx.conn, .{ .close = .{ .ch = a.ch, .reason = why } });
            core.removeAttach(a);
            core.gpa.destroy(a);
        }
        if (tell and !t.conn.dead) core.sendLine(t.conn, .{ .close = .{ .ch = t.ch, .reason = why } });
        _ = t.conn.channels.remove(t.ch);
        const in = t.input;
        removePtr(*Tx, &in.txs, t);
        if (in.holder == t) in.holder = null;
        t.attaches.deinit(core.gpa);
        core.gpa.free(t.schema);
        core.gpa.destroy(t);
        core.releaseInput(in);
    }

    fn removeReceiver(core: *Core, rx: *Receiver) void {
        while (rx.attaches.items.len != 0) {
            const a = rx.attaches.items[0];
            core.removeAttach(a);
            core.gpa.destroy(a);
        }
        _ = rx.conn.channels.remove(rx.ch);
        const in = rx.input;
        removePtr(*Receiver, &in.receivers, rx);
        // No receivers, no terms: the next one's decide again whether there is a holder.
        if (in.receivers.items.len == 0) in.holder = null;
        rx.attaches.deinit(core.gpa);
        core.gpa.free(rx.schema_buf);
        core.gpa.destroy(rx);
        // A transmitter whose last strict receiver went may now be owed credit by the rest.
        for (in.txs.items) |t| core.regrant(t);
        core.offerReceivers(in.name);
        core.releaseInput(in);
    }

    // ------------------------------------------------------------ request/reply

    fn declareServe(core: *Core, c: *Conn, s: proto.Serve) void {
        if (!core.channelFree(c, s.ch)) return;
        if (!c.key.?.allows(.serve, s.procedure)) return core.deny(c, s.ch, "serve", s.procedure);
        const serve = core.gpa.create(Serve) catch return;
        serve.* = .{ .conn = c, .ch = s.ch, .name = core.gpa.dupe(u8, s.procedure) catch {
            core.gpa.destroy(serve);
            return;
        }, .share = s.share };
        core.serves.append(core.gpa, serve) catch {};
        c.channels.put(s.ch, .{ .serve = serve }) catch {};
        for (core.watches.items) |w| if (w.kind == .procs) core.refreshOffer(w, serve.name);
    }

    fn served(core: *Core, name: []const u8) bool {
        for (core.serves.items) |s| if (std.mem.eql(u8, s.name, name)) return true;
        return false;
    }

    /// Offer `name` to `w`, or withdraw it, if what `w` should see has changed. A party is
    /// not offered its own procedures, only ones served elsewhere that its rules allow.
    fn refreshOffer(core: *Core, w: *Watch, name: []const u8) void {
        if (w.conn.dead or !topics.globMatch(w.glob, name)) return;
        var should = false;
        var o: proto.Offer = .{ .ch = w.ch, .procedure = name };
        switch (w.kind) {
            .procs => if (w.conn.key.?.allows(.request, name)) {
                for (core.serves.items) |s| if (s.conn != w.conn and std.mem.eql(u8, s.name, name)) {
                    should = true;
                };
            },
            .receivers => if (w.conn.key.?.allows(.transmit, name)) if (core.inputs.get(name)) |in| {
                for (in.receivers.items) |r| if (r.conn != w.conn) {
                    should = true;
                    o.contract = r.contract;
                    break;
                };
            },
        }
        const has = w.offered.contains(name);
        if (should == has) return;
        if (should) {
            const key = core.gpa.dupe(u8, name) catch return;
            w.offered.put(key, {}) catch {
                core.gpa.free(key);
                return;
            };
            core.sendLine(w.conn, .{ .offer = o });
        } else {
            const kv = w.offered.fetchRemove(name).?;
            core.sendLine(w.conn, .{ .withdraw = o });
            core.gpa.free(kv.key);
        }
    }

    fn removeServe(core: *Core, s: *Serve) void {
        // Calls waiting on it will not be answered by it.
        for (core.calls.items) |call| for (call.legs.items, 0..) |*leg, i| {
            if (leg.serve == s) {
                leg.serve = null;
                if (leg.state == .pending) {
                    if (leg.conn) |lc| _ = lc.channels.remove(leg.call_ch);
                    leg.conn = null;
                    leg.state = .failed;
                    _ = i;
                }
            }
        };
        removePtr(*Serve, &core.serves, s);
        _ = s.conn.channels.remove(s.ch);
        for (core.watches.items) |w| if (w.kind == .procs) core.refreshOffer(w, s.name);
        core.gpa.free(s.name);
        core.gpa.destroy(s);
        core.finishDone();
    }

    fn declareProcs(core: *Core, c: *Conn, p: proto.Procs, kind: @FieldType(Watch, "kind")) void {
        if (!core.channelFree(c, p.ch)) return;
        const verb: rules.Verb = if (kind == .procs) .request else .transmit;
        if (!c.key.?.any(verb)) return core.deny(c, p.ch, @tagName(kind), p.glob);
        const w = core.gpa.create(Watch) catch return;
        w.* = .{ .conn = c, .ch = p.ch, .glob = core.gpa.dupe(u8, p.glob) catch {
            core.gpa.destroy(w);
            return;
        }, .offered = .init(core.gpa), .kind = kind };
        core.watches.append(core.gpa, w) catch {};
        c.channels.put(p.ch, .{ .procs = w }) catch {};
        switch (kind) {
            .procs => for (core.serves.items) |s| core.refreshOffer(w, s.name),
            .receivers => {
                var it = core.inputs.keyIterator();
                while (it.next()) |name| core.refreshOffer(w, name.*);
            },
        }
    }

    fn removeWatch(core: *Core, w: *Watch) void {
        removePtr(*Watch, &core.watches, w);
        _ = w.conn.channels.remove(w.ch);
        var it = w.offered.keyIterator();
        while (it.next()) |k| core.gpa.free(k.*);
        w.offered.deinit();
        core.gpa.free(w.glob);
        core.gpa.destroy(w);
    }

    fn declareReq(core: *Core, c: *Conn, r: proto.Req) void {
        if (!core.channelFree(c, r.ch)) return;
        if (!c.key.?.any(.request)) return core.deny(c, r.ch, "request", r.target);
        const p = core.gpa.create(PendingReq) catch return;
        p.* = .{ .target = core.gpa.dupe(u8, r.target) catch {
            core.gpa.destroy(p);
            return;
        }, .mode = r.mode, .timeout_ms = r.timeout_ms };
        c.channels.put(r.ch, .{ .req_pending = p }) catch {};
    }

    fn freePending(core: *Core, p: *PendingReq) void {
        core.gpa.free(p.target);
        core.gpa.destroy(p);
    }

    fn startCall(core: *Core, c: *Conn, ch: u32, p: *PendingReq, payload: []const u8) void {
        const glob = topics.hasWildcard(p.target);
        const mode = p.mode orelse if (glob) proto.Mode.gather else proto.Mode.first;
        var targets: std.ArrayList(*Serve) = .empty;
        defer targets.deinit(core.gpa);
        for (core.serves.items) |s| {
            if (s.conn == c) continue;
            const hit = if (glob) topics.globMatch(p.target, s.name) else std.mem.eql(u8, p.target, s.name);
            if (hit and c.key.?.allows(.request, s.name)) targets.append(core.gpa, s) catch {};
        }
        if (mode == .first and targets.items.len > 1) {
            const pick = targets.items[core.rr_first % targets.items.len];
            core.rr_first +%= 1;
            targets.items[0] = pick;
            targets.shrinkRetainingCapacity(1);
        }
        if (targets.items.len == 0) {
            core.sendLine(c, .{ .end = .{ .ch = ch, .answered = 0, .asked = 0 } });
            return;
        }
        const deadline = core.now_us + @as(u64, p.timeout_ms) * 1000;
        var shareable = true;
        for (targets.items) |s| if (!s.share) {
            shareable = false;
        };
        const hash = callHash(p.target, mode, payload);

        // An identical call already in flight: ride on it, with what it has so far.
        if (shareable) for (core.calls.items) |call| {
            if (!call.shareable or call.hash != hash or call.mode != mode) continue;
            if (!std.mem.eql(u8, call.target, p.target) or !std.mem.eql(u8, call.payload, payload)) continue;
            call.requesters.append(core.gpa, .{ .conn = c, .ch = ch, .deadline_us = deadline }) catch return;
            c.channels.put(ch, .{ .req_active = call }) catch {};
            for (call.replies.items) |rep| core.sendReply(c, ch, rep);
            return;
        };

        const call = core.gpa.create(Call) catch return;
        call.* = .{
            .id = core.next_call,
            .hash = hash,
            .shareable = shareable,
            .mode = mode,
            .target = core.gpa.dupe(u8, p.target) catch {
                core.gpa.destroy(call);
                return;
            },
            .payload = core.gpa.dupe(u8, payload) catch {
                core.gpa.free(call.target);
                core.gpa.destroy(call);
                return;
            },
        };
        core.next_call += 1;
        core.calls.append(core.gpa, call) catch {};
        call.requesters.append(core.gpa, .{ .conn = c, .ch = ch, .deadline_us = deadline }) catch {};
        c.channels.put(ch, .{ .req_active = call }) catch {};
        for (targets.items) |s| {
            const rc = s.conn;
            const call_ch = junctionChannel(rc);
            call.legs.append(core.gpa, .{ .serve = s, .conn = rc, .call_ch = call_ch }) catch continue;
            rc.channels.put(call_ch, .{ .leg = .{ .call = call, .index = call.legs.items.len - 1 } }) catch {};
            core.sendLine(rc, .{ .call = .{ .serve_ch = s.ch, .call_ch = call_ch } });
            core.sendData(rc, call_ch, payload);
        }
    }

    fn callHash(target: []const u8, mode: proto.Mode, payload: []const u8) u64 {
        var h = std.hash.Wyhash.init(0x6a6374);
        h.update(target);
        h.update(&.{@intFromEnum(mode)});
        h.update(payload);
        return h.final();
    }

    fn sendReply(core: *Core, c: *Conn, ch: u32, rep: Reply) void {
        core.sendLine(c, .{ .from = .{ .ch = ch, .node = rep.node, .procedure = rep.procedure } });
        core.sendData(c, ch, rep.bytes);
    }

    fn legReplied(core: *Core, call: *Call, index: usize, bytes: []const u8) void {
        const leg = &call.legs.items[index];
        if (leg.state != .pending) return;
        leg.state = .answered;
        if (leg.conn) |lc| _ = lc.channels.remove(leg.call_ch);
        call.answered += 1;
        const node = if (leg.conn) |lc| lc.node() else "-";
        const procedure = if (leg.serve) |s| s.name else call.target;
        const rep: Reply = .{
            .node = core.gpa.dupe(u8, node) catch return,
            .procedure = core.gpa.dupe(u8, procedure) catch return,
            .bytes = core.gpa.dupe(u8, bytes) catch return,
        };
        call.replies.append(core.gpa, rep) catch {};
        for (call.requesters.items) |r| core.sendReply(r.conn, r.ch, rep);
        if (call.mode == .first or call.outstanding() == 0) core.finish(call);
    }

    fn callAlive(core: *Core, call: *Call) bool {
        for (core.calls.items) |c| if (c == call) return true;
        return false;
    }

    fn legFailed(core: *Core, call: *Call, index: usize) void {
        // A connection going away can hold two legs of one call; the first may end it.
        if (!core.callAlive(call)) return;
        const leg = &call.legs.items[index];
        if (leg.conn) |lc| _ = lc.channels.remove(leg.call_ch);
        leg.conn = null;
        if (leg.state != .pending) return;
        leg.state = .failed;
        if (call.outstanding() == 0) core.finish(call);
    }

    /// Calls whose legs have all ended, ended.
    fn finishDone(core: *Core) void {
        var i: usize = 0;
        while (i < core.calls.items.len) {
            const call = core.calls.items[i];
            if (call.outstanding() == 0) core.finish(call) else i += 1;
        }
    }

    fn endRequester(core: *Core, call: *Call, r: Requester) void {
        _ = r.conn.channels.remove(r.ch);
        if (!r.conn.dead) core.sendLine(r.conn, .{ .end = .{ .ch = r.ch, .answered = call.answered, .asked = @intCast(call.legs.items.len) } });
    }

    fn finish(core: *Core, call: *Call) void {
        for (call.requesters.items) |r| core.endRequester(call, r);
        for (call.legs.items) |leg| if (leg.state == .pending) if (leg.conn) |lc| {
            _ = lc.channels.remove(leg.call_ch);
            if (!lc.dead) core.sendLine(lc, .{ .close = .{ .ch = leg.call_ch, .reason = "timeout" } });
        };
        removePtr(*Call, &core.calls, call);
        for (call.replies.items) |rep| {
            core.gpa.free(rep.node);
            core.gpa.free(rep.procedure);
            core.gpa.free(rep.bytes);
        }
        call.replies.deinit(core.gpa);
        call.legs.deinit(core.gpa);
        call.requesters.deinit(core.gpa);
        core.gpa.free(call.target);
        core.gpa.free(call.payload);
        core.gpa.destroy(call);
    }

    /// The requester on `c`, channel `ch`, gave up (`close <ch>`).
    fn detach(core: *Core, call: *Call, c: *Conn, ch: u32) void {
        for (call.requesters.items, 0..) |r, i| if (r.conn == c and r.ch == ch) {
            _ = call.requesters.swapRemove(i);
            break;
        };
        if (call.requesters.items.len == 0) core.finish(call);
    }

    /// Connection `c` is gone: every request of its on `call` too.
    fn detachConn(core: *Core, call: *Call, c: *Conn) void {
        if (!core.callAlive(call)) return;
        var i: usize = 0;
        while (i < call.requesters.items.len) {
            if (call.requesters.items[i].conn == c) _ = call.requesters.swapRemove(i) else i += 1;
        }
        if (call.requesters.items.len == 0) core.finish(call);
    }
};

fn removePtr(comptime T: type, list: *std.ArrayList(T), item: T) void {
    for (list.items, 0..) |x, i| if (x == item) {
        _ = list.orderedRemove(i);
        return;
    };
}
