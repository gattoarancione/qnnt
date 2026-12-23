//! The junction's core, driven by scripted byte streams: no sockets, no clock but the one
//! the test sets. Each `Party` does the real handshake, then sends lines and data and reads
//! back what the junction wrote to it.

const std = @import("std");
const proto = @import("../proto/junction.zig");
const rules = @import("rules.zig");
const core_mod = @import("core.zig");
const Core = core_mod.Core;
const testing = std.testing;

const keys_text =
    \\# id     key                               publish  subscribe     serve   request
    \\site-a   000102030405060708090a0b0c0d0e0f  site-a/* *             site-a/* *
    \\site-b   101112131415161718191a1b1c1d1e1f  site-b/* *             site-b/* *
    \\dash     202122232425262728292a2b2c2d2e2f  -        site-a/pos    -        */status
    \\open     303132333435363738393a3b3c3d3e3f  *        *             *        *
;

const Frame = struct { ch: u32, line: ?[]u8, data: ?[]u8 };

const Party = struct {
    core: *Core,
    id: core_mod.ConnId,
    got: std.ArrayList(Frame) = .empty,
    /// How far `next` has read into `got`.
    read: usize = 0,

    fn keyOf(id: []const u8) []const u8 {
        const k = std.mem.indexOf(u8, keys_text, id).?;
        var it = std.mem.tokenizeAny(u8, keys_text[k..], " \n");
        _ = it.next();
        return it.next().?;
    }

    fn open(core: *Core, key_id: []const u8, node: []const u8) !Party {
        var p: Party = .{ .core = core, .id = try core.accept() };
        p.drain();
        const hello = p.nextLine().?.hello;
        var key_buf: [64]u8 = undefined;
        const key = proto.parseKey(keyOf(key_id), &key_buf).?;
        const nonce: proto.Nonce = @splat(0x42);
        p.line(.{ .auth = .{ .node = node, .key_id = key_id, .mac = proto.authMac(key, hello.nonce, node), .nonce = nonce, .max_frame = 1 << 16 } });
        p.drain();
        const ok = p.nextLine() orelse return error.Refused;
        try testing.expect(proto.macEql(ok.ok.mac, proto.okMac(key, hello.nonce, nonce, node)));
        return p;
    }

    fn deinit(p: *Party) void {
        for (p.got.items) |f| {
            if (f.line) |l| testing.allocator.free(l);
            if (f.data) |d| testing.allocator.free(d);
        }
        p.got.deinit(testing.allocator);
    }

    fn line(p: *Party, l: proto.Line) void {
        var buf: [600]u8 = undefined;
        p.core.receive(p.id, proto.encodeLine(&buf, l).?);
    }

    fn data(p: *Party, ch: u32, bytes: []const u8) void {
        p.core.receive(p.id, &proto.header(.data, ch, bytes.len));
        p.core.receive(p.id, bytes);
    }

    /// Read everything the junction has for this party.
    fn drain(p: *Party) void {
        while (true) {
            const out = p.core.pending(p.id);
            if (out.len == 0) return;
            var off: usize = 0;
            while ((proto.decode(out[off..], 1 << 20) catch unreachable)) |f| {
                const copy = testing.allocator.dupe(u8, f.payload) catch unreachable;
                p.got.append(testing.allocator, if (f.type == .line)
                    .{ .ch = 0, .line = copy, .data = null }
                else
                    .{ .ch = f.channel, .line = null, .data = copy }) catch unreachable;
                off += f.size;
            }
            p.core.sent(p.id, off);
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
    var c = Core.init(testing.allocator, opts, table, prng.random());
    c.now_us = 1_000_000;
    return c;
}

const node_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const node_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const node_d = "dddddddddddddddddddddddddddddddd";

test "the handshake proves both sides, and a wrong key gets silence and a delayed close" {
    var core = try newCore(.{});
    defer core.deinit();
    var a = try Party.open(&core, "site-a", node_a);
    defer a.deinit();

    // A wrong MAC: nothing back, closed only after the delay.
    var m: Party = .{ .core = &core, .id = try core.accept() };
    defer m.deinit();
    m.drain();
    const hello = m.nextLine().?.hello;
    m.line(.{ .auth = .{ .node = node_d, .key_id = "site-a", .mac = proto.authMac("not the key, but long enough", hello.nonce, node_d), .nonce = @splat(0), .max_frame = 4096 } });
    m.drain();
    try testing.expect(m.nextLine() == null);
    try testing.expect(!core.shouldDrop(m.id));
    core.now_us += core.opts.auth_fail_delay_us;
    try testing.expect(core.shouldDrop(m.id));
    core.disconnected(m.id);

    // An unknown key id, and anything but jct-auth first, the same.
    var u: Party = .{ .core = &core, .id = try core.accept() };
    defer u.deinit();
    u.line(.{ .sub = .{ .ch = 1, .glob = "*" } });
    u.drain();
    try testing.expectEqual(@as(usize, 1), u.got.items.len); // the hello, nothing more
    try testing.expectEqual(@as(u64, 2), core.stats.auth_failures);

    // Silent before authenticating: dropped at the handshake timeout.
    const s = try core.accept();
    core.now_us += core.opts.handshake_timeout_us;
    core.tick();
    try testing.expect(core.shouldDrop(s));
    core.disconnected(s);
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
        \\site-a   000102030405060708090a0b0c0d0e0f  site-a/secret  *  site-a/*  *
        \\dash     202122232425262728292a2b2c2d2e2f  -  site-a/*  -  */status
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
    core.reload(try rules.parse(testing.allocator, "site-a 000102030405060708090a0b0c0d0e0f *", &bad));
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
