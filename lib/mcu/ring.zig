//! A topic's outgoing messages: written once, read by every subscriber at its own pace.
//!
//! Records are a 4-byte little-endian length followed by the message, back to back, and
//! may wrap around the end of the buffer. Only the message bytes go on the wire; the length
//! is what lets a reader tell where one message ends, so a lagging subscriber can be moved
//! forward by whole messages and never into the middle of one.
//!
//! Positions are free-running u32s compared by wrapping distance, which keeps them
//! single-word on a 32-bit microcontroller and bounds a ring at 2 GiB. Readers' positions
//! live with the readers; the ring only knows where it writes.

const std = @import("std");

pub const header_bytes = 4;

pub fn Ring(comptime capacity: u32) type {
    comptime {
        if (!std.math.isPowerOfTwo(capacity)) @compileError("ring capacity must be a power of two");
        if (capacity > 1 << 31) @compileError("ring capacity is limited to 2 GiB");
    }

    return struct {
        const Self = @This();
        pub const size = capacity;
        const mask = capacity - 1;

        buf: [capacity]u8 = undefined,
        /// Where the next record goes.
        head: u32 = 0,

        /// Bytes between `pos` and the write position: what a reader at `pos` has not yet
        /// taken, headers included.
        pub fn pending(r: *const Self, pos: u32) u32 {
            return r.head -% pos;
        }

        /// Append one record. The caller has made room: `pending(oldest reader)` plus
        /// `header_bytes + msg.len` must fit in `capacity`.
        pub fn append(r: *Self, msg: []const u8) void {
            std.debug.assert(msg.len <= capacity - header_bytes);
            var len_le: [header_bytes]u8 = undefined;
            std.mem.writeInt(u32, &len_le, @intCast(msg.len), .little);
            r.put(r.head, &len_le);
            r.put(r.head +% header_bytes, msg);
            r.head +%= @intCast(header_bytes + msg.len);
        }

        /// The length in the record header at `pos`.
        pub fn lengthAt(r: *const Self, pos: u32) u32 {
            var len_le: [header_bytes]u8 = undefined;
            for (&len_le, 0..) |*b, i| b.* = r.buf[(pos +% @as(u32, @intCast(i))) & mask];
            return std.mem.readInt(u32, &len_le, .little);
        }

        /// The longest contiguous run of up to `max` bytes starting at `pos`: the rest
        /// follows from the start of the buffer.
        pub fn contiguous(r: *const Self, pos: u32, max: u32) []const u8 {
            const start = pos & mask;
            const n = @min(max, capacity - start);
            return r.buf[start .. start + n];
        }

        /// How many whole records lie between `pos`, which must be on a record boundary,
        /// and the write position.
        pub fn recordsFrom(r: *const Self, pos: u32) u32 {
            var p = pos;
            var n: u32 = 0;
            while (p != r.head) : (n += 1) p +%= header_bytes + r.lengthAt(p);
            return n;
        }

        fn put(r: *Self, pos: u32, bytes: []const u8) void {
            const start = pos & mask;
            const first = @min(bytes.len, capacity - start);
            @memcpy(r.buf[start .. start + first], bytes[0..first]);
            @memcpy(r.buf[0 .. bytes.len - first], bytes[first..]);
        }
    };
}

test "records wrap around the end and read back intact" {
    var r: Ring(16) = .{};
    r.head = 10; // so the second record's header straddles the end
    const start = r.head;
    r.append("ab");
    r.append("xyz");
    try std.testing.expectEqual(@as(u32, 2), r.lengthAt(start));
    const second = start +% header_bytes + 2;
    try std.testing.expectEqual(@as(u32, 3), r.lengthAt(second));
    try std.testing.expectEqual(@as(u32, 2), r.recordsFrom(start));

    // Gather the second payload across the wrap the way a sender does.
    var got: [3]u8 = undefined;
    var pos = second +% header_bytes;
    var n: usize = 0;
    while (n < 3) {
        const piece = r.contiguous(pos, @intCast(3 - n));
        @memcpy(got[n .. n + piece.len], piece);
        n += piece.len;
        pos +%= @intCast(piece.len);
    }
    try std.testing.expectEqualStrings("xyz", &got);
    try std.testing.expectEqual(r.head, pos);
}

test "positions keep working across the u32 wrap" {
    var r: Ring(64) = .{};
    r.head = std.math.maxInt(u32) - 5;
    const start = r.head;
    r.append("hello");
    try std.testing.expectEqual(@as(u32, 9), r.pending(start));
    try std.testing.expectEqual(@as(u32, 5), r.lengthAt(start));
    try std.testing.expectEqual(@as(u32, 1), r.recordsFrom(start));
}
