//! Turns a subscription's byte stream back into messages, however the bytes were split.
//!
//! A host subscriber reads through a `std.Io.Reader`; a microcontroller gets whatever
//! segment the network stack delivered, so this is the same framing pushed instead of
//! pulled. Text topics are lines, delivered with their newline as a host delivers them.
//! TOLD topics are frames, sized by `told.frameSize` from at most their first 9 bytes.
//!
//! One buffer of `max` bytes holds the message being assembled. A message longer than that
//! is skipped -- by its declared length for a frame, up to the next newline for a line --
//! and counted, never fatal: the stream stays in step, which a host subscriber, breaking
//! its connection on an oversized frame, does not manage.

const std = @import("std");
const told = @import("told");

pub const Kind = enum { text, frames };

pub const Error = error{
    /// A frame header no TOLD reader can size (a reserved type, or an extension): the
    /// stream is not what it claims to be, and nothing after it can be trusted.
    Malformed,
};

pub fn Parser(comptime max: u32) type {
    return struct {
        const Self = @This();

        kind: Kind,
        buf: [max]u8 = undefined,
        len: u32 = 0,
        /// Bytes still to discard from a message too large for `buf`. For text, nonzero
        /// means "discard to the next newline".
        skipping: u64 = 0,
        oversized: u32 = 0,

        pub fn init(kind: Kind) Self {
            return .{ .kind = kind };
        }

        pub fn reset(p: *Self) void {
            p.len = 0;
            p.skipping = 0;
        }

        /// Consume `bytes`, calling `emit(ctx, message)` for each complete message. The
        /// slice is valid only during the call.
        pub fn feed(
            p: *Self,
            bytes: []const u8,
            ctx: anytype,
            comptime emit: fn (@TypeOf(ctx), []const u8) void,
        ) Error!void {
            switch (p.kind) {
                .text => p.feedText(bytes, ctx, emit),
                .frames => try p.feedFrames(bytes, ctx, emit),
            }
        }

        fn feedText(p: *Self, bytes: []const u8, ctx: anytype, comptime emit: anytype) void {
            var rest = bytes;
            while (rest.len > 0) {
                const nl = std.mem.indexOfScalar(u8, rest, '\n');
                if (p.skipping != 0) {
                    const end = nl orelse return; // still inside the overlong line
                    p.skipping = 0;
                    rest = rest[end + 1 ..];
                    continue;
                }
                const take = if (nl) |i| i + 1 else rest.len;
                if (p.len + take > max) {
                    p.oversized += 1;
                    p.len = 0;
                    if (nl) |i| {
                        rest = rest[i + 1 ..];
                    } else {
                        p.skipping = 1;
                        return;
                    }
                    continue;
                }
                @memcpy(p.buf[p.len .. p.len + take], rest[0..take]);
                p.len += @intCast(take);
                rest = rest[take..];
                if (nl != null) {
                    emit(ctx, p.buf[0..p.len]);
                    p.len = 0;
                }
            }
        }

        fn feedFrames(p: *Self, bytes: []const u8, ctx: anytype, comptime emit: anytype) Error!void {
            var rest = bytes;
            while (rest.len > 0) {
                if (p.skipping != 0) {
                    const n = @min(p.skipping, rest.len);
                    p.skipping -= n;
                    rest = rest[@intCast(n)..];
                    continue;
                }

                // Gather the header first, a byte at a time until it can be sized: at most
                // nine bytes, so the cost is nothing next to the payload.
                const size = told.frameSize(p.buf[0..p.len]) catch return error.Malformed;
                if (size == null) {
                    p.buf[p.len] = rest[0];
                    p.len += 1;
                    rest = rest[1..];
                    const sized = told.frameSize(p.buf[0..p.len]) catch return error.Malformed;
                    if (sized) |total| {
                        if (total > max) {
                            p.oversized += 1;
                            p.skipping = total - p.len;
                            p.len = 0;
                        } else if (total == p.len) {
                            emit(ctx, p.buf[0..p.len]);
                            p.len = 0;
                        }
                    }
                    continue;
                }

                const total: u32 = @intCast(size.?);
                const take = @min(total - p.len, rest.len);
                @memcpy(p.buf[p.len .. p.len + take], rest[0..take]);
                p.len += @intCast(take);
                rest = rest[take..];
                if (p.len == total) {
                    emit(ctx, p.buf[0..p.len]);
                    p.len = 0;
                }
            }
        }
    };
}

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

const Collector = struct {
    out: [4096]u8 = undefined,
    len: usize = 0,
    count: usize = 0,
    sizes: [64]usize = undefined,

    fn emit(c: *Collector, msg: []const u8) void {
        @memcpy(c.out[c.len .. c.len + msg.len], msg);
        c.len += msg.len;
        if (c.count < c.sizes.len) c.sizes[c.count] = msg.len;
        c.count += 1;
    }
};

test "text lines come out whole, with their newline, however the bytes are split" {
    const stream = "one\ntwo two\n\nthree\n";
    for (1..stream.len + 1) |chunk| {
        var p = Parser(64).init(.text);
        var c: Collector = .{};
        var i: usize = 0;
        while (i < stream.len) : (i += chunk) try p.feed(stream[i..@min(i + chunk, stream.len)], &c, Collector.emit);
        try testing.expectEqual(@as(usize, 4), c.count);
        try testing.expectEqualStrings(stream, c.out[0..c.len]);
    }
}

test "an overlong line is skipped and counted, and the next one still arrives" {
    var p = Parser(8).init(.text);
    var c: Collector = .{};
    try p.feed("short\nthis line is far too long for the buffer", &c, Collector.emit);
    try p.feed(" and continues\nok\n", &c, Collector.emit);
    try testing.expectEqual(@as(usize, 2), c.count);
    try testing.expectEqualStrings("short\nok\n", c.out[0..c.len]);
    try testing.expectEqual(@as(u32, 1), p.oversized);
}

fn encodeSample(buf: *std.ArrayList(u8), seq: u64, blob_len: usize) !void {
    var e = told.Encoder.init(testing.allocator, buf);
    const o = try e.beginObject();
    try e.writeKey("seq");
    try e.writeUint(seq);
    try e.writeKey("data");
    const blob = try testing.allocator.alloc(u8, blob_len);
    defer testing.allocator.free(blob);
    for (blob, 0..) |*b, i| b.* = @truncate(i);
    try e.writeBuffer(blob);
    try e.end(o);
}

test "TOLD frames match what a host reader decodes, for every split, and big ones are skipped" {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    const lens = [_]usize{ 0, 1, 7, 300, 2000, 40 }; // 2000 exceeds the parser's buffer
    for (lens, 0..) |n, i| try encodeSample(&stream, i, n);

    // The reference: the host's own pull reader, frame by frame.
    var reference: [lens.len][]const u8 = undefined;
    {
        var r: std.Io.Reader = .fixed(stream.items);
        var off: usize = 0;
        for (&reference) |*ref| {
            var one: std.ArrayList(u8) = .empty;
            defer one.deinit(testing.allocator);
            const f = try told.readFrame(&r, testing.allocator, &one, 1 << 20);
            ref.* = stream.items[off .. off + f.raw.len];
            off += f.raw.len;
        }
    }

    for ([_]usize{ 1, 2, 3, 5, 9, 64, 1000, stream.items.len }) |chunk| {
        var p = Parser(1024).init(.frames);
        var c: Collector = .{};
        var i: usize = 0;
        while (i < stream.items.len) : (i += chunk) try p.feed(stream.items[i..@min(i + chunk, stream.items.len)], &c, Collector.emit);
        try testing.expectEqual(@as(usize, lens.len - 1), c.count);
        try testing.expectEqual(@as(u32, 1), p.oversized);
        var off: usize = 0;
        var k: usize = 0;
        for (reference) |ref| {
            if (ref.len > 1024) continue;
            try testing.expectEqualSlices(u8, ref, c.out[off .. off + ref.len]);
            off += ref.len;
            k += 1;
        }
    }
}

test "a reserved frame type breaks the stream instead of being guessed at" {
    var p = Parser(64).init(.frames);
    var c: Collector = .{};
    // 0xF0-0xFF is TOLD's extended family, which this framing cannot size.
    try testing.expectError(error.Malformed, p.feed(&.{0xF5}, &c, Collector.emit));
}

test "fuzz: random splits of random valid streams reproduce the reference exactly" {
    var prng = std.Random.DefaultPrng.init(0x9e3779b97f4a7c15);
    const rand = prng.random();
    for (0..200) |_| {
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(testing.allocator);
        const frames = rand.intRangeAtMost(usize, 1, 12);
        var fitting: usize = 0;
        var expected_bytes: std.ArrayList(u8) = .empty;
        defer expected_bytes.deinit(testing.allocator);
        for (0..frames) |i| {
            const before = stream.items.len;
            try encodeSample(&stream, i, rand.intRangeAtMost(usize, 0, 600));
            const frame = stream.items[before..];
            if (frame.len <= 256) {
                fitting += 1;
                try expected_bytes.appendSlice(testing.allocator, frame);
            }
        }
        var p = Parser(256).init(.frames);
        var c: Collector = .{};
        var i: usize = 0;
        while (i < stream.items.len) {
            const n = rand.intRangeAtMost(usize, 1, 40);
            try p.feed(stream.items[i..@min(i + n, stream.items.len)], &c, Collector.emit);
            i += n;
        }
        try testing.expectEqual(fitting, c.count);
        try testing.expectEqualSlices(u8, expected_bytes.items, c.out[0..c.len]);
        try testing.expectEqual(@as(u32, @intCast(frames - fitting)), p.oversized);
    }
}

test "fuzz: arbitrary bytes never crash the parser" {
    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();
    var junk: [512]u8 = undefined;
    for (0..2000) |_| {
        rand.bytes(&junk);
        const n = rand.intRangeAtMost(usize, 0, junk.len);
        inline for (.{ Kind.frames, Kind.text }) |kind| {
            var p = Parser(128).init(kind);
            var c: Collector = .{ .out = undefined };
            var i: usize = 0;
            while (i < n) {
                const step = rand.intRangeAtMost(usize, 1, 17);
                p.feed(junk[i..@min(i + step, n)], &c, struct {
                    fn sink(_: *Collector, _: []const u8) void {}
                }.sink) catch break;
                i += step;
            }
        }
    }
}
