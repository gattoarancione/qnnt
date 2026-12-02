//! The running firmware's side of an update: an image arrives as `begin` (the signed header),
//! `chunk`s (offset and bytes) and `apply`, and is written to the slot not running while the
//! node keeps serving its topics.
//!
//! Sans-I/O like the rest of the node: messages go in through `begin`, `chunk` and `apply`;
//! `poll` advances one background flash operation at a time and never waits; `status` is
//! what the node publishes on `<node>/update/state`. The transport and the encoding of the
//! messages are elsewhere (wire.zig).
//!
//! Order of writes, so that every interruption leaves a slot that is plainly invalid:
//!
//!   1. the header is checked -- signature, board, version, size -- before anything is
//!      erased, so a forged or misdirected image never costs the running slot's peer a byte;
//!   2. the slot's sectors are erased as the payload reaches them, the payload programmed
//!      page by page after the header's page, which stays erased;
//!   3. once all the payload is in, it is read back and hashed against the header;
//!   4. only then is the header programmed, read back, and the slot recorded as the trial.
//!
//! Nothing is written while the running firmware is itself on trial: the other slot is then
//! its fallback.
//!
//! A cut anywhere before 4 leaves an erased header, which the loader never boots. Flow
//! control: `status().written` is the offset durably programmed, and the sender keeps no
//! more than a window beyond it in flight; a chunk beyond what the buffer holds is refused
//! with `busy` and is sent again.

const std = @import("std");
const flash_mod = @import("flash.zig");
const image = @import("image.zig");
const boot = @import("boot.zig");
const table = @import("table.zig");
const AsyncFlash = flash_mod.AsyncFlash;
const Sha256 = std.crypto.hash.sha2.Sha256;

const S = flash_mod.sector_size;
const P = flash_mod.page_size;

pub const Phase = enum(u8) {
    idle,
    receiving,
    verifying,
    /// Written, verified and recorded as the trial: an `apply` reboots into it.
    ready,
    applying,
    failed,
};

pub const Fault = enum(u8) {
    none,
    bad_signature,
    wrong_board,
    downgrade,
    too_large,
    bad_offset,
    digest_mismatch,
    flash,
    not_ready,
    /// The running firmware is still on trial: the other slot is its fallback, and is not
    /// overwritten until the running one is confirmed.
    running_unconfirmed,
};

pub const Status = struct {
    phase: Phase,
    /// Payload bytes durably in flash.
    written: u32,
    total: u32,
    slot: u1,
    running_version: u64,
    /// The image being received, by its header digest: a `begin` with the same digest
    /// resumes instead of starting over.
    digest: [32]u8,
    fault: Fault,
    /// The running firmware is on trial, not yet confirmed.
    trial: bool = false,
};

pub const Config = struct {
    public_key: [32]u8,
    board: []const u8,
    layout: boot.Layout,
    /// The slot the firmware runs from, and its version.
    running_slot: u1,
    running_version: u64,
    /// Booted on trial: reported until `markConfirmed`.
    running_trial: bool = false,
};

pub const ChunkResult = enum {
    /// Taken, or already written (a resend): either way the sender moves on.
    accepted,
    /// Ahead of what the buffer holds: send it again once `written` moves.
    busy,
    /// No transfer in progress, or past the end: dropped.
    rejected,
};

/// One updater. `buffer_pages` pages of RAM stage the payload between the network and the
/// flash; the window the sender keeps in flight should not exceed them.
pub fn Updater(comptime buffer_pages: u32) type {
    return struct {
        const Self = @This();
        pub const buffer_bytes = buffer_pages * P;

        f: AsyncFlash,
        cfg: Config,
        phase: Phase = .idle,
        fault: Fault = .none,
        /// Set once a header has been accepted.
        header: ?image.Header = null,
        header_bytes: [image.header_size]u8 = undefined,
        digest: [32]u8 = @splat(0),

        /// Payload offsets: [written, received) sits in `buf`, a ring of pages. Bytes arrive
        /// in order: a chunk must start at `received` (or below, a resend).
        written: u32 = 0,
        received: u32 = 0,
        buf: [buffer_bytes]u8 = undefined,
        /// The highest sector (slot-relative) erased so far, plus one.
        erased_to: u32 = 0,
        /// A program is in flight and covers [written, written + in_flight).
        in_flight: u32 = 0,
        verify_at: u32 = 0,
        sha: Sha256 = undefined,
        header_step: enum { none, erase_wait, program, program_wait, done } = .none,

        pub fn init(f: AsyncFlash, cfg: Config) Self {
            return .{ .f = f, .cfg = cfg };
        }

        fn slot(self: *const Self) u1 {
            return boot.targetFor(self.cfg.running_slot);
        }
        fn base(self: *const Self) u32 {
            return self.cfg.layout.slots[self.slot()];
        }
        fn total(self: *const Self) u32 {
            return if (self.header) |h| h.payloadLen() else 0;
        }

        pub fn status(self: *const Self) Status {
            return .{
                .phase = self.phase,
                .written = self.written,
                .total = self.total(),
                .slot = self.slot(),
                .running_version = self.cfg.running_version,
                .digest = self.digest,
                .fault = self.fault,
                .trial = self.cfg.running_trial,
            };
        }

        /// The running firmware has confirmed itself.
        pub fn markConfirmed(self: *Self) void {
            self.cfg.running_trial = false;
        }

        fn fail(self: *Self, fault: Fault) void {
            self.phase = .failed;
            self.fault = fault;
        }

        /// A transfer starts, or resumes when the header is the one already being received.
        /// Resumption continues from what is in flash, so a dropped link costs no rewrite.
        pub fn begin(self: *Self, header_bytes: *const [image.header_size]u8) void {
            if (self.phase == .applying) return;
            const h = image.Header.decode(header_bytes) catch return self.fail(.bad_signature);
            // A refusal names the image it refused, so its sender can tell it from an old one.
            defer if (self.phase == .failed) {
                self.digest = h.digest();
            };
            if (self.phase != .idle and self.phase != .failed and std.mem.eql(u8, &h.digest(), &self.digest)) {
                // The same image again: keep going from what is durable.
                if (self.phase == .receiving) self.received = self.written + self.in_flight;
                return;
            }
            if (self.f.busy()) {
                // Let the operation in flight finish before starting over; the sender's next
                // begin comes with its retry.
                return;
            }
            const t = (table.load(self.f.blocking(), self.cfg.layout.table) catch return self.fail(.flash)) orelse return self.fail(.running_unconfirmed);
            if (t.table.slots[self.cfg.running_slot].state != .confirmed or t.table.boot != self.cfg.running_slot) return self.fail(.running_unconfirmed);
            image.verify(h, self.cfg.public_key, self.cfg.board, self.cfg.running_version, self.cfg.layout.slot_capacity) catch |err| {
                return self.fail(switch (err) {
                    error.BadSignature => .bad_signature,
                    error.WrongBoard => .wrong_board,
                    error.Downgrade => .downgrade,
                    error.TooLarge => .too_large,
                });
            };
            self.* = .{ .f = self.f, .cfg = self.cfg };
            self.header = h;
            self.header_bytes = header_bytes.*;
            self.digest = h.digest();
            self.phase = .receiving;
            self.sha = Sha256.init(.{});
        }

        pub fn chunk(self: *Self, offset: u32, bytes: []const u8) ChunkResult {
            if (self.phase != .receiving) return if (self.phase == .verifying or self.phase == .ready) .accepted else .rejected;
            const end = @as(u64, offset) + bytes.len;
            if (end > self.header.?.payloadLen()) {
                self.fail(.bad_offset);
                return .rejected;
            }
            if (end <= self.received) return .accepted; // a resend of what we have
            if (offset > self.received) return .busy; // a gap: something before it was lost
            const skip = self.received - offset;
            const fresh = bytes[skip..];
            if (self.received + fresh.len - self.written > buffer_bytes) return .busy;
            for (fresh, 0..) |b, i| self.buf[(self.received + i) % buffer_bytes] = b;
            self.received += @intCast(fresh.len);
            return .accepted;
        }

        /// Reboot into the update, once it is ready. Returns true when the caller should
        /// reset now (having published the state first, if it can).
        pub fn apply(self: *Self) bool {
            if (self.phase != .ready) {
                if (self.phase != .applying) self.fault = .not_ready;
                return self.phase == .applying;
            }
            self.phase = .applying;
            return true;
        }

        /// Advance at most one flash operation. Cheap when there is nothing to do.
        pub fn poll(self: *Self) void {
            if (self.f.busy()) return;
            self.step() catch self.fail(.flash);
        }

        fn step(self: *Self) flash_mod.Error!void {
            switch (self.phase) {
                .receiving => try self.stepReceive(),
                .verifying => try self.stepVerify(),
                else => {},
            }
        }

        fn stepReceive(self: *Self) flash_mod.Error!void {
            // The program that just finished is durable.
            self.written += self.in_flight;
            self.in_flight = 0;

            const len = self.header.?.payloadLen();
            if (self.written == len) {
                self.phase = .verifying;
                self.verify_at = 0;
                self.sha = Sha256.init(.{});
                return;
            }
            // The flash address the next byte goes to, past the header's page.
            const addr = image.header_size + self.written;
            const sector_end = (addr / S + 1) * S;
            if (sector_end > self.erased_to) {
                // The sector holding the header is erased with it, and its header page left
                // blank until the very end.
                try self.f.startErase(self.base() + (addr / S) * S);
                self.erased_to = sector_end;
                return;
            }
            // Program the rest of this page once it is complete, or the tail of the image.
            const page_end = (addr / P + 1) * P;
            const want = page_end - addr;
            const have = self.received - self.written;
            const is_tail = self.received == len;
            if (have < want and !is_tail) return;
            const n: u32 = @min(want, have);
            if (n == 0) return;
            var page: [P]u8 = undefined;
            for (0..n) |i| page[i] = self.buf[(self.written + i) % buffer_bytes];
            try self.f.startProgram(self.base() + addr, page[0..n]);
            self.in_flight = n;
        }

        fn stepVerify(self: *Self) flash_mod.Error!void {
            switch (self.header_step) {
                .none => {
                    // Read back and hash the payload, a page per poll.
                    const len = self.header.?.payloadLen();
                    if (self.verify_at < len) {
                        var page: [P]u8 = undefined;
                        const n: u32 = @min(P, len - self.verify_at);
                        try self.f.read(self.base() + image.header_size + self.verify_at, page[0..n]);
                        self.sha.update(page[0..n]);
                        self.verify_at += n;
                        return;
                    }
                    var d: [32]u8 = undefined;
                    self.sha.final(&d);
                    if (!std.mem.eql(u8, &d, &self.header.?.payload_sha256)) return self.fail(.digest_mismatch);
                    self.header_step = .program;
                },
                .program, .erase_wait, .program_wait => {
                    // The header goes in last, a page, in one operation.
                    if (self.header_step == .program) {
                        try self.f.startProgram(self.base(), &self.header_bytes);
                        self.header_step = .program_wait;
                        return;
                    }
                    // Done programming: check it, then record the trial. The table write
                    // blocks for a few milliseconds, once per update.
                    var hb: [image.header_size]u8 = undefined;
                    try self.f.read(self.base(), &hb);
                    if (!std.mem.eql(u8, &hb, &self.header_bytes)) return self.fail(.flash);
                    try boot.beginTrial(self.f.blocking(), self.cfg.layout, self.slot(), self.header.?);
                    self.header_step = .done;
                    self.phase = .ready;
                },
                .done => {},
            }
        }
    };
}
