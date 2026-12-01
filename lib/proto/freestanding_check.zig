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
