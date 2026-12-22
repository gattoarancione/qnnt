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
//!               4     1  kind: 1 data, 2 bell, 3 to_ring, 4 credit, 5 heartbeat,
//!                        6 lease_lost; a reader skips a kind it does not know
//!               5     1  flags, 0
//!               6     2  count, little-endian
//!               8     8  seq of the first message, little-endian
//!
//! A subscriber that said `ring=1` may be moved to a shared-memory ring (lib/ring.zig):
//! a `to_ring` item, sent with the segment's descriptor attached (SCM_RIGHTS), carries a
//! `RingOffer`, and from it on the topic's data is in the ring until a record there hands
//! back. While a reader sleeps on an empty ring, `bell` items (no body) wake it.
//!
//! Receive/transmit (proposals/receive-transmit.md) uses the same framing the other way
//! round. The transmitter dials and speaks first with its own verb, so neither side can
//! take the other's peer for its own:
//!
//!          QNNT/2 transmit arm/targets framing=told priority=0 delivery=strict schema=arm/2
//!
//! The receiver answers as a publisher does, with the window and the largest message:
//!
//!          \xFFQNNT/2 welcome delivery=strict credit=32 max=4096
//!
//! Then the transmitter sends `data` items, never more messages than it holds credit for,
//! and the receiver returns credit in `credit` items, bare headers whose `count` is the
//! grant.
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
    /// Receiver to transmitter: `count` more messages may be sent. No body.
    credit = 4,
    /// Transmitter to receiver: still here, with nothing to send. No body.
    heartbeat = 5,
    /// Receiver to transmitter: the exclusive lease is gone; body the reason, then close.
    lease_lost = 6,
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
    /// `credit`, `max` and `lease_ms` are a receiver's, and 0 in a publisher's welcome,
    /// which omits them. `lease_ms` is set by an exclusive receiver only: how long its
    /// holder may be silent before it loses the input.
    welcome: struct { delivery: Delivery, keep: u16 = 1, credit: u32 = 0, max: u32 = 0, lease_ms: u32 = 0 },
    /// The reason, borrowed from the line.
    refuse: []const u8,

    pub fn format(a: Answer, buf: []u8) []const u8 {
        return switch (a) {
            .welcome => |w| blk: {
                var out: std.Io.Writer = .fixed(buf);
                out.print("\xffQNNT/{d} welcome delivery={t}", .{ version, w.delivery }) catch unreachable;
                if (w.delivery == .keep_last) out.print(" keep={d}", .{w.keep}) catch unreachable;
                if (w.credit != 0) out.print(" credit={d} max={d}", .{ w.credit, w.max }) catch unreachable;
                if (w.lease_ms != 0) out.print(" lease_ms={d}", .{w.lease_ms}) catch unreachable;
                out.writeByte('\n') catch unreachable;
                break :blk out.buffered();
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
            var credit: u32 = 0;
            var max: u32 = 0;
            var lease_ms: u32 = 0;
            while (it.next()) |kv| {
                if (std.mem.startsWith(u8, kv, "lease_ms=")) lease_ms = std.fmt.parseInt(u32, kv["lease_ms=".len..], 10) catch return null;
                if (std.mem.startsWith(u8, kv, "delivery=")) delivery = Delivery.parse(kv["delivery=".len..]) orelse return null;
                if (std.mem.startsWith(u8, kv, "keep=")) keep = std.fmt.parseInt(u16, kv["keep=".len..], 10) catch return null;
                if (std.mem.startsWith(u8, kv, "credit=")) credit = std.fmt.parseInt(u32, kv["credit=".len..], 10) catch return null;
                if (std.mem.startsWith(u8, kv, "max=")) max = std.fmt.parseInt(u32, kv["max=".len..], 10) catch return null;
            }
            return .{ .welcome = .{ .delivery = delivery, .keep = keep, .credit = credit, .max = max, .lease_ms = lease_ms } };
        }
        if (std.mem.eql(u8, verb, "refuse")) return .{ .refuse = std.mem.trim(u8, it.rest(), " ") };
        return null;
    }
};

/// The largest window a receiver may grant: a grant rides in a header's 16-bit `count`.
pub const max_credit: u32 = std.math.maxInt(u16);

/// Why a receiver refuses, the first word after `refuse`. A transmitter reports the line.
pub const refuse_framing = "framing";
pub const refuse_schema = "schema";
pub const refuse_delivery = "delivery";
pub const refuse_not_a_receiver = "not_a_receiver";
pub const refuse_not_a_topic = "not_a_topic";
/// An exclusive receiver already held, by a transmitter of the same priority or higher.
pub const refuse_busy = "busy";

/// The body of a `lease_lost` item: why the holder lost an exclusive receiver.
pub const lease_preempted = "preempted";
pub const lease_expired = "expired";

/// A transmitter's first line. Its own verb, not `hello`, so a publisher that is dialled
/// by one by mistake can tell, and a receiver can tell a misdirected subscriber.
pub const Transmit = struct {
    /// The receiver it means to reach; checked against the one it reached.
    name: []const u8,
    /// `told` is the only framing so far. Carried so a later one is refused, not misread.
    framing: []const u8 = "told",
    /// Empty when the transmitter states none, which any receiver accepts.
    schema: []const u8 = "",
    priority: u8 = 0,
    /// What the transmitter insists on, if anything: a receiver declaring the other is a
    /// refusal. Null, written as no `delivery` at all, follows the receiver, whose welcome
    /// says which it is.
    delivery: ?Delivery = null,
    keep: u16 = 1,

    /// The line, newline included, or null if it would not fit in `max_line`.
    pub fn format(t: Transmit, buf: []u8) ?[]const u8 {
        var w: std.Io.Writer = .fixed(buf[0..@min(buf.len, max_line)]);
        w.print("QNNT/{d} transmit {s} framing={s} priority={d}", .{ version, t.name, t.framing, t.priority }) catch return null;
        if (t.delivery) |d| w.print(" delivery={t}", .{d}) catch return null;
        if (t.schema.len != 0) w.print(" schema={s}", .{t.schema}) catch return null;
        w.writeByte('\n') catch return null;
        return w.buffered();
    }

    /// Null for anything that is not a `transmit` of this version or later. Slices borrow
    /// from `line`. Unknown keys are ignored, as in `hello`.
    pub fn parse(line: []const u8) ?Transmit {
        var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
        const magic = it.next() orelse return null;
        if (!std.mem.startsWith(u8, magic, "QNNT/")) return null;
        const v = std.fmt.parseInt(u8, magic["QNNT/".len..], 10) catch return null;
        if (v < version) return null;
        const verb = it.next() orelse return null;
        if (!std.mem.eql(u8, verb, "transmit")) return null;
        var t: Transmit = .{ .name = it.next() orelse return null };
        if (std.mem.indexOfScalar(u8, t.name, '=') != null) return null;
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const key = kv[0..eq];
            const value = kv[eq + 1 ..];
            if (std.mem.eql(u8, key, "framing")) {
                t.framing = value;
            } else if (std.mem.eql(u8, key, "schema")) {
                t.schema = value;
            } else if (std.mem.eql(u8, key, "priority")) {
                t.priority = std.fmt.parseInt(u8, value, 10) catch return null;
            } else if (std.mem.eql(u8, key, "delivery")) {
                t.delivery = Delivery.parse(value) orelse return null;
            } else if (std.mem.eql(u8, key, "keep")) {
                t.keep = std.fmt.parseInt(u16, value, 10) catch return null;
                if (t.keep == 0 or t.keep > max_keep) return null;
            }
        }
        return t;
    }
};

/// Whether `line` is some `QNNT/` handshake line, of any verb: what a publisher refuses when
/// it is not a `hello`, rather than serve it as a subscriber that predates the handshake.
pub fn isHandshakeLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "QNNT/");
}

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

test "a transmit line round-trips, and is neither a hello nor taken for one" {
    var buf: [max_line]u8 = undefined;
    const line = (Transmit{ .name = "arm/targets", .schema = "arm/2", .priority = 7 }).format(&buf).?;
    try testing.expectEqualStrings("QNNT/2 transmit arm/targets framing=told priority=7 schema=arm/2\n", line);
    const t = Transmit.parse(line).?;
    try testing.expectEqualStrings("arm/targets", t.name);
    try testing.expectEqualStrings("told", t.framing);
    try testing.expectEqualStrings("arm/2", t.schema);
    try testing.expectEqual(@as(u8, 7), t.priority);
    try testing.expectEqual(@as(?Delivery, null), t.delivery);
    try testing.expect(Hello.parse(line) == null);
    try testing.expect(Transmit.parse("QNNT/2 hello delivery=strict ring=0\n") == null);
    try testing.expect(isHandshakeLine(line));

    const lossy = Transmit.parse((Transmit{ .name = "x", .delivery = .keep_last }).format(&buf).?).?;
    try testing.expectEqual(@as(?Delivery, .keep_last), lossy.delivery);
    try testing.expectEqualStrings("", lossy.schema);
    try testing.expectEqual(@as(?Delivery, .strict), Transmit.parse("QNNT/2 transmit x delivery=strict\n").?.delivery);
    try testing.expect(Transmit.parse("QNNT/2 transmit x delivery=sometimes\n") == null);

    // A name is required, and a key in its place is not one.
    try testing.expect(Transmit.parse("QNNT/2 transmit\n") == null);
    try testing.expect(Transmit.parse("QNNT/2 transmit framing=told\n") == null);
    try testing.expect(Transmit.parse("QNNT/2 transmit x priority=300\n") == null);
    try testing.expect(Transmit.parse("QNNT/1 transmit x\n") == null);
    // Too long for a handshake line: refused at the source.
    const long_name: [max_line]u8 = @splat('n');
    try testing.expect((Transmit{ .name = &long_name }).format(&buf) == null);
}

test "a receiver's welcome carries the window and the size; a publisher's does not" {
    var buf: [max_line]u8 = undefined;
    const rx = (Answer{ .welcome = .{ .delivery = .strict, .credit = 32, .max = 4096 } }).format(&buf);
    try testing.expectEqualStrings("\xffQNNT/2 welcome delivery=strict credit=32 max=4096\n", rx);
    const w = Answer.parse(rx).?.welcome;
    try testing.expectEqual(@as(u32, 32), w.credit);
    try testing.expectEqual(@as(u32, 4096), w.max);
    const pubw = (Answer{ .welcome = .{ .delivery = .strict } }).format(&buf);
    try testing.expectEqualStrings("\xffQNNT/2 welcome delivery=strict\n", pubw);
    try testing.expectEqual(@as(u32, 0), Answer.parse(pubw).?.welcome.credit);
    const ex = (Answer{ .welcome = .{ .delivery = .strict, .credit = 8, .max = 512, .lease_ms = 200 } }).format(&buf);
    try testing.expectEqualStrings("\xffQNNT/2 welcome delivery=strict credit=8 max=512 lease_ms=200\n", ex);
    try testing.expectEqual(@as(u32, 200), Answer.parse(ex).?.welcome.lease_ms);
    const lossy = (Answer{ .welcome = .{ .delivery = .keep_last, .keep = 4 } }).format(&buf);
    try testing.expectEqualStrings("\xffQNNT/2 welcome delivery=keep_last keep=4\n", lossy);
}

test "a credit item is a bare header whose count is the grant" {
    const b = (Header{ .len = 0, .kind = .credit, .count = 16, .seq = 0 }).encode();
    const h = Header.decode(&b);
    try testing.expectEqual(Kind.credit, h.kind);
    try testing.expectEqual(@as(u16, 16), h.count);
    try testing.expectEqual(@as(u32, 0), h.len);
}
