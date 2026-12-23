//! The junction's core, driven by scripted byte streams: no sockets, no clock but the one
//! the test sets. Each `Party` does the real handshake, then sends lines and data and reads
//! back what the junction wrote to it.

const std = @import("std");
const proto = @import("../proto/junction.zig");
const noise = @import("../proto/noise.zig");
const rules = @import("rules.zig");
const core_mod = @import("core.zig");
const Core = core_mod.Core;
const testing = std.testing;

// Static key pairs from fixed secrets (0x0a.. for site-a, and so on); the file names only
// the public halves, as a real one does.
const junction_secret: [32]u8 = @splat(0x10);

const keys_text =
    \\# id     public key                                                        publish  subscribe     serve   request  transmit receive
    \\site-a   f77ff4b10788bfdca62ca0bb160d427cf5762d85f2b5cad6807ec9c3febbde09  site-a/* *             site-a/* *     arm/*    log/*
    \\site-b   73b2d8b76aa9b53660032bc8f5d8bee3a3ae4e3b3a7fd49ade81f7347a34aa68  site-b/* *             site-b/* *     log/*    arm/*
    \\dash     b307ae8660efaed4d6a65f6640896892ea4a1f0075555c489d1312a2e1677c28  -        site-a/pos    -        */status
    \\open     5855784cb3c8c796d84ac93e8f4a53dab0bb31e80960042cfa87f03a4293b308  *        *             *        *     *        *
;
const pub_a = "f77ff4b10788bfdca62ca0bb160d427cf5762d85f2b5cad6807ec9c3febbde09";
const pub_d = "b307ae8660efaed4d6a65f6640896892ea4a1f0075555c489d1312a2e1677c28";

fn secretOf(key_id: []const u8) [32]u8 {
    const Names = enum { @"site-a", @"site-b", dash, open, stranger };
    return @splat(switch (std.meta.stringToEnum(Names, key_id).?) {
        .@"site-a" => 0x0a,
        .@"site-b" => 0x0b,
        .dash => 0x0d,
        .open => 0x0e,
        .stranger => 0x5e,
    });
}

const Frame = struct { ch: u32, line: ?[]u8, data: ?[]u8 };

const Party = struct {
    core: *Core,
    id: core_mod.ConnId,
    transport: noise.Transport = .{ .send = .{}, .recv = .{} },
    /// Wire bytes from the junction not yet a whole record, and frame bytes not yet a frame.
    raw: std.ArrayList(u8) = .empty,
    plain: std.ArrayList(u8) = .empty,
    /// The last record `takeRecord` returned.
    rec: std.ArrayList(u8) = .empty,
    got: std.ArrayList(Frame) = .empty,
    /// How far `next` has read into `got`.
    read: usize = 0,
    /// What this party announces, and the largest record body the junction sent it.
    max_frame: u32 = 1 << 20,
    max_rec: usize = 0,

    var eph_counter: u8 = 0x40;

    /// The uplink's side of the handshake, as `qnnt-uplink` runs it. Refused: an error.
    fn open(core: *Core, key_id: []const u8, node: []const u8) !Party {
        return openWith(core, key_id, node, 1 << 20);
    }

    fn openWith(core: *Core, key_id: []const u8, node: []const u8, max_frame: u32) !Party {
        var p: Party = .{ .core = core, .id = try core.accept(), .max_frame = max_frame };
        errdefer p.deinit();
        try p.handshake(secretOf(key_id), node);
        p.drain();
        const ok = p.nextLine() orelse return error.Refused;
        try testing.expect(ok == .ok);
        return p;
    }

    /// The three handshake messages; the junction's answer, if any, is left to `drain`.
    fn handshake(p: *Party, secret: [32]u8, node: []const u8) !void {
        eph_counter +%= 1;
        var hs = noise.Handshake.init(.initiator, proto.prologue, try .fromSecret(secret), try .fromSecret(@splat(eph_counter)));
        var buf: [1024]u8 = undefined;
        p.record(try hs.writeMessage("", &buf));
        const m2 = p.takeRecord() orelse return error.NoAnswer;
        var payload: [64]u8 = undefined;
        _ = try hs.readMessage(m2, &payload);
        const junction_pub = (try noise.KeyPair.fromSecret(junction_secret)).public;
        try testing.expectEqualSlices(u8, &junction_pub, &hs.remoteStatic().?);
        var auth_buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&auth_buf);
        try (proto.Line{ .auth = .{ .node = node, .max_frame = p.max_frame } }).format(&w);
        p.record(try hs.writeMessage(w.buffered(), &buf));
        p.transport = hs.split();
    }

    fn deinit(p: *Party) void {
        for (p.got.items) |f| {
            if (f.line) |l| testing.allocator.free(l);
            if (f.data) |d| testing.allocator.free(d);
        }
        p.got.deinit(testing.allocator);
        p.raw.deinit(testing.allocator);
        p.plain.deinit(testing.allocator);
        p.rec.deinit(testing.allocator);
    }

    /// Send one record as it is (a handshake message, or a forged one).
    fn record(p: *Party, body: []const u8) void {
        p.core.receive(p.id, &proto.recordHeader(body.len));
        p.core.receive(p.id, body);
    }

    /// The next whole record the junction wrote, valid until the next call.
    fn takeRecord(p: *Party) ?[]const u8 {
        const out = p.core.pending(p.id);
        p.raw.appendSlice(testing.allocator, out) catch unreachable;
        p.core.sent(p.id, out.len);
        const r = (proto.decodeRecord(p.raw.items, proto.max_record) catch unreachable) orelse return null;
        p.rec.clearRetainingCapacity();
        p.rec.appendSlice(testing.allocator, r.body) catch unreachable;
        p.max_rec = @max(p.max_rec, r.body.len);
        std.mem.copyForwards(u8, p.raw.items, p.raw.items[r.size..]);
        p.raw.shrinkRetainingCapacity(p.raw.items.len - r.size);
        return p.rec.items;
    }

    /// Encrypt frame-stream bytes and hand them to the junction, cut into records.
    fn send(p: *Party, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, proto.max_record_plain);
            const sealed = testing.allocator.alloc(u8, n + noise.tag_len) catch unreachable;
            defer testing.allocator.free(sealed);
            p.record(p.transport.send.encrypt("", rest[0..n], sealed) catch unreachable);
            rest = rest[n..];
        }
    }

    fn line(p: *Party, l: proto.Line) void {
        var buf: [600]u8 = undefined;
        p.send(proto.encodeLine(&buf, l).?);
    }

    fn data(p: *Party, ch: u32, bytes: []const u8) void {
        const frame = testing.allocator.alloc(u8, proto.header_len + bytes.len) catch unreachable;
        defer testing.allocator.free(frame);
        frame[0..proto.header_len].* = proto.header(.data, ch, bytes.len);
        @memcpy(frame[proto.header_len..], bytes);
        p.send(frame);
    }

    /// Read everything the junction has for this party.
    fn drain(p: *Party) void {
        while (p.takeRecord()) |sealed| {
            const at = p.plain.items.len;
            p.plain.resize(testing.allocator, at + sealed.len) catch unreachable;
            const opened = p.transport.recv.decrypt("", sealed, p.plain.items[at..]) catch unreachable;
            p.plain.shrinkRetainingCapacity(at + opened.len);
            var off: usize = 0;
            while ((proto.decode(p.plain.items[off..], 1 << 20) catch unreachable)) |f| {
                const copy = testing.allocator.dupe(u8, f.payload) catch unreachable;
                p.got.append(testing.allocator, if (f.type == .line)
                    .{ .ch = 0, .line = copy, .data = null }
                else
                    .{ .ch = f.channel, .line = null, .data = copy }) catch unreachable;
                off += f.size;
            }
            std.mem.copyForwards(u8, p.plain.items, p.plain.items[off..]);
            p.plain.shrinkRetainingCapacity(p.plain.items.len - off);
        }
    }

    fn next(p: *Party) ?Frame {
        if (p.read == p.got.items.len) return null;
        p.read += 1;
        return p.got.items[p.read - 1];
    }

    fn nextLine(p: *Party) ?proto.Line {
        while (p.next()) |f| if (f.line) |l| return proto.Line.parse(l);
        return null;
    }

    /// The next line that is not a ping.
    fn expectLine(p: *Party) !proto.Line {
        while (p.nextLine()) |l| if (l != .ping) return l;
        return error.NoLine;
    }

    fn count(p: *Party, comptime tag: std.meta.Tag(proto.Line)) usize {
        var n: usize = 0;
        for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == tag) {
            n += 1;
        };
        return n;
    }

    fn dataOn(p: *Party, ch: u32) usize {
        var n: usize = 0;
        for (p.got.items) |f| if (f.data != null and f.ch == ch) {
            n += 1;
        };
        return n;
    }

    fn skippedOn(p: *Party, ch: u32) u64 {
        var n: u64 = 0;
        for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .skipped and pl.skipped.ch == ch) {
            n += pl.skipped.n;
        };
        return n;
    }

    /// The last `end` for request channel `ch`.
    fn endOf(p: *Party, ch: u32) ?proto.End {
        var e: ?proto.End = null;
        for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .end and pl.end.ch == ch) {
            e = pl.end;
        };
        return e;
    }

    /// The last line of this kind the junction sent, if any.
    fn last(p: *Party, comptime tag: std.meta.Tag(proto.Line)) ?@FieldType(proto.Line, @tagName(tag)) {
        var found: ?@FieldType(proto.Line, @tagName(tag)) = null;
        for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == tag) {
            found = @field(pl, @tagName(tag));
        };
        return found;
    }

    /// Credit granted on `ch`, all told.
    fn grantsOn(p: *Party, ch: u32) u64 {
        var n: u64 = 0;
        for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .grant and pl.grant.ch == ch) {
            n += pl.grant.n;
        };
        return n;
    }

    /// The reason of the last `close` on `ch`, or null.
    fn closedWith(p: *Party, ch: u32) ?[]const u8 {
        var r: ?[]const u8 = null;
        for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .close and pl.close.ch == ch) {
            r = pl.close.reason;
        };
        return r;
    }

    /// The data on `ch`, in order, joined with `,`.
    fn dataText(p: *Party, ch: u32, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for (p.got.items) |f| if (f.data) |d| if (f.ch == ch) {
            if (w.end != 0) w.writeByte(',') catch {};
            w.writeAll(d) catch {};
        };
        return w.buffered();
    }

    /// The channel of the match for `topic`.
    fn matchOf(p: *Party, topic: []const u8) ?u32 {
        var ch: ?u32 = null;
        for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .match and std.mem.eql(u8, pl.match.topic, topic)) {
            ch = pl.match.ch;
        };
        return ch;
    }
};

var prng = std.Random.DefaultPrng.init(7);

fn newCore(opts: core_mod.Options) !Core {
    var bad: usize = 0;
    const table = try rules.parse(testing.allocator, keys_text, &bad);
    var c = Core.init(testing.allocator, opts, table, try .fromSecret(junction_secret), prng.random());
    c.now_us = 1_000_000;
    return c;
}

const node_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const node_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const node_d = "dddddddddddddddddddddddddddddddd";

test "the handshake proves both sides; an unknown key, old bytes or a replay get silence" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    try testing.expectEqualStrings("site-a", core.conns.get(a.id).?.keyId());

    // A key the file does not list: the handshake itself completes (Noise cannot tell
    // before the third message), and then nothing -- no jct-ok, closed after the delay.
    var u: Party = .{ .core = &core, .id = try core.accept() };
    defer u.deinit();
    try u.handshake(secretOf("stranger"), node_d);
    u.drain();
    try testing.expectEqual(@as(usize, 0), u.got.items.len);
    try testing.expect(!core.shouldDrop(u.id));
    core.now_us += core.opts.auth_fail_delay_us;
    try testing.expect(core.shouldDrop(u.id));
    core.disconnected(u.id);

    // A phase-1 uplink's first frame: not a record, refused the same way.
    const old = try core.accept();
    var buf: [128]u8 = undefined;
    core.receive(old, proto.encodeLine(&buf, .{ .ping = {} }).?);
    try testing.expectEqual(@as(usize, 0), core.pending(old).len);
    try testing.expect(core.conns.get(old).?.state == .failed);

    // A recorded third message, replayed into a new connection: its ephemeral is
    // different, so the replay fails to decrypt.
    var r: Party = .{ .core = &core, .id = try core.accept() };
    defer r.deinit();
    {
        var hs = noise.Handshake.init(.initiator, proto.prologue, try .fromSecret(secretOf("site-a")), try .fromSecret(@splat(0x77)));
        var m: [1024]u8 = undefined;
        var rec: [1024]u8 = undefined;
        r.record(try hs.writeMessage("", &m));
        _ = r.takeRecord().?;
        // The real third message went to another connection, whose answer was different.
        var other: Party = .{ .core = &core, .id = try core.accept() };
        defer other.deinit();
        var hs2 = noise.Handshake.init(.initiator, proto.prologue, try .fromSecret(secretOf("site-a")), try .fromSecret(@splat(0x78)));
        other.record(try hs2.writeMessage("", &m));
        var pl: [64]u8 = undefined;
        _ = try hs2.readMessage(other.takeRecord().?, &pl);
        const m3 = try hs2.writeMessage("jct-auth node=x max_frame=4096", &rec);
        r.record(m3);
        try testing.expect(core.conns.get(r.id).?.state == .failed);
    }

    // After the handshake, one flipped bit in a record drops the connection at once.
    var t = try Party.open(&core, "site-b", node_b);
    defer t.deinit();
    var frame_buf: [128]u8 = undefined;
    const ping = proto.encodeLine(&frame_buf, .ping).?;
    var sealed: [256]u8 = undefined;
    const rec = try t.transport.send.encrypt("", ping, &sealed);
    rec[3] ^= 0x20;
    t.record(rec);
    try testing.expect(core.shouldDrop(t.id));

    // Before authenticating, a record above 1024 bytes is refused, not buffered.
    const big = try core.accept();
    core.receive(big, &proto.recordHeader(2000));
    try testing.expect(core.conns.get(big).?.state == .failed);

    // Silent before authenticating: dropped at the handshake timeout.
    const s = try core.accept();
    core.now_us += core.opts.handshake_timeout_us;
    core.tick();
    try testing.expect(core.shouldDrop(s));
    try testing.expectEqual(@as(u64, 4), core.stats.auth_failures);
}

test "one copy in, every subscriber out; globs match as topics.zig does; nobody hears itself" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();
    var o = try Party.open(&core, "open", node_d);
    defer o.deinit();

    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-a/imu" } });
    a.line(.{ .@"pub" = .{ .ch = 2, .topic = "site-a/gps/fix", .framing = .lines } });
    // A subscribes to its own namespace too: it must never be matched to its own topics.
    a.line(.{ .sub = .{ .ch = 3, .glob = "site-a/*" } });
    b.line(.{ .sub = .{ .ch = 1, .glob = "site-a/*" } }); // `*` crosses `/`
    o.line(.{ .sub = .{ .ch = 1, .glob = "site-a/imu" } });
    a.drain();
    b.drain();
    o.drain();
    try testing.expect(b.matchOf("site-a/imu") != null);
    try testing.expect(b.matchOf("site-a/gps/fix") != null);
    try testing.expect(o.matchOf("site-a/imu") != null);
    try testing.expect(o.matchOf("site-a/gps/fix") == null);
    try testing.expect(a.matchOf("site-a/imu") == null);

    for (0..100) |i| {
        var buf: [16]u8 = undefined;
        a.data(1, std.fmt.bufPrint(&buf, "imu {d}", .{i}) catch unreachable);
        a.data(2, "fix\n");
    }
    b.drain();
    o.drain();
    try testing.expectEqual(@as(usize, 100), b.dataOn(b.matchOf("site-a/imu").?));
    try testing.expectEqual(@as(usize, 100), b.dataOn(b.matchOf("site-a/gps/fix").?));
    try testing.expectEqual(@as(usize, 100), o.dataOn(o.matchOf("site-a/imu").?));
    // In order.
    var want: usize = 0;
    for (b.got.items) |f| if (f.data != null and f.ch == b.matchOf("site-a/imu").?) {
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(std.fmt.bufPrint(&buf, "imu {d}", .{want}) catch unreachable, f.data.?);
        want += 1;
    };
    try testing.expectEqual(@as(u64, 200), core.stats.messages_in);
    try testing.expectEqual(@as(u64, 300), core.stats.messages_out);
}

test "want and quiet follow interest exactly, lazy subscriptions included" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();

    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-a/imu" } });
    a.drain();
    try testing.expectEqual(@as(usize, 0), a.count(.want)); // nobody yet

    // A lazy match carries nothing until its subscriber says want.
    b.line(.{ .sub = .{ .ch = 1, .glob = "site-a/*", .lazy = true } });
    b.drain();
    a.drain();
    try testing.expectEqual(@as(usize, 0), a.count(.want));
    const ch = b.matchOf("site-a/imu").?;
    a.data(1, "lost: nobody wanted it");
    b.line(.{ .want = ch });
    a.drain();
    try testing.expectEqual(@as(usize, 1), a.count(.want));
    a.data(1, "one");
    b.drain();
    try testing.expectEqual(@as(usize, 1), b.dataOn(ch)); // nothing replayed from before
    b.line(.{ .quiet = ch });
    a.drain();
    try testing.expectEqual(@as(usize, 1), a.count(.quiet));
    a.data(1, "two");
    b.drain();
    try testing.expectEqual(@as(usize, 1), b.dataOn(ch));

    // An eager subscription wants at once; closing it is quiet again.
    var o = try Party.open(&core, "open", node_d);
    defer o.deinit();
    o.line(.{ .sub = .{ .ch = 5, .glob = "*" } });
    a.drain();
    try testing.expectEqual(@as(usize, 2), a.count(.want));
    o.line(.{ .close = .{ .ch = 5 } });
    a.drain();
    try testing.expectEqual(@as(usize, 2), a.count(.quiet));
}

/// A publisher, a reader that keeps up and one that does not read at all until the end,
/// on a ring of 16 messages.
fn slowReader(policy: proto.Policy) !void {
    var core = try newCore(.{ .ring_messages = 16, .out_high_water = 600 });
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var fast = try Party.open(&core, "site-b", node_b);
    defer fast.deinit();
    var slow = try Party.open(&core, "open", node_d);
    defer slow.deinit();
    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-a/imu", .policy = policy } });
    fast.line(.{ .sub = .{ .ch = 1, .glob = "site-a/imu" } });
    slow.line(.{ .sub = .{ .ch = 1, .glob = "site-a/imu" } });
    fast.drain();
    slow.drain();
    const slow_first = slow.matchOf("site-a/imu").?;
    // The slow one's buffer fills once, to its high water, and then it reads nothing.
    _ = core.pending(slow.id);
    const n = 1000;
    for (0..n) |i| {
        var buf: [64]u8 = undefined;
        a.data(1, std.fmt.bufPrint(&buf, "{d:0>50}", .{i}) catch unreachable);
        fast.drain();
    }
    // The publisher was never held up, and the fast reader missed nothing, in order.
    const fch = fast.matchOf("site-a/imu").?;
    try testing.expectEqual(@as(usize, n), fast.dataOn(fch));
    try testing.expectEqual(@as(u64, 0), fast.skippedOn(fch));
    // The ring stayed within its bound throughout.
    try testing.expect(core.topics.get("site-a/imu").?.count() <= 16);
    slow.drain();
    switch (policy) {
        .latest => {
            // Whole messages skipped, and the count is exactly the gap.
            const got = slow.dataOn(slow_first);
            const skipped = slow.skippedOn(slow_first);
            try testing.expect(skipped > 0);
            try testing.expectEqual(@as(u64, n), got + skipped);
            try testing.expectEqual(@as(usize, 0), slow.count(.close));
        },
        .strict => {
            // Closed, told why, and matched again from now.
            var closes: usize = 0;
            for (slow.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .close) {
                try testing.expectEqualStrings("slow", pl.close.reason);
                closes += 1;
            };
            try testing.expect(closes >= 1);
            try testing.expect(slow.matchOf("site-a/imu").? != slow_first);
            try testing.expectEqual(@as(u64, 0), slow.skippedOn(slow_first));
            try testing.expectEqual(@as(usize, 0), fast.count(.close));
        },
    }
}

test "latest: a reader that falls behind skips whole messages, counted exactly, and holds up nobody" {
    try slowReader(.latest);
}

test "strict: only the slow reader is closed, told so, and restarted from now" {
    try slowReader(.strict);
}

test "a second publisher of a topic is refused; the first keeps it" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "open", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "open", node_b);
    defer b.deinit();
    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "x/y" } });
    b.line(.{ .@"pub" = .{ .ch = 1, .topic = "x/y" } });
    b.drain();
    const l = try b.expectLine();
    try testing.expectEqualStrings("conflict", l.close.reason);
    try testing.expect(core.topics.get("x/y").?.conn.id == a.id);
    // When the first goes, its subscribers hear `gone`, and the name is free again.
    var s = try Party.open(&core, "open", node_d);
    defer s.deinit();
    s.line(.{ .sub = .{ .ch = 1, .glob = "x/*" } });
    core.disconnected(a.id);
    s.drain();
    try testing.expect(s.count(.close) == 1);
    b.line(.{ .@"pub" = .{ .ch = 2, .topic = "x/y" } });
    s.drain();
    try testing.expectEqual(@as(usize, 2), s.count(.match));
}

fn respond(p: *Party, reply: []const u8) !void {
    p.drain();
    const call = (try p.expectLine()).call;
    _ = p.next(); // the payload
    p.data(call.call_ch, reply);
}

test "gather asks every match and counts answers; first asks one; a silent responder times out" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();
    var d = try Party.open(&core, "dash", node_d);
    defer d.deinit();
    a.line(.{ .serve = .{ .ch = 1, .procedure = "site-a/status" } });
    b.line(.{ .serve = .{ .ch = 1, .procedure = "site-b/status" } });

    d.line(.{ .req = .{ .ch = 1, .target = "*/status", .timeout_ms = 500 } });
    d.data(1, "how are you");
    try respond(&a, "a: fine");
    try respond(&b, "b: fine");
    d.drain();
    try testing.expectEqual(@as(usize, 2), d.dataOn(1));
    try testing.expectEqual(@as(usize, 2), d.count(.from));
    var end: ?proto.End = null;
    for (d.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .end) {
        end = pl.end;
    };
    try testing.expectEqual(@as(u32, 2), end.?.answered);
    try testing.expectEqual(@as(u32, 2), end.?.asked);

    // A silent one: the requester's deadline ends it, with the count, and the responder is
    // told its call is over.
    d.line(.{ .req = .{ .ch = 2, .target = "*/status", .timeout_ms = 500 } });
    d.data(2, "again");
    try respond(&a, "a: fine");
    core.now_us += 500_000;
    core.tick();
    d.drain();
    b.drain();
    var last: proto.End = undefined;
    for (d.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .end) {
        last = pl.end;
    };
    try testing.expectEqual(@as(u32, 2), last.ch);
    try testing.expectEqual(@as(u32, 1), last.answered);
    try testing.expectEqual(@as(u32, 2), last.asked);
    var timeout_close = false;
    for (b.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .close and std.mem.eql(u8, pl.close.reason, "timeout")) {
        timeout_close = true;
    };
    try testing.expect(timeout_close);

    // A plain name is `first`: one responder, one reply. Nobody serving it: an empty end.
    d.line(.{ .req = .{ .ch = 3, .target = "nobody/status" } });
    d.data(3, "?");
    d.drain();
    const empty = d.endOf(3).?;
    try testing.expectEqual(@as(u32, 0), empty.asked);

    // A party asking a glob that also matches what it serves itself is not called back:
    // only the other site is asked.
    a.drain();
    b.drain();
    b.read = b.got.items.len; // past the silent call above, never answered
    const calls_before = a.count(.call);
    a.line(.{ .req = .{ .ch = 4, .target = "*/status", .timeout_ms = 500 } });
    a.data(4, "roll call");
    try respond(&b, "b: here");
    a.drain();
    try testing.expectEqual(calls_before, a.count(.call));
    const own = a.endOf(4).?;
    try testing.expectEqual(@as(u32, 1), own.asked);
    try testing.expectEqual(@as(u32, 1), own.answered);
}

test "identical requests in flight share one call, and a latecomer gets what already came" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();
    a.line(.{ .serve = .{ .ch = 1, .procedure = "site-a/config", .share = true } });
    a.line(.{ .serve = .{ .ch = 2, .procedure = "site-a/next-id" } }); // not shareable

    var reqs: [5]Party = undefined;
    for (&reqs, 0..) |*r, i| {
        r.* = try Party.open(&core, "open", node_d);
        r.line(.{ .req = .{ .ch = 1, .target = "site-a/config" } });
        r.data(1, "same payload");
        if (i == 0) {
            // a second, different payload is its own call
            r.line(.{ .req = .{ .ch = 2, .target = "site-a/config" } });
            r.data(2, "other payload");
        }
    }
    defer for (&reqs) |*r| r.deinit();
    a.drain();
    try testing.expectEqual(@as(usize, 2), a.count(.call));
    // Answer the shared one; all five get it.
    var call_ch: u32 = 0;
    for (a.got.items, 0..) |f, i| if (f.data) |d| if (std.mem.eql(u8, d, "same payload")) {
        call_ch = a.got.items[i].ch;
    };
    a.data(call_ch, "config v7");
    for (&reqs) |*r| {
        r.drain();
        try testing.expectEqual(@as(usize, 1), r.dataOn(1));
    }
    // Not shareable: every request is its own call.
    for (&reqs) |*r| {
        r.line(.{ .req = .{ .ch = 3, .target = "site-a/next-id" } });
        r.data(3, "same");
    }
    a.drain();
    try testing.expectEqual(@as(usize, 7), a.count(.call));

    // A latecomer to a gather in flight gets the replies already in.
    b.line(.{ .serve = .{ .ch = 1, .procedure = "site-b/config", .share = true } });
    var r1 = try Party.open(&core, "open", node_d);
    defer r1.deinit();
    var r2 = try Party.open(&core, "open", node_d);
    defer r2.deinit();
    r1.line(.{ .req = .{ .ch = 1, .target = "*/config", .timeout_ms = 1000 } });
    r1.data(1, "q");
    a.drain();
    b.drain();
    const a_call = lastCall(&a);
    a.data(a_call, "from a");
    r2.line(.{ .req = .{ .ch = 9, .target = "*/config", .timeout_ms = 1000 } });
    r2.data(9, "q");
    r2.drain();
    try testing.expectEqual(@as(usize, 1), r2.dataOn(9)); // a's, at once
    b.drain();
    b.data(lastCall(&b), "from b");
    r1.drain();
    r2.drain();
    try testing.expectEqual(@as(usize, 2), r1.dataOn(1));
    try testing.expectEqual(@as(usize, 2), r2.dataOn(9));
    try testing.expectEqual(@as(usize, 1), r2.count(.end));
}

fn lastCall(p: *Party) u32 {
    var ch: u32 = 0;
    for (p.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .call) {
        ch = pl.call.call_ch;
    };
    return ch;
}

test "every verb is denied outside its rules, a glob is narrowed, and a reload closes what it no longer allows" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var d = try Party.open(&core, "dash", node_d);
    defer d.deinit();

    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-b/imu" } }); // not its namespace
    a.line(.{ .serve = .{ .ch = 2, .procedure = "site-b/status" } });
    d.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-a/pos" } }); // may publish nothing
    d.line(.{ .procs = .{ .ch = 2, .glob = "*" } }); // allowed: request */status
    a.drain();
    d.drain();
    try testing.expectEqual(@as(usize, 2), a.count(.close));
    try testing.expectEqual(@as(usize, 1), d.count(.close));
    try testing.expectEqual(@as(u64, 3), core.stats.denied);

    // dash asks for everything and gets only what its rule allows.
    a.line(.{ .@"pub" = .{ .ch = 3, .topic = "site-a/pos" } });
    a.line(.{ .@"pub" = .{ .ch = 4, .topic = "site-a/secret" } });
    d.line(.{ .sub = .{ .ch = 3, .glob = "*" } });
    d.drain();
    try testing.expect(d.matchOf("site-a/pos") != null);
    try testing.expect(d.matchOf("site-a/secret") == null);
    // And offers only procedures its request rule allows.
    a.line(.{ .serve = .{ .ch = 5, .procedure = "site-a/status" } });
    a.line(.{ .serve = .{ .ch = 6, .procedure = "site-a/reboot" } });
    d.drain();
    try testing.expectEqual(@as(usize, 1), d.count(.offer));

    // Reload: site-a may no longer publish site-a/pos; dash may now read secrets.
    const narrowed =
        \\site-a   f77ff4b10788bfdca62ca0bb160d427cf5762d85f2b5cad6807ec9c3febbde09  site-a/secret  *  site-a/*  *
        \\dash     b307ae8660efaed4d6a65f6640896892ea4a1f0075555c489d1312a2e1677c28  -  site-a/*  -  */status
    ;
    var bad: usize = 0;
    core.reload(try rules.parse(testing.allocator, narrowed, &bad));
    a.drain();
    d.drain();
    var denied_pos = false;
    for (a.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .close and pl.close.ch == 3) {
        denied_pos = std.mem.eql(u8, pl.close.reason, "denied");
    };
    try testing.expect(denied_pos);
    try testing.expect(core.topics.get("site-a/pos") == null);
    try testing.expect(d.matchOf("site-a/secret") != null);
}

test "a key removed on reload drops its connections" {
    var core = try newCore(.{});
    defer core.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();
    var bad: usize = 0;
    core.reload(try rules.parse(testing.allocator, "site-a " ++ pub_a ++ " *", &bad));
    try testing.expect(core.shouldDrop(b.id));
    core.disconnected(b.id);
}

test "pings when idle, and a peer silent for three of them is dropped" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    a.line(.ping);
    a.drain();
    try testing.expectEqual(@as(usize, 1), a.count(.pong));
    // The pong carries the junction's clock: a microcontroller's time sample.
    for (a.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .pong) {
        try testing.expectEqual(core.now_us, pl.pong.time_us.?);
    };
    core.now_us += core.opts.ping_interval_us;
    core.tick();
    a.drain();
    try testing.expectEqual(@as(usize, 1), a.count(.ping));
    try testing.expect(!core.shouldDrop(a.id));
    core.now_us += core.opts.dead_after_us;
    core.tick();
    try testing.expect(core.shouldDrop(a.id));
}

test "procs offers what others serve, once per name, and withdraws it when the last goes" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "open", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "open", node_b);
    defer b.deinit();
    var w = try Party.open(&core, "open", node_d);
    defer w.deinit();
    w.line(.{ .procs = .{ .ch = 1, .glob = "*/status" } });
    // Its own serve is not offered to it.
    w.line(.{ .serve = .{ .ch = 2, .procedure = "w/status" } });
    a.line(.{ .serve = .{ .ch = 1, .procedure = "x/status" } });
    b.line(.{ .serve = .{ .ch = 1, .procedure = "x/status" } });
    b.line(.{ .serve = .{ .ch = 2, .procedure = "x/other" } });
    w.drain();
    try testing.expectEqual(@as(usize, 1), w.count(.offer));
    a.line(.{ .close = .{ .ch = 1 } });
    w.drain();
    try testing.expectEqual(@as(usize, 0), w.count(.withdraw)); // b still serves it
    core.disconnected(b.id);
    w.drain();
    try testing.expectEqual(@as(usize, 1), w.count(.withdraw));
}

test "a connection dropping mid-call fails its legs, and a requester dropping ends its call" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "open", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "open", node_b);
    defer b.deinit();
    var r = try Party.open(&core, "open", node_d);
    defer r.deinit();
    // Two legs on one connection, so dropping it must not end the call twice.
    a.line(.{ .serve = .{ .ch = 1, .procedure = "a/one" } });
    a.line(.{ .serve = .{ .ch = 2, .procedure = "a/two" } });
    b.line(.{ .serve = .{ .ch = 1, .procedure = "b/one" } });
    r.line(.{ .req = .{ .ch = 1, .target = "*", .timeout_ms = 1000 } });
    r.data(1, "?");
    core.disconnected(a.id);
    try respond(&b, "b");
    r.drain();
    const e = r.endOf(1).?;
    try testing.expectEqual(@as(u32, 1), e.answered);
    try testing.expectEqual(@as(u32, 3), e.asked);

    // The requester goes before anyone answers: the responder hears its call is over.
    r.line(.{ .req = .{ .ch = 2, .target = "b/one", .timeout_ms = 1000 } });
    r.data(2, "?");
    core.disconnected(r.id);
    b.drain();
    var over = false;
    for (b.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .close) {
        over = true;
    };
    try testing.expect(over);
    try testing.expectEqual(@as(usize, 0), core.calls.items.len);
}

test "a message larger than a record crosses in pieces, both ways, intact" {
    var core = try newCore(.{ .max_frame = 1 << 20, .ring_bytes = 4 << 20 });
    defer core.deinit();
    var a = try Party.open(&core, "open", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "open", node_b);
    defer b.deinit();
    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "big/blob" } });
    b.line(.{ .sub = .{ .ch = 1, .glob = "big/*" } });
    a.drain();
    b.drain();
    // Three records' worth and a bit: 200 000 bytes, a pattern that shows any misplaced piece.
    const blob = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(blob);
    for (blob, 0..) |*x, i| x.* = @truncate(i *% 31 +% i / 251);
    a.data(1, blob);
    b.drain();
    const ch = b.matchOf("big/blob").?;
    var got: ?[]const u8 = null;
    for (b.got.items) |f| if (f.data) |d| if (f.ch == ch) {
        got = d;
    };
    try testing.expectEqualSlices(u8, blob, got.?);
}

test "a party with small buffers gets records no larger than one of its frames, and no message it cannot take" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    // A microcontroller: the protocol's smallest max_frame.
    var b = try Party.openWith(&core, "site-b", node_b, proto.min_max_frame);
    defer b.deinit();
    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-a/imu" } });
    b.line(.{ .sub = .{ .ch = 1, .glob = "site-a/*" } });
    a.drain();
    b.drain();
    const m = (try b.expectLine()).match;

    const small: [100]u8 = @splat('s');
    const big: [3000]u8 = @splat('b');
    for (0..50) |_| a.data(1, &small);
    a.data(1, &big);
    a.data(1, &small);
    b.drain();
    // Fifty-one small messages arrive -- 5 KiB in all, so several records -- and no record
    // is larger than one 1024-byte frame and its header, sealed.
    try testing.expectEqual(@as(usize, 51), b.dataOn(m.ch));
    try testing.expect(b.max_rec <= proto.min_max_frame + proto.header_len + noise.tag_len);
    try testing.expect(b.max_rec > 1000);
    // The 3000-byte one is skipped and counted, as a slow reader's would be.
    try testing.expectEqual(@as(u64, 1), b.skippedOn(m.ch));
    try testing.expectEqual(@as(u64, 1), core.stats.oversized);
}

// ---------------------------------------------------------------- receive/transmit

fn contract(text: []const u8) proto.Contract {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    return proto.Contract.parseTokens(&it).?;
}

test "a transmission reaches every receiver of the name, each at its own pace; credit is the strictest's" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();
    var o = try Party.open(&core, "open", node_d);
    defer o.deinit();

    // A transmitter before any receiver: declared, and granted nothing yet.
    a.line(.{ .tx = .{ .ch = 1, .name = "arm/x", .priority = 3 } });
    a.drain();
    try testing.expectEqual(@as(u64, 0), a.grantsOn(1));

    b.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=4") } });
    o.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=2") } });
    b.drain();
    o.drain();
    const ab = b.last(.attach).?;
    const ao = o.last(.attach).?;
    try testing.expectEqual(@as(u32, 1), ab.rx_ch);
    try testing.expectEqual(@as(u8, 3), ab.priority);
    a.drain();
    // Granted 4 when b attached, before o came with room for 2. Credit already given is
    // never taken back: o's share of the surplus waits at the junction for o's credit,
    // rather than overrunning it.
    try testing.expectEqual(@as(u64, 4), a.grantsOn(1));
    for ([_][]const u8{ "m1", "m2", "m3", "m4" }) |m| a.data(1, m);
    b.drain();
    o.drain();
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("m1,m2,m3,m4", b.dataText(ab.ch, &buf));
    try testing.expectEqualStrings("m1,m2", o.dataText(ao.ch, &buf));
    a.drain();
    try testing.expectEqual(@as(u64, 4), a.grantsOn(1)); // o has no room: nothing more

    // b frees all of its window; o only some: the transmitter gets what o has room for.
    b.line(.{ .grant = .{ .ch = ab.ch, .n = 4 } });
    o.line(.{ .grant = .{ .ch = ao.ch, .n = 2 } });
    o.drain();
    try testing.expectEqualStrings("m1,m2,m3,m4", o.dataText(ao.ch, &buf)); // the held two
    o.line(.{ .grant = .{ .ch = ao.ch, .n = 2 } });
    a.drain();
    try testing.expectEqual(@as(u64, 6), a.grantsOn(1));
    try testing.expectEqual(@as(u64, 0), core.stats.overrun);

    // Beyond its credit: dropped, counted, and nobody gets it.
    a.data(1, "m5");
    a.data(1, "m6");
    a.data(1, "m7");
    b.drain();
    try testing.expectEqualStrings("m1,m2,m3,m4,m5,m6", b.dataText(ab.ch, &buf));
    try testing.expectEqual(@as(u64, 1), core.stats.overrun);

    // A party never transmits to itself: o's transmitter attaches to b only.
    o.line(.{ .tx = .{ .ch = 2, .name = "arm/x" } });
    o.drain();
    b.drain();
    try testing.expectEqual(@as(usize, 2), b.count(.attach));
    try testing.expectEqual(@as(usize, 1), o.count(.attach));

    // The transmitter goes: each receiver is told on its attachment.
    a.line(.{ .close = .{ .ch = 1 } });
    b.drain();
    o.drain();
    try testing.expectEqualStrings("gone", b.closedWith(ab.ch).?);
    try testing.expectEqualStrings("gone", o.closedWith(ao.ch).?);
}

test "receivers of one name share their terms; a transmitter not meeting them is refused" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();
    var o = try Party.open(&core, "open", node_d);
    defer o.deinit();
    var d = try Party.open(&core, "dash", node_d);
    defer d.deinit();

    b.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=8 schema=arm/2") } });
    o.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=8 schema=arm/3") } });
    o.drain();
    try testing.expectEqualStrings("contract", o.closedWith(1).?);
    // Credit is a receiver's own: a different window is the same terms.
    o.line(.{ .rx = .{ .ch = 2, .name = "arm/x", .contract = contract("credit=2 schema=arm/2") } });
    o.drain();
    try testing.expect(o.closedWith(2) == null);

    a.line(.{ .tx = .{ .ch = 1, .name = "arm/x" } });
    a.line(.{ .tx = .{ .ch = 2, .name = "arm/x", .schema = "arm/2", .delivery = .keep_last } });
    a.line(.{ .tx = .{ .ch = 3, .name = "arm/x", .schema = "arm/2" } });
    a.drain();
    try testing.expectEqualStrings("schema", a.closedWith(1).?);
    try testing.expectEqualStrings("delivery", a.closedWith(2).?);
    try testing.expect(a.closedWith(3) == null);
    try testing.expectEqual(@as(u64, 2), a.grantsOn(3));

    // Rules: dash may do neither; site-a may not receive on arm/*.
    d.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=8 schema=arm/2") } });
    d.line(.{ .tx = .{ .ch = 2, .name = "arm/x" } });
    d.line(.{ .receivers = .{ .ch = 3, .glob = "*" } });
    a.line(.{ .rx = .{ .ch = 4, .name = "arm/x", .contract = contract("credit=8 schema=arm/2") } });
    d.drain();
    a.drain();
    try testing.expectEqualStrings("denied", d.closedWith(1).?);
    try testing.expectEqualStrings("denied", d.closedWith(2).?);
    try testing.expectEqualStrings("denied", d.closedWith(3).?);
    try testing.expectEqualStrings("denied", a.closedWith(4).?);
}

test "keep_last: a receiver with no credit is kept the newest messages, and holds nobody back" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();

    b.line(.{ .rx = .{ .ch = 1, .name = "arm/set", .contract = contract("credit=1 delivery=keep_last keep=2") } });
    a.line(.{ .tx = .{ .ch = 1, .name = "arm/set" } });
    b.drain();
    const at = b.last(.attach).?.ch;
    var buf: [128]u8 = undefined;
    for ([_][]const u8{ "s1", "s2", "s3", "s4", "s5" }) |m| {
        a.drain();
        a.data(1, m);
    }
    a.drain();
    try testing.expectEqual(@as(u64, 0), core.stats.overrun); // never short of credit
    b.drain();
    try testing.expectEqualStrings("s1", b.dataText(at, &buf));
    try testing.expectEqual(@as(u64, 2), core.stats.superseded);
    b.line(.{ .grant = .{ .ch = at, .n = 1 } });
    b.drain();
    try testing.expectEqualStrings("s1,s4", b.dataText(at, &buf));
    try testing.expectEqual(@as(u64, 2), b.skippedOn(at)); // s2 and s3, reported
    b.line(.{ .grant = .{ .ch = at, .n = 1 } });
    b.drain();
    try testing.expectEqualStrings("s1,s4,s5", b.dataText(at, &buf));
}

test "exclusive: one holder for every receiver; a higher priority takes over, a peer is refused, silence loses it" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();
    var o = try Party.open(&core, "open", node_d);
    defer o.deinit();

    // Two transmitters waiting before the receiver: the higher priority is elected.
    a.line(.{ .tx = .{ .ch = 1, .name = "arm/drive", .priority = 2 } });
    o.line(.{ .tx = .{ .ch = 1, .name = "arm/drive", .priority = 1 } });
    b.line(.{ .rx = .{ .ch = 1, .name = "arm/drive", .contract = contract("credit=4 mode=exclusive lease_ms=200") } });
    o.drain();
    a.drain();
    try testing.expectEqualStrings("busy 2", o.closedWith(1).?);
    try testing.expectEqual(@as(u64, 4), a.grantsOn(1));
    b.drain();
    const first = b.last(.attach).?;
    try testing.expectEqual(@as(u8, 2), first.priority);
    try testing.expectEqual(@as(usize, 1), b.count(.attach));

    // A peer is refused; the holder carries on.
    o.line(.{ .tx = .{ .ch = 2, .name = "arm/drive", .priority = 2 } });
    o.drain();
    try testing.expectEqualStrings("busy 2", o.closedWith(2).?);

    // Its beats keep the lease and reach the receiver.
    core.now_us += 150_000;
    a.line(.{ .beat = 1 });
    core.now_us += 150_000;
    core.tick();
    a.drain();
    b.drain();
    try testing.expect(a.closedWith(1) == null);
    try testing.expectEqual(first.ch, b.last(.beat).?);

    // Higher: takes over. The old holder and its attachment hear why.
    o.line(.{ .tx = .{ .ch = 3, .name = "arm/drive", .priority = 9 } });
    a.drain();
    b.drain();
    o.drain();
    try testing.expectEqualStrings("preempted", a.closedWith(1).?);
    try testing.expectEqualStrings("preempted", b.closedWith(first.ch).?);
    const second = b.last(.attach).?;
    try testing.expectEqual(@as(u8, 9), second.priority);
    try testing.expectEqual(@as(u64, 4), o.grantsOn(3));

    // Silent past the lease: lost, and the input is free again.
    core.now_us += 201_000;
    core.tick();
    o.drain();
    b.drain();
    try testing.expectEqualStrings("expired", o.closedWith(3).?);
    try testing.expectEqualStrings("expired", b.closedWith(second.ch).?);
    a.line(.{ .tx = .{ .ch = 4, .name = "arm/drive", .priority = 0 } });
    a.drain();
    try testing.expect(a.closedWith(4) == null);
    try testing.expectEqual(@as(u64, 4), a.grantsOn(4));

    // Out of credit, it waits for the receiver, as a `transmit` waiting on a direct
    // connection does: that is not silence, and the lease holds however long it takes.
    for (0..4) |_| a.data(4, "m");
    core.now_us += 2_000_000;
    core.tick();
    a.drain();
    try testing.expect(a.closedWith(4) == null);
    // Credit again: the lease starts over from the grant.
    b.drain();
    b.line(.{ .grant = .{ .ch = b.last(.attach).?.ch, .n = 4 } });
    a.drain();
    core.now_us += 150_000;
    core.tick();
    a.drain();
    try testing.expect(a.closedWith(4) == null);
    core.now_us += 100_000;
    core.tick();
    a.drain();
    try testing.expectEqualStrings("expired", a.closedWith(4).?);
}

test "receivers watches offer each reachable receiver with its terms, and withdraw it when it goes" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    defer b.deinit();

    var o = try Party.open(&core, "open", node_d);
    defer o.deinit();

    a.line(.{ .receivers = .{ .ch = 9, .glob = "*" } });
    b.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=5 mode=exclusive lease_ms=300 schema=s/1") } });
    // Not offered to b: its rules let it transmit to log/* only.
    b.line(.{ .receivers = .{ .ch = 9, .glob = "*" } });
    // o may transmit anywhere, and is offered b's receiver -- but never its own.
    o.line(.{ .rx = .{ .ch = 1, .name = "arm/own", .contract = contract("credit=1") } });
    o.line(.{ .receivers = .{ .ch = 9, .glob = "*" } });
    a.drain();
    b.drain();
    o.drain();
    try testing.expectEqual(@as(usize, 1), o.count(.offer));
    try testing.expectEqualStrings("arm/x", o.last(.offer).?.procedure);
    // a may transmit to arm/*: offered both, b's first, with its terms.
    try testing.expectEqual(@as(usize, 2), a.count(.offer));
    var off: proto.Offer = undefined;
    for (a.got.items) |f| if (f.line) |l| if (proto.Line.parse(l)) |pl| if (pl == .offer and std.mem.eql(u8, pl.offer.procedure, "arm/x")) {
        off = pl.offer;
    };
    try testing.expectEqualStrings("arm/x", off.procedure);
    try testing.expectEqual(@as(u16, 5), off.contract.?.credit);
    try testing.expectEqual(proto.RxMode.exclusive, off.contract.?.mode);
    try testing.expectEqualStrings("s/1", off.contract.?.schema);
    try testing.expect(b.last(.offer) == null);

    b.line(.{ .close = .{ .ch = 1 } });
    a.drain();
    try testing.expectEqualStrings("arm/x", a.last(.withdraw).?.procedure);
    o.line(.{ .close = .{ .ch = 1 } });
    try testing.expectEqual(@as(usize, 0), core.inputs.count());
}

test "a receiver's connection dropping frees its attachments; the transmitter is owed what the rest have room for" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&core, "site-b", node_b);
    var b_open = true;
    defer if (b_open) b.deinit();
    var o = try Party.open(&core, "open", node_d);
    defer o.deinit();

    o.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=8") } });
    a.line(.{ .tx = .{ .ch = 1, .name = "arm/x" } });
    b.line(.{ .rx = .{ .ch = 1, .name = "arm/x", .contract = contract("credit=1") } });
    for (0..8) |_| a.data(1, "m");
    a.drain();
    try testing.expectEqual(@as(u64, 8), a.grantsOn(1));
    // b came after the first grant: its share waits at the junction, held for it.
    core.disconnected(b.id);
    b.deinit();
    b_open = false;
    a.drain();
    try testing.expectEqual(@as(u64, 8), a.grantsOn(1)); // o still has none to spare
    o.drain();
    const ao = o.last(.attach).?.ch;
    o.line(.{ .grant = .{ .ch = ao, .n = 8 } });
    a.drain();
    try testing.expectEqual(@as(u64, 16), a.grantsOn(1));
    core.disconnected(a.id);
    o.drain();
    try testing.expectEqualStrings("gone", o.closedWith(ao).?);
    core.disconnected(o.id);
    try testing.expectEqual(@as(usize, 0), core.inputs.count());
}


// ---------------------------------------------------------------- junctions in a tree

const bridge_mod = @import("bridge.zig");

/// A child junction, its link to a parent, and both cores, pumped by hand.
const Tree = struct {
    parent: Core,
    child: Core,
    up_id: core_mod.ConnId,
    down_id: core_mod.ConnId,
    session: bridge_mod.Session,
    bridge: bridge_mod.Bridge,

    const Sink = struct {
        b: *bridge_mod.Bridge,
        pub fn feed(s: *const Sink, bytes: []const u8) void {
            s.b.feed(bridge_mod.up, bytes);
        }
    };

    /// The child's key file: site-a, and the parent junction under its own public key,
    /// whose rules say what the parent may bring in and take out.
    fn init(t: *Tree, parent_rules: []const u8) !void {
        t.parent = try newCore(.{});
        const junction_pub = (try noise.KeyPair.fromSecret(junction_secret)).public;
        var text_buf: [1024]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "site-a {s} site-a/* * site-a/* * arm/* log/*\nparent {x} {s}\n", .{ pub_a, &junction_pub, parent_rules });
        var bad: usize = 0;
        t.child = Core.init(testing.allocator, .{}, try rules.parse(testing.allocator, text, &bad), try .fromSecret(junction_secret), prng.random());
        t.child.now_us = 1_000_000;
        // The child authenticates to the parent with the key the parent's file calls `open`.
        t.up_id = try t.parent.accept();
        t.session = try .begin(testing.allocator, try .fromSecret(secretOf("open")), @splat(0x77), junction_pub, "child", 1 << 20);
        t.bridge = .init(testing.allocator, t.child.opts.max_frame, 1 << 20);
        t.pump();
        try testing.expect(t.session.state == .up);
        t.down_id = try t.child.acceptInternal(junction_pub, "parent");
        t.bridge.start();
        t.pump();
    }

    fn deinit(t: *Tree) void {
        t.bridge.deinit();
        t.session.deinit();
        t.child.deinit();
        t.parent.deinit();
    }

    /// Move bytes every way until nothing moves.
    fn pump(t: *Tree) void {
        var moved = true;
        while (moved) {
            moved = false;
            if (t.session.state == .up and t.child.conns.contains(t.down_id)) {
                const from_child = t.child.pending(t.down_id);
                if (from_child.len != 0) {
                    moved = true;
                    const n = from_child.len;
                    t.bridge.feed(bridge_mod.down, from_child);
                    t.child.sent(t.down_id, n);
                }
                const to_child = t.bridge.output(bridge_mod.down);
                if (to_child.len != 0) {
                    moved = true;
                    t.child.receive(t.down_id, to_child);
                    t.bridge.consumed(bridge_mod.down, to_child.len);
                }
            }
            const to_parent = t.bridge.output(bridge_mod.up);
            if (to_parent.len != 0 and t.session.state == .up) {
                moved = true;
                t.session.send(to_parent) catch unreachable;
                t.bridge.consumed(bridge_mod.up, to_parent.len);
            }
            const wire_up = t.session.pending();
            if (wire_up.len != 0) {
                moved = true;
                t.parent.receive(t.up_id, wire_up);
                t.session.sent(wire_up.len);
            }
            const wire_down = t.parent.pending(t.up_id);
            if (wire_down.len != 0) {
                moved = true;
                const n = wire_down.len;
                const sink: Sink = .{ .b = &t.bridge };
                t.session.receive(wire_down, &sink) catch unreachable;
                t.parent.sent(t.up_id, n);
            }
        }
    }
};

test "two junctions in a tree: a topic, a call and a transmission each cross the link" {
    var t: Tree = undefined;
    try t.init("* * * * * *");
    defer t.deinit();
    var a = try Party.open(&t.child, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&t.parent, "site-b", node_b);
    defer b.deinit();

    // A topic published at the child, subscribed at the parent: nothing moves until then.
    a.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-a/t" } });
    t.pump();
    a.drain();
    try testing.expectEqual(@as(usize, 0), a.count(.want));
    b.line(.{ .sub = .{ .ch = 1, .glob = "site-a/*" } });
    t.pump();
    a.drain();
    try testing.expectEqual(@as(usize, 1), a.count(.want));
    a.data(1, "one");
    a.data(1, "two");
    t.pump();
    b.drain();
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("one,two", b.dataText(b.matchOf("site-a/t").?, &buf));
    // Unsubscribed at the parent: the child's publisher is told quiet, through the link.
    b.line(.{ .close = .{ .ch = 1 } });
    t.pump();
    a.drain();
    try testing.expectEqual(@as(usize, 1), a.count(.quiet));

    // A procedure served at the parent, called from the child.
    b.line(.{ .serve = .{ .ch = 2, .procedure = "site-b/status" } });
    t.pump();
    a.line(.{ .req = .{ .ch = 5, .target = "site-b/status", .timeout_ms = 1000 } });
    a.data(5, "ping?");
    t.pump();
    b.drain();
    const call = b.last(.call).?;
    try testing.expectEqualStrings("ping?", b.dataText(call.call_ch, &buf));
    b.data(call.call_ch, "pong!");
    t.pump();
    a.drain();
    try testing.expectEqualStrings("pong!", a.dataText(5, &buf));
    try testing.expectEqual(@as(u32, 1), a.endOf(5).?.answered);

    // A receiver at the parent, a transmitter at the child: credit from the far end.
    b.line(.{ .rx = .{ .ch = 3, .name = "arm/x", .contract = contract("credit=2") } });
    t.pump();
    a.line(.{ .tx = .{ .ch = 6, .name = "arm/x", .priority = 4 } });
    t.pump();
    a.drain();
    b.drain();
    const at = b.last(.attach).?;
    try testing.expectEqual(@as(u8, 4), at.priority);
    try testing.expectEqual(@as(u64, 2), a.grantsOn(6));
    for ([_][]const u8{ "x1", "x2" }) |m| a.data(6, m);
    t.pump();
    b.drain();
    try testing.expectEqualStrings("x1,x2", b.dataText(at.ch, &buf));
    // Credit is per hop, as it is through an uplink: once the link has passed x1 and x2
    // on, the child refills a's window, while the parent holds them for b. So a may be a
    // window per hop ahead of b, and no more.
    a.drain();
    try testing.expectEqual(@as(u64, 4), a.grantsOn(6));
    for ([_][]const u8{ "x3", "x4" }) |m| a.data(6, m);
    t.pump();
    a.drain();
    b.drain();
    try testing.expectEqual(@as(u64, 4), a.grantsOn(6)); // they wait at the link
    try testing.expectEqualStrings("x1,x2", b.dataText(at.ch, &buf));
    b.line(.{ .grant = .{ .ch = at.ch, .n = 2 } });
    t.pump();
    a.drain();
    b.drain();
    try testing.expectEqualStrings("x1,x2,x3,x4", b.dataText(at.ch, &buf));
    try testing.expectEqual(@as(u64, 6), a.grantsOn(6));
}

test "in a tree, the child's key file bounds what the parent brings in, and lease answers come back" {
    var t: Tree = undefined;
    // The parent may publish nothing into the child, nor serve; it may receive arm/*.
    try t.init("- site-a/* - - - arm/*");
    defer t.deinit();
    var a = try Party.open(&t.child, "site-a", node_a);
    defer a.deinit();
    var b = try Party.open(&t.parent, "site-b", node_b);
    defer b.deinit();
    var o = try Party.open(&t.parent, "open", node_d);
    defer o.deinit();

    b.line(.{ .@"pub" = .{ .ch = 1, .topic = "site-b/t" } });
    b.line(.{ .serve = .{ .ch = 2, .procedure = "site-b/status" } });
    a.line(.{ .sub = .{ .ch = 1, .glob = "*" } });
    t.pump();
    a.drain();
    try testing.expect(a.matchOf("site-b/t") == null);
    a.line(.{ .req = .{ .ch = 5, .target = "site-b/status" } });
    a.data(5, "?");
    t.pump();
    a.drain();
    try testing.expectEqual(@as(u32, 0), a.endOf(5).?.asked);

    // An exclusive receiver at the parent, held there by o at priority 5: the child's
    // transmitter at priority 4 is refused at the parent, and hears it at the child.
    b.line(.{ .rx = .{ .ch = 3, .name = "arm/drive", .contract = contract("credit=2 mode=exclusive lease_ms=200") } });
    o.line(.{ .tx = .{ .ch = 1, .name = "arm/drive", .priority = 5 } });
    t.pump();
    a.line(.{ .tx = .{ .ch = 6, .name = "arm/drive", .priority = 4 } });
    t.pump();
    a.drain();
    try testing.expectEqualStrings("busy 5", a.closedWith(6).?);
    // Higher: takes over at the parent, and o hears it was preempted.
    a.line(.{ .tx = .{ .ch = 7, .name = "arm/drive", .priority = 9 } });
    t.pump();
    o.drain();
    a.drain();
    try testing.expectEqualStrings("preempted", o.closedWith(1).?);
    try testing.expect(a.closedWith(7) == null);
    try testing.expectEqual(@as(u64, 2), a.grantsOn(7));
}
