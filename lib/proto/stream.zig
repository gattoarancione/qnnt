//! The data stream between a publisher and one subscriber, from version 2 on: the connect
//! handshake and the transport header in front of each write. See
//! proposals/adaptive-local-transport.md, "Connect handshake and registry advertisement".
//!
//! A version-1 stream -- every stream before this, and every stream with a peer that
//! predates it -- is the topic's bytes and nothing else. Version 2 adds:
//!
//!   1. `hello`, a line from the subscriber, sent right after connecting:
//!
//!          QNNT/2 hello delivery=strict ring=0
//!          QNNT/2 hello delivery=keep_last keep=4 ring=0
//!
//!   2. the publisher's answer, a line that starts with the byte 0xFF:
//!
//!          \xFFQNNT/2 welcome delivery=strict
//!          \xFFQNNT/2 welcome delivery=keep_last keep=4
//!          \xFFQNNT/2 refuse <reason>
//!
//!      0xFF never starts a text message (it is not UTF-8) nor a TOLD frame (type 0xF is
//!      the extension type, which no encoder writes), so a subscriber that sent `hello` to a
//!      publisher that does not know it can tell the publisher's first data from an answer
//!      by its first byte, and carry on with a version-1 stream.
//!
//!   3. after `welcome`, items: a 16-byte header, then `length` bytes of the topic's data
//!      holding `count` whole messages, the first numbered `seq`. One item per write, so
//!      a coalesced batch is one item and still one write.
//!
//!          offset  size  field
//!               0     4  length of what follows, little-endian
//!               4     1  kind: 1 data, 2 bell, 3 to_ring; a reader skips a kind it
//!                        does not know
//!               5     1  flags, 0
//!               6     2  count, little-endian
//!               8     8  seq of the first message, little-endian
//!
//! A subscriber that said `ring=1` may be moved to a shared-memory ring (lib/ring.zig):
//! a `to_ring` item, sent with the segment's descriptor attached (SCM_RIGHTS), carries a
//! `RingOffer`, and from it on the topic's data is in the ring until a record there hands
//! back. While a reader sleeps on an empty ring, `bell` items (no body) wake it.
//!
//! The numbers are what make dropped messages countable once a subscriber may ask for only
//! the newest (`keep_last`): a gap in `seq` is exactly the messages it did not get. On a
//! strict stream there is never a gap.
//!
//! A publisher waits a short while (`legacy_wait_ms`) for `hello` before treating a quiet
//! subscriber as version 1; a current subscriber sends it at once, so only old ones wait.
//! The registry advertises `v=2` beside a publisher's endpoint, and a subscriber sends
//! `hello` only when it sees it, so a publisher that predates this is never sent one.

const std = @import("std");

pub const version: u8 = 2;

/// How long a publisher waits for `hello` before it serves the connection as version 1.
pub const legacy_wait_ms: u64 = 200;

/// The first byte of every answer to `hello`.
pub const answer_marker: u8 = 0xFF;

/// Longest handshake line, newline included. Anything longer is not a handshake.
pub const max_line = 256;

pub const header_len = 16;

/// The advertisement token in a registration, a `sub` reply and a fed-entry.
pub const advert_token = "v=2";

pub const Kind = enum(u8) {
    data = 1,
    /// Something was published to the ring this reader sleeps on. No body.
    bell = 2,
    /// Move to the ring whose descriptor came with this item; body a `RingOffer`.
    to_ring = 3,
    _,
};

/// The body of a `to_ring` item: how to map the segment that came with it, and which of
/// its reader slots is this subscriber's.
pub const RingOffer = struct {
    /// Bytes of data after the control block: a power of two.
    capacity: u32,
    /// Bytes of control block at the start of the segment: whole pages.
    control_bytes: u32,
    slot: u16,

    pub const len = 16;

    pub fn encode(o: RingOffer) [len]u8 {
        var out: [len]u8 = @splat(0);
        std.mem.writeInt(u32, out[0..4], o.capacity, .little);
        std.mem.writeInt(u32, out[4..8], o.control_bytes, .little);
        std.mem.writeInt(u16, out[8..10], o.slot, .little);
        return out;
    }

    pub fn decode(b: *const [len]u8) RingOffer {
        return .{
            .capacity = std.mem.readInt(u32, b[0..4], .little),
            .control_bytes = std.mem.readInt(u32, b[4..8], .little),
            .slot = std.mem.readInt(u16, b[8..10], .little),
        };
    }
};

pub const Header = struct {
    len: u32,
    kind: Kind = .data,
    count: u16 = 1,
    seq: u64,

    pub fn encode(h: Header) [header_len]u8 {
        var out: [header_len]u8 = @splat(0);
        std.mem.writeInt(u32, out[0..4], h.len, .little);
        out[4] = @intFromEnum(h.kind);
        out[5] = 0;
        std.mem.writeInt(u16, out[6..8], h.count, .little);
        std.mem.writeInt(u64, out[8..16], h.seq, .little);
        return out;
    }

    pub fn decode(b: *const [header_len]u8) Header {
        return .{
            .len = std.mem.readInt(u32, b[0..4], .little),
            .kind = @enumFromInt(b[4]),
            .count = std.mem.readInt(u16, b[6..8], .little),
            .seq = std.mem.readInt(u64, b[8..16], .little),
        };
    }
};

pub const Delivery = enum {
    strict,
    keep_last,

    fn parse(text: []const u8) ?Delivery {
        return std.meta.stringToEnum(Delivery, text);
    }
};

/// The most messages a `keep_last` subscriber may ask to have held for it.
pub const max_keep: u16 = 1024;

pub const Hello = struct {
    delivery: Delivery = .strict,
    /// For `keep_last`: how many of the newest writes to hold while the subscriber is behind.
    keep: u16 = 1,
    ring: bool = false,

    /// The line, newline included.
    pub fn format(h: Hello, buf: []u8) []const u8 {
        return switch (h.delivery) {
            .strict => std.fmt.bufPrint(buf, "QNNT/{d} hello delivery=strict ring={d}\n", .{ version, @intFromBool(h.ring) }),
            .keep_last => std.fmt.bufPrint(buf, "QNNT/{d} hello delivery=keep_last keep={d} ring={d}\n", .{ version, h.keep, @intFromBool(h.ring) }),
        } catch unreachable; // max_line is far more than this needs
    }

    /// Null for anything that is not a `hello` of this version or later. Unknown keys are
    /// ignored, so a later subscriber can add some; an unknown value of a known key is
    /// not, since guessing at a delivery mode is how a strict subscriber loses data.
    pub fn parse(line: []const u8) ?Hello {
        var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
        const magic = it.next() orelse return null;
        if (!std.mem.startsWith(u8, magic, "QNNT/")) return null;
        const v = std.fmt.parseInt(u8, magic["QNNT/".len..], 10) catch return null;
        if (v < version) return null;
        const verb = it.next() orelse return null;
        if (!std.mem.eql(u8, verb, "hello")) return null;
        var h: Hello = .{};
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const key = kv[0..eq];
            const value = kv[eq + 1 ..];
            if (std.mem.eql(u8, key, "delivery")) {
                h.delivery = Delivery.parse(value) orelse return null;
            } else if (std.mem.eql(u8, key, "keep")) {
                h.keep = std.fmt.parseInt(u16, value, 10) catch return null;
                if (h.keep == 0 or h.keep > max_keep) return null;
            } else if (std.mem.eql(u8, key, "ring")) {
                h.ring = std.mem.eql(u8, value, "1");
            }
        }
        return h;
    }
};

pub const Answer = union(enum) {
    welcome: struct { delivery: Delivery, keep: u16 = 1 },
    /// The reason, borrowed from the line.
    refuse: []const u8,

    pub fn format(a: Answer, buf: []u8) []const u8 {
        return switch (a) {
            .welcome => |w| switch (w.delivery) {
                .strict => std.fmt.bufPrint(buf, "\xffQNNT/{d} welcome delivery=strict\n", .{version}),
                .keep_last => std.fmt.bufPrint(buf, "\xffQNNT/{d} welcome delivery=keep_last keep={d}\n", .{ version, w.keep }),
            },
            .refuse => |reason| std.fmt.bufPrint(buf, "\xffQNNT/{d} refuse {s}\n", .{ version, reason }),
        } catch unreachable;
    }

    /// `line` starts with the marker byte. Null for anything else.
    pub fn parse(line: []const u8) ?Answer {
        if (line.len == 0 or line[0] != answer_marker) return null;
        const text = std.mem.trimEnd(u8, line[1..], "\r\n");
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        const magic = it.next() orelse return null;
        if (!std.mem.startsWith(u8, magic, "QNNT/")) return null;
        const verb = it.next() orelse return null;
        if (std.mem.eql(u8, verb, "welcome")) {
            var delivery: Delivery = .strict;
            var keep: u16 = 1;
            while (it.next()) |kv| {
                if (std.mem.startsWith(u8, kv, "delivery=")) delivery = Delivery.parse(kv["delivery=".len..]) orelse return null;
                if (std.mem.startsWith(u8, kv, "keep=")) keep = std.fmt.parseInt(u16, kv["keep=".len..], 10) catch return null;
            }
            return .{ .welcome = .{ .delivery = delivery, .keep = keep } };
        }
        if (std.mem.eql(u8, verb, "refuse")) return .{ .refuse = std.mem.trim(u8, it.rest(), " ") };
        return null;
    }
};

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

test "a header round-trips, little-endian at fixed offsets" {
    const h: Header = .{ .len = 0x01020304, .count = 32, .seq = 0x1122334455667788 };
    const b = h.encode();
    try testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1, 1, 0, 32, 0, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 }, &b);
    const back = Header.decode(&b);
    try testing.expectEqual(h.len, back.len);
    try testing.expectEqual(Kind.data, back.kind);
    try testing.expectEqual(h.count, back.count);
    try testing.expectEqual(h.seq, back.seq);
}

test "an unknown kind survives decoding, so a reader can skip it" {
    var b = (Header{ .len = 5, .seq = 1 }).encode();
    b[4] = 9;
    try testing.expectEqual(@as(u8, 9), @intFromEnum(Header.decode(&b).kind));
}

test "hello round-trips and refuses what it cannot read safely" {
    var buf: [max_line]u8 = undefined;
    const line = (Hello{ .delivery = .keep_last, .keep = 4, .ring = true }).format(&buf);
    try testing.expectEqualStrings("QNNT/2 hello delivery=keep_last keep=4 ring=1\n", line);
    const h = Hello.parse(line).?;
    try testing.expectEqual(Delivery.keep_last, h.delivery);
    try testing.expectEqual(@as(u16, 4), h.keep);
    try testing.expect(h.ring);
    try testing.expect(Hello.parse("QNNT/2 hello delivery=keep_last keep=0\n") == null);
    try testing.expect(Hello.parse("QNNT/2 hello delivery=keep_last keep=5000\n") == null);

    // A later version, with a key this one does not know, is still a hello.
    try testing.expect(Hello.parse("QNNT/3 hello delivery=strict window=8\n") != null);
    // Not a hello: an older version, another verb, garbage, a delivery mode not known.
    for ([_][]const u8{ "QNNT/1 hello\n", "QNNT/2 howdy\n", "hello\n", "", "QNNT/2 hello delivery=sometimes\n" }) |bad| {
        try testing.expect(Hello.parse(bad) == null);
    }
}

test "answers round-trip, and only a line with the marker is one" {
    var buf: [max_line]u8 = undefined;
    const w = (Answer{ .welcome = .{ .delivery = .strict } }).format(&buf);
    try testing.expectEqual(answer_marker, w[0]);
    try testing.expectEqual(Delivery.strict, Answer.parse(w).?.welcome.delivery);
    const k = (Answer{ .welcome = .{ .delivery = .keep_last, .keep = 3 } }).format(&buf);
    try testing.expectEqual(@as(u16, 3), Answer.parse(k).?.welcome.keep);

    const r = (Answer{ .refuse = "strict subscriber on a block=never topic" }).format(&buf);
    try testing.expectEqualStrings("strict subscriber on a block=never topic", Answer.parse(r).?.refuse);

    try testing.expect(Answer.parse("QNNT/2 welcome\n") == null);
    try testing.expect(Answer.parse("\xffsomething else\n") == null);
}

test "a ring offer round trips" {
    const o: RingOffer = .{ .capacity = 4 << 20, .control_bytes = 16384, .slot = 59 };
    const b = o.encode();
    try testing.expectEqual(o, RingOffer.decode(&b));
}
