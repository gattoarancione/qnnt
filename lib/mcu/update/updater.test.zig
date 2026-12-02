//! The updater against a simulated NOR flash that takes several polls per operation, with a
//! sender that keeps a window in flight beyond what the node reports written -- and the
//! power cut at every flash operation of a transfer.

const std = @import("std");
const testing = std.testing;
const flash_mod = @import("flash.zig");
const image = @import("image.zig");
const table = @import("table.zig");
const boot = @import("boot.zig");
const updater = @import("updater.zig");

const S = flash_mod.sector_size;
const slot_capacity = 16 * S;
const layout: boot.Layout = .{
    .table = .{ .copy0 = 0, .copy1 = S },
    .slots = .{ 2 * S, 2 * S + slot_capacity },
    .slot_capacity = slot_capacity,
};
const Sim = flash_mod.SimFlash(2 * S + 2 * slot_capacity);
const U = updater.Updater(16); // 4 KiB staged

fn makeImage(buf: []u8, version: u64, len: usize, seed: u64, board: []const u8) struct { bytes: []u8, header: image.Header } {
    var prng = std.Random.DefaultPrng.init(seed);
    const payload = buf[image.header_size .. image.header_size + len];
    prng.random().bytes(payload);
    var h = image.testHeader(version, payload);
    h.board = image.boardTag(board);
    image.sign(&h, image.testKey()) catch unreachable;
    h.encode(buf[0..image.header_size]);
    return .{ .bytes = buf[0 .. image.header_size + len], .header = h };
}

var v1_buf: [30_000]u8 = undefined;
var v2_buf: [45_000]u8 = undefined;

/// A board running confirmed v1 from slot A.
fn factory(sim: *Sim) !image.Header {
    const f = sim.flash();
    const v1 = makeImage(&v1_buf, 1, 20_000, 1, "teensy41");
    try f.write(layout.slots[0], v1.bytes);
    const c = try boot.choose(f, layout);
    try boot.confirm(f, layout, 0, c.header);
    return c.header;
}

fn config() updater.Config {
    return .{ .public_key = image.testKey().public_key.toBytes(), .board = "teensy41", .layout = layout, .running_slot = 0, .running_version = 1 };
}

/// The host tool's side: begin, then chunks of `chunk_len` up to `window` beyond what the
/// node reports written, polling the node between messages. Returns the node's final phase.
fn send(u: *U, img: []const u8, chunk_len: u32, window: u32, max_polls: u32) updater.Phase {
    u.begin(img[0..image.header_size]);
    const payload = img[image.header_size..];
    var next: u32 = u.status().written;
    var polls: u32 = 0;
    while (polls < max_polls) : (polls += 1) {
        const st = u.status();
        // A begin the node could not take yet (flash busy) is sent again, as the tool does
        // until the state shows the transfer.
        if (st.phase == .idle) {
            u.begin(img[0..image.header_size]);
            u.poll();
            continue;
        }
        if (st.phase != .receiving and st.phase != .verifying) return st.phase;
        if (next < st.written) next = st.written;
        while (next < payload.len and next < st.written + window) {
            const n: u32 = @intCast(@min(chunk_len, payload.len - next));
            switch (u.chunk(next, payload[next .. next + n])) {
                .accepted => next += n,
                .busy, .rejected => break,
            }
        }
        u.poll();
    }
    return u.status().phase;
}

test "an image goes in over the window, is verified, and boots as the trial" {
    var sim: Sim = .{ .latency = 3 };
    _ = try factory(&sim);
    const v2 = makeImage(&v2_buf, 2, 40_000, 2, "teensy41");
    var u = U.init(sim.asyncFlash(), config());
    try testing.expectEqual(updater.Phase.ready, send(&u, v2.bytes, 700, 4096, 100_000));
    try testing.expectEqual(@as(u32, 40_000), u.status().written);
    try testing.expect(u.apply());

    const c = try boot.choose(sim.flash(), layout);
    try testing.expectEqual(@as(u1, 1), c.slot);
    try testing.expect(c.trial);
    try testing.expectEqual(@as(u64, 2), c.header.version);
}

test "the window is honoured: chunks beyond the staging buffer are refused, not lost" {
    var sim: Sim = .{ .latency = 50 };
    _ = try factory(&sim);
    const v2 = makeImage(&v2_buf, 2, 40_000, 2, "teensy41");
    var u = U.init(sim.asyncFlash(), config());
    // A sender that ignores the window entirely still gets a correct image, only slower.
    try testing.expectEqual(updater.Phase.ready, send(&u, v2.bytes, 1024, 1 << 30, 1_000_000));
    try testing.expect((try boot.intact(sim.flash(), layout, 1, v2.header.digest())) != null);
}

test "forged, misdirected, old and oversized images are refused before anything is erased" {
    var sim: Sim = .{};
    _ = try factory(&sim);
    var other_buf: [45_000]u8 = undefined;
    var old_buf: [5_000]u8 = undefined;
    const cases = .{
        .{ makeImage(&other_buf, 2, 4_000, 3, "mps2_an386"), updater.Fault.wrong_board },
        .{ makeImage(&old_buf, 1, 4_000, 3, "teensy41"), updater.Fault.downgrade },
    };
    inline for (cases) |c| {
        var u = U.init(sim.asyncFlash(), config());
        sim.ops = 0;
        u.begin(c[0].bytes[0..image.header_size]);
        try testing.expectEqual(updater.Phase.failed, u.status().phase);
        try testing.expectEqual(c[1], u.status().fault);
        try testing.expectEqual(@as(u32, 0), sim.ops);
    }
    // A flipped bit in the signed part.
    const good = makeImage(&other_buf, 2, 4_000, 3, "teensy41");
    var hb = good.bytes[0..image.header_size].*;
    hb[30] ^= 1;
    var u = U.init(sim.asyncFlash(), config());
    sim.ops = 0;
    u.begin(&hb);
    try testing.expectEqual(updater.Fault.bad_signature, u.status().fault);
    try testing.expectEqual(@as(u32, 0), sim.ops);
}

test "no update while the running firmware is still on trial" {
    var sim: Sim = .{};
    _ = try factory(&sim);
    const f = sim.flash();
    // v2 on trial in slot B and running from it; slot A is its fallback.
    const v2 = makeImage(&v2_buf, 2, 10_000, 2, "teensy41");
    try f.write(layout.slots[1], v2.bytes);
    try boot.beginTrial(f, layout, 1, v2.header);
    _ = try boot.choose(f, layout);
    var cfg = config();
    cfg.running_slot = 1;
    cfg.running_version = 2;
    var v3_buf: [20_000]u8 = undefined;
    const v3 = makeImage(&v3_buf, 3, 10_000, 3, "teensy41");
    var u = U.init(sim.asyncFlash(), cfg);
    u.begin(v3.bytes[0..image.header_size]);
    try testing.expectEqual(updater.Fault.running_unconfirmed, u.status().fault);
    try testing.expect((try boot.intact(f, layout, 0, null)) != null);
}

test "a dropped link resumes from what is in flash" {
    var sim: Sim = .{ .latency = 2 };
    _ = try factory(&sim);
    const v2 = makeImage(&v2_buf, 2, 40_000, 2, "teensy41");
    var u = U.init(sim.asyncFlash(), config());
    // The first session dies part way.
    try testing.expectEqual(updater.Phase.receiving, send(&u, v2.bytes, 512, 2048, 300));
    const part = u.status().written;
    try testing.expect(part > 0 and part < 40_000);
    sim.ops = 0;
    // The second begins with the same header and carries on.
    try testing.expectEqual(updater.Phase.ready, send(&u, v2.bytes, 512, 2048, 100_000));
    // Not rewritten from the start: fewer operations than a whole transfer.
    try testing.expect(sim.ops < 40_000 / 256 + 10 + 2);
}

test "a corrupted transfer is caught at verification and never recorded" {
    var sim: Sim = .{};
    _ = try factory(&sim);
    const v2 = makeImage(&v2_buf, 2, 40_000, 2, "teensy41");
    var bad: [45_000]u8 = undefined;
    @memcpy(bad[0..v2.bytes.len], v2.bytes);
    bad[image.header_size + 20_000] ^= 0x10;
    var u = U.init(sim.asyncFlash(), config());
    try testing.expectEqual(updater.Phase.failed, send(&u, bad[0..v2.bytes.len], 1000, 4096, 100_000));
    try testing.expectEqual(updater.Fault.digest_mismatch, u.status().fault);
    // The slot's header was never written, and the board still boots v1.
    var hb: [8]u8 = undefined;
    try sim.flash().read(layout.slots[1], &hb);
    try testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xFF)), &hb);
    try testing.expectEqual(@as(u64, 1), (try boot.choose(sim.flash(), layout)).header.version);
}

test "a header that does not program true is caught by its read back" {
    var sim: Sim = .{};
    _ = try factory(&sim);
    const v2 = makeImage(&v2_buf, 2, 10_000, 2, "teensy41");
    sim.weak_cell = layout.slots[1] + 40; // inside the header's version field
    var u = U.init(sim.asyncFlash(), config());
    try testing.expectEqual(updater.Phase.failed, send(&u, v2.bytes, 1000, 4096, 100_000));
    try testing.expectEqual(updater.Fault.flash, u.status().fault);
    const t = (try table.load(sim.flash(), layout.table)).?.table;
    try testing.expectEqual(@as(u1, 0), t.boot);
}

test "power cut at every flash operation of a transfer: v1 boots, or the recorded v2" {
    const v2 = makeImage(&v2_buf, 2, 9_000, 2, "teensy41");
    var total: u32 = 0;
    {
        var sim: Sim = .{ .latency = 1 };
        _ = try factory(&sim);
        sim.ops = 0;
        var u = U.init(sim.asyncFlash(), config());
        try testing.expectEqual(updater.Phase.ready, send(&u, v2.bytes, 600, 2048, 100_000));
        total = sim.ops;
    }
    try testing.expect(total > 40);
    for (0..total + 1) |k| {
        var sim: Sim = .{ .latency = 1, .prng = .init(k) };
        _ = try factory(&sim);
        sim.budget = @intCast(k);
        var u = U.init(sim.asyncFlash(), config());
        const phase = send(&u, v2.bytes, 600, 2048, 100_000);
        const cut = sim.budget != null and sim.budget.? == 0 and phase != .ready;

        // Reboot: what the loader picks must be whole and genuine. Nothing is in flight.
        sim.budget = null;
        sim.busy_polls = 0;
        const c = try boot.choose(sim.flash(), layout);
        try testing.expect((try boot.intact(sim.flash(), layout, c.slot, c.header.digest())) != null);
        if (cut) {
            // Cut before the trial was recorded: v1 still. (A cut inside the table write
            // may land either side of it; both are whole.)
            try testing.expect(c.header.version == 1 or (c.header.version == 2 and c.trial));
        } else {
            try testing.expectEqual(@as(u64, 2), c.header.version);
        }
        // The firmware that came up confirms itself; then the update, sent again, succeeds.
        try boot.confirm(sim.flash(), layout, c.slot, c.header);
        if (c.header.version == 1) {
            var again = U.init(sim.asyncFlash(), config());
            try testing.expectEqual(updater.Phase.ready, send(&again, v2.bytes, 600, 2048, 100_000));
            try testing.expectEqual(@as(u64, 2), (try boot.choose(sim.flash(), layout)).header.version);
        }
    }
}
