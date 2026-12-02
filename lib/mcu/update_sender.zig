//! The sending side of a live update, as a pure state machine: `qnnt-flash` drives it with
//! the node's state as it arrives and publishes what it returns. Kept here, beside the
//! node's side, so both ends are tested together.
//!
//! The pacing: chunks go out only up to `window` beyond what the node reports durably
//! written. If `written` stops moving for `stall_us` -- a chunk lost, or a link that came
//! back -- sending restarts from `written`. A `begin` goes out until the node's state shows
//! this image, so a node that subscribes late, or reboots, still picks the transfer up.

const std = @import("std");
const update = @import("update/update.zig");
const wire = @import("update_wire.zig");
const image = update.image;
const Status = update.updater.Status;

pub const Step = union(enum) {
    /// Publish these bytes on `<node>/update`, then call `step` again.
    send: []const u8,
    /// Nothing to send until the state moves (or time passes).
    wait,
    /// Written, verified, recorded as the trial (and, when asked, applied).
    done,
    failed: update.updater.Fault,
};

pub const Sender = struct {
    img: []const u8,
    digest: [32]u8,
    apply: bool,
    window: u32 = 8 * 1024,
    chunk: u32 = wire.max_chunk,
    stall_us: u64 = 1_000_000,
    repeat_us: u64 = 1_000_000,

    next: u32 = 0,
    last_written: u32 = 0,
    progress_us: u64 = 0,
    last_control_us: ?u64 = null,
    /// Times sending went back to `written` after a stall.
    restarts: u32 = 0,

    pub fn init(img: []const u8, apply: bool) error{BadImage}!Sender {
        if (img.len < image.header_size) return error.BadImage;
        const h = image.Header.decode(img[0..image.header_size]) catch return error.BadImage;
        if (img.len != image.header_size + h.payloadLen()) return error.BadImage;
        return .{ .img = img, .digest = h.digest(), .apply = apply };
    }

    fn payloadLen(self: *const Sender) u32 {
        return @intCast(self.img.len - image.header_size);
    }

    /// A control message (begin, apply) at most once per `repeat_us`.
    fn control(self: *Sender, now_us: u64) bool {
        if (self.last_control_us) |t| if (now_us - t < self.repeat_us) return false;
        self.last_control_us = now_us;
        return true;
    }

    pub fn step(self: *Sender, status: ?Status, now_us: u64, out: []u8) Step {
        const ours = if (status) |s| std.mem.eql(u8, &s.digest, &self.digest) else false;
        if (!ours) {
            if (!self.control(now_us)) return .wait;
            return .{ .send = wire.encodeBegin(out, self.img[0..image.header_size]) catch return .wait };
        }
        const s = status.?;
        switch (s.phase) {
            .idle => {
                if (!self.control(now_us)) return .wait;
                return .{ .send = wire.encodeBegin(out, self.img[0..image.header_size]) catch return .wait };
            },
            .failed => return .{ .failed = s.fault },
            .receiving => {
                if (s.written != self.last_written or self.progress_us == 0) {
                    self.last_written = s.written;
                    self.progress_us = now_us;
                } else if (now_us - self.progress_us > self.stall_us) {
                    self.next = s.written; // something was lost: from what is durable
                    self.restarts += 1;
                    self.progress_us = now_us;
                }
                if (self.next < s.written) self.next = s.written;
                const len = self.payloadLen();
                if (self.next >= len) return .wait;
                const n = @min(self.chunk, len - self.next);
                // The whole chunk inside the window, not just its start: the window is the
                // node's staging buffer, and a chunk that overruns it is refused.
                if (self.next + n > s.written + self.window) return .wait;
                const at = self.next;
                const bytes = wire.encodeChunk(out, at, self.img[image.header_size + at ..][0..n]) catch return .wait;
                self.next += n;
                return .{ .send = bytes };
            },
            .verifying => return .wait,
            .ready => {
                if (!self.apply) return .done;
                if (!self.control(now_us)) return .wait;
                return .{ .send = wire.encodeApply(out) catch return .wait };
            },
            .applying => return .done,
        }
    }
};

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

test "chunks never reach past the window, which is the node's staging buffer" {
    var buf: [image.header_size + 20_000]u8 = undefined;
    @memset(&buf, 0x5A);
    var h = image.testHeader(2, buf[image.header_size..]);
    image.sign(&h, image.testKey()) catch unreachable;
    h.encode(buf[0..image.header_size]);
    var snd = try Sender.init(&buf, false);
    snd.window = 4096;
    snd.chunk = 1000; // not a divisor of the window
    var out: [wire.max_message]u8 = undefined;
    var st: Status = .{ .phase = .receiving, .written = 0, .total = 20_000, .slot = 1, .running_version = 1, .digest = h.digest(), .fault = .none };
    var sent_to: u32 = 0;
    while (true) switch (snd.step(st, 1, &out)) {
        .send => |m| switch (try wire.decode(m)) {
            .chunk => |c| {
                try testing.expect(c.at + c.data.len <= st.written + snd.window);
                sent_to = c.at + @as(u32, @intCast(c.data.len));
            },
            else => return error.TestUnexpectedResult,
        },
        .wait => break,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u32, 4000), sent_to);
    // The node writes a page: one more chunk fits only once the room is there.
    st.written = 256;
    try testing.expect(snd.step(st, 2, &out) == .wait);
    st.written = 1000;
    try testing.expect(snd.step(st, 3, &out) == .send);
}
