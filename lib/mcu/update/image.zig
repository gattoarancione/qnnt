//! A slot image: a 256-byte signed header, then the payload -- the firmware's code bytes
//! followed by its data bytes, to be copied to the RAM addresses the header names.
//!
//!     0    magic "qnntimg1"
//!     8    format u16 = 1, flags u16 (bit 0: downgrade allowed)
//!     12   board [16]u8, zero padded: an image for one board is refused by another
//!     28   version u64: must rise from one update to the next, unless downgrade is allowed
//!     36   payload_len u32 = code_len + data_len
//!     40   code_len u32, code_load u32, data_len u32, data_load u32, entry u32
//!     60   boot_param u32: board-specific (on Teensy, the FlexRAM bank configuration)
//!     64   payload_sha256 [32]u8
//!     96   reserved, zero
//!     192  signature [64]u8: Ed25519 over bytes 0..192
//!
//! Little-endian throughout. See proposals/mcu-main-loop.md, "Live update on the Teensy".

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const header_size = 256;
pub const signed_size = 192;
pub const magic = "qnntimg1";
pub const format: u16 = 1;
pub const flag_allow_downgrade: u16 = 1;

pub const Header = struct {
    flags: u16 = 0,
    board: [16]u8 = @splat(0),
    version: u64,
    code_len: u32,
    code_load: u32,
    data_len: u32,
    data_load: u32,
    entry: u32,
    boot_param: u32 = 0,
    payload_sha256: [32]u8,
    signature: [64]u8 = @splat(0),

    pub fn payloadLen(h: Header) u32 {
        return h.code_len + h.data_len;
    }

    pub fn boardName(h: *const Header) []const u8 {
        return std.mem.sliceTo(&h.board, 0);
    }

    pub fn encode(h: Header, out: *[header_size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..8], magic);
        std.mem.writeInt(u16, out[8..10], format, .little);
        std.mem.writeInt(u16, out[10..12], h.flags, .little);
        @memcpy(out[12..28], &h.board);
        std.mem.writeInt(u64, out[28..36], h.version, .little);
        std.mem.writeInt(u32, out[36..40], h.payloadLen(), .little);
        std.mem.writeInt(u32, out[40..44], h.code_len, .little);
        std.mem.writeInt(u32, out[44..48], h.code_load, .little);
        std.mem.writeInt(u32, out[48..52], h.data_len, .little);
        std.mem.writeInt(u32, out[52..56], h.data_load, .little);
        std.mem.writeInt(u32, out[56..60], h.entry, .little);
        std.mem.writeInt(u32, out[60..64], h.boot_param, .little);
        @memcpy(out[64..96], &h.payload_sha256);
        @memcpy(out[192..256], &h.signature);
    }

    pub const ParseError = error{ BadMagic, BadFormat, BadLength };

    /// The fields, checked for shape only: nothing here says the header is genuine.
    pub fn decode(bytes: *const [header_size]u8) ParseError!Header {
        if (!std.mem.eql(u8, bytes[0..8], magic)) return error.BadMagic;
        if (std.mem.readInt(u16, bytes[8..10], .little) != format) return error.BadFormat;
        const h: Header = .{
            .flags = std.mem.readInt(u16, bytes[10..12], .little),
            .board = bytes[12..28].*,
            .version = std.mem.readInt(u64, bytes[28..36], .little),
            .code_len = std.mem.readInt(u32, bytes[40..44], .little),
            .code_load = std.mem.readInt(u32, bytes[44..48], .little),
            .data_len = std.mem.readInt(u32, bytes[48..52], .little),
            .data_load = std.mem.readInt(u32, bytes[52..56], .little),
            .entry = std.mem.readInt(u32, bytes[56..60], .little),
            .boot_param = std.mem.readInt(u32, bytes[60..64], .little),
            .payload_sha256 = bytes[64..96].*,
            .signature = bytes[192..256].*,
        };
        const total = std.math.add(u32, h.code_len, h.data_len) catch return error.BadLength;
        if (std.mem.readInt(u32, bytes[36..40], .little) != total) return error.BadLength;
        return h;
    }

    /// The digest the slot table records for this header: what the loader trusts once the
    /// updater has checked the signature.
    pub fn digest(h: Header) [32]u8 {
        var bytes: [header_size]u8 = undefined;
        h.encode(&bytes);
        var d: [32]u8 = undefined;
        Sha256.hash(&bytes, &d, .{});
        return d;
    }
};

pub fn boardTag(name: []const u8) [16]u8 {
    var tag: [16]u8 = @splat(0);
    @memcpy(tag[0..@min(name.len, 16)], name[0..@min(name.len, 16)]);
    return tag;
}

/// Sign `h` in place with `key`: the signature covers the first 192 encoded bytes.
pub fn sign(h: *Header, key: Ed25519.KeyPair) !void {
    var bytes: [header_size]u8 = undefined;
    h.signature = @splat(0);
    h.encode(&bytes);
    const sig = try key.sign(bytes[0..signed_size], null);
    h.signature = sig.toBytes();
}

pub const VerifyError = error{ BadSignature, WrongBoard, Downgrade, TooLarge };

/// Whether `h` is genuine, for this board, newer than `running` (unless it says a downgrade
/// is allowed), and fits a slot of `slot_capacity` bytes.
pub fn verify(h: Header, public_key: [32]u8, board: []const u8, running: u64, slot_capacity: u32) VerifyError!void {
    var bytes: [header_size]u8 = undefined;
    h.encode(&bytes);
    const key = Ed25519.PublicKey.fromBytes(public_key) catch return error.BadSignature;
    Ed25519.Signature.fromBytes(h.signature).verify(bytes[0..signed_size], key) catch return error.BadSignature;
    if (!std.mem.eql(u8, h.boardName(), board)) return error.WrongBoard;
    if (h.version <= running and h.flags & flag_allow_downgrade == 0) return error.Downgrade;
    if (@as(u64, header_size) + h.payloadLen() > slot_capacity) return error.TooLarge;
}

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

pub fn testKey() Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(0x42)) catch unreachable;
}

pub fn testHeader(version: u64, payload: []const u8) Header {
    var h: Header = .{
        .board = boardTag("teensy41"),
        .version = version,
        .code_len = @intCast(payload.len / 2),
        .code_load = 0x20,
        .data_len = @intCast(payload.len - payload.len / 2),
        .data_load = 0x2000_0000,
        .entry = 0x21,
        .payload_sha256 = undefined,
    };
    Sha256.hash(payload, &h.payload_sha256, .{});
    return h;
}

test "a header round-trips through its bytes" {
    var h = testHeader(7, "the payload");
    try sign(&h, testKey());
    var bytes: [header_size]u8 = undefined;
    h.encode(&bytes);
    const back = try Header.decode(&bytes);
    try testing.expectEqual(h.version, back.version);
    try testing.expectEqualStrings("teensy41", back.boardName());
    try testing.expectEqual(h.payloadLen(), back.payloadLen());
    try testing.expectEqualSlices(u8, &h.signature, &back.signature);
}

test "a signed header verifies; tampering, another key, another board, or an old version does not" {
    const key = testKey();
    var h = testHeader(10, "firmware");
    try sign(&h, key);
    const pk = key.public_key.toBytes();
    try verify(h, pk, "teensy41", 9, 1 << 20);

    var tampered = h;
    tampered.entry += 2;
    try testing.expectError(error.BadSignature, verify(tampered, pk, "teensy41", 9, 1 << 20));

    const other = Ed25519.KeyPair.generateDeterministic(@splat(0x43)) catch unreachable;
    try testing.expectError(error.BadSignature, verify(h, other.public_key.toBytes(), "teensy41", 9, 1 << 20));
    try testing.expectError(error.WrongBoard, verify(h, pk, "mps2-an386", 9, 1 << 20));
    try testing.expectError(error.Downgrade, verify(h, pk, "teensy41", 10, 1 << 20));
    try testing.expectError(error.TooLarge, verify(h, pk, "teensy41", 9, 100));

    // A downgrade the signer allowed is accepted.
    var down = testHeader(3, "older firmware");
    down.flags = flag_allow_downgrade;
    try sign(&down, key);
    try verify(down, pk, "teensy41", 10, 1 << 20);
}

test "malformed headers are refused before anything trusts them" {
    var bytes: [header_size]u8 = undefined;
    testHeader(1, "x").encode(&bytes);
    var bad = bytes;
    bad[0] = 'Q';
    try testing.expectError(error.BadMagic, Header.decode(&bad));
    bad = bytes;
    bad[8] = 2;
    try testing.expectError(error.BadFormat, Header.decode(&bad));
    bad = bytes;
    bad[36] +%= 1;
    try testing.expectError(error.BadLength, Header.decode(&bad));
}
