//! The Internet checksum (RFC 1071): the ones'-complement sum of 16-bit words, folded and
//! inverted. IPv4 headers, ICMP and TCP all use it, TCP over a pseudo-header as well.

const std = @import("std");

/// A running sum, so a header and its payload -- or TCP's pseudo-header -- can be added in
/// pieces of any length, odd ones included.
pub const Sum = struct {
    acc: u32 = 0,
    /// A byte waiting for its partner when a piece had odd length.
    odd: ?u8 = null,

    pub fn add(s: *Sum, bytes: []const u8) void {
        var rest = bytes;
        if (s.odd) |hi| {
            if (rest.len == 0) return;
            s.acc += (@as(u32, hi) << 8) | rest[0];
            s.odd = null;
            rest = rest[1..];
        }
        var i: usize = 0;
        while (i + 1 < rest.len) : (i += 2) s.acc += (@as(u32, rest[i]) << 8) | rest[i + 1];
        if (i < rest.len) s.odd = rest[i];
        // Fold now and then so the accumulator never overflows, whatever the length.
        s.acc = (s.acc & 0xffff) + (s.acc >> 16);
    }

    pub fn addU16(s: *Sum, v: u16) void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .big);
        s.add(&b);
    }

    /// The checksum to write into the header, in network byte order as two bytes.
    pub fn finish(s: Sum) u16 {
        var acc = s.acc;
        if (s.odd) |hi| acc += @as(u32, hi) << 8;
        while (acc > 0xffff) acc = (acc & 0xffff) + (acc >> 16);
        return ~@as(u16, @truncate(acc));
    }
};

pub fn of(bytes: []const u8) u16 {
    var s: Sum = .{};
    s.add(bytes);
    return s.finish();
}

/// True when `bytes`, checksum field included, sums to all ones -- i.e. is intact.
pub fn valid(bytes: []const u8) bool {
    return of(bytes) == 0;
}

test "RFC 1071's worked example" {
    // Section 3: 00 01 f2 03 f4 f5 f6 f7 sums to ddf2, so the checksum is 220d.
    try std.testing.expectEqual(@as(u16, 0x220d), of(&.{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 }));
}

test "a real IPv4 header checks out, and fails when a byte changes" {
    // A captured header (Wikipedia's example), checksum b861 in place.
    var h = [_]u8{ 0x45, 0x00, 0x00, 0x73, 0x00, 0x00, 0x40, 0x00, 0x40, 0x11, 0xb8, 0x61, 0xc0, 0xa8, 0x00, 0x01, 0xc0, 0xa8, 0x00, 0xc7 };
    try std.testing.expect(valid(&h));
    h[10] = 0;
    h[11] = 0;
    try std.testing.expectEqual(@as(u16, 0xb861), of(&h));
    h[15] ^= 1;
    try std.testing.expect(of(&h) != 0xb861);
}

test "summing in odd-length pieces gives the same answer as all at once" {
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var buf: [301]u8 = undefined;
    for (0..200) |_| {
        rand.bytes(&buf);
        const n = rand.intRangeAtMost(usize, 0, buf.len);
        var s: Sum = .{};
        var i: usize = 0;
        while (i < n) {
            const step = rand.intRangeAtMost(usize, 1, 9);
            s.add(buf[i..@min(i + step, n)]);
            i += step;
        }
        try std.testing.expectEqual(of(buf[0..n]), s.finish());
    }
}
