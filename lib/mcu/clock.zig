//! Bus time on a node with no clock of its own worth trusting: its free-running
//! microsecond counter, corrected towards the gateway's clock from the signed samples the
//! federation link brings. See proposals/mcu-main-loop.md, "Keeping it".
//!
//!   * The first sample sets the clock outright.
//!   * After that the correction is slewed, at most 500 µs per second of local time, so
//!     bus time never runs backwards; only an error over 128 ms forward is stepped.
//!   * Of the last eight samples the one with the shortest round trip is trusted, since
//!     queuing only ever lengthens it.
//!   * Once synchronised, a sample more than a second from the estimate is ignored unless
//!     three in a row agree, so one odd reply cannot move the clock but a gateway whose own
//!     clock was stepped is followed.
//!
//! Not yet: estimating the crystal's frequency error between samples. The error bound
//! grows by an assumed 50 ppm instead, which is what an uncorrected crystal may drift.

const std = @import("std");
const fed_time = @import("../proto/fed_time.zig");

pub const max_slew_ppm = 500;
pub const step_forward_us: i64 = 128_000;
pub const outlier_us: i64 = 1_000_000;
pub const outliers_to_follow = 3;
pub const assumed_drift_ppm = 50;

pub const Status = struct {
    synced: bool,
    /// The true bus time lies within ± this of `busNow`.
    error_bound_us: u64,
    last_sample_age_us: u64,
    /// Bus clock minus local clock, as currently applied.
    offset_us: i64,
};

pub const Clock = struct {
    filter: fed_time.Filter = .{},
    synced: bool = false,
    /// Applied now; moves towards `target_us` by slewing.
    offset_us: i64 = 0,
    target_us: i64 = 0,
    bound_us: u64 = 0,
    sample_local_us: u64 = 0,
    slewed_local_us: u64 = 0,
    last_bus_us: u64 = 0,
    outliers: u8 = 0,
    outlier_first_us: i64 = 0,

    /// Fold in one sample, taken at local time `now_us`.
    pub fn addSample(c: *Clock, s: fed_time.Sample, now_us: u64) void {
        if (s.delay_us == std.math.maxInt(u64)) return;

        if (c.synced and @abs(s.offset_us - c.target_us) > outlier_us) {
            // Count agreeing outliers; three in a row means the gateway's clock really did
            // move, and the old samples describe a clock that no longer exists.
            if (c.outliers == 0 or @abs(s.offset_us - c.outlier_first_us) > outlier_us) {
                c.outliers = 1;
                c.outlier_first_us = s.offset_us;
                return;
            }
            c.outliers += 1;
            if (c.outliers < outliers_to_follow) return;
            c.filter = .{};
        }
        c.outliers = 0;

        c.advance(now_us);
        c.filter.add(s);
        const best = c.filter.best() orelse return;
        c.target_us = best.offset_us;
        c.bound_us = best.errorBoundUs();
        c.sample_local_us = now_us;

        if (!c.synced) {
            c.offset_us = c.target_us;
            c.synced = true;
        } else if (c.target_us - c.offset_us > step_forward_us) {
            c.offset_us = c.target_us;
        }
        c.slewed_local_us = now_us;
    }

    /// Bus time at local time `now_us`: monotonic, whatever corrections happen.
    pub fn busNow(c: *Clock, now_us: u64) u64 {
        c.advance(now_us);
        const raw: i128 = @as(i128, now_us) + c.offset_us;
        const bus: u64 = if (raw < 0) 0 else std.math.cast(u64, raw) orelse std.math.maxInt(u64);
        c.last_bus_us = @max(c.last_bus_us, bus);
        return c.last_bus_us;
    }

    pub fn status(c: *const Clock, now_us: u64) Status {
        const age = now_us -| c.sample_local_us;
        const residual = @abs(c.target_us - c.offset_us);
        return .{
            .synced = c.synced,
            .error_bound_us = if (!c.synced) std.math.maxInt(u64) else c.bound_us + residual + age * assumed_drift_ppm / 1_000_000,
            .last_sample_age_us = if (!c.synced) std.math.maxInt(u64) else age,
            .offset_us = c.offset_us,
        };
    }

    fn advance(c: *Clock, now_us: u64) void {
        if (!c.synced) return;
        const elapsed = now_us -| c.slewed_local_us;
        c.slewed_local_us = @max(c.slewed_local_us, now_us);
        const max_step: i64 = @intCast(@min(elapsed * max_slew_ppm / 1_000_000, std.math.maxInt(i32)));
        const gap = c.target_us - c.offset_us;
        c.offset_us += std.math.clamp(gap, -max_step, max_step);
    }
};

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

fn smp(offset: i64, delay: u64) fed_time.Sample {
    return .{ .offset_us = offset, .delay_us = delay };
}

test "the first sample sets the clock, and bus time follows the local clock from there" {
    var c: Clock = .{};
    try testing.expect(!c.status(0).synced);
    c.addSample(smp(1_764_000_000_000_000, 200), 1_000);
    try testing.expect(c.status(1_000).synced);
    try testing.expectEqual(@as(u64, 1_764_000_000_001_000), c.busNow(1_000));
    try testing.expectEqual(@as(u64, 1_764_000_000_501_000), c.busNow(501_000));
}

test "a backward correction is slewed, never stepped, and bus time never decreases" {
    var c: Clock = .{};
    c.addSample(smp(10_000_000, 100), 0);
    // The gateway now says we are 50 ms fast: target 9.95 s.
    c.addSample(smp(9_950_000, 50), 1_000_000);
    var last: u64 = c.busNow(1_000_000);
    var t: u64 = 1_000_000;
    while (t < 200_000_000) : (t += 250_000) {
        const now = c.busNow(t);
        try testing.expect(now >= last);
        last = now;
    }
    // 50 ms at 500 ppm takes 100 s of local time; by 200 s it is done.
    try testing.expectEqual(@as(i64, 9_950_000), c.offset_us);
}

test "a large forward error is stepped" {
    var c: Clock = .{};
    c.addSample(smp(0, 100), 0);
    c.addSample(smp(200_000, 100), 1_000);
    try testing.expectEqual(@as(i64, 200_000), c.offset_us);
}

test "one wild sample is ignored, three agreeing ones are followed" {
    var c: Clock = .{};
    c.addSample(smp(5_000_000, 100), 0);
    c.addSample(smp(9_000_000, 100), 1_000); // 4 s off: ignored
    try testing.expectEqual(@as(i64, 5_000_000), c.target_us);
    c.addSample(smp(5_000_100, 120), 2_000); // a normal one resets the count
    c.addSample(smp(60_000_000, 100), 3_000);
    c.addSample(smp(60_000_050, 100), 4_000);
    try testing.expectEqual(@as(i64, 5_000_000), c.target_us);
    c.addSample(smp(60_000_020, 100), 5_000);
    try testing.expectEqual(@as(i64, 60_000_020), c.target_us);
}

test "the error bound grows with the age of the last sample" {
    var c: Clock = .{};
    c.addSample(smp(0, 400), 0);
    try testing.expectEqual(@as(u64, 200), c.status(0).error_bound_us);
    try testing.expectEqual(@as(u64, 200 + 3_000), c.status(60_000_000).error_bound_us);
}
