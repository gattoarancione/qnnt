//! The loader and the table changes against a simulated NOR flash, with the power cut at
//! every single erase and program of a device's update lifetime.

const std = @import("std");
const testing = std.testing;
const flash_mod = @import("flash.zig");
const image = @import("image.zig");
const table = @import("table.zig");
const boot = @import("boot.zig");
const Flash = flash_mod.Flash;

const S = flash_mod.sector_size;
const slot_capacity = 16 * S;
const layout: boot.Layout = .{
    .table = .{ .copy0 = 0, .copy1 = S },
    .slots = .{ 2 * S, 2 * S + slot_capacity },
    .slot_capacity = slot_capacity,
};
const Sim = flash_mod.SimFlash(2 * S + 2 * slot_capacity);

/// A slot image: signed header, then a payload made from `seed`.
fn makeImage(buf: []u8, version: u64, len: usize, seed: u64) struct { bytes: []u8, header: image.Header } {
    var prng = std.Random.DefaultPrng.init(seed);
    const payload = buf[image.header_size .. image.header_size + len];
    prng.random().bytes(payload);
    var h = image.testHeader(version, payload);
    image.sign(&h, image.testKey()) catch unreachable;
    h.encode(buf[0..image.header_size]);
    return .{ .bytes = buf[0 .. image.header_size + len], .header = h };
}

var v1_buf: [30_000]u8 = undefined;
var v2_buf: [45_000]u8 = undefined;

test "a fresh board boots slot A, and confirming writes the first table" {
    var sim: Sim = .{};
    const f = sim.flash();
    const v1 = makeImage(&v1_buf, 1, 20_000, 1);
    try f.write(layout.slots[0], v1.bytes);
    const c = try boot.choose(f, layout);
    try testing.expectEqual(@as(u1, 0), c.slot);
    try testing.expect(!c.trial);
    try boot.confirm(f, layout, 0, c.header);
    const t = (try table.load(f, layout.table)).?.table;
    try testing.expectEqual(table.State.confirmed, t.slots[0].state);
}

test "an update boots on trial, confirms, and stays" {
    var sim: Sim = .{};
    const f = sim.flash();
    const v1 = makeImage(&v1_buf, 1, 20_000, 1);
    const v2 = makeImage(&v2_buf, 2, 40_000, 2);
    try f.write(layout.slots[0], v1.bytes);
    try boot.confirm(f, layout, 0, (try boot.choose(f, layout)).header);

    try f.write(layout.slots[1], v2.bytes);
    try boot.beginTrial(f, layout, 1, v2.header);
    const c = try boot.choose(f, layout);
    try testing.expectEqual(@as(u1, 1), c.slot);
    try testing.expect(c.trial);
    try boot.confirm(f, layout, 1, c.header);
    const again = try boot.choose(f, layout);
    try testing.expectEqual(@as(u1, 1), again.slot);
    try testing.expect(!again.trial);
    try testing.expectEqual(@as(u64, 2), again.header.version);
}

test "a trial that never confirms is rolled back after three boots" {
    var sim: Sim = .{};
    const f = sim.flash();
    const v1 = makeImage(&v1_buf, 1, 20_000, 1);
    const v2 = makeImage(&v2_buf, 2, 40_000, 2);
    try f.write(layout.slots[0], v1.bytes);
    try boot.confirm(f, layout, 0, (try boot.choose(f, layout)).header);
    try f.write(layout.slots[1], v2.bytes);
    try boot.beginTrial(f, layout, 1, v2.header);

    for (0..boot.max_attempts) |_| {
        const c = try boot.choose(f, layout);
        try testing.expectEqual(@as(u1, 1), c.slot);
        try testing.expect(c.trial);
    }
    const back = try boot.choose(f, layout);
    try testing.expectEqual(@as(u1, 0), back.slot);
    try testing.expectEqual(@as(u64, 2), back.rolled_back_from);
    const t = (try table.load(f, layout.table)).?.table;
    try testing.expectEqual(table.State.failed, t.slots[1].state);
    try testing.expectEqual(@as(u64, 2), t.rolled_back_version);
    // And it stays back.
    try testing.expectEqual(@as(u1, 0), (try boot.choose(f, layout)).slot);
}

test "a damaged trial image is never booted, and an altered header neither" {
    for ([_]u32{ image.header_size + 1234, 70 }) |offset| {
        var sim: Sim = .{};
        const f = sim.flash();
        const v1 = makeImage(&v1_buf, 1, 20_000, 1);
        const v2 = makeImage(&v2_buf, 2, 40_000, 2);
        try f.write(layout.slots[0], v1.bytes);
        try boot.confirm(f, layout, 0, (try boot.choose(f, layout)).header);
        try f.write(layout.slots[1], v2.bytes);
        try boot.beginTrial(f, layout, 1, v2.header);
        // One bit cleared in the payload (1234) or in the header's digest field (70): the
        // lowest bit that is set, so the byte really changes.
        var byte: [1]u8 = undefined;
        var at = layout.slots[1] + offset;
        while (true) : (at += 1) {
            try f.read(at, &byte);
            if (byte[0] != 0) break;
        }
        try f.program(at, &.{byte[0] & (byte[0] - 1)});
        const c = try boot.choose(f, layout);
        try testing.expectEqual(@as(u1, 0), c.slot);
    }
}

test "a complete image the table never recorded is not booted, even when intact" {
    // Slot B holds confirmed v2; then something writes a whole, self-consistent v3 over it
    // without going through the updater -- so its signature was never checked. The table's
    // digest is what stops it: the loader falls back to A rather than boot unverified code.
    var sim: Sim = .{};
    const f = sim.flash();
    const v1 = makeImage(&v1_buf, 1, 20_000, 1);
    const v2 = makeImage(&v2_buf, 2, 40_000, 2);
    try f.write(layout.slots[0], v1.bytes);
    try boot.confirm(f, layout, 0, (try boot.choose(f, layout)).header);
    try f.write(layout.slots[1], v2.bytes);
    try boot.beginTrial(f, layout, 1, v2.header);
    try boot.confirm(f, layout, 1, (try boot.choose(f, layout)).header);
    // A confirmed too, so both slots are candidates.
    var t = (try table.load(f, layout.table)).?;
    var tt = t.table;
    tt.slots[0] = .{ .state = .confirmed, .version = 1, .digest = v1.header.digest() };
    t = try table.store(f, layout.table, t, tt);

    var v3_buf: [30_000]u8 = undefined;
    const v3 = makeImage(&v3_buf, 3, 25_000, 3);
    try f.write(layout.slots[1], v3.bytes);
    try testing.expect((try boot.intact(f, layout, 1, null)) != null); // whole and consistent
    const c = try boot.choose(f, layout);
    try testing.expectEqual(@as(u1, 0), c.slot);
    try testing.expectEqual(@as(u64, 1), c.header.version);
}

/// One device's life: factory image, first boot and confirm, an update written and put on
/// trial, a boot into it, and its confirmation. Run to completion whatever the power does:
/// a cut means a reboot, after which the device carries on from what flash says.
const Life = struct {
    f: Flash,
    sim: *Sim,
    v1: []u8,
    v1h: image.Header,
    v2: []u8,
    v2h: image.Header,

    /// What the device does after any (re)boot, until v2 runs confirmed or `steps` runs out.
    fn run(l: Life, steps: *u32) !void {
        while (steps.* > 0) : (steps.* -= 1) {
            const c = boot.choose(l.f, l.layoutRef()) catch |err| switch (err) {
                error.PowerCut => return error.PowerCut,
                else => return err,
            };
            // The invariant everything else serves: what boots is a complete, genuine image.
            try testing.expect(c.header.version == 1 or c.header.version == 2);
            try testing.expect((try boot.intact(l.f, layout, c.slot, c.header.digest())) != null);

            // The firmware comes up healthy and confirms whatever it was booted from.
            try boot.confirm(l.f, layout, c.slot, c.header);
            if (c.header.version == 2) return; // done: the update is in and confirmed

            // Running v1: (re)do the update into the other slot, then reboot into it.
            const target = boot.targetFor(c.slot);
            try l.f.write(layout.slots[target], l.v2);
            if ((try boot.intact(l.f, layout, target, null)) == null) continue; // write was bad
            try boot.beginTrial(l.f, layout, target, l.v2h);
        }
        return error.TestUnexpectedResult;
    }

    fn layoutRef(_: Life) boot.Layout {
        return layout;
    }
};

test "power cut at every flash operation of an update: the board always boots a whole image" {
    // First, the uninterrupted life, to count its operations.
    const v1 = makeImage(&v1_buf, 1, 9_000, 1);
    const v2 = makeImage(&v2_buf, 2, 13_000, 2);
    var total: u32 = 0;
    {
        var sim: Sim = .{};
        const f = sim.flash();
        try f.write(layout.slots[0], v1.bytes);
        sim.ops = 0;
        var steps: u32 = 10;
        try (Life{ .f = f, .sim = &sim, .v1 = v1.bytes, .v1h = v1.header, .v2 = v2.bytes, .v2h = v2.header }).run(&steps);
        total = sim.ops;
    }
    try testing.expect(total > 50);

    // Then the same life with the power cut at operation k, for every k, and a second cut
    // at a pseudo-random later point in the recovery for good measure.
    var prng = std.Random.DefaultPrng.init(77);
    for (0..total) |k| {
        var sim: Sim = .{ .prng = .init(k) };
        const f = sim.flash();
        try f.write(layout.slots[0], v1.bytes);
        const life: Life = .{ .f = f, .sim = &sim, .v1 = v1.bytes, .v1h = v1.header, .v2 = v2.bytes, .v2h = v2.header };
        var cuts: u32 = 0;
        sim.budget = @intCast(k);
        var steps: u32 = 20;
        while (true) {
            life.run(&steps) catch |err| switch (err) {
                error.PowerCut => {
                    cuts += 1;
                    // Reboot. The second time round, cut again somewhere further on.
                    sim.budget = if (cuts == 1) prng.random().uintLessThan(u32, total) else null;
                    continue;
                },
                else => return err,
            };
            break;
        }
        // However it went, v2 ends up running and confirmed, and a reboot keeps it.
        sim.budget = null;
        const c = try boot.choose(f, layout);
        try testing.expectEqual(@as(u64, 2), c.header.version);
        try testing.expect(!c.trial);
    }
}
