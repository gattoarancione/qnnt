//! Identity files: a party's static X25519 key pair, for the junction and its uplinks
//! (proposals/junction.md, phase 2).
//!
//!     # qnnt junction identity: the secret half. Keep it on this host, mode 0600.
//!     # public f77ff4b10788bfdca62ca0bb160d427cf5762d85f2b5cad6807ec9c3febbde09
//!     0a0a0a0a…
//!
//! The last line is the secret, 64 hex digits; comments are ignored on reading, and the
//! public half is written into one only for the operator's convenience -- it is always
//! derived again from the secret, never trusted from the file.

const std = @import("std");
const noise = @import("../proto/noise.zig");

/// The pair in an identity file's text, or null if it holds no well-formed secret.
pub fn parse(text: []const u8) ?noise.KeyPair {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        const secret = noise.parseKey(line) orelse return null;
        return noise.KeyPair.fromSecret(secret) catch null;
    }
    return null;
}

/// The text of an identity file for `kp`.
pub fn format(kp: noise.KeyPair, buf: *[256]u8) []const u8 {
    return std.fmt.bufPrint(buf,
        \\# qnnt junction identity: the secret half. Keep it on this host, mode 0600.
        \\# public {x}
        \\{x}
        \\
    , .{ &kp.public, &kp.secret }) catch unreachable;
}

pub const LoadError = error{ CannotRead, Malformed };

/// Read an identity file. Warns, as ssh does, when others may read it.
pub fn load(path: []const u8, warn_prefix: []const u8) LoadError!noise.KeyPair {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pathz = std.fmt.bufPrintZ(&path_buf, "{s}", .{path}) catch return error.CannotRead;
    const fd = std.c.open(pathz, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.CannotRead;
    defer _ = std.c.close(fd);
    if (modeOf(fd, pathz)) |mode| if (mode & 0o077 != 0)
        std.debug.print("{s}: {s} can be read by others; it holds a secret key (chmod 600)\n", .{ warn_prefix, path });
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const r = std.c.read(fd, buf[n..].ptr, buf.len - n);
        if (r <= 0) break;
        n += @intCast(r);
    }
    defer std.crypto.secureZero(u8, &buf);
    return parse(buf[0..n]) orelse error.Malformed;
}

/// The file's permission bits. std.c has no fstat for Linux, where statx is the call.
fn modeOf(fd: std.c.fd_t, pathz: [*:0]const u8) ?u32 {
    if (@import("builtin").os.tag == .linux) {
        var sx: std.os.linux.Statx = undefined;
        if (std.c.statx(std.c.AT.FDCWD, pathz, 0, .{ .MODE = true }, &sx) != 0) return null;
        return sx.mode;
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0) return null;
    return @intCast(st.mode);
}

pub const SaveError = error{ Exists, CannotWrite, WeakKey };

/// A fresh pair from `random` (32 bytes from the OS), written to `path`, which must not
/// exist yet, readable by its owner only.
pub fn generate(path: []const u8, random: [noise.key_len]u8) SaveError!noise.KeyPair {
    const kp = noise.KeyPair.fromSecret(random) catch return error.WeakKey;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pathz = std.fmt.bufPrintZ(&path_buf, "{s}", .{path}) catch return error.CannotWrite;
    const fd = std.c.open(pathz, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return if (std.posix.errno(fd) == .EXIST) error.Exists else error.CannotWrite;
    defer _ = std.c.close(fd);
    var text_buf: [256]u8 = undefined;
    const text = format(kp, &text_buf);
    defer std.crypto.secureZero(u8, &text_buf);
    if (std.c.write(fd, text.ptr, text.len) != text.len) return error.CannotWrite;
    return kp;
}

const testing = std.testing;

test "an identity file gives back its pair, and the public half is derived, not read" {
    const kp = try noise.KeyPair.fromSecret(@splat(0x0a));
    var buf: [256]u8 = undefined;
    const text = format(kp, &buf);
    const back = parse(text).?;
    try testing.expectEqualSlices(u8, &kp.secret, &back.secret);
    try testing.expectEqualSlices(u8, &kp.public, &back.public);
    // A wrong `# public` comment changes nothing.
    const lying = "# public 0000000000000000000000000000000000000000000000000000000000000000\n" ++ "0a" ** 32 ++ "\n";
    try testing.expectEqualSlices(u8, &kp.public, &parse(lying).?.public);
    try testing.expect(parse("# nothing here\n") == null);
    try testing.expect(parse("0a0a") == null);
}
