//! Which slot to boot, and the two table changes the running firmware makes: starting a
//! trial after an update, and confirming itself once healthy.
//!
//! `choose` is the loader's whole decision. It runs synchronously from flash at every
//! reset, so it may itself be cut by the power at any point; the rules are arranged so that
//! every intermediate state still leads to an intact image:
//!
//!   * a trial slot is booted at most `max_attempts` times, the attempt counted in the
//!     table before the boot, so a firmware that hangs or reboots cannot loop for ever;
//!   * past that, or if the trial image is damaged, the slot is marked failed and the other
//!     confirmed slot booted -- the rollback;
//!   * an image is booted only when its header matches the digest the table recorded and
//!     its payload matches the header's SHA-256. The signature is not checked here: the
//!     running firmware checked it before writing the digest (see image.verify), which
//!     keeps the loader small and never-updated.
//!   * no table at all is a fresh board: slot A is booted if intact, and the firmware
//!     writes the first table when it confirms itself.

const std = @import("std");
const flash_mod = @import("flash.zig");
const image = @import("image.zig");
const table = @import("table.zig");
const Flash = flash_mod.Flash;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_attempts = 3;

pub const Layout = struct {
    table: table.Location,
    slots: [2]u32,
    slot_capacity: u32,
};

pub const Choice = struct {
    slot: u1,
    header: image.Header,
    /// Booted on probation: the firmware must confirm, or the next boots count down.
    trial: bool,
    /// Set when this boot is the fallback from a trial that failed.
    rolled_back_from: u64 = 0,
};

pub const Error = error{NoBootableImage} || flash_mod.Error;

/// The header in `slot`, if its payload is intact and, when `expect` is given, if the
/// header is the one the table recorded.
pub fn intact(f: Flash, layout: Layout, slot: u1, expect: ?[32]u8) flash_mod.Error!?image.Header {
    const base = layout.slots[slot];
    var hb: [image.header_size]u8 = undefined;
    try f.read(base, &hb);
    const h = image.Header.decode(&hb) catch return null;
    if (@as(u64, image.header_size) + h.payloadLen() > layout.slot_capacity) return null;
    if (expect) |d| if (!std.mem.eql(u8, &d, &h.digest())) return null;
    var sha = Sha256.init(.{});
    var buf: [512]u8 = undefined;
    var off: u32 = 0;
    while (off < h.payloadLen()) {
        const n: u32 = @min(buf.len, h.payloadLen() - off);
        try f.read(base + image.header_size + off, buf[0..n]);
        sha.update(buf[0..n]);
        off += n;
    }
    var d: [32]u8 = undefined;
    sha.final(&d);
    if (!std.mem.eql(u8, &d, &h.payload_sha256)) return null;
    return h;
}

/// The loader's decision, with the table updated to record it.
pub fn choose(f: Flash, layout: Layout) Error!Choice {
    const loaded = (try table.load(f, layout.table)) orelse {
        const h = (try intact(f, layout, 0, null)) orelse return error.NoBootableImage;
        return .{ .slot = 0, .header = h, .trial = false };
    };
    var t = loaded.table;
    const b = t.boot;
    const s = t.slots[b];

    if (s.state == .trial) {
        if (t.attempts < max_attempts) {
            if (try intact(f, layout, b, s.digest)) |h| {
                t.attempts += 1;
                _ = try table.store(f, layout.table, loaded, t);
                return .{ .slot = b, .header = h, .trial = true };
            }
        }
        // Out of attempts, or damaged: give the trial up and go back.
        const other = ~b;
        if (t.slots[other].state != .confirmed) return error.NoBootableImage;
        const h = (try intact(f, layout, other, t.slots[other].digest)) orelse return error.NoBootableImage;
        t.slots[b].state = .failed;
        t.rolled_back_version = s.version;
        t.boot = other;
        t.attempts = 0;
        _ = try table.store(f, layout.table, loaded, t);
        return .{ .slot = other, .header = h, .trial = false, .rolled_back_from = s.version };
    }

    if (s.state == .confirmed) {
        if (try intact(f, layout, b, s.digest)) |h| return .{ .slot = b, .header = h, .trial = false };
    }
    // The slot to boot is unusable: the other confirmed one, if any, becomes the boot slot.
    const other = ~b;
    if (t.slots[other].state != .confirmed) return error.NoBootableImage;
    const h = (try intact(f, layout, other, t.slots[other].digest)) orelse return error.NoBootableImage;
    t.boot = other;
    t.attempts = 0;
    _ = try table.store(f, layout.table, loaded, t);
    return .{ .slot = other, .header = h, .trial = false };
}

/// After an update is written and verified (signature included): make `slot` the trial to
/// boot next.
pub fn beginTrial(f: Flash, layout: Layout, slot: u1, h: image.Header) flash_mod.Error!void {
    const loaded = try table.load(f, layout.table);
    var t: table.Table = if (loaded) |l| l.table else .{};
    t.slots[slot] = .{ .state = .trial, .version = h.version, .digest = h.digest() };
    t.boot = slot;
    t.attempts = 0;
    _ = try table.store(f, layout.table, loaded, t);
}

/// The running firmware is healthy: confirm `slot`, the one it was booted from. On a fresh
/// board this writes the first table.
pub fn confirm(f: Flash, layout: Layout, slot: u1, h: image.Header) flash_mod.Error!void {
    const loaded = try table.load(f, layout.table);
    var t: table.Table = if (loaded) |l| l.table else .{};
    if (loaded != null and t.slots[slot].state == .confirmed and t.boot == slot) return;
    t.slots[slot] = .{ .state = .confirmed, .version = h.version, .digest = h.digest() };
    t.boot = slot;
    t.attempts = 0;
    _ = try table.store(f, layout.table, loaded, t);
}

/// The slot an update should go to: the one not running.
pub fn targetFor(running: u1) u1 {
    return ~running;
}
