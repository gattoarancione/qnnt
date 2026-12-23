//! Built by `zig build test` for a bare-metal Cortex-M4, never run. It only has to compile
//! and link: it calls everything in `proto` the way the microcontroller core will -- fixed
//! buffers, no allocator -- so a change that pulls in the OS, threads or a heap fails the
//! build here instead of on the first board.

const std = @import("std");
const proto = @import("proto.zig");

var line_buf: [256]u8 = undefined;

export fn qnnt_proto_check_fed_entry(line: [*]const u8, len: usize) usize {
    const entry = proto.FedEntry.parseLine(line[0..len]) orelse return 0;
    var w: std.Io.Writer = .fixed(&line_buf);
    w.print("{f}\n", .{entry}) catch return 0;
    return w.buffered().len;
}

export fn qnnt_proto_check_uri(text: [*]const u8, len: usize) u32 {
    const hp = proto.uri.parseTcp(text[0..len]) catch return 0;
    const unix_len: u32 = if (proto.uri.parseUnixPath(text[0..len])) |p| @intCast(p.len) else 0;
    return hp.port + unix_len;
}

export fn qnnt_proto_check_node_id(id: *const proto.NodeId, out: *[proto.node_id.text_len]u8) bool {
    var back: proto.NodeId = undefined;
    return proto.node_id.parse(proto.node_id.format(out, id.*), &back);
}

export fn qnnt_proto_check_fed_time(key: [*]const u8, key_len: usize, sn: *const proto.fed_time.Nonce, cn: *const proto.fed_time.Nonce, line: [*]const u8, len: usize, t1: u64, t4: u64) i64 {
    var it = std.mem.tokenizeAny(u8, line[0..len], " \t\r\n");
    _ = it.next();
    const r = proto.fed_time.Reply.parseFields(&it) orelse return 0;
    if (!proto.fed_time.verify(key[0..key_len], sn.*, cn.*, r)) return 0;
    var f: proto.fed_time.Filter = .{};
    f.add(proto.fed_time.sample(t1, r, t4));
    return f.best().?.offset_us;
}

export fn qnnt_proto_check_stream(line: [*]const u8, len: usize, header: *const [proto.stream.header_len]u8) u64 {
    const h = proto.stream.Header.decode(header);
    const hello = proto.stream.Hello.parse(line[0..len]) orelse return 0;
    var buf: [proto.stream.max_line]u8 = undefined;
    const answer = (proto.stream.Answer{ .welcome = .{ .delivery = hello.delivery } }).format(&buf);
    return h.seq + answer.len;
}

export fn qnnt_proto_check_junction(bytes: [*]const u8, len: usize, out: *[256]u8) usize {
    const frame = (proto.junction.decode(bytes[0..len], proto.junction.min_max_frame) catch return 0) orelse return 0;
    if (frame.type != .line) return 0;
    const line = proto.junction.Line.parse(frame.payload) orelse return 0;
    const again = proto.junction.encodeLine(out, line) orelse return 0;
    return again.len;
}

/// The uplink's side of the Noise handshake, as an MCU would run it (phase 4): the whole
/// of X25519, ChaCha20-Poly1305 and BLAKE2s must build without an OS.
export fn qnnt_proto_check_noise(secret: *const [32]u8, eph: *const [32]u8, reply: [*]const u8, reply_len: usize, out: *[256]u8) usize {
    const noise = proto.noise;
    const s = noise.KeyPair.fromSecret(secret.*) catch return 0;
    const e = noise.KeyPair.fromSecret(eph.*) catch return 0;
    var hs = noise.Handshake.init(.initiator, proto.junction.prologue, s, e);
    const m1 = hs.writeMessage("", out) catch return 0;
    var payload: [64]u8 = undefined;
    _ = hs.readMessage(reply[0..reply_len], &payload) catch return m1.len;
    const m3 = hs.writeMessage("jct-auth node=0 max_frame=1024", out) catch return 0;
    var t = hs.split();
    var sealed: [64]u8 = undefined;
    _ = t.send.encrypt("", "ping", &sealed) catch return 0;
    return m3.len + sealed[0];
}
