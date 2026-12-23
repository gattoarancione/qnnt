//! The junction's key file: who may connect, and what each may do (proposals/junction.md,
//! "Access").
//!
//!     # key id     key (hex)       publish      subscribe       serve       request    transmit  receive
//!     site-a       9f3c…           site-a/*     *               site-a/*    *          -         -
//!     lte-17       41ab…           vehicle/17/* vehicle/17/cmd  -           -          -         vehicle/17/setpoint
//!
//! One key per line: an id, the key in hex (at least 16 bytes), then one field per verb, each
//! a comma-separated list of globs or `-` for none. Globs are the library's (`lib/topics.zig`):
//! `*` crosses `/`. Missing trailing fields mean none. `transmit` and `receive` are read and
//! kept for when the junction carries receive/transmit (phase 5).

const std = @import("std");
const topics = @import("../topics.zig");
const proto = @import("../proto/junction.zig");

pub const Verb = enum { publish, subscribe, serve, request, transmit, receive };
const verb_count = @typeInfo(Verb).@"enum".fields.len;

pub const Key = struct {
    id: []const u8,
    key: []const u8,
    globs: [verb_count][]const []const u8,

    /// Whether `name` is allowed for `verb`.
    pub fn allows(k: *const Key, verb: Verb, name: []const u8) bool {
        for (k.globs[@intFromEnum(verb)]) |g| if (topics.globMatch(g, name)) return true;
        return false;
    }

    /// Whether `verb` is allowed anything at all.
    pub fn any(k: *const Key, verb: Verb) bool {
        return k.globs[@intFromEnum(verb)].len != 0;
    }

    /// Whether a pattern asked for is covered by a rule as written, rather than narrowed by
    /// it. Judged on the text: a rule that matches the pattern's own characters, `*`
    /// included, admits everything the pattern does.
    pub fn covers(k: *const Key, verb: Verb, pattern: []const u8) bool {
        return k.allows(verb, pattern);
    }
};

pub const Table = struct {
    arena: std.heap.ArenaAllocator,
    keys: []Key,

    pub fn deinit(t: *Table) void {
        t.arena.deinit();
    }

    pub fn find(t: *const Table, id: []const u8) ?*const Key {
        for (t.keys) |*k| if (std.mem.eql(u8, k.id, id)) return k;
        return null;
    }
};

pub const ParseError = error{ OutOfMemory, BadKeyFile };

/// Parse a key file. On a malformed line, `bad_line` is set to its number (from 1) and the
/// whole file is refused: a junction must not start with half its rules.
pub fn parse(gpa: std.mem.Allocator, text: []const u8, bad_line: *usize) ParseError!Table {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var keys: std.ArrayList(Key) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        bad_line.* = number;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const id = it.next() orelse continue;
        if (id.len > 64) return error.BadKeyFile;
        for (id) |c| if (c < 0x21 or c == 0x7f) return error.BadKeyFile;
        var key_buf: [256]u8 = undefined;
        const key = proto.parseKey(it.next() orelse return error.BadKeyFile, &key_buf) orelse return error.BadKeyFile;
        var k: Key = .{ .id = try a.dupe(u8, id), .key = try a.dupe(u8, key), .globs = @splat(&.{}) };
        for (0..verb_count) |v| {
            const field = it.next() orelse break;
            if (std.mem.eql(u8, field, "-")) continue;
            var globs: std.ArrayList([]const u8) = .empty;
            var parts = std.mem.tokenizeScalar(u8, field, ',');
            while (parts.next()) |g| {
                if (g.len > proto.max_name) return error.BadKeyFile;
                try globs.append(a, try a.dupe(u8, g));
            }
            k.globs[v] = try globs.toOwnedSlice(a);
        }
        if (it.next() != null) return error.BadKeyFile;
        for (keys.items) |other| if (std.mem.eql(u8, other.id, k.id)) return error.BadKeyFile;
        try keys.append(a, k);
    }
    bad_line.* = 0;
    return .{ .arena = arena, .keys = try keys.toOwnedSlice(a) };
}

const testing = std.testing;

test "a key file is read field by field, and `-` and missing fields allow nothing" {
    const text =
        \\# id   key                               publish   subscribe       serve     request
        \\site-a 000102030405060708090a0b0c0d0e0f  site-a/*  *               site-a/*  *
        \\lte-17 101112131415161718191a1b1c1d1e1f  vehicle/17/* vehicle/17/cmd - - - vehicle/17/setpoint
        \\dash   202122232425262728292a2b2c2d2e2f  -  vehicle/*/pos,site-a/imu
    ;
    var bad: usize = 0;
    var t = try parse(testing.allocator, text, &bad);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 3), t.keys.len);
    const a = t.find("site-a").?;
    try testing.expect(a.allows(.publish, "site-a/imu"));
    try testing.expect(!a.allows(.publish, "site-b/imu"));
    try testing.expect(a.allows(.subscribe, "anything/at/all"));
    try testing.expect(!a.any(.transmit));
    const l = t.find("lte-17").?;
    try testing.expect(l.allows(.receive, "vehicle/17/setpoint"));
    try testing.expect(!l.any(.serve));
    const d = t.find("dash").?;
    try testing.expect(!d.any(.publish));
    try testing.expect(d.allows(.subscribe, "vehicle/9/pos"));
    try testing.expect(d.allows(.subscribe, "site-a/imu"));
    try testing.expect(!d.allows(.subscribe, "vehicle/9/cmd"));
    try testing.expect(!d.any(.request));
    try testing.expectEqual(@as([]const u8, &.{ 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f }).len, d.key.len);
    try testing.expect(t.find("nobody") == null);
    // Narrowing is judged on the pattern's text.
    try testing.expect(a.covers(.subscribe, "site-b/*"));
    try testing.expect(!d.covers(.subscribe, "*"));
}

test "a malformed key file is refused whole, with the line that broke it" {
    const cases = [_]struct { text: []const u8, line: usize }{
        .{ .text = "a 0011", .line = 1 }, // key too short
        .{ .text = "a zz0102030405060708090a0b0c0d0e0f", .line = 1 }, // not hex
        .{ .text = "\n\na", .line = 3 }, // no key
        .{ .text = "a 000102030405060708090a0b0c0d0e0f - - - - - - extra", .line = 1 },
        .{ .text = "a 000102030405060708090a0b0c0d0e0f\na 000102030405060708090a0b0c0d0e0f", .line = 2 },
    };
    for (cases) |c| {
        var bad: usize = 0;
        try testing.expectError(error.BadKeyFile, parse(testing.allocator, c.text, &bad));
        try testing.expectEqual(c.line, bad);
    }
}
