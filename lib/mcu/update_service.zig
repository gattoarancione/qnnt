//! The live update as a node service: an `Updater` bound to the bus.
//!
//! It subscribes to `<name>/update` (TOLD frames: begin, chunk, apply) and publishes the
//! updater's state on `<name>/update/state` whenever it changes, and every half second while
//! anyone listens, which is what the sender paces itself by. It also does the confirm:
//! a firmware booted on trial confirms itself once it is healthy -- by default, joined to the
//! gateway with the gateway proven and the bus clock synchronised -- and has a deadline to
//! get there, after which it asks for a reset so the loader counts the attempt.
//!
//! The application calls `poll` from its main loop and resets the board when it returns
//! `.reset`; the state saying `applying` has been handed to the transport by then.

const std = @import("std");
const update = @import("update/update.zig");
const wire = @import("update_wire.zig");
const node_mod = @import("node.zig");
const boot = update.boot;

pub const Action = enum { none, reset };

pub const Options = struct {
    /// The topic prefix: `<name>/update`, `<name>/update/state`.
    name: []const u8,
    /// What the loader chose for this boot.
    booted: boot.Choice,
    /// Confirm a trial by itself once `healthy` holds. Off, the application confirms (or
    /// never does, and the deadline resets the board).
    auto_confirm: bool = true,
    /// A trial that is not healthy within this long resets, so the loader counts it.
    confirm_deadline_us: u64 = 60_000_000,
    /// How long `applying` is given to reach the transport before the reset.
    apply_grace_us: u64 = 300_000,
};

pub fn UpdateService(comptime Node: type, comptime Updater: type) type {
    return struct {
        const Self = @This();

        node: *Node,
        u: *Updater,
        opts: Options,
        state_pub: Node.PubHandle = undefined,
        topic_buf: [2][96]u8 = undefined,
        out: [128]u8 = undefined,
        last_sent: ?update.updater.Status = null,
        next_heartbeat: u64 = 0,
        started_us: u64 = 0,
        confirmed: bool,
        reset_at: ?u64 = null,
        /// Set when the confirm write failed; reported, and the trial left to the loader.
        confirm_failed: bool = false,
        /// Chunks the updater could not take (ahead of its buffer, or a gap): each costs the
        /// sender a stall, so a steady count means its window is too large.
        chunks_refused: u32 = 0,

        pub fn init(self: *Self, node: *Node, u: *Updater, opts: Options, now_us: u64) !void {
            self.* = .{ .node = node, .u = u, .opts = opts, .confirmed = !opts.booted.trial, .started_us = now_us };
            u.cfg.running_trial = opts.booted.trial;
            // A confirmed boot makes sure the table says so: on a board's first boot there is
            // no table yet, and without one no update is accepted. A no-op otherwise.
            if (!opts.booted.trial) {
                self.confirmed = false;
                self.confirm();
            }
            const sub = try std.fmt.bufPrint(&self.topic_buf[0], "{s}/update", .{opts.name});
            const st = try std.fmt.bufPrint(&self.topic_buf[1], "{s}/update/state", .{opts.name});
            self.state_pub = try node.publisher(st, .latest);
            try node.subscribe(sub, .frames, onMessage, self);
        }

        fn onMessage(ctx: ?*anyopaque, _: []const u8, msg: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            const m = wire.decode(msg) catch return;
            switch (m) {
                .begin => |h| self.u.begin(h),
                .chunk => |c| if (self.u.chunk(c.at, c.data) != .accepted) {
                    self.chunks_refused += 1;
                },
                .apply => if (self.u.apply() and self.reset_at == null) {
                    self.reset_at = self.now() + self.opts.apply_grace_us;
                },
            }
        }

        fn now(self: *Self) u64 {
            return self.node.opts.now_us();
        }

        /// The default health check. An application with more to prove (sensors read,
        /// actuators answering) calls `confirm` itself instead and sets a long deadline.
        pub fn healthy(self: *Self) bool {
            return self.node.gatewayUp() and self.node.gatewayProved() and self.node.timeStatus().synced;
        }

        /// Confirm the running slot now.
        pub fn confirm(self: *Self) void {
            if (self.confirmed) return;
            const b = self.opts.booted;
            boot.confirm(self.u.f.blocking(), self.u.cfg.layout, b.slot, b.header) catch {
                self.confirm_failed = true;
                return;
            };
            self.confirmed = true;
            self.u.markConfirmed();
        }

        pub fn poll(self: *Self) Action {
            self.u.poll();
            const t = self.now();

            if (!self.confirmed and !self.confirm_failed) {
                if (self.opts.auto_confirm and self.healthy()) {
                    self.confirm();
                } else if (t - self.started_us > self.opts.confirm_deadline_us) {
                    return .reset; // the loader counts this attempt, and rolls back after three
                }
            }

            const s = self.u.status();
            const changed = if (self.last_sent) |l| !std.meta.eql(l, s) else true;
            if (self.node.subscriberCount(self.state_pub) > 0 and (changed or t >= self.next_heartbeat)) {
                if (wire.encodeStatus(&self.out, s)) |bytes| {
                    if (self.node.publish(self.state_pub, bytes)) |_| {
                        self.last_sent = s;
                        self.next_heartbeat = t + 500_000;
                    } else |_| {}
                } else |_| {}
            }
            if (self.reset_at) |at| if (t >= at) return .reset;
            return .none;
        }

        /// Whether this boot is still on probation.
        pub fn onTrial(self: *const Self) bool {
            return !self.confirmed;
        }
    };
}
