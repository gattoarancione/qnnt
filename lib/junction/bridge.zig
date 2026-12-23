//! A junction's link to its parent junction (proposals/junction.md, phase 5): junctions in
//! a tree.
//!
//! The link is an ordinary party at both ends. At the parent it is the child junction,
//! authenticated by the child's own key, so the parent's key file says what the child may
//! publish, subscribe, serve and so on. In the child it is an internal connection under
//! the parent's public key, so the child's key file says what the parent may bring in.
//! Between the two, `Bridge` passes each side's names to the other as its own:
//!
//!   * a topic matched on one side is published on the other; `want` and `quiet` go back,
//!     data comes forward;
//!   * a procedure offered on one side is served on the other; each call becomes a
//!     request on the first, `first` mode, and its first reply the answer;
//!   * a receiver offered on one side is a receiver on the other, with the same contract;
//!     each transmitter attached there becomes a transmitter on the first side, credit
//!     coming back the way the messages went.
//!
//! No loops: a junction never sends a party its own names, so nothing the bridge declares
//! on a side comes back to it from that side. That holds on a link, and so in a tree; a
//! cycle of junctions would pass names around it, which is why a junction has one parent.
//!
//! Both sides are frame streams, `side` 0 the child's core and 1 the parent. Sans-I/O, as
//! the core is: `feed` hands it bytes from a side, `output` and `consumed` give what to
//! write to it. `Session` is the Noise initiator for the parent's side.

const std = @import("std");
const proto = @import("../proto/junction.zig");
const noise = @import("../proto/noise.zig");

pub const down: u1 = 0;
pub const up: u1 = 1;

fn other(side: u1) u1 {
    return side ^ 1;
}

const TopicRelay = struct { src: u1, m: u32, p: u32, refused: bool = false };
const ProcRelay = struct { src: u1, name: []u8, q: u32 };
const CallRelay = struct {
    /// Where the call came from (`call` on `c`), and where it went (`req` on `r`).
    dst: u1,
    c: u32,
    r: u32 = 0,
    name: []const u8,
    expect_reply: bool = false,
    replied: bool = false,
};
const RxRelay = struct { src: u1, name: []u8, contract: proto.Contract, schema: []u8, x: u32, attaches: std.ArrayList(*AttachRelay) = .empty };
const AttachRelay = struct {
    rx: *RxRelay,
    /// The transmitter's side, where it arrives on `a`; the receiver's, where it goes on `t`.
    a: u32,
    t: u32,
    /// Credit the receiver's side granted for `t`, not yet used.
    credit: u64 = 0,
    /// What arrived on `a` with no credit for it yet: at most the window the transmitter's
    /// side was given.
    queue: std.ArrayList([]u8) = .empty,
    /// Forwarded and not yet granted back to the transmitter's side.
    unreported: u64 = 0,
};

const Ref = union(enum) {
    sub_watch,
    procs_watch,
    rx_watch,
    /// On `src`: data for a topic.
    match: *TopicRelay,
    /// On the other side: the topic's publication.
    publish: *TopicRelay,
    serve: *ProcRelay,
    call: *CallRelay,
    req: *CallRelay,
    rx: *RxRelay,
    attach: *AttachRelay,
    tx: *AttachRelay,
};

const Side = struct {
    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    in: std.ArrayList(u8) = .empty,
    chans: std.AutoHashMap(u32, Ref),
    next_ch: u32 = 1,
    /// The largest message this side takes.
    max_frame: u32 = proto.min_max_frame,
    /// Names offered by this side, by name: what `withdraw` takes back.
    procs: std.StringHashMap(*ProcRelay),
    rxs: std.StringHashMap(*RxRelay),
};

pub const Bridge = struct {
    gpa: std.mem.Allocator,
    sides: [2]Side,
    timeout_ms: u32 = 5000,
    /// Messages larger than the side they were going to takes, dropped.
    oversized: u64 = 0,
    broken: bool = false,

    pub fn init(gpa: std.mem.Allocator, max_frame_down: u32, max_frame_up: u32) Bridge {
        var b: Bridge = .{ .gpa = gpa, .sides = undefined };
        for (&b.sides, [2]u32{ max_frame_down, max_frame_up }) |*s, mf| s.* = .{ .chans = .init(gpa), .max_frame = mf, .procs = .init(gpa), .rxs = .init(gpa) };
        return b;
    }

    pub fn deinit(b: *Bridge) void {
        var seen: std.AutoHashMap(usize, void) = .init(b.gpa);
        defer seen.deinit();
        for (&b.sides) |*s| {
            var it = s.chans.valueIterator();
            while (it.next()) |ref| {
                const ptr: usize = switch (ref.*) {
                    .sub_watch, .procs_watch, .rx_watch => continue,
                    inline else => |p| @intFromPtr(p),
                };
                if ((seen.getOrPut(ptr) catch continue).found_existing) continue;
                switch (ref.*) {
                    .match, .publish => |t| b.gpa.destroy(t),
                    .call, .req => |c| b.gpa.destroy(c),
                    .attach, .tx => |a| b.freeAttach(a),
                    .serve, .rx => {}, // freed below, by name
                    else => {},
                }
            }
        }
        for (&b.sides) |*s| {
            var pi = s.procs.valueIterator();
            while (pi.next()) |p| {
                b.gpa.free(p.*.name);
                b.gpa.destroy(p.*);
            }
            var ri = s.rxs.valueIterator();
            while (ri.next()) |r| b.freeRx(r.*);
            s.chans.deinit();
            s.procs.deinit();
            s.rxs.deinit();
            s.out.deinit(b.gpa);
            s.in.deinit(b.gpa);
        }
    }

    fn freeAttach(b: *Bridge, a: *AttachRelay) void {
        for (a.queue.items) |m| b.gpa.free(m);
        a.queue.deinit(b.gpa);
        b.gpa.destroy(a);
    }

    fn freeRx(b: *Bridge, r: *RxRelay) void {
        r.attaches.deinit(b.gpa);
        b.gpa.free(r.schema);
        b.gpa.free(r.name);
        b.gpa.destroy(r);
    }

    /// Ask each side for everything its rules let it give the other.
    pub fn start(b: *Bridge) void {
        for (0..2) |i| {
            const side: u1 = @intCast(i);
            b.declare(side, .sub_watch, .{ .sub = .{ .ch = 0, .glob = "*", .lazy = true } });
            b.declare(side, .procs_watch, .{ .procs = .{ .ch = 0, .glob = "*" } });
            b.declare(side, .rx_watch, .{ .receivers = .{ .ch = 0, .glob = "*" } });
        }
    }

    fn newChannel(s: *Side) u32 {
        while (true) {
            const ch = s.next_ch;
            s.next_ch = (s.next_ch + 1) & ~proto.junction_channel_bit;
            if (s.next_ch == 0) s.next_ch = 1;
            if (!s.chans.contains(ch)) return ch;
        }
    }

    /// Send a declaration on a fresh channel of `side`, remembered as `ref`.
    fn declare(b: *Bridge, side: u1, ref: Ref, decl: proto.Line) void {
        const s = &b.sides[side];
        const ch = newChannel(s);
        var l = decl;
        switch (l) {
            inline .sub, .procs, .receivers, .@"pub", .serve, .rx, .tx, .req => |*d| d.ch = ch,
            else => unreachable,
        }
        switch (ref) {
            .publish => |t| t.p = ch,
            .serve => |p| p.q = ch,
            .rx => |r| r.x = ch,
            .tx => |a| a.t = ch,
            .req => |c| c.r = ch,
            else => {},
        }
        s.chans.put(ch, ref) catch {
            b.broken = true;
            return;
        };
        b.line(side, l);
    }

    fn line(b: *Bridge, side: u1, l: proto.Line) void {
        var buf: [proto.header_len + 600]u8 = undefined;
        const bytes = proto.encodeLine(&buf, l) orelse return;
        b.sides[side].out.appendSlice(b.gpa, bytes) catch {
            b.broken = true;
        };
    }

    fn data(b: *Bridge, side: u1, ch: u32, payload: []const u8) void {
        const s = &b.sides[side];
        if (payload.len > s.max_frame) {
            b.oversized += 1;
            return;
        }
        const h = proto.header(.data, ch, payload.len);
        s.out.ensureUnusedCapacity(b.gpa, h.len + payload.len) catch {
            b.broken = true;
            return;
        };
        s.out.appendSliceAssumeCapacity(&h);
        s.out.appendSliceAssumeCapacity(payload);
    }

    /// What to write to `side` now; `consumed` after writing some of it.
    pub fn output(b: *Bridge, side: u1) []const u8 {
        const s = &b.sides[side];
        return s.out.items[s.out_start..];
    }

    pub fn consumed(b: *Bridge, side: u1, n: usize) void {
        const s = &b.sides[side];
        s.out_start += n;
        if (s.out_start == s.out.items.len) {
            s.out.clearRetainingCapacity();
            s.out_start = 0;
        }
    }

    /// Frame-stream bytes from `side`.
    pub fn feed(b: *Bridge, side: u1, bytes: []const u8) void {
        const s = &b.sides[side];
        s.in.appendSlice(b.gpa, bytes) catch {
            b.broken = true;
            return;
        };
        var off: usize = 0;
        while (!b.broken) {
            // Frames from a junction are at most what this side was told to expect, and a
            // line is small; the far side's limit bounds the data it may send.
            const f = (proto.decode(s.in.items[off..], @max(s.max_frame, proto.min_max_frame)) catch {
                b.broken = true;
                break;
            }) orelse break;
            off += f.size;
            b.frame(side, f);
        }
        const rest = s.in.items.len - off;
        std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[off..]);
        s.in.shrinkRetainingCapacity(rest);
    }

    /// One frame from `side`, as a session would hand it over.
    pub fn frame(b: *Bridge, side: u1, f: proto.Frame) void {
        switch (f.type) {
            .line => if (proto.Line.parse(f.payload)) |l| b.onLine(side, l),
            .data => b.onData(side, f.channel, f.payload),
            _ => {},
        }
    }

    fn onData(b: *Bridge, side: u1, ch: u32, payload: []const u8) void {
        const ref = b.sides[side].chans.get(ch) orelse return;
        switch (ref) {
            .match => |t| if (!t.refused) b.data(other(side), t.p, payload),
            // A call's payload: the request on the side that serves it.
            .call => |c| if (c.r == 0) {
                b.declare(other(side), .{ .req = c }, .{ .req = .{ .ch = 0, .target = c.name, .mode = .first, .timeout_ms = b.timeout_ms } });
                b.data(other(side), c.r, payload);
            },
            .req => |c| if (c.expect_reply and !c.replied) {
                c.replied = true;
                b.data(c.dst, c.c, payload);
            },
            .attach => |a| b.transmit(a, payload),
            else => {},
        }
    }

    fn onLine(b: *Bridge, side: u1, l: proto.Line) void {
        const s = &b.sides[side];
        switch (l) {
            .match => |m| {
                const t = b.gpa.create(TopicRelay) catch return;
                t.* = .{ .src = side, .m = m.ch, .p = 0 };
                s.chans.put(m.ch, .{ .match = t }) catch return b.gpa.destroy(t);
                b.declare(other(side), .{ .publish = t }, .{ .@"pub" = .{ .ch = 0, .topic = m.topic, .framing = m.framing, .policy = m.policy } });
            },
            .want, .quiet => |ch| if (s.chans.get(ch)) |ref| if (ref == .publish) {
                const t = ref.publish;
                b.line(t.src, if (l == .want) .{ .want = t.m } else .{ .quiet = t.m });
            },
            .offer => |o| if (o.contract) |terms| b.offerRx(side, o.procedure, terms) else b.offerProc(side, o.procedure, o.share),
            .withdraw => |o| b.withdraw(side, o.ch, o.procedure),
            .call => |c| if (s.chans.get(c.serve_ch)) |ref| if (ref == .serve) {
                const call = b.gpa.create(CallRelay) catch return b.line(side, .{ .close = .{ .ch = c.call_ch, .reason = "failed" } });
                call.* = .{ .dst = side, .c = c.call_ch, .name = ref.serve.name };
                s.chans.put(c.call_ch, .{ .call = call }) catch b.gpa.destroy(call);
            },
            .from => |f| if (s.chans.get(f.ch)) |ref| if (ref == .req) {
                ref.req.expect_reply = true;
            },
            .end => |e| if (s.chans.get(e.ch)) |ref| if (ref == .req) {
                const c = ref.req;
                if (!c.replied) b.line(c.dst, .{ .close = .{ .ch = c.c, .reason = "no_answer" } });
                b.endCall(c);
            },
            .attach => |a| if (s.chans.get(a.rx_ch)) |ref| if (ref == .rx) {
                const rx = ref.rx;
                const ar = b.gpa.create(AttachRelay) catch return;
                ar.* = .{ .rx = rx, .a = a.ch, .t = 0 };
                rx.attaches.append(b.gpa, ar) catch return b.freeAttach(ar);
                s.chans.put(a.ch, .{ .attach = ar }) catch {};
                b.declare(rx.src, .{ .tx = ar }, .{ .tx = .{ .ch = 0, .name = rx.name, .priority = a.priority, .schema = rx.contract.schema } });
            },
            .grant => |g| if (s.chans.get(g.ch)) |ref| if (ref == .tx) {
                ref.tx.credit += g.n;
                b.flush(ref.tx);
            },
            .beat => |ch| if (s.chans.get(ch)) |ref| if (ref == .attach) b.line(ref.attach.rx.src, .{ .beat = ref.attach.t }),
            .close => |c| b.closed(side, c.ch, c.reason),
            .ping => b.line(side, .{ .pong = .{} }),
            else => {}, // ok, pong, skipped: each junction reports its own
        }
    }

    fn offerProc(b: *Bridge, side: u1, name: []const u8, share: bool) void {
        const s = &b.sides[side];
        if (s.procs.contains(name)) return;
        const p = b.gpa.create(ProcRelay) catch return;
        p.* = .{ .src = side, .name = b.gpa.dupe(u8, name) catch return b.gpa.destroy(p), .q = 0 };
        s.procs.put(p.name, p) catch {
            b.gpa.free(p.name);
            return b.gpa.destroy(p);
        };
        b.declare(other(side), .{ .serve = p }, .{ .serve = .{ .ch = 0, .procedure = p.name, .share = share } });
    }

    fn offerRx(b: *Bridge, side: u1, name: []const u8, terms: proto.Contract) void {
        const s = &b.sides[side];
        if (s.rxs.contains(name)) return;
        const r = b.gpa.create(RxRelay) catch return;
        r.* = .{ .src = side, .name = b.gpa.dupe(u8, name) catch return b.gpa.destroy(r), .contract = terms, .schema = &.{}, .x = 0 };
        r.schema = b.gpa.dupe(u8, terms.schema) catch {
            b.gpa.free(r.name);
            return b.gpa.destroy(r);
        };
        r.contract.schema = r.schema;
        s.rxs.put(r.name, r) catch return b.freeRx(r);
        b.declare(other(side), .{ .rx = r }, .{ .rx = .{ .ch = 0, .name = r.name, .contract = r.contract } });
    }

    fn withdraw(b: *Bridge, side: u1, watch_ch: u32, name: []const u8) void {
        const s = &b.sides[side];
        const kind = s.chans.get(watch_ch) orelse return;
        if (kind == .procs_watch) {
            const kv = s.procs.fetchRemove(name) orelse return;
            const p = kv.value;
            const o = &b.sides[other(side)];
            _ = o.chans.remove(p.q);
            b.line(other(side), .{ .close = .{ .ch = p.q } });
            b.gpa.free(p.name);
            b.gpa.destroy(p);
        } else if (kind == .rx_watch) {
            const kv = s.rxs.fetchRemove(name) orelse return;
            b.dropRx(kv.value, true);
        }
    }

    /// The receiver is gone from its side: its stand-in goes from the other, and each
    /// transmitter declared for it on its own side with it.
    fn dropRx(b: *Bridge, r: *RxRelay, close_stand_in: bool) void {
        const o = other(r.src);
        for (r.attaches.items) |a| {
            _ = b.sides[o].chans.remove(a.a);
            _ = b.sides[r.src].chans.remove(a.t);
            b.line(r.src, .{ .close = .{ .ch = a.t } });
            b.freeAttach(a);
        }
        r.attaches.clearRetainingCapacity();
        _ = b.sides[o].chans.remove(r.x);
        if (close_stand_in) b.line(o, .{ .close = .{ .ch = r.x } });
        b.freeRx(r);
    }

    fn endCall(b: *Bridge, c: *CallRelay) void {
        _ = b.sides[c.dst].chans.remove(c.c);
        if (c.r != 0) _ = b.sides[other(c.dst)].chans.remove(c.r);
        b.gpa.destroy(c);
    }

    /// A message from the transmitter's side for the receiver's: on against the credit
    /// the receiver's side gave, or kept until it does.
    fn transmit(b: *Bridge, a: *AttachRelay, payload: []const u8) void {
        if (a.credit != 0 and a.queue.items.len == 0 and a.t != 0) {
            b.data(a.rx.src, a.t, payload);
            a.credit -= 1;
            a.unreported += 1;
            return b.report(a, false);
        }
        const copy = b.gpa.dupe(u8, payload) catch return;
        a.queue.append(b.gpa, copy) catch b.gpa.free(copy);
    }

    fn flush(b: *Bridge, a: *AttachRelay) void {
        var n: usize = 0;
        while (a.credit != 0 and n < a.queue.items.len) : (n += 1) {
            b.data(a.rx.src, a.t, a.queue.items[n]);
            b.gpa.free(a.queue.items[n]);
            a.credit -= 1;
            a.unreported += 1;
        }
        const rest = a.queue.items.len - n;
        std.mem.copyForwards([]u8, a.queue.items[0..rest], a.queue.items[n..]);
        a.queue.shrinkRetainingCapacity(rest);
        b.report(a, a.queue.items.len == 0);
    }

    /// Credit back to the transmitter's side for what was passed on, half a window at a
    /// time, or all of it when nothing is waiting.
    fn report(b: *Bridge, a: *AttachRelay, idle: bool) void {
        if (a.unreported == 0) return;
        if (!idle and a.unreported < @max(1, a.rx.contract.credit / 2)) return;
        b.line(other(a.rx.src), .{ .grant = .{ .ch = a.a, .n = a.unreported } });
        a.unreported = 0;
    }

    fn closed(b: *Bridge, side: u1, ch: u32, reason: []const u8) void {
        const s = &b.sides[side];
        const ref = s.chans.get(ch) orelse return;
        switch (ref) {
            .sub_watch, .procs_watch, .rx_watch => {}, // refused by the rules: nothing comes on it
            // The topic is gone there (or restarts, `slow`, with a new match to follow).
            .match => |t| {
                _ = s.chans.remove(ch);
                _ = b.sides[other(side)].chans.remove(t.p);
                if (!t.refused) b.line(other(side), .{ .close = .{ .ch = t.p } });
                b.gpa.destroy(t);
            },
            // Refused there (denied, conflict): no data is wanted for it any more.
            .publish => |t| {
                t.refused = true;
                b.line(t.src, .{ .quiet = t.m });
            },
            .serve => {}, // refused there; calls will not come
            .call => |c| {
                if (c.r != 0) b.line(other(side), .{ .close = .{ .ch = c.r } });
                b.endCall(c);
            },
            .req => {},
            .rx => |r| {
                // Refused there (contract, denied): nobody there can transmit to it.
                _ = s.chans.remove(ch);
                _ = b.sides[r.src].rxs.remove(r.name);
                b.dropRx(r, false);
            },
            // The transmitter is gone on its side, or lost the input there.
            .attach => |a| {
                b.line(a.rx.src, .{ .close = .{ .ch = a.t, .reason = reason } });
                b.unattach(a);
            },
            // Refused or ended on the receiver's side: its answer goes back as is, so an
            // exclusive input's busy, preempted and expired reach the transmitter.
            .tx => |a| {
                b.line(other(a.rx.src), .{ .close = .{ .ch = a.a, .reason = reason } });
                b.unattach(a);
            },
        }
    }

    fn unattach(b: *Bridge, a: *AttachRelay) void {
        _ = b.sides[other(a.rx.src)].chans.remove(a.a);
        _ = b.sides[a.rx.src].chans.remove(a.t);
        for (a.rx.attaches.items, 0..) |x, i| if (x == a) {
            _ = a.rx.attaches.swapRemove(i);
            break;
        };
        b.freeAttach(a);
    }
};

// ---------------------------------------------------------------- the parent's side

/// The initiator's side of a link to a junction: Noise_XX, the `jct-auth`, then records.
/// Sans-I/O: `receive` takes bytes read, `pending` and `sent` what to write.
pub const Session = struct {
    gpa: std.mem.Allocator,
    state: enum { await_msg2, await_ok, up } = .await_msg2,
    hs: noise.Handshake,
    transport: noise.Transport = .{ .send = .{}, .recv = .{} },
    junction_key: [noise.key_len]u8,
    node: []const u8,
    max_frame: u32,
    /// The junction's, from its `jct-ok`.
    peer_max_frame: u32 = proto.min_max_frame,
    raw: std.ArrayList(u8) = .empty,
    plain: std.ArrayList(u8) = .empty,
    wire: std.ArrayList(u8) = .empty,
    wire_start: usize = 0,

    pub const Error = error{ WrongJunction, Malformed, OutOfMemory, Refused };

    /// `ephemeral` must come from a CSPRNG.
    pub fn begin(gpa: std.mem.Allocator, me: noise.KeyPair, ephemeral: [32]u8, junction_key: [noise.key_len]u8, node: []const u8, max_frame: u32) !Session {
        var s: Session = .{
            .gpa = gpa,
            .hs = .init(.initiator, proto.prologue, me, try noise.KeyPair.fromSecret(ephemeral)),
            .junction_key = junction_key,
            .node = node,
            .max_frame = max_frame,
        };
        var buf: [128]u8 = undefined;
        const m1 = try s.hs.writeMessage("", &buf);
        try s.wire.appendSlice(gpa, &proto.recordHeader(m1.len));
        try s.wire.appendSlice(gpa, m1);
        return s;
    }

    pub fn deinit(s: *Session) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&s.hs));
        s.raw.deinit(s.gpa);
        s.plain.deinit(s.gpa);
        s.wire.deinit(s.gpa);
    }

    pub fn pending(s: *const Session) []const u8 {
        return s.wire.items[s.wire_start..];
    }

    pub fn sent(s: *Session, n: usize) void {
        s.wire_start += n;
        if (s.wire_start == s.wire.items.len) {
            s.wire.clearRetainingCapacity();
            s.wire_start = 0;
        }
    }

    /// Frame-stream bytes to the junction, sealed into records.
    pub fn send(s: *Session, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, proto.max_record_plain);
            const at = s.wire.items.len;
            try s.wire.resize(s.gpa, at + proto.record_header + n + noise.tag_len);
            s.wire.items[at..][0..proto.record_header].* = proto.recordHeader(n + noise.tag_len);
            _ = s.transport.send.encrypt("", rest[0..n], s.wire.items[at + proto.record_header ..]) catch return error.Malformed;
            rest = rest[n..];
        }
    }

    /// Bytes read from the junction. Frame-stream bytes after `jct-ok` go to
    /// `sink.feed(bytes)`; true once that line has come.
    pub fn receive(s: *Session, bytes: []const u8, sink: anytype) Error!void {
        try s.raw.appendSlice(s.gpa, bytes);
        var off: usize = 0;
        defer {
            const rest = s.raw.items.len - off;
            std.mem.copyForwards(u8, s.raw.items[0..rest], s.raw.items[off..]);
            s.raw.shrinkRetainingCapacity(rest);
        }
        while (true) {
            const cap = if (s.state == .await_msg2) proto.preauth_max_record else proto.max_record;
            const rec = (proto.decodeRecord(s.raw.items[off..], cap) catch return error.Malformed) orelse return;
            off += rec.size;
            switch (s.state) {
                .await_msg2 => {
                    var payload: [proto.preauth_max_record]u8 = undefined;
                    _ = s.hs.readMessage(rec.body, &payload) catch return error.Malformed;
                    // Before saying who this is: an impostor learns nothing.
                    if (!std.crypto.timing_safe.eql([noise.key_len]u8, s.hs.remoteStatic().?, s.junction_key)) return error.WrongJunction;
                    var auth_buf: [160]u8 = undefined;
                    var w: std.Io.Writer = .fixed(&auth_buf);
                    (proto.Line{ .auth = .{ .node = s.node, .max_frame = s.max_frame } }).format(&w) catch return error.Malformed;
                    var msg: [proto.preauth_max_record]u8 = undefined;
                    const m3 = s.hs.writeMessage(w.buffered(), &msg) catch return error.Malformed;
                    try s.wire.appendSlice(s.gpa, &proto.recordHeader(m3.len));
                    try s.wire.appendSlice(s.gpa, m3);
                    s.transport = s.hs.split();
                    s.state = .await_ok;
                },
                .await_ok, .up => {
                    const at = s.plain.items.len;
                    try s.plain.resize(s.gpa, at + rec.body.len);
                    const opened = s.transport.recv.decrypt("", rec.body, s.plain.items[at..]) catch return error.Malformed;
                    s.plain.shrinkRetainingCapacity(at + opened.len);
                    if (s.state == .await_ok) {
                        const f = (proto.decode(s.plain.items, proto.min_max_frame) catch return error.Malformed) orelse continue;
                        const l = (if (f.type == .line) proto.Line.parse(f.payload) else null) orelse return error.Malformed;
                        if (l != .ok) return error.Malformed;
                        s.peer_max_frame = @max(proto.min_max_frame, l.ok.max_frame);
                        s.state = .up;
                        const rest = s.plain.items.len - f.size;
                        std.mem.copyForwards(u8, s.plain.items[0..rest], s.plain.items[f.size..]);
                        s.plain.shrinkRetainingCapacity(rest);
                    }
                    if (s.plain.items.len != 0) {
                        sink.feed(s.plain.items);
                        s.plain.clearRetainingCapacity();
                    }
                },
            }
        }
    }
};
