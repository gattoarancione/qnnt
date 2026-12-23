//! A microcontroller's link to a junction (proposals/junction.md, phase 4): the byte level
//! of it. The Noise_XX handshake as the initiator, then records opened into a frame
//! stream and frames sealed into records, in buffers sized at compile time. What the
//! frames mean -- declarations, data, time -- is the node's (node.zig); this file only
//! moves them.
//!
//! Sizes follow from one number, the largest frame. The junction cuts its records at a
//! party's announced `max_frame` plus a frame header, so one record buffer holds any
//! record, and a frame stream buffer of two frames holds what is left of one frame plus
//! the next record. Outgoing, each frame is sealed into a record of its own: 18 bytes a
//! message, against a buffer the size of two of the largest.
//!
//! Nothing allocates, nothing blocks. The handshake's three X25519 operations run inside
//! the call that completes each message, several milliseconds on a Cortex-M7, so the main
//! loop stalls that long once per connection.

const std = @import("std");
const proto = @import("../proto/junction.zig");
const noise = @import("../proto/noise.zig");
const fed_time = @import("../proto/fed_time.zig");

pub const Options = struct {
    /// The junction, as a numeric address.
    host: []const u8,
    port: u16 = proto.default_port,
    /// Its public key, which it must prove before this node says who it is.
    junction_key: [noise.key_len]u8,
    /// This node's static secret: its identity to the junction's key file.
    secret: [noise.key_len]u8,
};

pub const State = enum { idle, connecting, await_msg2, await_ok, up };

pub const Error = error{
    /// The junction proved another key than the one configured.
    WrongJunction,
    /// It refused this node, or spoke another protocol, or a record failed to open.
    Refused,
    Malformed,
};

/// One frame of the stream, valid during the callback.
pub const Frame = proto.Frame;

pub fn Link(comptime max_frame_cfg: u32) type {
    return struct {
        const Self = @This();

        /// What this node announces, and the largest frame it takes. The protocol's floor
        /// is 1024, so a node built for smaller messages still holds that much here; its
        /// own parsers skip what they cannot take.
        pub const max_frame: u32 = @max(max_frame_cfg, proto.min_max_frame);
        pub const frame_max = max_frame + proto.header_len;
        const record_body_max = frame_max + noise.tag_len;
        pub const record_max = proto.record_header + record_body_max;
        /// Room for two of the largest records, so a message can be queued while the
        /// previous one is still with the transport.
        pub const out_capacity = 2 * record_max;

        state: State = .idle,
        hs: noise.Handshake = undefined,
        transport: noise.Transport = .{ .send = .{}, .recv = .{} },
        /// The record being received.
        rec: [record_max]u8 = undefined,
        rec_len: usize = 0,
        /// Opened bytes not yet a whole frame.
        plain: [2 * frame_max]u8 = undefined,
        plain_len: usize = 0,
        /// Sealed bytes for the transport.
        out: [out_capacity]u8 = undefined,
        out_len: usize = 0,
        /// When the third handshake message was queued, for the time sample `jct-ok` gives.
        t_auth_us: u64 = 0,
        /// The junction's limit for what this node sends it.
        peer_max_frame: u32 = proto.min_max_frame,

        pub fn reset(l: *Self) void {
            l.state = .idle;
            l.rec_len = 0;
            l.plain_len = 0;
            l.out_len = 0;
            l.transport = .{ .send = .{}, .recv = .{} };
            // The handshake held the static secret and an ephemeral one: not left behind.
            std.crypto.secureZero(u8, std.mem.asBytes(&l.hs));
        }

        /// The connection is up: write the first handshake message. `ephemeral` must be
        /// fresh random bytes; a predictable one lets a listener open the whole session.
        pub fn begin(l: *Self, opts: *const Options, ephemeral: [noise.key_len]u8) Error!void {
            l.reset();
            const s = noise.KeyPair.fromSecret(opts.secret) catch return error.Malformed;
            const e = noise.KeyPair.fromSecret(ephemeral) catch return error.Malformed;
            l.hs = noise.Handshake.init(.initiator, proto.prologue, s, e);
            const body = l.hs.writeMessage("", l.out[proto.record_header..]) catch return error.Malformed;
            l.out[0..proto.record_header].* = proto.recordHeader(body.len);
            l.out_len = proto.record_header + body.len;
            l.state = .await_msg2;
        }

        /// What the junction's frames are for. `frame` is called for every frame after
        /// `jct-ok`, which itself arrives as `ok`.
        pub fn Handler(comptime Ctx: type) type {
            return struct {
                ok: fn (ctx: Ctx, ok: proto.Ok, t_auth_us: u64) void,
                frame: fn (ctx: Ctx, f: Frame) void,
            };
        }

        /// Bytes from the junction. Stops at the first error; the connection is then over.
        /// `now_us` stamps the third handshake message, which is sent from inside here.
        pub fn feed(l: *Self, bytes: []const u8, opts: *const Options, node_id: []const u8, now_us: u64, ctx: anytype, comptime h: Handler(@TypeOf(ctx))) Error!void {
            var rest = bytes;
            while (rest.len != 0) {
                // The two-byte length first, then exactly that many bytes: never more than
                // one record held.
                if (l.rec_len < proto.record_header) {
                    const n = @min(rest.len, proto.record_header - l.rec_len);
                    @memcpy(l.rec[l.rec_len..][0..n], rest[0..n]);
                    l.rec_len += n;
                    rest = rest[n..];
                    if (l.rec_len < proto.record_header) return;
                }
                const body_len: usize = std.mem.readInt(u16, l.rec[0..2], .big);
                const cap: usize = if (l.state == .up or l.state == .await_ok) record_body_max else proto.preauth_max_record;
                if (body_len == 0 or body_len > cap) return error.Malformed;
                const have = l.rec_len - proto.record_header;
                const n = @min(rest.len, body_len - have);
                @memcpy(l.rec[l.rec_len..][0..n], rest[0..n]);
                l.rec_len += n;
                rest = rest[n..];
                if (l.rec_len < proto.record_header + body_len) return;
                l.rec_len = 0;
                try l.record(l.rec[proto.record_header..][0..body_len], opts, node_id, now_us, ctx, h);
            }
        }

        fn record(l: *Self, body: []u8, opts: *const Options, node_id: []const u8, now_us: u64, ctx: anytype, comptime h: Handler(@TypeOf(ctx))) Error!void {
            switch (l.state) {
                .await_msg2 => {
                    var payload: [proto.preauth_max_record]u8 = undefined;
                    _ = l.hs.readMessage(body, &payload) catch return error.Refused;
                    const theirs = l.hs.remoteStatic().?;
                    if (!std.crypto.timing_safe.eql([noise.key_len]u8, theirs, opts.junction_key)) return error.WrongJunction;
                    var auth: [128]u8 = undefined;
                    var w: std.Io.Writer = .fixed(&auth);
                    (proto.Line{ .auth = .{ .node = node_id, .max_frame = max_frame } }).format(&w) catch return error.Malformed;
                    const space = l.out[l.out_len + proto.record_header ..];
                    const m3 = l.hs.writeMessage(w.buffered(), space) catch return error.Malformed;
                    l.out[l.out_len..][0..proto.record_header].* = proto.recordHeader(m3.len);
                    l.out_len += proto.record_header + m3.len;
                    l.transport = l.hs.split();
                    std.crypto.secureZero(u8, std.mem.asBytes(&l.hs));
                    l.t_auth_us = now_us;
                    l.state = .await_ok;
                },
                .await_ok, .up => {
                    // Opened in place: the plaintext is shorter than the record.
                    const plain = l.transport.recv.decrypt("", body, body) catch return error.Refused;
                    if (l.plain_len + plain.len > l.plain.len) return error.Malformed;
                    @memcpy(l.plain[l.plain_len..][0..plain.len], plain);
                    l.plain_len += plain.len;
                    var off: usize = 0;
                    while (true) {
                        const f = (proto.decode(l.plain[off..l.plain_len], max_frame) catch return error.Malformed) orelse break;
                        off += f.size;
                        if (l.state == .await_ok) {
                            const line = (if (f.type == .line) proto.Line.parse(f.payload) else null) orelse return error.Refused;
                            if (line != .ok) return error.Refused;
                            l.peer_max_frame = @max(proto.min_max_frame, line.ok.max_frame);
                            l.state = .up;
                            h.ok(ctx, line.ok, l.t_auth_us);
                        } else {
                            h.frame(ctx, f);
                        }
                        if (l.state != .up) return; // the handler ended the link
                    }
                    std.mem.copyForwards(u8, l.plain[0 .. l.plain_len - off], l.plain[off..l.plain_len]);
                    l.plain_len -= off;
                },
                .idle, .connecting => return error.Malformed,
            }
        }

        /// Whether a frame with `payload_len` bytes fits in the outgoing buffer now.
        pub fn room(l: *const Self, payload_len: usize) bool {
            return l.out_len + proto.record_header + proto.header_len + payload_len + noise.tag_len <= l.out.len;
        }

        /// Seal one frame into a record of its own. False when there is no room yet (try
        /// again after a flush) or the link is not up. `pieces` are the payload, in order:
        /// a message that wraps around its ring comes in two.
        pub fn sendFrame(l: *Self, frame_type: proto.FrameType, ch: u32, pieces: []const []const u8) bool {
            if (l.state != .up) return false;
            var len: usize = 0;
            for (pieces) |p| len += p.len;
            if (len > l.peer_max_frame or len > max_frame or !l.room(len)) return false;
            const at = l.out_len + proto.record_header;
            // Assembled in place, then sealed in place.
            const plain = l.out[at..][0 .. proto.header_len + len];
            plain[0..proto.header_len].* = proto.header(frame_type, ch, len);
            var o: usize = proto.header_len;
            for (pieces) |p| {
                @memcpy(plain[o..][0..p.len], p);
                o += p.len;
            }
            const sealed = l.transport.send.encrypt("", plain, l.out[at..][0 .. plain.len + noise.tag_len]) catch return false;
            l.out[l.out_len..][0..proto.record_header].* = proto.recordHeader(sealed.len);
            l.out_len += proto.record_header + sealed.len;
            return true;
        }

        pub fn sendLine(l: *Self, line: proto.Line) bool {
            var buf: [proto.header_len + 320]u8 = undefined;
            const frame = proto.encodeLine(&buf, line) orelse return false;
            return l.sendFrame(.line, 0, &.{frame[proto.header_len..]});
        }

        /// What waits for the transport.
        pub fn pending(l: *const Self) []const u8 {
            return l.out[0..l.out_len];
        }

        /// `n` bytes of `pending` were taken.
        pub fn sent(l: *Self, n: usize) void {
            std.mem.copyForwards(u8, l.out[0 .. l.out_len - n], l.out[n..l.out_len]);
            l.out_len -= n;
        }
    };
}

/// What a node built without `Config.junction` holds in the link's place: nothing, and
/// the same calls, which do nothing, so the node's code needs no compile-time branches.
pub const NoLink = struct {
    state: State = .idle,
    peer_max_frame: u32 = 0,
    t_auth_us: u64 = 0,

    pub fn reset(_: *NoLink) void {}
    pub fn begin(_: *NoLink, _: *const Options, _: [noise.key_len]u8) Error!void {
        return error.Refused;
    }
    pub fn feed(_: *NoLink, _: []const u8, _: *const Options, _: []const u8, _: u64, _: anytype, comptime _: anytype) Error!void {
        return error.Refused;
    }
    pub fn sendFrame(_: *NoLink, _: proto.FrameType, _: u32, _: []const []const u8) bool {
        return false;
    }
    pub fn sendLine(_: *NoLink, _: proto.Line) bool {
        return false;
    }
    pub fn pending(_: *const NoLink) []const u8 {
        return &.{};
    }
    pub fn sent(_: *NoLink, _: usize) void {}
};

/// A time sample from a round trip to the junction: asked at `t1_us`, answered with the
/// junction's clock reading `junction_us`, received at `t4_us`. The junction stamps its
/// answer once, so its own time between receiving and replying counts as round trip.
pub fn sample(t1_us: u64, junction_us: u64, t4_us: u64) fed_time.Sample {
    const t1: i128 = t1_us;
    const t4: i128 = t4_us;
    const j: i128 = junction_us;
    const offset = j - @divFloor(t1 + t4, 2);
    const delay = t4 - t1;
    return .{
        .offset_us = std.math.cast(i64, offset) orelse if (offset < 0) std.math.minInt(i64) else std.math.maxInt(i64),
        .delay_us = if (delay < 0) std.math.maxInt(u64) else @intCast(delay),
    };
}

test "a time sample puts the junction's reading at the middle of the round trip" {
    const s = sample(1_000, 5_000_600, 2_000);
    try std.testing.expectEqual(@as(i64, 5_000_600 - 1_500), s.offset_us);
    try std.testing.expectEqual(@as(u64, 1_000), s.delay_us);
    try std.testing.expectEqual(std.math.maxInt(u64), sample(2_000, 0, 1_000).delay_us);
}
