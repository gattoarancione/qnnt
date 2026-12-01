//! The signed time exchange on a federation connection, which gives a peer -- above all a
//! clockless microcontroller -- the gateway's time, and proves the gateway holds the
//! cluster key. See proposals/mcu-main-loop.md, "Time reference from the gateway".
//!
//! It rides on the existing handshake, and every addition is one an older build ignores:
//!
//!     gateway → peer   fed-nonce <sn>
//!     peer → gateway   fed-auth <HMAC(K, sn)> cn=<cn>                 peer notes t1
//!     gateway → peer   ok t2=<µs> t3=<µs> sig=<hex>                   peer notes t4
//!
//! and is refreshed on the open connection with
//!
//!     peer → gateway   fed-time <cn'>
//!     gateway → peer   fed-time t2=<µs> t3=<µs> sig=<hex>
//!
//! `sn` is the gateway's nonce for the connection, `cn` a fresh nonce of the peer's for
//! each exchange, `t2` and `t3` the gateway's real clock when the request arrived and just
//! before the reply left, and `sig` is
//!
//!     HMAC-SHA256(K, "qnnt-time-v1" ‖ sn ‖ cn ‖ be64(t2) ‖ be64(t3))
//!
//! Binding both nonces means a reply can be neither replayed (the peer's nonce is fresh)
//! nor carried into another connection (the gateway's is). An older gateway ignores `cn=`
//! and answers a bare `ok`, and answers `fed-time` with `error: unknown federation
//! command`; an older peer sends no `cn=` and gets the bare `ok` it expects.

const std = @import("std");

pub const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
pub const Nonce = [16]u8;
pub const Signature = [Hmac.mac_length]u8;

pub const refresh_verb = "fed-time";
const domain = "qnnt-time-v1";

/// The gateway's half of one exchange.
pub const Reply = struct {
    t2_us: u64,
    t3_us: u64,
    sig: Signature,

    /// `t2=… t3=… sig=…` in any order, from a tokenizer positioned after the verb (`ok`
    /// or `fed-time`). Unknown `key=value` tokens are skipped, so the reply can grow.
    /// Null when any of the three is missing or malformed -- which is also what a bare
    /// `ok` from an older gateway gives.
    pub fn parseFields(it: *std.mem.TokenIterator(u8, .any)) ?Reply {
        var t2: ?u64 = null;
        var t3: ?u64 = null;
        var sig: ?Signature = null;
        while (it.next()) |token| {
            const eq = std.mem.indexOfScalar(u8, token, '=') orelse continue;
            const name = token[0..eq];
            const value = token[eq + 1 ..];
            if (std.mem.eql(u8, name, "t2")) {
                t2 = std.fmt.parseInt(u64, value, 10) catch return null;
            } else if (std.mem.eql(u8, name, "t3")) {
                t3 = std.fmt.parseInt(u64, value, 10) catch return null;
            } else if (std.mem.eql(u8, name, "sig")) {
                var bytes: Signature = undefined;
                if (value.len != bytes.len * 2) return null;
                _ = std.fmt.hexToBytes(&bytes, value) catch return null;
                sig = bytes;
            }
        }
        return .{ .t2_us = t2 orelse return null, .t3_us = t3 orelse return null, .sig = sig orelse return null };
    }

    /// The fields after the verb, without a newline: `"ok {f}\n"` writes a whole reply.
    pub fn format(r: Reply, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("t2={d} t3={d} sig={x}", .{ r.t2_us, r.t3_us, r.sig });
    }
};

pub fn sign(key: []const u8, server_nonce: Nonce, client_nonce: Nonce, t2_us: u64, t3_us: u64) Signature {
    var mac = Hmac.init(key);
    mac.update(domain);
    mac.update(&server_nonce);
    mac.update(&client_nonce);
    var times: [16]u8 = undefined;
    std.mem.writeInt(u64, times[0..8], t2_us, .big);
    std.mem.writeInt(u64, times[8..16], t3_us, .big);
    mac.update(&times);
    var out: Signature = undefined;
    mac.final(&out);
    return out;
}

/// The gateway's reply for one exchange, signed.
pub fn reply(key: []const u8, server_nonce: Nonce, client_nonce: Nonce, t2_us: u64, t3_us: u64) Reply {
    return .{ .t2_us = t2_us, .t3_us = t3_us, .sig = sign(key, server_nonce, client_nonce, t2_us, t3_us) };
}

/// Whether `r` was signed with `key` for exactly these two nonces. Constant-time.
pub fn verify(key: []const u8, server_nonce: Nonce, client_nonce: Nonce, r: Reply) bool {
    const expected = sign(key, server_nonce, client_nonce, r.t2_us, r.t3_us);
    return std.crypto.timing_safe.eql(Signature, expected, r.sig);
}

/// The `cn=<hex>` token of a `fed-auth` line, from a tokenizer positioned after the mac.
/// Null when absent or malformed, which the gateway treats as an older peer.
pub fn parseClientNonce(it: *std.mem.TokenIterator(u8, .any)) ?Nonce {
    while (it.next()) |token| {
        if (!std.mem.startsWith(u8, token, "cn=")) continue;
        return parseNonceHex(token["cn=".len..]);
    }
    return null;
}

pub fn parseNonceHex(text: []const u8) ?Nonce {
    var n: Nonce = undefined;
    if (text.len != n.len * 2) return null;
    _ = std.fmt.hexToBytes(&n, text) catch return null;
    return n;
}

/// One measurement, as in NTP. `t1` and `t4` are the peer's clock when it sent the request
/// and when the reply arrived; `t2` and `t3` the gateway's.
pub const Sample = struct {
    /// Gateway clock minus peer clock.
    offset_us: i64,
    /// The round trip, less the gateway's own time between `t2` and `t3`.
    delay_us: u64,

    /// The true offset lies within ± this of `offset_us`.
    pub fn errorBoundUs(s: Sample) u64 {
        return s.delay_us / 2 + s.delay_us % 2;
    }
};

pub fn sample(t1_us: u64, r: Reply, t4_us: u64) Sample {
    const t1: i128 = t1_us;
    const t2: i128 = r.t2_us;
    const t3: i128 = r.t3_us;
    const t4: i128 = t4_us;
    const offset = @divFloor((t2 - t1) + (t3 - t4), 2);
    const delay = (t4 - t1) - (t3 - t2);
    return .{
        .offset_us = std.math.cast(i64, offset) orelse if (offset < 0) std.math.minInt(i64) else std.math.maxInt(i64),
        // Negative only when a clock stepped mid-exchange; a sample that says so is
        // worthless, and the caller's filter drops it as an infinitely long round trip.
        .delay_us = if (delay < 0) std.math.maxInt(u64) else std.math.cast(u64, delay) orelse std.math.maxInt(u64),
    };
}

/// The best of the last few samples: the one with the shortest round trip, since queuing
/// delay only ever lengthens it, and a longer path is a looser bound. Owned by whoever
/// takes the samples; not thread-safe.
pub const Filter = struct {
    pub const capacity = 8;

    samples: [capacity]Sample = undefined,
    len: usize = 0,
    next: usize = 0,

    pub fn add(f: *Filter, s: Sample) void {
        if (s.delay_us == std.math.maxInt(u64)) return;
        f.samples[f.next] = s;
        f.next = (f.next + 1) % capacity;
        f.len = @min(f.len + 1, capacity);
    }

    /// On a tie the newest wins, so a clock that really moved is followed as soon as a
    /// sample shows it with no worse a path than the old ones had.
    pub fn best(f: *const Filter) ?Sample {
        if (f.len == 0) return null;
        const oldest = (f.next + capacity - f.len) % capacity;
        var pick = f.samples[oldest];
        for (1..f.len) |i| {
            const s = f.samples[(oldest + i) % capacity];
            if (s.delay_us <= pick.delay_us) pick = s;
        }
        return pick;
    }
};

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;
const test_key = "cluster-key";
const sn: Nonce = @splat(0x5a);
const cn: Nonce = @splat(0xc3);

test "a signed reply verifies, round-trips through text, and binds both nonces" {
    const r = reply(test_key, sn, cn, 1_764_604_800_000_000, 1_764_604_800_000_120);
    try testing.expect(verify(test_key, sn, cn, r));

    var buf: [160]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("ok {f}\n", .{r});
    var it = std.mem.tokenizeAny(u8, w.buffered(), " \t\r\n");
    try testing.expectEqualStrings("ok", it.next().?);
    const back = Reply.parseFields(&it).?;
    try testing.expectEqual(r.t2_us, back.t2_us);
    try testing.expectEqual(r.t3_us, back.t3_us);
    try testing.expect(verify(test_key, sn, cn, back));

    // Replayed against a fresh client nonce, carried into another connection, or checked
    // with another key: refused.
    try testing.expect(!verify(test_key, sn, @splat(0xc4), r));
    try testing.expect(!verify(test_key, @splat(0x5b), cn, r));
    try testing.expect(!verify("other-key", sn, cn, r));
}

test "a reply whose time was altered no longer verifies" {
    var r = reply(test_key, sn, cn, 1000, 1100);
    r.t2_us += 1;
    try testing.expect(!verify(test_key, sn, cn, r));
    r = reply(test_key, sn, cn, 1000, 1100);
    r.sig[31] ^= 1;
    try testing.expect(!verify(test_key, sn, cn, r));
}

test "reply fields parse in any order, skip unknown keys, and refuse a bare ok" {
    const sig_hex = "00" ** 32;
    var it = std.mem.tokenizeAny(u8, "sig=" ++ sig_hex ++ " future=1 t3=9 t2=8\n", " \t\r\n");
    const r = Reply.parseFields(&it).?;
    try testing.expectEqual(@as(u64, 8), r.t2_us);
    try testing.expectEqual(@as(u64, 9), r.t3_us);

    for ([_][]const u8{
        "",
        "\n",
        "t2=1 t3=2",
        "t2=1 sig=" ++ sig_hex,
        "t2=x t3=2 sig=" ++ sig_hex,
        "t2=1 t3=2 sig=abcd",
    }) |text| {
        var bad = std.mem.tokenizeAny(u8, text, " \t\r\n");
        try testing.expect(Reply.parseFields(&bad) == null);
    }
}

test "the client nonce is found after the mac, and absent from an older peer" {
    var it = std.mem.tokenizeAny(u8, "cn=c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3\n", " \t\r\n");
    try testing.expectEqualSlices(u8, &cn, &parseClientNonce(&it).?);
    var old = std.mem.tokenizeAny(u8, "\n", " \t\r\n");
    try testing.expect(parseClientNonce(&old) == null);
    var short = std.mem.tokenizeAny(u8, "cn=c3c3", " \t\r\n");
    try testing.expect(parseClientNonce(&short) == null);
}

test "a sample recovers an injected clock offset within its stated bound" {
    // The gateway's clock runs 5 s ahead of the peer's. The request takes 300 µs out and
    // 500 µs back -- asymmetric on purpose -- and the gateway spends 40 µs on it.
    const skew: u64 = 5_000_000;
    const t1: u64 = 1_000_000;
    const t2 = t1 + 300 + skew;
    const t3 = t2 + 40;
    const t4 = t3 - skew + 500;
    const s = sample(t1, .{ .t2_us = t2, .t3_us = t3, .sig = undefined }, t4);
    try testing.expectEqual(@as(u64, 800), s.delay_us);
    const err = @abs(s.offset_us - @as(i64, skew));
    try testing.expect(err <= s.errorBoundUs());
    try testing.expectEqual(@as(i64, skew - 100), s.offset_us); // the asymmetry, halved

    // Behind instead of ahead.
    const t1b: u64 = 20_000_000;
    const b = sample(t1b, .{ .t2_us = t1b + 300 - skew, .t3_us = t1b + 340 - skew, .sig = undefined }, t1b + 840);
    try testing.expect(@abs(b.offset_us + @as(i64, skew)) <= b.errorBoundUs());
}

test "the filter keeps the shortest round trip and drops impossible samples" {
    var f: Filter = .{};
    try testing.expect(f.best() == null);
    f.add(.{ .offset_us = 10, .delay_us = 900 });
    f.add(.{ .offset_us = 3, .delay_us = 200 });
    f.add(.{ .offset_us = 50, .delay_us = 5000 });
    f.add(.{ .offset_us = 999, .delay_us = std.math.maxInt(u64) }); // a stepped clock
    try testing.expectEqual(@as(i64, 3), f.best().?.offset_us);

    // Equal round trips: the newer sample wins.
    f.add(.{ .offset_us = 4, .delay_us = 200 });
    try testing.expectEqual(@as(i64, 4), f.best().?.offset_us);

    // Old samples age out of the window.
    for (0..Filter.capacity) |_| f.add(.{ .offset_us = 7, .delay_us = 400 });
    try testing.expectEqual(@as(i64, 7), f.best().?.offset_us);

    // A clock stepped mid-exchange gives a negative round trip.
    const stepped = sample(1000, .{ .t2_us = 5000, .t3_us = 9000, .sig = undefined }, 2000);
    try testing.expectEqual(std.math.maxInt(u64), stepped.delay_us);
}
