//! A node's identity as it travels: 16 random bytes, written as 32 lowercase hex digits.
//!
//! The identity is what version comparisons and loop suppression key on; addresses are
//! only routing hints. See `NodeId` in qnnt.zig for how a host picks one.

const std = @import("std");

pub const NodeId = [16]u8;

/// Length of the text form.
pub const text_len = 32;

/// The 32-digit lowercase hex form of `id`, written into `buf`.
pub fn format(buf: *[text_len]u8, id: NodeId) []const u8 {
    return std.fmt.bufPrint(buf, "{x}", .{id}) catch buf[0..0];
}

/// Parse the text form into `out`. False for anything but exactly 32 hex digits; either
/// case is accepted, as `std.fmt.hexToBytes` does.
pub fn parse(text: []const u8, out: *NodeId) bool {
    if (text.len != text_len) return false;
    _ = std.fmt.hexToBytes(out, text) catch return false;
    return true;
}

test "a node id round-trips through its text form" {
    const id: NodeId = .{ 0x00, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x10 };
    var buf: [text_len]u8 = undefined;
    const text = format(&buf, id);
    try std.testing.expectEqualStrings("000123456789abcdeffedcba98765410", text);

    var back: NodeId = undefined;
    try std.testing.expect(parse(text, &back));
    try std.testing.expectEqualSlices(u8, &id, &back);
}

test "node id parsing rejects wrong lengths and non-hex, and accepts upper case" {
    var out: NodeId = undefined;
    try std.testing.expect(!parse("", &out));
    try std.testing.expect(!parse("000123456789abcdeffedcba9876541", &out)); // 31
    try std.testing.expect(!parse("000123456789abcdeffedcba987654100", &out)); // 33
    try std.testing.expect(!parse("000123456789abcdeffedcba9876541g", &out));
    try std.testing.expect(parse("000123456789ABCDEFFEDCBA98765410", &out));
    try std.testing.expectEqual(@as(u8, 0xab), out[6]);
}
