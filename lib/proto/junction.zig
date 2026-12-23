//! The uplink protocol between a junction and the parties that dial it
//! (proposals/junction.md): records, framing and the lines on channel 0. The handshake's
//! cryptography is `noise.zig`.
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
//! Underneath, everything travels in **records**, `u16 length (big-endian) · bytes`. The
//! first three are a Noise_XX handshake (`noise.zig`), prologue `qnnt-jct-2`:
//!
//!     U → J   e                                   (32 bytes)
//!     J → U   e, ee, s, es                        the junction's static key, encrypted
//!     U → J   s, se, payload "jct-auth node=<node id> max_frame=<n>"
//!
//! The uplink checks the junction's static key against the one it was given before it
//! sends its own; the junction looks the uplink's static key up in its key file, which
//! names it and says what it may do. An unknown key gets no answer and a delayed close.
//! Then every record is a transport message: the frame stream below, cut into pieces of
//! at most `max_record_plain` bytes and sealed with ChaCha20-Poly1305, one nonce per
//! record in each direction. A record that fails to open ends the connection. The first
//! frame from the junction is the line `jct-ok max_frame=<n> time=<µs>`.
//!
//! Then declarations, both ways (see `Line`). Data for a topic flows only after the
//! junction says `want`: a publisher declares, then stays silent until someone somewhere
//! subscribes.

const std = @import("std");

pub const version: u8 = 2;

/// Bound into the handshake: a party speaking another version fails it.
pub const prologue = "qnnt-jct-2";

/// A record's length field.
pub const record_header = 2;
pub const max_record: usize = 65535;
/// The most frame-stream bytes one transport record carries: the record less its tag.
pub const max_record_plain: usize = max_record - 16;

/// The well-known port, after the registry's 2222 and federation's 2223.
pub const default_port: u16 = 2224;

pub const header_len = 9;

/// The largest record either side accepts before the handshake is over: enough for its
/// messages, small enough that an unauthenticated peer cannot make the junction buffer much.
pub const preauth_max_record: usize = 1024;

/// Frames are at least this large whatever was negotiated, so `jct-ok` and the
/// declarations always fit.
pub const min_max_frame: u32 = 1024;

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

// ---------------------------------------------------------------- records

pub const Record = struct {
    body: []const u8,
    /// Bytes the record took in the buffer, header included.
    size: usize,
};

/// The next whole record at the start of `buf`, or null when more bytes are needed. An
/// empty record, or one above `max_body`, ends the connection: nothing after it can be
/// trusted to be in step. (A version-1 junction's first bytes read as an empty record.)
pub fn decodeRecord(buf: []const u8, max_body: usize) error{BadLength}!?Record {
    if (buf.len < record_header) return null;
    const len = std.mem.readInt(u16, buf[0..2], .big);
    if (len == 0 or len > max_body) return error.BadLength;
    if (buf.len < record_header + @as(usize, len)) return null;
    return .{ .body = buf[record_header..][0..len], .size = record_header + @as(usize, len) };
}

pub fn recordHeader(body_len: usize) [record_header]u8 {
    var h: [record_header]u8 = undefined;
    std.mem.writeInt(u16, &h, @intCast(body_len), .big);
    return h;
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
pub const Match = struct { sub_ch: u32, ch: u32, topic: []const u8, framing: Framing, policy: Policy = .latest };
/// A procedure, or with `contract` a receiver, now reachable through the junction.
/// `share` repeats the responder's `serve ... share=1`, for a junction passing it on.
pub const Offer = struct { ch: u32, procedure: []const u8, share: bool = false, contract: ?Contract = null };
pub const Call = struct { serve_ch: u32, call_ch: u32 };
pub const From = struct { ch: u32, node: []const u8, procedure: []const u8 };
pub const End = struct { ch: u32, answered: u32, asked: u32 };
pub const Count = struct { ch: u32, n: u64 };
pub const Close = struct { ch: u32, reason: []const u8 = "" };
pub const Auth = struct { node: []const u8, max_frame: u32 };
/// `name` is the key file's name for the party, so it can say who it was taken for.
pub const Ok = struct { max_frame: u32, time_us: u64, name: []const u8 = "" };
/// `time` is the junction's clock when it answered a `ping`: with the ping's round trip,
/// a time sample for a party with no clock of its own (a microcontroller).
pub const Pong = struct { time_us: ?u64 = null };

pub const RxMode = enum { shared, exclusive };
pub const Delivery = enum { strict, keep_last };

/// What a receiver accepts (proposals/receive-transmit.md, "The accept contract"), as it
/// travels on `rx` and on a receiver's `offer`. The tokens are the directory's, so an
/// uplink copies a receiver's `rx-find` answer across unchanged.
pub const Contract = struct {
    credit: u16 = 32,
    mode: RxMode = .shared,
    delivery: Delivery = .strict,
    keep: u16 = 1,
    lease_ms: u32 = 500,
    /// The largest message; 0 for the receiver's node's frame limit.
    max: u32 = 0,
    schema: []const u8 = "",

    /// Read `key=value` tokens; unknown keys are skipped, as everywhere on this wire.
    pub fn parseTokens(it: anytype) ?Contract {
        var c: Contract = .{};
        while (it.next()) |t| {
            if (value(t, "credit")) |x| {
                c.credit = std.fmt.parseInt(u16, x, 10) catch return null;
                if (c.credit == 0) return null;
            } else if (value(t, "mode")) |x| {
                c.mode = std.meta.stringToEnum(RxMode, x) orelse return null;
            } else if (value(t, "delivery")) |x| {
                c.delivery = std.meta.stringToEnum(Delivery, x) orelse return null;
            } else if (value(t, "keep")) |x| {
                c.keep = std.fmt.parseInt(u16, x, 10) catch return null;
                if (c.keep == 0) return null;
            } else if (value(t, "lease_ms")) |x| {
                c.lease_ms = std.fmt.parseInt(u32, x, 10) catch return null;
            } else if (value(t, "max")) |x| {
                c.max = std.fmt.parseInt(u32, x, 10) catch return null;
            } else if (value(t, "schema")) |x| {
                c.schema = schemaToken(x) orelse return null;
            }
        }
        return c;
    }

    pub fn format(c: Contract, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("credit={d} mode={t} delivery={t} keep={d} lease_ms={d} max={d}", .{ c.credit, c.mode, c.delivery, c.keep, c.lease_ms, c.max });
        if (c.schema.len != 0) try w.print(" schema={s}", .{c.schema});
    }

    /// Whether two receivers of one name take the same messages the same way. Credit is
    /// each receiver's own and may differ.
    pub fn sameTerms(a: Contract, b: Contract) bool {
        return a.mode == b.mode and a.delivery == b.delivery and a.keep == b.keep and
            (a.mode == .shared or a.lease_ms == b.lease_ms) and a.max == b.max and std.mem.eql(u8, a.schema, b.schema);
    }
};

/// U → J: I receive on `name`; transmissions come to me as `attach`.
pub const Rx = struct { ch: u32, name: []const u8, contract: Contract };
/// U → J: I transmit to `name` on `ch`, once granted credit.
pub const Tx = struct { ch: u32, name: []const u8, priority: u8 = 0, schema: []const u8 = "", delivery: ?Delivery = null };
/// J → U: a transmitter now sends to the receiver declared on `rx_ch`; its messages come
/// on `ch`, and the receiver grants credit for them there.
pub const Attach = struct { rx_ch: u32, ch: u32, priority: u8 = 0 };

/// One line on channel 0. `parse` borrows from the text it was given.
pub const Line = union(enum) {
    /// U → J, inside the handshake's third message.
    auth: Auth,
    /// J → U, the first frame after the handshake.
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
    /// U → J: a receiver, its contract with it (receive/transmit through the junction).
    rx: Rx,
    /// U → J: a transmitter to a name. It sends only as `grant`ed.
    tx: Tx,
    /// U → J: tell me which receivers matching this glob are reachable: `offer`s with a
    /// contract, and `withdraw`.
    receivers: Procs,
    /// J → U, to a receiver: a transmitter attached (see `Attach`).
    attach: Attach,
    /// Both ways: credit for `n` more messages on `ch`. From a receiver's party on an
    /// attachment; from the junction to a transmitter.
    grant: Count,
    /// Both ways: an exclusive holder's heartbeat on `ch`, which keeps its lease and uses
    /// no credit. From a transmitter's party; passed on by the junction to each receiver.
    beat: u32,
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
    pong: Pong,

    pub fn parse(text: []const u8) ?Line {
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        const verb = it.next() orelse return null;
        const V = enum { @"jct-auth", @"jct-ok", @"pub", sub, serve, req, procs, rx, tx, receivers, attach, grant, beat, match, offer, withdraw, call, from, end, want, quiet, skipped, close, ping, pong };
        const v = std.meta.stringToEnum(V, verb) orelse return null;
        switch (v) {
            .@"jct-auth" => {
                var a: Auth = .{ .node = "", .max_frame = 0 };
                var seen: u8 = 0;
                while (it.next()) |t| {
                    if (value(t, "node")) |x| {
                        a.node = x;
                        seen |= 1;
                    } else if (value(t, "max_frame")) |x| {
                        a.max_frame = std.fmt.parseInt(u32, x, 10) catch return null;
                        seen |= 2;
                    }
                }
                if (seen != 3 or a.node.len == 0 or a.node.len > 64) return null;
                return .{ .auth = a };
            },
            .@"jct-ok" => {
                var o: Ok = .{ .max_frame = 0, .time_us = 0 };
                var seen = false;
                while (it.next()) |t| {
                    if (value(t, "max_frame")) |x| {
                        o.max_frame = std.fmt.parseInt(u32, x, 10) catch return null;
                        seen = true;
                    } else if (value(t, "time")) |x| {
                        o.time_us = std.fmt.parseInt(u64, x, 10) catch return null;
                    } else if (value(t, "name")) |x| {
                        o.name = x;
                    }
                }
                if (!seen) return null;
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
            .receivers => return .{ .receivers = .{ .ch = chanToken(it.next()) orelse return null, .glob = nameToken(it.next()) orelse return null } },
            .rx => {
                const ch = chanToken(it.next()) orelse return null;
                const name = nameToken(it.next()) orelse return null;
                return .{ .rx = .{ .ch = ch, .name = name, .contract = Contract.parseTokens(&it) orelse return null } };
            },
            .tx => {
                var t: Tx = .{ .ch = chanToken(it.next()) orelse return null, .name = nameToken(it.next()) orelse return null };
                while (it.next()) |tok| {
                    if (value(tok, "priority")) |x| t.priority = std.fmt.parseInt(u8, x, 10) catch return null;
                    if (value(tok, "schema")) |x| t.schema = schemaToken(x) orelse return null;
                    if (value(tok, "delivery")) |x| t.delivery = std.meta.stringToEnum(Delivery, x) orelse return null;
                }
                return .{ .tx = t };
            },
            .attach => {
                var a: Attach = .{ .rx_ch = chanToken(it.next()) orelse return null, .ch = chanToken(it.next()) orelse return null };
                while (it.next()) |tok| if (value(tok, "priority")) |x| {
                    a.priority = std.fmt.parseInt(u8, x, 10) catch return null;
                };
                return .{ .attach = a };
            },
            .grant => return .{ .grant = .{
                .ch = chanToken(it.next()) orelse return null,
                .n = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null,
            } },
            .beat => return .{ .beat = chanToken(it.next()) orelse return null },
            .match => {
                var m: Match = .{
                    .sub_ch = chanToken(it.next()) orelse return null,
                    .ch = chanToken(it.next()) orelse return null,
                    .topic = nameToken(it.next()) orelse return null,
                    .framing = .told,
                };
                while (it.next()) |t| {
                    if (value(t, "framing")) |x| m.framing = std.meta.stringToEnum(Framing, x) orelse return null;
                    if (value(t, "policy")) |x| m.policy = std.meta.stringToEnum(Policy, x) orelse return null;
                }
                return .{ .match = m };
            },
            .offer, .withdraw => {
                var o: Offer = .{ .ch = chanToken(it.next()) orelse return null, .procedure = nameToken(it.next()) orelse return null };
                if (v == .withdraw) return .{ .withdraw = o };
                // A receiver's offer carries its contract; a procedure's at most `share`.
                const rest = it.rest();
                var keys = std.mem.tokenizeScalar(u8, rest, ' ');
                while (keys.next()) |t| {
                    if (value(t, "share")) |x| o.share = std.mem.eql(u8, x, "1");
                    if (value(t, "credit") != null) o.contract = .{};
                }
                if (o.contract != null) {
                    var again = std.mem.tokenizeScalar(u8, rest, ' ');
                    o.contract = Contract.parseTokens(&again) orelse return null;
                }
                return .{ .offer = o };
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
            .pong => {
                var p: Pong = .{};
                while (it.next()) |t| if (value(t, "time")) |x| {
                    p.time_us = std.fmt.parseInt(u64, x, 10) catch return null;
                };
                return .{ .pong = p };
            },
        }
    }

    pub fn format(line: Line, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (line) {
            .auth => |a| try w.print("jct-auth node={s} max_frame={d}", .{ a.node, a.max_frame }),
            .ok => |o| {
                try w.print("jct-ok max_frame={d} time={d}", .{ o.max_frame, o.time_us });
                if (o.name.len != 0) try w.print(" name={s}", .{o.name});
            },
            .@"pub" => |p| try w.print("pub {d} {s} framing={t} policy={t}", .{ p.ch, p.topic, p.framing, p.policy }),
            .sub => |s| try w.print("sub {d} {s}{s}", .{ s.ch, s.glob, if (s.lazy) " lazy=1" else "" }),
            .serve => |s| try w.print("serve {d} {s}{s}", .{ s.ch, s.procedure, if (s.share) " share=1" else "" }),
            .req => |r| {
                try w.print("req {d} {s}", .{ r.ch, r.target });
                if (r.mode) |m| try w.print(" mode={t}", .{m});
                try w.print(" timeout={d}", .{r.timeout_ms});
            },
            .procs => |p| try w.print("procs {d} {s}", .{ p.ch, p.glob }),
            .receivers => |p| try w.print("receivers {d} {s}", .{ p.ch, p.glob }),
            .rx => |r| try w.print("rx {d} {s} {f}", .{ r.ch, r.name, r.contract }),
            .tx => |t| {
                try w.print("tx {d} {s} priority={d}", .{ t.ch, t.name, t.priority });
                if (t.schema.len != 0) try w.print(" schema={s}", .{t.schema});
                if (t.delivery) |d| try w.print(" delivery={t}", .{d});
            },
            .attach => |a| try w.print("attach {d} {d} priority={d}", .{ a.rx_ch, a.ch, a.priority }),
            .grant => |g| try w.print("grant {d} {d}", .{ g.ch, g.n }),
            .beat => |ch| try w.print("beat {d}", .{ch}),
            .match => |m| {
                try w.print("match {d} {d} {s} framing={t}", .{ m.sub_ch, m.ch, m.topic, m.framing });
                if (m.policy != .latest) try w.print(" policy={t}", .{m.policy});
            },
            .offer => |o| {
                try w.print("offer {d} {s}", .{ o.ch, o.procedure });
                if (o.share) try w.writeAll(" share=1");
                if (o.contract) |c| try w.print(" {f}", .{c});
            },
            .withdraw => |o| try w.print("withdraw {d} {s}", .{ o.ch, o.procedure }),
            .call => |c| try w.print("call {d} {d}", .{ c.serve_ch, c.call_ch }),
            .from => |f| try w.print("from {d} {s} {s}", .{ f.ch, f.node, f.procedure }),
            .end => |e| try w.print("end {d} {d}/{d}", .{ e.ch, e.answered, e.asked }),
            .want => |ch| try w.print("want {d}", .{ch}),
            .quiet => |ch| try w.print("quiet {d}", .{ch}),
            .skipped => |s| try w.print("skipped {d} {d}", .{ s.ch, s.n }),
            .close => |c| if (c.reason.len == 0) try w.print("close {d}", .{c.ch}) else try w.print("close {d} {s}", .{ c.ch, c.reason }),
            .ping => try w.writeAll("ping"),
            .pong => |p| if (p.time_us) |t| try w.print("pong time={d}", .{t}) else try w.writeAll("pong"),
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

/// A schema as the library allows one: printable, at most 64 bytes, no `=`.
fn schemaToken(t: []const u8) ?[]const u8 {
    if (t.len == 0 or t.len > 64) return null;
    for (t) |c| if (c < 0x21 or c == 0x7f or c == '=') return null;
    return t;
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
    const lines = [_]Line{
        .{ .auth = .{ .node = "00112233445566778899aabbccddeeff", .max_frame = 65536 } },
        .{ .ok = .{ .max_frame = 4096, .time_us = 1734000000000000 } },
        .{ .ok = .{ .max_frame = 4096, .time_us = 1, .name = "site-a" } },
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
        .{ .pong = .{} },
        .{ .pong = .{ .time_us = 1_766_500_000_000_000 } },
        .{ .match = .{ .sub_ch = 2, .ch = junction_channel_bit | 8, .topic = "a/b", .framing = .lines, .policy = .strict } },
        .{ .offer = .{ .ch = 5, .procedure = "site-b/get", .share = true } },
        .{ .offer = .{ .ch = 6, .procedure = "arm/targets", .contract = .{ .credit = 8, .mode = .exclusive, .delivery = .keep_last, .keep = 2, .lease_ms = 200, .max = 4096, .schema = "arm.targets/2" } } },
        .{ .rx = .{ .ch = 7, .name = "arm/targets", .contract = .{} } },
        .{ .rx = .{ .ch = 7, .name = "log/in", .contract = .{ .credit = 100, .schema = "ev/1" } } },
        .{ .tx = .{ .ch = 8, .name = "arm/targets" } },
        .{ .tx = .{ .ch = 8, .name = "arm/targets", .priority = 10, .schema = "arm.targets/2", .delivery = .keep_last } },
        .{ .receivers = .{ .ch = 9, .glob = "arm/*" } },
        .{ .attach = .{ .rx_ch = 7, .ch = junction_channel_bit | 3, .priority = 10 } },
        .{ .grant = .{ .ch = junction_channel_bit | 3, .n = 16 } },
        .{ .beat = 8 },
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
        "jct-hello 1 nonce=00", // version 1's
        "jct-auth node=a",
        "jct-auth max_frame=1",
        "jct-ok time=5",
        "pub 1 " ++ "x" ** 256,
        "rx 1 a credit=0",
        "rx 1 a mode=solo",
        "rx 1 a schema=a=b",
        "tx 1 a priority=256",
        "tx 1 a delivery=maybe",
        "attach 1",
        "grant 1",
        "beat 0",
        "offer 1 a credit=x",
        "unknown 1 2",
    };
    for (bad) |text| try testing.expect(Line.parse(text) == null);
}

test "a record is waited for until whole; empty or oversized ends the stream" {
    var buf: [7]u8 = undefined;
    buf[0..2].* = recordHeader(5);
    @memcpy(buf[2..], "hello");
    for (0..buf.len) |n| try testing.expect(try decodeRecord(buf[0..n], 64) == null);
    const r = (try decodeRecord(&buf, 64)).?;
    try testing.expectEqualStrings("hello", r.body);
    try testing.expectEqual(@as(usize, 7), r.size);
    try testing.expectError(error.BadLength, decodeRecord(&buf, 4));
    // A version-1 junction's hello starts with a u32 length: two zero bytes here.
    try testing.expectError(error.BadLength, decodeRecord(&.{ 0, 0, 0, 40 }, 64));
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
        off = 0;
        while (off < n) {
            const rec = (decodeRecord(buf[off..n], preauth_max_record) catch break) orelse break;
            off += rec.size;
        }
        // And lines made of plausible tokens.
        const words = [_][]const u8{ "pub", "sub", "req", "end", "match", "close", "1", "0", "4294967295", "4294967296", "a/b", "mode=first", "framing=told", "lazy=1", "3/", "/4", "node=", "jct-auth", "jct-ok", "max_frame=", "time=", "rx", "tx", "attach", "grant", "beat", "offer", "credit=1", "mode=exclusive", "schema=", "priority=9" };
        var lw: std.Io.Writer = .fixed(&buf);
        for (0..r.uintLessThan(usize, 6)) |_| lw.print("{s} ", .{words[r.uintLessThan(usize, words.len)]}) catch break;
        _ = Line.parse(lw.buffered());
    }
}
