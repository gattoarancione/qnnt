//! The uplink protocol between a junction and the parties that dial it
//! (proposals/junction.md): framing, the lines on channel 0, and the handshake's MACs.
//! Pure, with no allocator and no I/O, so the junction, `qnnt-uplink`, and later the
//! library and the MCU core all parse the same bytes the same way.
//!
//! One TCP connection carries many channels. Every frame is
//!
//!     u32 length (big-endian, of what follows) · u8 type · u32 channel (big-endian) · payload
//!
//! Type 1 is a `line`, text with no newline, and only ever on channel 0. Type 2 is `data`,
//! one whole message, and never on channel 0. A reader skips a type it does not know.
//!
//! Channels are allocated by whoever opens them. An uplink numbers its own from 1 up; the
//! junction sets the top bit on the ones it opens (`match`, `call`), so the two never
//! collide and neither has to ask.
//!
//! The handshake, before anything else, as lines:
//!
//!     J: jct-hello 1 nonce=<32 hex>
//!     U: jct-auth node=<node id> key=<key id> mac=<64 hex> nonce=<32 hex> max_frame=<n>
//!     J: jct-ok mac=<64 hex> max_frame=<n> time=<µs>
//!
//! where the uplink's mac is HMAC-SHA256(K, "qnnt-jct-auth-v1" ‖ nonce_J ‖ node) and the
//! junction's HMAC-SHA256(K, "qnnt-jct-ok-v1" ‖ nonce_J ‖ nonce_U ‖ node). The labels keep
//! one side's MAC from ever being usable as the other's, and binding both nonces keeps a
//! junction's answer from being replayed into another connection. A wrong MAC is answered
//! by closing, after a delay, with no reason given.
//!
//! Then declarations, both ways (see `Line`). Data for a topic flows only after the
//! junction says `want`: a publisher declares, then stays silent until someone somewhere
//! subscribes.

const std = @import("std");

pub const version: u8 = 1;

/// The well-known port, after the registry's 2222 and federation's 2223.
pub const default_port: u16 = 2224;

pub const header_len = 9;

/// The largest frame either side accepts before `jct-ok` has settled the real limit:
/// enough for the handshake lines, small enough that an unauthenticated peer cannot make
/// the junction buffer much.
pub const preauth_max_frame: u32 = 1024;

/// The bit the junction sets on the channels it opens.
pub const junction_channel_bit: u32 = 0x8000_0000;

/// Longest name a declaration may carry: a topic, a procedure or a glob.
pub const max_name = 255;

pub const FrameType = enum(u8) {
    line = 1,
    data = 2,
    _,
};

pub const Frame = struct {
    type: FrameType,
    channel: u32,
    payload: []const u8,
    /// Bytes the frame took in the buffer, header included.
    size: usize,
};

pub const DecodeError = error{
    /// The length field is above the negotiated limit, or too small to hold a header.
    /// Nothing after it can be trusted to be in step, so the connection ends.
    BadLength,
    /// A line on a channel other than 0, or data on channel 0.
    BadChannel,
};

/// The header of a frame carrying `payload_len` bytes.
pub fn header(frame_type: FrameType, channel: u32, payload_len: usize) [header_len]u8 {
    var h: [header_len]u8 = undefined;
    std.mem.writeInt(u32, h[0..4], @intCast(payload_len + 5), .big);
    h[4] = @intFromEnum(frame_type);
    std.mem.writeInt(u32, h[5..9], channel, .big);
    return h;
}

/// The next whole frame at the start of `buf`, or null when more bytes are needed.
/// `max_payload` bounds the payload, so a peer cannot announce a frame larger than it may
/// send and make the reader wait, buffering, for it.
pub fn decode(buf: []const u8, max_payload: u32) DecodeError!?Frame {
    if (buf.len < 4) return null;
    const len = std.mem.readInt(u32, buf[0..4], .big);
    if (len < 5 or len - 5 > max_payload) return error.BadLength;
    if (buf.len < 4 + @as(usize, len)) return null;
    const frame_type: FrameType = @enumFromInt(buf[4]);
    const channel = std.mem.readInt(u32, buf[5..9], .big);
    switch (frame_type) {
        .line => if (channel != 0) return error.BadChannel,
        .data => if (channel == 0) return error.BadChannel,
        _ => {},
    }
    return .{ .type = frame_type, .channel = channel, .payload = buf[9 .. 4 + @as(usize, len)], .size = 4 + @as(usize, len) };
}

// ---------------------------------------------------------------- handshake

pub const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
pub const Nonce = [16]u8;
pub const Mac = [Hmac.mac_length]u8;

const auth_label = "qnnt-jct-auth-v1";
const ok_label = "qnnt-jct-ok-v1";

/// The uplink's proof that it holds `key`, for the junction's nonce.
pub fn authMac(key: []const u8, junction_nonce: Nonce, node: []const u8) Mac {
    var h = Hmac.init(key);
    h.update(auth_label);
    h.update(&junction_nonce);
    h.update(node);
    var out: Mac = undefined;
    h.final(&out);
    return out;
}

/// The junction's proof that it holds `key` too, bound to both nonces.
pub fn okMac(key: []const u8, junction_nonce: Nonce, uplink_nonce: Nonce, node: []const u8) Mac {
    var h = Hmac.init(key);
    h.update(ok_label);
    h.update(&junction_nonce);
    h.update(&uplink_nonce);
    h.update(node);
    var out: Mac = undefined;
    h.final(&out);
    return out;
}

/// Constant-time, so a wrong MAC takes as long to refuse wherever it differs.
pub fn macEql(a: Mac, b: Mac) bool {
    return std.crypto.timing_safe.eql(Mac, a, b);
}

fn parseHex(comptime T: type, text: []const u8) ?T {
    var out: T = undefined;
    if (text.len != out.len * 2) return null;
    _ = std.fmt.hexToBytes(&out, text) catch return null;
    return out;
}

/// A key as the key file and the uplink's configuration write it: hex, at least 16 bytes.
pub fn parseKey(text: []const u8, out: []u8) ?[]const u8 {
    if (text.len % 2 != 0 or text.len / 2 > out.len or text.len < 32) return null;
    return std.fmt.hexToBytes(out, text) catch null;
}

// ---------------------------------------------------------------- lines

pub const Framing = enum { told, lines };
pub const Policy = enum { latest, strict };
pub const Mode = enum { first, gather };

pub const Pub = struct { ch: u32, topic: []const u8, framing: Framing = .told, policy: Policy = .latest };
pub const Sub = struct { ch: u32, glob: []const u8, lazy: bool = false };
pub const Serve = struct { ch: u32, procedure: []const u8, share: bool = false };
pub const Req = struct { ch: u32, target: []const u8, mode: ?Mode = null, timeout_ms: u32 = 5000 };
pub const Procs = struct { ch: u32, glob: []const u8 };
pub const Match = struct { sub_ch: u32, ch: u32, topic: []const u8, framing: Framing };
pub const Offer = struct { ch: u32, procedure: []const u8 };
pub const Call = struct { serve_ch: u32, call_ch: u32 };
pub const From = struct { ch: u32, node: []const u8, procedure: []const u8 };
pub const End = struct { ch: u32, answered: u32, asked: u32 };
pub const Count = struct { ch: u32, n: u64 };
pub const Close = struct { ch: u32, reason: []const u8 = "" };
pub const Hello = struct { version: u8, nonce: Nonce };
pub const Auth = struct { node: []const u8, key_id: []const u8, mac: Mac, nonce: Nonce, max_frame: u32 };
pub const Ok = struct { mac: Mac, max_frame: u32, time_us: u64 };

/// One line on channel 0. `parse` borrows from the text it was given.
pub const Line = union(enum) {
    hello: Hello,
    auth: Auth,
    ok: Ok,
    /// U → J: I publish this topic on `ch`.
    @"pub": Pub,
    /// U → J: deliver what matches. Each topic that does arrives as `match`, then on its
    /// own channel. `lazy=1`: a match carries nothing until the subscriber says `want`.
    sub: Sub,
    /// U → J: I answer this procedure; calls arrive as `call`.
    serve: Serve,
    /// U → J: a request, its payload the next data frame on `ch`.
    req: Req,
    /// U → J: tell me which procedures matching this glob are served (`offer`, `withdraw`).
    procs: Procs,
    /// J → U: a topic matching subscription `sub_ch`, whose messages come on `ch`.
    match: Match,
    offer: Offer,
    withdraw: Offer,
    /// J → U: a request for the procedure served on `serve_ch`; its payload follows on
    /// `call_ch`, and the reply goes back on it, or `close <call_ch> <reason>`.
    call: Call,
    /// J → U: the next data frame on `ch` is a reply, from this node's procedure.
    from: From,
    /// J → U: a request is over.
    end: End,
    /// Both ways: data is wanted on `ch` (J to a publisher; a lazy subscriber to J).
    want: u32,
    quiet: u32,
    /// J → U: whole messages dropped on `ch` by the `latest` policy.
    skipped: Count,
    close: Close,
    ping,
    pong,

    pub fn parse(text: []const u8) ?Line {
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        const verb = it.next() orelse return null;
        const V = enum { @"jct-hello", @"jct-auth", @"jct-ok", @"pub", sub, serve, req, procs, match, offer, withdraw, call, from, end, want, quiet, skipped, close, ping, pong };
        const v = std.meta.stringToEnum(V, verb) orelse return null;
        switch (v) {
            .@"jct-hello" => {
                const ver = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
                var nonce: ?Nonce = null;
                while (it.next()) |t| if (value(t, "nonce")) |x| {
                    nonce = parseHex(Nonce, x) orelse return null;
                };
                return .{ .hello = .{ .version = ver, .nonce = nonce orelse return null } };
            },
            .@"jct-auth" => {
                var a: Auth = .{ .node = "", .key_id = "", .mac = undefined, .nonce = undefined, .max_frame = 0 };
                var seen: u8 = 0;
                while (it.next()) |t| {
                    if (value(t, "node")) |x| {
                        a.node = x;
                        seen |= 1;
                    } else if (value(t, "key")) |x| {
                        a.key_id = x;
                        seen |= 2;
                    } else if (value(t, "mac")) |x| {
                        a.mac = parseHex(Mac, x) orelse return null;
                        seen |= 4;
                    } else if (value(t, "nonce")) |x| {
                        a.nonce = parseHex(Nonce, x) orelse return null;
                        seen |= 8;
                    } else if (value(t, "max_frame")) |x| {
                        a.max_frame = std.fmt.parseInt(u32, x, 10) catch return null;
                        seen |= 16;
                    }
                }
                if (seen != 31 or a.node.len == 0 or a.key_id.len == 0 or a.node.len > 64) return null;
                return .{ .auth = a };
            },
            .@"jct-ok" => {
                var o: Ok = .{ .mac = undefined, .max_frame = 0, .time_us = 0 };
                var seen: u8 = 0;
                while (it.next()) |t| {
                    if (value(t, "mac")) |x| {
                        o.mac = parseHex(Mac, x) orelse return null;
                        seen |= 1;
                    } else if (value(t, "max_frame")) |x| {
                        o.max_frame = std.fmt.parseInt(u32, x, 10) catch return null;
                        seen |= 2;
                    } else if (value(t, "time")) |x| {
                        o.time_us = std.fmt.parseInt(u64, x, 10) catch return null;
                    }
                }
                if (seen != 3) return null;
                return .{ .ok = o };
            },
            .@"pub" => {
                var p: Pub = .{ .ch = chanToken(it.next()) orelse return null, .topic = nameToken(it.next()) orelse return null };
                while (it.next()) |t| {
                    if (value(t, "framing")) |x| p.framing = std.meta.stringToEnum(Framing, x) orelse return null;
                    if (value(t, "policy")) |x| p.policy = std.meta.stringToEnum(Policy, x) orelse return null;
                }
                return .{ .@"pub" = p };
            },
            .sub => {
                var s: Sub = .{ .ch = chanToken(it.next()) orelse return null, .glob = nameToken(it.next()) orelse return null };
                while (it.next()) |t| if (value(t, "lazy")) |x| {
                    s.lazy = std.mem.eql(u8, x, "1");
                };
                return .{ .sub = s };
            },
            .serve => {
                var s: Serve = .{ .ch = chanToken(it.next()) orelse return null, .procedure = nameToken(it.next()) orelse return null };
                while (it.next()) |t| if (value(t, "share")) |x| {
                    s.share = std.mem.eql(u8, x, "1");
                };
                return .{ .serve = s };
            },
            .req => {
                var r: Req = .{ .ch = chanToken(it.next()) orelse return null, .target = nameToken(it.next()) orelse return null };
                while (it.next()) |t| {
                    if (value(t, "mode")) |x| r.mode = std.meta.stringToEnum(Mode, x) orelse return null;
                    if (value(t, "timeout")) |x| r.timeout_ms = std.fmt.parseInt(u32, x, 10) catch return null;
                }
                return .{ .req = r };
            },
            .procs => return .{ .procs = .{ .ch = chanToken(it.next()) orelse return null, .glob = nameToken(it.next()) orelse return null } },
            .match => {
                var m: Match = .{
                    .sub_ch = chanToken(it.next()) orelse return null,
                    .ch = chanToken(it.next()) orelse return null,
                    .topic = nameToken(it.next()) orelse return null,
                    .framing = .told,
                };
                while (it.next()) |t| if (value(t, "framing")) |x| {
                    m.framing = std.meta.stringToEnum(Framing, x) orelse return null;
                };
                return .{ .match = m };
            },
            .offer, .withdraw => {
                const o: Offer = .{ .ch = chanToken(it.next()) orelse return null, .procedure = nameToken(it.next()) orelse return null };
                return if (v == .offer) .{ .offer = o } else .{ .withdraw = o };
            },
            .call => return .{ .call = .{ .serve_ch = chanToken(it.next()) orelse return null, .call_ch = chanToken(it.next()) orelse return null } },
            .from => return .{ .from = .{
                .ch = chanToken(it.next()) orelse return null,
                .node = nameToken(it.next()) orelse return null,
                .procedure = nameToken(it.next()) orelse return null,
            } },
            .end => {
                const ch = chanToken(it.next()) orelse return null;
                const frac = it.next() orelse return null;
                const slash = std.mem.indexOfScalar(u8, frac, '/') orelse return null;
                return .{ .end = .{
                    .ch = ch,
                    .answered = std.fmt.parseInt(u32, frac[0..slash], 10) catch return null,
                    .asked = std.fmt.parseInt(u32, frac[slash + 1 ..], 10) catch return null,
                } };
            },
            .want => return .{ .want = chanToken(it.next()) orelse return null },
            .quiet => return .{ .quiet = chanToken(it.next()) orelse return null },
            .skipped => return .{ .skipped = .{
                .ch = chanToken(it.next()) orelse return null,
                .n = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null,
            } },
            .close => {
                const ch = chanToken(it.next()) orelse return null;
                return .{ .close = .{ .ch = ch, .reason = it.rest() } };
            },
            .ping => return .ping,
            .pong => return .pong,
        }
    }

    pub fn format(line: Line, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (line) {
            .hello => |h| try w.print("jct-hello {d} nonce={x}", .{ h.version, &h.nonce }),
            .auth => |a| try w.print("jct-auth node={s} key={s} mac={x} nonce={x} max_frame={d}", .{ a.node, a.key_id, &a.mac, &a.nonce, a.max_frame }),
            .ok => |o| try w.print("jct-ok mac={x} max_frame={d} time={d}", .{ &o.mac, o.max_frame, o.time_us }),
            .@"pub" => |p| try w.print("pub {d} {s} framing={t} policy={t}", .{ p.ch, p.topic, p.framing, p.policy }),
            .sub => |s| try w.print("sub {d} {s}{s}", .{ s.ch, s.glob, if (s.lazy) " lazy=1" else "" }),
            .serve => |s| try w.print("serve {d} {s}{s}", .{ s.ch, s.procedure, if (s.share) " share=1" else "" }),
            .req => |r| {
                try w.print("req {d} {s}", .{ r.ch, r.target });
                if (r.mode) |m| try w.print(" mode={t}", .{m});
                try w.print(" timeout={d}", .{r.timeout_ms});
            },
            .procs => |p| try w.print("procs {d} {s}", .{ p.ch, p.glob }),
            .match => |m| try w.print("match {d} {d} {s} framing={t}", .{ m.sub_ch, m.ch, m.topic, m.framing }),
            .offer => |o| try w.print("offer {d} {s}", .{ o.ch, o.procedure }),
            .withdraw => |o| try w.print("withdraw {d} {s}", .{ o.ch, o.procedure }),
            .call => |c| try w.print("call {d} {d}", .{ c.serve_ch, c.call_ch }),
            .from => |f| try w.print("from {d} {s} {s}", .{ f.ch, f.node, f.procedure }),
            .end => |e| try w.print("end {d} {d}/{d}", .{ e.ch, e.answered, e.asked }),
            .want => |ch| try w.print("want {d}", .{ch}),
            .quiet => |ch| try w.print("quiet {d}", .{ch}),
            .skipped => |s| try w.print("skipped {d} {d}", .{ s.ch, s.n }),
            .close => |c| if (c.reason.len == 0) try w.print("close {d}", .{c.ch}) else try w.print("close {d} {s}", .{ c.ch, c.reason }),
            .ping => try w.writeAll("ping"),
            .pong => try w.writeAll("pong"),
        }
    }
};

fn value(token: []const u8, key: []const u8) ?[]const u8 {
    if (token.len <= key.len or token[key.len] != '=' or !std.mem.startsWith(u8, token, key)) return null;
    return token[key.len + 1 ..];
}

fn chanToken(token: ?[]const u8) ?u32 {
    const ch = std.fmt.parseInt(u32, token orelse return null, 10) catch return null;
    return if (ch == 0) null else ch;
}

fn nameToken(token: ?[]const u8) ?[]const u8 {
    const t = token orelse return null;
    if (t.len > max_name) return null;
    for (t) |c| if (c < 0x21 or c == 0x7f) return null;
    return t;
}

/// A whole line frame for `line` in `out`: header and text. Null when it does not fit.
pub fn encodeLine(out: []u8, line: Line) ?[]const u8 {
    if (out.len < header_len) return null;
    var w: std.Io.Writer = .fixed(out[header_len..]);
    line.format(&w) catch return null;
    const text_len = w.buffered().len;
    out[0..header_len].* = header(.line, 0, text_len);
    return out[0 .. header_len + text_len];
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn roundTrip(line: Line) !void {
    var buf: [512]u8 = undefined;
    const bytes = encodeLine(&buf, line) orelse return error.TooLong;
    const frame = (try decode(bytes, 512)).?;
    try testing.expectEqual(FrameType.line, frame.type);
    try testing.expectEqual(bytes.len, frame.size);
    const back = Line.parse(frame.payload) orelse return error.Unparsed;
    var again: [512]u8 = undefined;
    try testing.expectEqualStrings(bytes, encodeLine(&again, back).?);
}

test "every line survives its own framing and parse" {
    const nonce: Nonce = @splat(0xab);
    const mac: Mac = @splat(0x5c);
    const lines = [_]Line{
        .{ .hello = .{ .version = 1, .nonce = nonce } },
        .{ .auth = .{ .node = "00112233445566778899aabbccddeeff", .key_id = "site-a", .mac = mac, .nonce = nonce, .max_frame = 65536 } },
        .{ .ok = .{ .mac = mac, .max_frame = 4096, .time_us = 1734000000000000 } },
        .{ .@"pub" = .{ .ch = 1, .topic = "site-a/imu", .framing = .lines, .policy = .strict } },
        .{ .sub = .{ .ch = 2, .glob = "site-b/*", .lazy = true } },
        .{ .serve = .{ .ch = 3, .procedure = "site-a/status", .share = true } },
        .{ .req = .{ .ch = 4, .target = "*/status", .mode = .gather, .timeout_ms = 250 } },
        .{ .procs = .{ .ch = 5, .glob = "site-b/*" } },
        .{ .match = .{ .sub_ch = 2, .ch = junction_channel_bit | 7, .topic = "site-b/x", .framing = .told } },
        .{ .offer = .{ .ch = 5, .procedure = "site-b/status" } },
        .{ .withdraw = .{ .ch = 5, .procedure = "site-b/status" } },
        .{ .call = .{ .serve_ch = 3, .call_ch = junction_channel_bit | 9 } },
        .{ .from = .{ .ch = 4, .node = "00112233445566778899aabbccddeeff", .procedure = "site-a/status" } },
        .{ .end = .{ .ch = 4, .answered = 2, .asked = 3 } },
        .{ .want = 1 },
        .{ .quiet = 1 },
        .{ .skipped = .{ .ch = 7, .n = 12 } },
        .{ .close = .{ .ch = 1, .reason = "conflict" } },
        .{ .close = .{ .ch = 1 } },
        .ping,
        .pong,
    };
    for (lines) |l| try roundTrip(l);
}

test "a frame is waited for until whole, and a bad length ends the stream" {
    const h = header(.data, 3, 4);
    var buf: [13]u8 = undefined;
    @memcpy(buf[0..9], &h);
    @memcpy(buf[9..], "abcd");
    for (0..buf.len) |n| try testing.expect(try decode(buf[0..n], 64) == null);
    const f = (try decode(&buf, 64)).?;
    try testing.expectEqualStrings("abcd", f.payload);
    try testing.expectEqual(@as(u32, 3), f.channel);
    try testing.expectError(error.BadLength, decode(&buf, 3));
    var tiny: [9]u8 = header(.data, 3, 0);
    std.mem.writeInt(u32, tiny[0..4], 4, .big);
    try testing.expectError(error.BadLength, decode(&tiny, 64));
}

test "lines go on channel 0 only, data never does" {
    try testing.expectError(error.BadChannel, decode(&header(.line, 1, 0), 64));
    try testing.expectError(error.BadChannel, decode(&header(.data, 0, 0), 64));
    // An unknown type is handed up for the caller to skip.
    const f = (try decode(&header(@enumFromInt(9), 5, 0), 64)).?;
    try testing.expectEqual(@as(u8, 9), @intFromEnum(f.type));
}

test "malformed lines are refused, not half-read" {
    const bad = [_][]const u8{
        "",
        "pub",
        "pub 0 topic", // channel 0 is control
        "pub 1",
        "pub 1 t framing=xml",
        "sub x glob",
        "req 1 t mode=all",
        "end 4 2",
        "jct-hello 1",
        "jct-hello 1 nonce=abcd",
        "jct-auth node=a key=b mac=00 nonce=00 max_frame=1",
        "jct-ok max_frame=5",
        "pub 1 " ++ "x" ** 256,
        "unknown 1 2",
    };
    for (bad) |text| try testing.expect(Line.parse(text) == null);
}

test "the two MACs differ for the same inputs, and each checks only its own" {
    const key = "0123456789abcdef0123456789abcdef";
    const jn: Nonce = @splat(1);
    const un: Nonce = @splat(2);
    const node = "00112233445566778899aabbccddeeff";
    const a = authMac(key, jn, node);
    const o = okMac(key, jn, un, node);
    try testing.expect(!macEql(a, o));
    try testing.expect(macEql(a, authMac(key, jn, node)));
    try testing.expect(!macEql(a, authMac(key, un, node)));
    try testing.expect(!macEql(o, okMac(key, jn, jn, node)));
    try testing.expect(!macEql(a, authMac("another key, just as long as it", jn, node)));
}

test "fuzz: random bytes never crash the frame decoder or the line parser" {
    var prng = std.Random.DefaultPrng.init(0x6a756e6374696f6e);
    const r = prng.random();
    var buf: [600]u8 = undefined;
    for (0..20000) |_| {
        const n = r.uintLessThan(usize, buf.len);
        r.bytes(buf[0..n]);
        // Bias towards plausible lengths and types, so the deeper paths run too.
        if (n >= 9 and r.boolean()) {
            std.mem.writeInt(u32, buf[0..4], @intCast(r.uintLessThan(usize, n)), .big);
            buf[4] = r.uintLessThan(u8, 4);
        }
        var off: usize = 0;
        while (off < n) {
            const f = (decode(buf[off..n], 512) catch break) orelse break;
            if (f.type == .line) _ = Line.parse(f.payload);
            off += f.size;
        }
        // And lines made of plausible tokens.
        const words = [_][]const u8{ "pub", "sub", "req", "end", "match", "close", "1", "0", "4294967295", "4294967296", "a/b", "mode=first", "framing=told", "lazy=1", "3/", "/4", "nonce=", "jct-auth", "mac=" };
        var lw: std.Io.Writer = .fixed(&buf);
        for (0..r.uintLessThan(usize, 6)) |_| lw.print("{s} ", .{words[r.uintLessThan(usize, words.len)]}) catch break;
        _ = Line.parse(lw.buffered());
    }
}
