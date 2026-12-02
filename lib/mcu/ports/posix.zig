//! The microcontroller core's transport on a POSIX host: non-blocking sockets and poll(2).
//!
//! It exists so the core can be tested against real qnnt nodes without a board, and as the
//! reference for a port: everything a board port does -- listen, connect, accept, move
//! bytes, report what happened -- is here in its plainest form. IPv4 only, as on the boards.
//!
//!     var port: PosixPort(32) = .{};
//!     defer port.deinit();
//!     try node.init(options, port.transport());
//!     while (running) port.pump(&node, msUntil(node.poll()));
//!
//! A handle is a slot index plus a generation byte, so a stale handle -- one the node holds
//! after the port released it -- never reaches a socket that has since reused the slot.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Transport = @import("../transport.zig").Transport;
const Handle = @import("../transport.zig").Handle;

pub fn PosixPort(comptime max_slots: u8) type {
    return struct {
        const Self = @This();

        const Kind = enum { free, listener, connecting, stream };

        const Slot = struct {
            fd: c_int = -1,
            kind: Kind = .free,
            gen: u8 = 0,
            want_write: bool = false,
            /// A send failed for good; reported as closed at the next pump.
            dead: bool = false,
        };

        slots: [max_slots]Slot = @splat(.{}),
        rbuf: [16 * 1024]u8 = undefined,
        /// Listeners bind every interface, as a device's would; tests reach them on 127.0.0.1.
        bind_any: bool = true,

        pub fn deinit(self: *Self) void {
            for (&self.slots) |*s| self.release(s);
        }

        pub fn transport(self: *Self) Transport {
            return .{ .ctx = self, .vtable = &vtable };
        }

        const vtable: Transport.VTable = .{
            .listen = listenFn,
            .local_port = localPortFn,
            .connect = connectFn,
            .send = sendFn,
            .close = closeFn,
        };

        fn handleOf(self: *Self, s: *Slot) Handle {
            const index: u16 = @intCast((@intFromPtr(s) - @intFromPtr(&self.slots)) / @sizeOf(Slot));
            return (@as(u16, s.gen) << 8) | index;
        }

        fn slotOf(self: *Self, h: Handle) ?*Slot {
            const index = h & 0xff;
            if (index >= max_slots) return null;
            const s = &self.slots[index];
            if (s.kind == .free or s.gen != @as(u8, @truncate(h >> 8))) return null;
            return s;
        }

        fn claim(self: *Self, fd: c_int, kind: Kind) ?*Slot {
            for (&self.slots) |*s| {
                if (s.kind != .free) continue;
                s.* = .{ .fd = fd, .kind = kind, .gen = s.gen +% 1 };
                return s;
            }
            return null;
        }

        fn release(self: *Self, s: *Slot) void {
            _ = self;
            if (s.kind == .free) return;
            _ = std.c.close(s.fd);
            const gen = s.gen;
            s.* = .{ .gen = gen };
        }

        fn ctxSelf(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn setNonBlocking(fd: c_int) bool {
            const flags = std.c.fcntl(fd, posix.F.GETFL, @as(c_int, 0));
            if (flags < 0) return false;
            if (std.c.fcntl(fd, posix.F.SETFL, flags | @as(c_int, @bitCast(posix.O{ .NONBLOCK = true }))) < 0) return false;
            _ = std.c.fcntl(fd, posix.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            // Nagle off, as on qnnet and lwIP: a leaf's frames are small and timely, and Nagle
            // would hold each one until the last was acknowledged, which a receiver that
            // delays its ACKs makes up to 40 ms. Inherited by accepted sockets; a no-op on a
            // listener otherwise.
            const nodelay: c_int = 1;
            const tcp_nodelay = 1; // TCP_NODELAY, the same on Linux and the BSDs
            _ = std.c.setsockopt(fd, std.c.IPPROTO.TCP, tcp_nodelay, &nodelay, @sizeOf(c_int));
            // A write to a peer that has gone must be an error, not a signal that kills us.
            if (comptime @hasDecl(posix.SO, "NOSIGPIPE")) {
                const one: c_int = 1;
                _ = std.c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &one, @sizeOf(c_int));
            }
            return true;
        }

        fn sockaddr4(addr: [4]u8, port: u16) posix.sockaddr.in {
            var sa: posix.sockaddr.in = std.mem.zeroes(posix.sockaddr.in);
            sa.family = posix.AF.INET;
            sa.port = std.mem.nativeToBig(u16, port);
            sa.addr = @bitCast(addr);
            if (@hasField(posix.sockaddr.in, "len")) sa.len = @sizeOf(posix.sockaddr.in);
            return sa;
        }

        fn parseIp4(text: []const u8) ?[4]u8 {
            var out: [4]u8 = undefined;
            var it = std.mem.splitScalar(u8, text, '.');
            for (&out) |*b| b.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
            if (it.next() != null) return null;
            return out;
        }

        fn listenFn(ctx: *anyopaque, port: u16) ?Handle {
            const self = ctxSelf(ctx);
            const fd = std.c.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
            if (fd < 0) return null;
            const one: c_int = 1;
            _ = std.c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &one, @sizeOf(c_int));
            const sa = sockaddr4(if (self.bind_any) .{ 0, 0, 0, 0 } else .{ 127, 0, 0, 1 }, port);
            if (std.c.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) != 0 or
                std.c.listen(fd, 16) != 0 or !setNonBlocking(fd))
            {
                _ = std.c.close(fd);
                return null;
            }
            const s = self.claim(fd, .listener) orelse {
                _ = std.c.close(fd);
                return null;
            };
            return self.handleOf(s);
        }

        fn localPortFn(ctx: *anyopaque, h: Handle) u16 {
            const self = ctxSelf(ctx);
            const s = self.slotOf(h) orelse return 0;
            var sa: posix.sockaddr.in = undefined;
            var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
            if (std.c.getsockname(s.fd, @ptrCast(&sa), &len) != 0) return 0;
            return std.mem.bigToNative(u16, sa.port);
        }

        fn connectFn(ctx: *anyopaque, host: []const u8, port: u16) ?Handle {
            const self = ctxSelf(ctx);
            const addr = parseIp4(host) orelse return null;
            const fd = std.c.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
            if (fd < 0) return null;
            if (!setNonBlocking(fd)) {
                _ = std.c.close(fd);
                return null;
            }
            const sa = sockaddr4(addr, port);
            const rc = std.c.connect(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa)));
            if (rc != 0) switch (posix.errno(rc)) {
                .INPROGRESS, .AGAIN => {},
                else => {
                    _ = std.c.close(fd);
                    return null;
                },
            };
            // Even an immediate connect is reported from `pump`, so the core always hears
            // of completion the same way.
            const s = self.claim(fd, .connecting) orelse {
                _ = std.c.close(fd);
                return null;
            };
            return self.handleOf(s);
        }

        fn sendFn(ctx: *anyopaque, h: Handle, bytes: []const u8) usize {
            const self = ctxSelf(ctx);
            const s = self.slotOf(h) orelse return 0;
            if (s.kind != .stream or s.dead or bytes.len == 0) return 0;
            const flags: c_int = if (comptime @hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0;
            const rc = std.c.send(s.fd, bytes.ptr, bytes.len, flags);
            if (rc < 0) {
                switch (posix.errno(rc)) {
                    .AGAIN, .INTR => s.want_write = true,
                    else => s.dead = true,
                }
                return 0;
            }
            const n: usize = @intCast(rc);
            if (n < bytes.len) s.want_write = true;
            return n;
        }

        fn closeFn(ctx: *anyopaque, h: Handle) void {
            const self = ctxSelf(ctx);
            if (self.slotOf(h)) |s| self.release(s);
        }

        /// Wait up to `timeout_ms` for network activity and report all of it to `node`.
        pub fn pump(self: *Self, node: anytype, timeout_ms: i32) void {
            var fds: [max_slots]posix.pollfd = undefined;
            var which: [max_slots]Handle = undefined;
            var n: usize = 0;
            for (&self.slots) |*s| {
                if (s.kind == .free) continue;
                if (s.dead) {
                    const h = self.handleOf(s);
                    self.release(s);
                    node.onClosed(h);
                    continue;
                }
                const events: i16 = switch (s.kind) {
                    .listener => posix.POLL.IN,
                    .connecting => posix.POLL.OUT,
                    .stream => if (s.want_write) posix.POLL.IN | posix.POLL.OUT else posix.POLL.IN,
                    .free => unreachable,
                };
                fds[n] = .{ .fd = s.fd, .events = events, .revents = 0 };
                which[n] = self.handleOf(s);
                n += 1;
            }
            const ready = std.c.poll(&fds, @intCast(n), timeout_ms);
            if (ready <= 0) return;

            for (fds[0..n], which[0..n]) |pfd, h| {
                if (pfd.revents == 0) continue;
                const s = self.slotOf(h) orelse continue; // released by an earlier callback
                switch (s.kind) {
                    .listener => self.acceptAll(node, s, h),
                    .connecting => {
                        var so_error: c_int = 0;
                        var len: posix.socklen_t = @sizeOf(c_int);
                        const failed = std.c.getsockopt(s.fd, posix.SOL.SOCKET, posix.SO.ERROR, &so_error, &len) != 0 or so_error != 0;
                        if (failed) {
                            self.release(s);
                            node.onConnected(h, false);
                        } else {
                            s.kind = .stream;
                            node.onConnected(h, true);
                        }
                    },
                    .stream => {
                        const hup = pfd.revents & (posix.POLL.HUP | posix.POLL.ERR) != 0;
                        if (pfd.revents & posix.POLL.IN != 0 or hup) self.readAll(node, h);
                        if (self.slotOf(h)) |still| {
                            if (still.want_write and pfd.revents & posix.POLL.OUT != 0) {
                                still.want_write = false;
                                node.onWritable(h);
                            }
                        }
                    },
                    .free => {},
                }
            }
        }

        fn acceptAll(self: *Self, node: anytype, listener: *Slot, lh: Handle) void {
            while (true) {
                const fd = std.c.accept(listener.fd, null, null);
                if (fd < 0) return;
                if (!setNonBlocking(fd)) {
                    _ = std.c.close(fd);
                    continue;
                }
                const s = self.claim(fd, .stream) orelse {
                    _ = std.c.close(fd);
                    continue;
                };
                node.onAccepted(lh, self.handleOf(s));
                if (self.slotOf(lh) == null) return;
            }
        }

        fn readAll(self: *Self, node: anytype, h: Handle) void {
            // Bounded, so one busy connection cannot starve the rest of the loop.
            for (0..8) |_| {
                const s = self.slotOf(h) orelse return;
                const rc = std.c.recv(s.fd, &self.rbuf, self.rbuf.len, 0);
                if (rc > 0) {
                    node.onData(h, self.rbuf[0..@intCast(rc)]);
                    continue;
                }
                if (rc < 0) switch (posix.errno(rc)) {
                    .AGAIN, .INTR => return,
                    else => {},
                };
                // Orderly shutdown or a hard error: either way the connection is over.
                self.release(s);
                node.onClosed(h);
                return;
            }
        }
    };
}
