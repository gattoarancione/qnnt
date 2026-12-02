//! qnnt-image: make, sign and inspect live-update slot images.
//!
//!     qnnt-image keygen <key-file>
//!         A new Ed25519 signing key, written as its 32-byte seed in hex; prints the public
//!         key, which goes into the firmware.
//!     qnnt-image make --board <name> --version <n> --key <key-file> --code <file>
//!                     [--code-load <addr>] [--data <file> --data-load <addr>] [--entry <addr>]
//!                     [--allow-downgrade] -o <out.slot>
//!         A slot image: the signed 256-byte header, then code, then data.
//!     qnnt-image show <image.slot> [--pubkey <hex>]
//!         The header, whether the payload matches it, and with a public key the signature.
//!
//! Addresses take 0x for hex. The key file is a secret: whoever holds it can update every
//! board that trusts its public key.

const std = @import("std");
const mcu = @import("qnnt").mcu;
const image = mcu.update.image;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

extern "c" fn getentropy(buf: [*]u8, len: usize) c_int;

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print("qnnt-image: " ++ fmt ++ "\n", args);
    return 1;
}

fn readFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try alloc.dupeZ(u8, path);
    defer alloc.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.CannotOpen;
    defer _ = std.c.close(fd);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try list.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    return list.toOwnedSlice(alloc);
}

fn writeFile(alloc: std.mem.Allocator, path: []const u8, bytes: []const u8, mode: std.c.mode_t) !void {
    const z = try alloc.dupeZ(u8, path);
    defer alloc.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
    if (fd < 0) return error.CannotOpen;
    defer _ = std.c.close(fd);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

fn parseNum(text: []const u8) !u64 {
    if (std.mem.startsWith(u8, text, "0x")) return std.fmt.parseInt(u64, text[2..], 16);
    return std.fmt.parseInt(u64, text, 10);
}

fn loadKey(alloc: std.mem.Allocator, path: []const u8) !Ed25519.KeyPair {
    const text = try readFile(alloc, path);
    defer alloc.free(text);
    const hex = std.mem.trim(u8, text, " \r\n\t");
    var seed: [32]u8 = undefined;
    if (hex.len != 64) return error.BadKeyFile;
    _ = std.fmt.hexToBytes(&seed, hex) catch return error.BadKeyFile;
    return Ed25519.KeyPair.generateDeterministic(seed) catch error.BadKeyFile;
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(alloc);
    while (it.next()) |a| try args.append(alloc, a);
    if (args.items.len == 0) return fail("usage: qnnt-image keygen|make|show ... (see the source's header)", .{});
    const cmd = args.items[0];
    const rest = args.items[1..];

    if (std.mem.eql(u8, cmd, "keygen")) {
        if (rest.len != 1) return fail("usage: qnnt-image keygen <key-file>", .{});
        var seed: [32]u8 = undefined;
        if (getentropy(&seed, seed.len) != 0) return fail("no entropy from the system", .{});
        const kp = Ed25519.KeyPair.generateDeterministic(seed) catch return fail("key generation failed", .{});
        const hex = std.fmt.bytesToHex(seed, .lower);
        writeFile(alloc, rest[0], &(hex ++ "\n".*), 0o600) catch return fail("cannot write {s}", .{rest[0]});
        const pub_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);
        // On stdout, alone, so a script can capture it.
        const line = pub_hex ++ "\n".*;
        _ = std.c.write(1, &line, line.len);
        std.debug.print("qnnt-image: secret key in {s} (mode 600); the line above is the public key for the firmware\n", .{rest[0]});
        return 0;
    }

    if (std.mem.eql(u8, cmd, "make")) {
        var board: ?[]const u8 = null;
        var version: ?u64 = null;
        var key_path: ?[]const u8 = null;
        var code_path: ?[]const u8 = null;
        var data_path: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var code_load: u64 = 0;
        var data_load: u64 = 0;
        var entry: ?u64 = null;
        var downgrade = false;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--allow-downgrade")) {
                downgrade = true;
                continue;
            }
            if (i + 1 >= rest.len) return fail("{s} needs a value", .{a});
            const v = rest[i + 1];
            i += 1;
            if (std.mem.eql(u8, a, "--board")) board = v //
            else if (std.mem.eql(u8, a, "--version")) version = parseNum(v) catch return fail("bad version {s}", .{v}) //
            else if (std.mem.eql(u8, a, "--key")) key_path = v //
            else if (std.mem.eql(u8, a, "--code")) code_path = v //
            else if (std.mem.eql(u8, a, "--data")) data_path = v //
            else if (std.mem.eql(u8, a, "-o")) out_path = v //
            else if (std.mem.eql(u8, a, "--code-load")) code_load = parseNum(v) catch return fail("bad address {s}", .{v}) //
            else if (std.mem.eql(u8, a, "--data-load")) data_load = parseNum(v) catch return fail("bad address {s}", .{v}) //
            else if (std.mem.eql(u8, a, "--entry")) entry = parseNum(v) catch return fail("bad address {s}", .{v}) //
            else return fail("unknown option {s}", .{a});
        }
        if (board == null or version == null or key_path == null or code_path == null or out_path == null)
            return fail("make needs --board, --version, --key, --code and -o", .{});
        if (board.?.len > 16) return fail("board name over 16 bytes", .{});
        const kp = loadKey(alloc, key_path.?) catch return fail("cannot read the key in {s}", .{key_path.?});
        const code = readFile(alloc, code_path.?) catch return fail("cannot read {s}", .{code_path.?});
        defer alloc.free(code);
        const data: []u8 = if (data_path) |p| readFile(alloc, p) catch return fail("cannot read {s}", .{p}) else &.{};
        defer if (data_path != null) alloc.free(data);

        var sha = Sha256.init(.{});
        sha.update(code);
        sha.update(data);
        var h: image.Header = .{
            .flags = if (downgrade) image.flag_allow_downgrade else 0,
            .board = image.boardTag(board.?),
            .version = version.?,
            .code_len = @intCast(code.len),
            .code_load = @intCast(code_load),
            .data_len = @intCast(data.len),
            .data_load = @intCast(data_load),
            .entry = @intCast(entry orelse code_load),
            .payload_sha256 = undefined,
        };
        sha.final(&h.payload_sha256);
        image.sign(&h, kp) catch return fail("signing failed", .{});
        const out = try alloc.alloc(u8, image.header_size + code.len + data.len);
        defer alloc.free(out);
        h.encode(out[0..image.header_size]);
        @memcpy(out[image.header_size..][0..code.len], code);
        @memcpy(out[image.header_size + code.len ..], data);
        writeFile(alloc, out_path.?, out, 0o644) catch return fail("cannot write {s}", .{out_path.?});
        const d = std.fmt.bytesToHex(h.digest(), .lower);
        std.debug.print("{s}: {s} v{d}, {d} bytes of code and {d} of data, digest {s}\n", .{ out_path.?, board.?, version.?, code.len, data.len, d[0..16] });
        return 0;
    }

    if (std.mem.eql(u8, cmd, "show")) {
        if (rest.len != 1 and !(rest.len == 3 and std.mem.eql(u8, rest[1], "--pubkey")))
            return fail("usage: qnnt-image show <image.slot> [--pubkey <hex>]", .{});
        const bytes = readFile(alloc, rest[0]) catch return fail("cannot read {s}", .{rest[0]});
        defer alloc.free(bytes);
        if (bytes.len < image.header_size) return fail("too short for a header", .{});
        const h = image.Header.decode(bytes[0..image.header_size]) catch |e| return fail("not a slot image: {s}", .{@errorName(e)});
        var d: [32]u8 = undefined;
        Sha256.hash(bytes[image.header_size..], &d, .{});
        const payload_ok = bytes.len == image.header_size + h.payloadLen() and std.mem.eql(u8, &d, &h.payload_sha256);
        const digest = std.fmt.bytesToHex(h.digest(), .lower);
        std.debug.print(
            \\board      {s}
            \\version    {d}{s}
            \\code       {d} bytes at 0x{x:0>8}
            \\data       {d} bytes at 0x{x:0>8}
            \\entry      0x{x:0>8}
            \\digest     {s}
            \\payload    {s}
            \\
        , .{
            h.boardName(),                                                  h.version,   if (h.flags & image.flag_allow_downgrade != 0) " (downgrade allowed)" else "",
            h.code_len,                                                     h.code_load, h.data_len,
            h.data_load,                                                    h.entry,     &digest,
            if (payload_ok) "intact" else "DOES NOT MATCH the header",
        });
        if (rest.len == 3) {
            var pk: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&pk, rest[2]) catch return fail("bad public key", .{});
            image.verify(h, pk, h.boardName(), 0, std.math.maxInt(u32)) catch |e| {
                std.debug.print("signature  {s}\n", .{@errorName(e)});
                return 1;
            };
            std.debug.print("signature  good\n", .{});
        }
        return if (payload_ok) 0 else 1;
    }
    return fail("unknown command {s}", .{cmd});
}
