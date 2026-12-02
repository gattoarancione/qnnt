//! qnnt-image: make, sign and inspect live-update slot images.
//!
//!     qnnt-image keygen <key-file>
//!         A new Ed25519 signing key, written as its 32-byte seed in hex; prints the public
//!         key, which goes into the firmware.
//!     qnnt-image make --board <name> --version <n> --key <key-file> --code <file>
//!                     [--code-load <addr>] [--data <file> --data-load <addr>] [--entry <addr>]
//!                     [--allow-downgrade] -o <out.slot>
//!         A slot image: the signed 256-byte header, then code, then data.
//!     qnnt-image make --elf <firmware> --board <name> --version <n> --key <key-file> -o <out.slot>
//!         The same from a slot firmware's ELF (built with -Dslot): segments in ITCM become
//!         the code, segments in DTCM the data, the ELF's entry the entry. A segment
//!         anywhere else is refused -- a slot firmware must not run from flash.
//!     qnnt-image hex <loader.hex> <image.slot> -o <factory.hex>
//!         A whole-flash HEX for teensy_loader_cli: the loader, and the image in slot A, as
//!         a board leaves the factory. (Flashing it erases the rest of the flash, the slot
//!         table included.)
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

/// Where slot A starts on the Teensy 4.1 (boards/teensy41/board.zig, `update.slots`).
const slot_a_address: u32 = 0x6002_0000;

const itcm_end: u64 = 512 * 1024;
const dtcm_start: u64 = 0x2000_0000;
const dtcm_end: u64 = dtcm_start + 512 * 1024;

const Split = struct { code: []u8, data: []u8, code_load: u64, data_load: u64, entry: u64 };

/// A slot firmware's loadable segments, by where they run: ITCM is code, DTCM is data.
fn splitElf(alloc: std.mem.Allocator, elf: []const u8) !Split {
    if (elf.len < 52 or !std.mem.eql(u8, elf[0..4], "\x7fELF")) return error.NotAnElf;
    if (elf[4] != 1 or elf[5] != 1) return error.NotA32BitLittleEndianElf;
    const entry = std.mem.readInt(u32, elf[0x18..0x1C], .little);
    const phoff = std.mem.readInt(u32, elf[0x1C..0x20], .little);
    const phentsize = std.mem.readInt(u16, elf[0x2A..0x2C], .little);
    const phnum = std.mem.readInt(u16, elf[0x2C..0x2E], .little);
    var ranges: [2]struct { lo: u64 = std.math.maxInt(u64), hi: u64 = 0 } = .{ .{}, .{} };
    // Two passes: the extent of each region, then the bytes.
    for (0..2) |pass| {
        var bufs: [2][]u8 = .{ &.{}, &.{} };
        if (pass == 1) {
            for (0..2) |k| {
                if (ranges[k].hi > ranges[k].lo) {
                    bufs[k] = try alloc.alloc(u8, @intCast(ranges[k].hi - ranges[k].lo));
                    @memset(bufs[k], 0);
                }
            }
        }
        for (0..phnum) |i| {
            const ph = phoff + i * phentsize;
            if (ph + 32 > elf.len) return error.Truncated;
            const p = elf[ph..][0..32];
            if (std.mem.readInt(u32, p[0..4], .little) != 1) continue; // PT_LOAD
            const off = std.mem.readInt(u32, p[4..8], .little);
            const vaddr = std.mem.readInt(u32, p[8..12], .little);
            const filesz = std.mem.readInt(u32, p[16..20], .little);
            if (filesz == 0) continue;
            if (@as(u64, off) + filesz > elf.len) return error.Truncated;
            const end = @as(u64, vaddr) + filesz;
            const k: usize = if (end <= itcm_end) 0 else if (vaddr >= dtcm_start and end <= dtcm_end) 1 else return error.SegmentOutsideItcmAndDtcm;
            if (pass == 0) {
                ranges[k].lo = @min(ranges[k].lo, vaddr);
                ranges[k].hi = @max(ranges[k].hi, end);
            } else {
                @memcpy(bufs[k][@intCast(vaddr - ranges[k].lo)..][0..filesz], elf[off..][0..filesz]);
            }
        }
        if (pass == 1) {
            if (bufs[0].len == 0) return error.NoCode;
            if (entry & ~@as(u32, 1) >= itcm_end) return error.EntryOutsideItcm;
            return .{
                .code = bufs[0],
                .data = bufs[1],
                .code_load = ranges[0].lo,
                .data_load = if (bufs[1].len > 0) ranges[1].lo else 0,
                .entry = entry & ~@as(u32, 1),
            };
        }
    }
    unreachable;
}

/// Intel HEX data records for `bytes` at `addr`, with extended linear address records.
fn appendHex(alloc: std.mem.Allocator, out: *std.ArrayList(u8), addr: u32, bytes: []const u8) !void {
    var upper: ?u16 = null;
    var off: usize = 0;
    while (off < bytes.len) {
        const a: u32 = addr + @as(u32, @intCast(off));
        const hi: u16 = @truncate(a >> 16);
        if (upper != hi) {
            upper = hi;
            try record(alloc, out, 0, 4, &.{ @truncate(hi >> 8), @truncate(hi) });
        }
        // Sixteen bytes, never across a 64 KiB boundary.
        const n = @min(16, bytes.len - off, 0x10000 - (a & 0xFFFF));
        try record(alloc, out, @truncate(a), 0, bytes[off..][0..n]);
        off += n;
    }
}

fn record(alloc: std.mem.Allocator, out: *std.ArrayList(u8), addr: u16, kind: u8, data: []const u8) !void {
    var sum: u8 = @truncate(data.len);
    sum +%= @truncate(addr >> 8);
    sum +%= @truncate(addr);
    sum +%= kind;
    for (data) |b| sum +%= b;
    var line: [64]u8 = undefined;
    var w: usize = 0;
    const head = try std.fmt.bufPrint(line[w..], ":{X:0>2}{X:0>4}{X:0>2}", .{ data.len, addr, kind });
    w += head.len;
    for (data) |b| w += (try std.fmt.bufPrint(line[w..], "{X:0>2}", .{b})).len;
    w += (try std.fmt.bufPrint(line[w..], "{X:0>2}\n", .{(~sum) +% 1})).len;
    try out.appendSlice(alloc, line[0..w]);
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
        var elf_path: ?[]const u8 = null;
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
            else if (std.mem.eql(u8, a, "--elf")) elf_path = v //
            else if (std.mem.eql(u8, a, "--data")) data_path = v //
            else if (std.mem.eql(u8, a, "-o")) out_path = v //
            else if (std.mem.eql(u8, a, "--code-load")) code_load = parseNum(v) catch return fail("bad address {s}", .{v}) //
            else if (std.mem.eql(u8, a, "--data-load")) data_load = parseNum(v) catch return fail("bad address {s}", .{v}) //
            else if (std.mem.eql(u8, a, "--entry")) entry = parseNum(v) catch return fail("bad address {s}", .{v}) //
            else return fail("unknown option {s}", .{a});
        }
        if (board == null or version == null or key_path == null or (code_path == null and elf_path == null) or out_path == null)
            return fail("make needs --board, --version, --key, --code or --elf, and -o", .{});
        if (board.?.len > 16) return fail("board name over 16 bytes", .{});
        const kp = loadKey(alloc, key_path.?) catch return fail("cannot read the key in {s}", .{key_path.?});
        var code: []u8 = undefined;
        var data: []u8 = &.{};
        if (elf_path) |ep| {
            const elf = readFile(alloc, ep) catch return fail("cannot read {s}", .{ep});
            defer alloc.free(elf);
            const split = splitElf(alloc, elf) catch |e| return fail("{s}: {s}", .{ ep, @errorName(e) });
            code = split.code;
            data = split.data;
            code_load = split.code_load;
            data_load = split.data_load;
            entry = split.entry;
        } else {
            code = readFile(alloc, code_path.?) catch return fail("cannot read {s}", .{code_path.?});
            if (data_path) |p| data = readFile(alloc, p) catch return fail("cannot read {s}", .{p});
        }
        defer alloc.free(code);
        defer if (data.len > 0) alloc.free(data);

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

    if (std.mem.eql(u8, cmd, "hex")) {
        if (rest.len != 4 or !std.mem.eql(u8, rest[2], "-o")) return fail("usage: qnnt-image hex <loader.hex> <image.slot> -o <factory.hex>", .{});
        const loader = readFile(alloc, rest[0]) catch return fail("cannot read {s}", .{rest[0]});
        defer alloc.free(loader);
        const img = readFile(alloc, rest[1]) catch return fail("cannot read {s}", .{rest[1]});
        defer alloc.free(img);
        if (img.len < image.header_size) return fail("{s} is not a slot image", .{rest[1]});
        _ = image.Header.decode(img[0..image.header_size]) catch return fail("{s} is not a slot image", .{rest[1]});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        // The loader's records, all but its end-of-file record.
        var lines = std.mem.tokenizeAny(u8, loader, "\r\n");
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, ":00000001")) continue;
            try out.appendSlice(alloc, line);
            try out.append(alloc, '\n');
        }
        try appendHex(alloc, &out, slot_a_address, img);
        try out.appendSlice(alloc, ":00000001FF\n");
        writeFile(alloc, rest[3], out.items, 0o644) catch return fail("cannot write {s}", .{rest[3]});
        std.debug.print("{s}: loader, and {d} bytes in slot A at 0x{x}\n", .{ rest[3], img.len, slot_a_address });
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
