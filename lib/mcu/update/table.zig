//! The slot table: which slot to boot, what each slot holds, and how often a trial slot has
//! been tried. Two copies in two sectors; every write goes to the copy that was not written
//! last, with a higher sequence number and a CRC, so a power cut during a write leaves the
//! other copy whole and current. Reading takes the valid copy with the highest sequence.
//!
//!     0    magic "QSLT" u32
//!     4    seq u32
//!     8    boot u8 (0 = slot A, 1 = slot B), attempts u8 (boots of a trial slot so far)
//!     10   slot A: state u8, version u64, header digest [32]u8   (41 bytes)
//!     51   slot B: the same
//!     92   rolled_back_version u64: a trial that never confirmed, 0 if none
//!     100  crc32 u32 over bytes 0..100

const std = @import("std");
const flash_mod = @import("flash.zig");
const Flash = flash_mod.Flash;

pub const magic: u32 = 0x544C5351; // "QSLT"
pub const record_size = 104;

pub const State = enum(u8) {
    empty = 0,
    /// Written and verified, booted on probation until it confirms.
    trial = 1,
    confirmed = 2,
    /// A trial that never confirmed; never booted again.
    failed = 3,
};

pub const Slot = struct {
    state: State = .empty,
    version: u64 = 0,
    digest: [32]u8 = @splat(0),
};

pub const Table = struct {
    seq: u32 = 0,
    boot: u1 = 0,
    attempts: u8 = 0,
    slots: [2]Slot = .{ .{}, .{} },
    rolled_back_version: u64 = 0,

    pub fn encode(t: Table, out: *[record_size]u8) void {
        @memset(out, 0);
        std.mem.writeInt(u32, out[0..4], magic, .little);
        std.mem.writeInt(u32, out[4..8], t.seq, .little);
        out[8] = t.boot;
        out[9] = t.attempts;
        for (t.slots, 0..) |s, i| {
            const o = 10 + i * 41;
            out[o] = @intFromEnum(s.state);
            std.mem.writeInt(u64, out[o + 1 ..][0..8], s.version, .little);
            @memcpy(out[o + 9 .. o + 41], &s.digest);
        }
        std.mem.writeInt(u64, out[92..100], t.rolled_back_version, .little);
        std.mem.writeInt(u32, out[100..104], std.hash.Crc32.hash(out[0..100]), .little);
    }

    /// Null for anything but an intact record: erased, half-written, or corrupt.
    pub fn decode(b: *const [record_size]u8) ?Table {
        if (std.mem.readInt(u32, b[0..4], .little) != magic) return null;
        if (std.mem.readInt(u32, b[100..104], .little) != std.hash.Crc32.hash(b[0..100])) return null;
        if (b[8] > 1) return null;
        var t: Table = .{
            .seq = std.mem.readInt(u32, b[4..8], .little),
            .boot = @intCast(b[8]),
            .attempts = b[9],
            .rolled_back_version = std.mem.readInt(u64, b[92..100], .little),
        };
        for (&t.slots, 0..) |*s, i| {
            const o = 10 + i * 41;
            s.state = switch (b[o]) {
                0 => .empty,
                1 => .trial,
                2 => .confirmed,
                3 => .failed,
                else => return null,
            };
            s.version = std.mem.readInt(u64, b[o + 1 ..][0..8], .little);
            s.digest = b[o + 9 ..][0..32].*;
        }
        return t;
    }
};

/// Where the two copies live.
pub const Location = struct { copy0: u32, copy1: u32 };

pub const Loaded = struct {
    table: Table,
    /// Which copy it came from; the next write goes to the other.
    from: u1,
};

/// The current table, or null when neither copy is intact (a fresh board).
pub fn load(f: Flash, loc: Location) flash_mod.Error!?Loaded {
    var best: ?Loaded = null;
    for ([2]u32{ loc.copy0, loc.copy1 }, 0..) |addr, i| {
        var b: [record_size]u8 = undefined;
        try f.read(addr, &b);
        const t = Table.decode(&b) orelse continue;
        if (best == null or t.seq -% best.?.table.seq < 0x8000_0000 and t.seq != best.?.table.seq) {
            best = .{ .table = t, .from = @intCast(i) };
        }
    }
    return best;
}

/// Write `t` with the next sequence number into the copy not written last. Returns what was
/// written, so the caller holds the current state.
pub fn store(f: Flash, loc: Location, current: ?Loaded, t: Table) flash_mod.Error!Loaded {
    var next = t;
    next.seq = if (current) |c| c.table.seq +% 1 else 1;
    const target: u1 = if (current) |c| ~c.from else 0;
    var b: [record_size]u8 = undefined;
    next.encode(&b);
    const addr = if (target == 0) loc.copy0 else loc.copy1;
    try f.erase(addr);
    try f.program(addr, &b);
    return .{ .table = next, .from = target };
}

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;
const sim_loc: Location = .{ .copy0 = 0, .copy1 = flash_mod.sector_size };

test "a table round-trips, and any damage makes it unreadable" {
    var t: Table = .{ .seq = 9, .boot = 1, .attempts = 2, .rolled_back_version = 4 };
    t.slots[0] = .{ .state = .confirmed, .version = 3, .digest = @splat(0xAA) };
    t.slots[1] = .{ .state = .trial, .version = 4, .digest = @splat(0xBB) };
    var b: [record_size]u8 = undefined;
    t.encode(&b);
    const back = Table.decode(&b).?;
    try testing.expectEqual(t.boot, back.boot);
    try testing.expectEqual(State.trial, back.slots[1].state);
    try testing.expectEqual(@as(u64, 4), back.rolled_back_version);
    for (0..record_size) |i| {
        var bad = b;
        bad[i] ^= 0x01;
        try testing.expect(Table.decode(&bad) == null);
    }
    var erased: [record_size]u8 = @splat(0xFF);
    try testing.expect(Table.decode(&erased) == null);
}

test "writes alternate between the copies and the newest wins" {
    var sim: flash_mod.SimFlash(2 * flash_mod.sector_size) = .{};
    const f = sim.flash();
    try testing.expect(try load(f, sim_loc) == null);
    var cur = try store(f, sim_loc, null, .{ .attempts = 1 });
    try testing.expectEqual(@as(u1, 0), cur.from);
    cur = try store(f, sim_loc, cur, .{ .attempts = 2 });
    try testing.expectEqual(@as(u1, 1), cur.from);
    cur = try store(f, sim_loc, cur, .{ .attempts = 3 });
    const got = (try load(f, sim_loc)).?;
    try testing.expectEqual(@as(u8, 3), got.table.attempts);
    try testing.expectEqual(@as(u32, 3), got.table.seq);
}

test "a write cut by the power leaves the previous table in force" {
    for (0..2) |op| {
        var sim: flash_mod.SimFlash(2 * flash_mod.sector_size) = .{};
        const f = sim.flash();
        var cur = try store(f, sim_loc, null, .{ .attempts = 1 });
        cur = try store(f, sim_loc, cur, .{ .attempts = 2 });
        sim.budget = @intCast(op); // die during the erase, or during the program
        try testing.expectError(error.PowerCut, store(f, sim_loc, cur, .{ .attempts = 3 }));
        sim.budget = null;
        try testing.expectEqual(@as(u8, 2), (try load(f, sim_loc)).?.table.attempts);
    }
}

test "sequence numbers compare across the u32 wrap" {
    var sim: flash_mod.SimFlash(2 * flash_mod.sector_size) = .{};
    const f = sim.flash();
    var cur = try store(f, sim_loc, null, .{});
    cur.table.seq = std.math.maxInt(u32) - 1;
    cur = try store(f, sim_loc, cur, .{ .attempts = 7 }); // seq maxInt
    cur = try store(f, sim_loc, cur, .{ .attempts = 8 }); // seq 0
    try testing.expectEqual(@as(u8, 8), (try load(f, sim_loc)).?.table.attempts);
}
