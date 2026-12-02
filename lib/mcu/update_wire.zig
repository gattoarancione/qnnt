//! The live update's messages on the bus, as TOLD objects, for both ends: the node decodes
//! what arrives on `<node>/update` and encodes its state for `<node>/update/state`; the host
//! tool does the reverse.
//!
//!   {"op": "begin", "header": <256-byte buffer>}
//!   {"op": "chunk", "at": <payload offset>, "data": <buffer, up to 1 KiB>}
//!   {"op": "apply"}
//!
//!   {"phase": "receiving", "written": n, "total": n, "slot": 0|1, "version": n,
//!    "digest": <32-byte buffer>, "fault": "none", "trial": false}
//!
//! Unknown keys are ignored in both directions, so either side can grow fields.

const std = @import("std");
const Told = @import("told");
const update = @import("update/update.zig");
const image = update.image;
const updater = update.updater;

pub const max_chunk = 1024;
/// Room for the largest message: a full chunk with its keys and framing.
pub const max_message = max_chunk + 64;

pub const Message = union(enum) {
    begin: *const [image.header_size]u8,
    chunk: struct { at: u32, data: []const u8 },
    apply,
};

pub const DecodeError = error{Malformed};

/// What arrived on `<node>/update`. Slices point into `bytes`.
pub fn decode(bytes: []const u8) DecodeError!Message {
    const frame = Told.decode(bytes) catch return error.Malformed;
    var it = frame.objectIterator() catch return error.Malformed;
    var op: []const u8 = "";
    var header: ?[]const u8 = null;
    var at: ?u64 = null;
    var data: ?[]const u8 = null;
    while (it.next() catch return error.Malformed) |kv| {
        if (std.mem.eql(u8, kv.key, "op")) {
            op = kv.value.asString() catch return error.Malformed;
        } else if (std.mem.eql(u8, kv.key, "header")) {
            header = kv.value.asBytes() catch return error.Malformed;
        } else if (std.mem.eql(u8, kv.key, "at")) {
            at = kv.value.asUint() catch return error.Malformed;
        } else if (std.mem.eql(u8, kv.key, "data")) {
            data = kv.value.asBytes() catch return error.Malformed;
        }
    }
    if (std.mem.eql(u8, op, "begin")) {
        const h = header orelse return error.Malformed;
        if (h.len != image.header_size) return error.Malformed;
        return .{ .begin = h[0..image.header_size] };
    }
    if (std.mem.eql(u8, op, "chunk")) {
        const a = at orelse return error.Malformed;
        const d = data orelse return error.Malformed;
        if (a > std.math.maxInt(u32) or d.len > max_chunk) return error.Malformed;
        return .{ .chunk = .{ .at = @intCast(a), .data = d } };
    }
    if (std.mem.eql(u8, op, "apply")) return .apply;
    return error.Malformed;
}

/// Encoding into a caller's buffer, with no heap: TOLD's encoder works on a fixed list.
const Writer = struct {
    scratch: [256]u8 = undefined,
    fba: std.heap.FixedBufferAllocator = undefined,
    list: std.ArrayList(u8),
    enc: Told.Encoder = undefined,

    fn start(w: *Writer) void {
        w.fba = .init(&w.scratch);
        w.enc = Told.Encoder.init(w.fba.allocator(), &w.list);
    }
};

pub const EncodeError = error{NoSpace};

fn encodeWith(out: []u8, comptime body: anytype, args: anytype) EncodeError![]u8 {
    var w: Writer = .{ .list = std.ArrayList(u8).initBuffer(out) };
    w.start();
    const o = w.enc.beginObject() catch return error.NoSpace;
    body(&w.enc, args) catch return error.NoSpace;
    w.enc.end(o) catch return error.NoSpace;
    return w.list.items;
}

pub fn encodeBegin(out: []u8, header: *const [image.header_size]u8) EncodeError![]u8 {
    return encodeWith(out, struct {
        fn f(e: *Told.Encoder, h: *const [image.header_size]u8) !void {
            try e.writeKey("op");
            try e.writeString("begin");
            try e.writeKey("header");
            try e.writeBuffer(h);
        }
    }.f, header);
}

pub fn encodeChunk(out: []u8, at: u32, data: []const u8) EncodeError![]u8 {
    std.debug.assert(data.len <= max_chunk);
    return encodeWith(out, struct {
        fn f(e: *Told.Encoder, a: struct { u32, []const u8 }) !void {
            try e.writeKey("op");
            try e.writeString("chunk");
            try e.writeKey("at");
            try e.writeUint(a[0]);
            try e.writeKey("data");
            try e.writeBuffer(a[1]);
        }
    }.f, .{ at, data });
}

pub fn encodeApply(out: []u8) EncodeError![]u8 {
    return encodeWith(out, struct {
        fn f(e: *Told.Encoder, _: void) !void {
            try e.writeKey("op");
            try e.writeString("apply");
        }
    }.f, {});
}

pub fn encodeStatus(out: []u8, s: updater.Status) EncodeError![]u8 {
    return encodeWith(out, struct {
        fn f(e: *Told.Encoder, st: updater.Status) !void {
            try e.writeKey("phase");
            try e.writeString(@tagName(st.phase));
            try e.writeKey("written");
            try e.writeUint(st.written);
            try e.writeKey("total");
            try e.writeUint(st.total);
            try e.writeKey("slot");
            try e.writeUint(st.slot);
            try e.writeKey("version");
            try e.writeUint(st.running_version);
            try e.writeKey("digest");
            try e.writeBuffer(&st.digest);
            try e.writeKey("fault");
            try e.writeString(@tagName(st.fault));
            try e.writeKey("trial");
            try e.writeBool(st.trial);
        }
    }.f, s);
}

/// The host tool's view of a state message.
pub fn decodeStatus(bytes: []const u8) DecodeError!updater.Status {
    return statusFromFrame(Told.decode(bytes) catch return error.Malformed);
}

/// The same, from a frame a host subscriber was handed already decoded.
pub fn statusFromFrame(frame: Told.Frame) DecodeError!updater.Status {
    var it = frame.objectIterator() catch return error.Malformed;
    var s: updater.Status = .{ .phase = .idle, .written = 0, .total = 0, .slot = 0, .running_version = 0, .digest = @splat(0), .fault = .none };
    while (it.next() catch return error.Malformed) |kv| {
        const k = kv.key;
        const v = kv.value;
        if (std.mem.eql(u8, k, "phase")) {
            s.phase = std.meta.stringToEnum(updater.Phase, v.asString() catch return error.Malformed) orelse return error.Malformed;
        } else if (std.mem.eql(u8, k, "fault")) {
            s.fault = std.meta.stringToEnum(updater.Fault, v.asString() catch return error.Malformed) orelse return error.Malformed;
        } else if (std.mem.eql(u8, k, "written")) {
            s.written = std.math.cast(u32, v.asUint() catch return error.Malformed) orelse return error.Malformed;
        } else if (std.mem.eql(u8, k, "total")) {
            s.total = std.math.cast(u32, v.asUint() catch return error.Malformed) orelse return error.Malformed;
        } else if (std.mem.eql(u8, k, "slot")) {
            s.slot = std.math.cast(u1, v.asUint() catch return error.Malformed) orelse return error.Malformed;
        } else if (std.mem.eql(u8, k, "version")) {
            s.running_version = v.asUint() catch return error.Malformed;
        } else if (std.mem.eql(u8, k, "trial")) {
            s.trial = v.asBool() catch return error.Malformed;
        } else if (std.mem.eql(u8, k, "digest")) {
            const d = v.asBytes() catch return error.Malformed;
            if (d.len != 32) return error.Malformed;
            @memcpy(&s.digest, d);
        }
    }
    return s;
}

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

test "every message round-trips, and the state too" {
    var buf: [max_message]u8 = undefined;
    var header: [image.header_size]u8 = undefined;
    for (&header, 0..) |*b, i| b.* = @truncate(i * 7);
    switch (try decode(try encodeBegin(&buf, &header))) {
        .begin => |h| try testing.expectEqualSlices(u8, &header, h),
        else => return error.TestUnexpectedResult,
    }
    var data: [max_chunk]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i);
    switch (try decode(try encodeChunk(&buf, 123_456, &data))) {
        .chunk => |c| {
            try testing.expectEqual(@as(u32, 123_456), c.at);
            try testing.expectEqualSlices(u8, &data, c.data);
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(Message.apply, try decode(try encodeApply(&buf)));

    const st: updater.Status = .{ .phase = .verifying, .written = 40_000, .total = 40_000, .slot = 1, .running_version = 7, .digest = @splat(0xAB), .fault = .none, .trial = true };
    try testing.expectEqualDeep(st, try decodeStatus(try encodeStatus(&buf, st)));
}

test "malformed and hostile messages are refused, never trusted" {
    var buf: [max_message]u8 = undefined;
    var short: [image.header_size - 1]u8 = @splat(0);
    // A begin whose header is the wrong size.
    var w: Writer = .{ .list = std.ArrayList(u8).initBuffer(&buf) };
    w.start();
    const o = try w.enc.beginObject();
    try w.enc.writeKey("op");
    try w.enc.writeString("begin");
    try w.enc.writeKey("header");
    try w.enc.writeBuffer(&short);
    try w.enc.end(o);
    try testing.expectError(error.Malformed, decode(w.list.items));
    // Unknown op, garbage, and a truncated chunk.
    try testing.expectError(error.Malformed, decode("not told at all"));
    const chunk = try encodeChunk(&buf, 0, "abc");
    for (0..chunk.len) |n| _ = decode(chunk[0..n]) catch {};
    var prng = std.Random.DefaultPrng.init(5);
    var junk: [64]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&junk);
        _ = decode(&junk) catch {};
        _ = decodeStatus(&junk) catch {};
    }
}
