//! The microcontroller core on lwIP, the comparison stack beside qnnet: lwIP 2.2.1
//! (deps/lwip) without an OS, raw callback API, compiled into the firmware by zig cc with
//! lib/mcu/ports/lwip/lwipopts.h.
//!
//! It provides the same two faces as qnnet does -- a network interface fed with frames by
//! the board, and the node's transport -- so the same firmware runs on either stack:
//!
//!     var port: LwipPort(Node, 16) = undefined;
//!     port.init(&node, .{ .mac = mac, .transmit = board.eth.transmit, .now_ms = nowMs, .seed = s });
//!     try node.init(options, port.transport());
//!     // loop: port.input(frame) per received frame, port.poll(), node.poll()

const std = @import("std");
const Transport = @import("../transport.zig").Transport;
const Handle = @import("../transport.zig").Handle;

pub const c = @cImport({
    @cInclude("lwip/init.h");
    @cInclude("lwip/netif.h");
    @cInclude("lwip/tcp.h");
    @cInclude("lwip/timeouts.h");
    @cInclude("lwip/dhcp.h");
    @cInclude("lwip/etharp.h");
    @cInclude("lwip/pbuf.h");
    @cInclude("netif/ethernet.h");
});

pub const Options = struct {
    mac: [6]u8,
    transmit: *const fn (frame: []const u8) bool,
    now_ms: *const fn () u32,
    seed: u64,
};

// lwIP's platform hooks are C globals; one port per firmware, as there is one stack.
var g_options: Options = undefined;
var g_rand: u64 = 0;

export fn sys_now() u32 {
    return g_options.now_ms();
}

export fn qnnt_lwip_rand() c_uint {
    g_rand ^= g_rand << 13;
    g_rand ^= g_rand >> 7;
    g_rand ^= g_rand << 17;
    return @truncate(g_rand);
}

export fn qnnt_lwip_assert(msg: [*:0]const u8, file: [*:0]const u8, line: c_int) noreturn {
    _ = file;
    _ = line;
    @panic(std.mem.span(msg));
}

export fn strlen(s: [*:0]const u8) usize {
    return std.mem.len(s);
}

export fn strncmp(a: [*]const u8, b: [*]const u8, n: usize) c_int {
    for (0..n) |i| {
        if (a[i] != b[i]) return @as(c_int, a[i]) - @as(c_int, b[i]);
        if (a[i] == 0) return 0;
    }
    return 0;
}

export fn atoi(s: [*:0]const u8) c_int {
    return std.fmt.parseInt(c_int, std.mem.span(s), 10) catch 0;
}

pub fn LwipPort(comptime NodeT: type, comptime slots: u8) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            pcb: ?*c.struct_tcp_pcb = null,
            gen: u8 = 0,
            kind: enum { free, listener, connecting, open } = .free,
            want_writable: bool = false,
        };

        node: *NodeT = undefined,
        netif: c.struct_netif = undefined,
        slots: [slots]Slot = @splat(.{}),
        frame: [1514]u8 = undefined,
        /// Connections lwIP itself ended, and the err_t of the last one: ERR_ABRT (-13) for an
        /// abort such as running out of retransmissions, ERR_RST (-14) for a reset by the peer.
        errors: u32 = 0,
        last_error: i8 = 0,

        pub fn init(self: *Self, node: *NodeT, options: Options) void {
            g_options = options;
            g_rand = options.seed | 1;
            self.node = node;
            for (&self.slots) |*s| s.kind = .free;
            c.lwip_init();
            var any: c.ip4_addr_t = .{ .addr = 0 };
            _ = c.netif_add(&self.netif, &any, &any, &any, self, netifInit, c.ethernet_input);
            c.netif_set_default(&self.netif);
            c.netif_set_up(&self.netif);
            c.netif_set_link_up(&self.netif);
            _ = c.dhcp_start(&self.netif);
        }

        pub fn bound(self: *Self) bool {
            return c.dhcp_supplied_address(&self.netif) != 0;
        }

        pub fn address(self: *Self) [4]u8 {
            return @bitCast(self.netif.ip_addr.addr);
        }

        pub fn router(self: *Self) [4]u8 {
            return @bitCast(self.netif.gw.addr);
        }

        /// One received frame, FCS stripped.
        pub fn input(self: *Self, frame: []const u8) void {
            const p = c.pbuf_alloc(c.PBUF_RAW, @intCast(frame.len), c.PBUF_POOL) orelse return;
            _ = c.pbuf_take(p, frame.ptr, @intCast(frame.len));
            if (self.netif.input.?(p, &self.netif) != c.ERR_OK) _ = c.pbuf_free(p);
        }

        /// lwIP's timers: TCP, ARP, DHCP.
        pub fn poll(self: *Self) void {
            _ = self;
            c.sys_check_timeouts();
        }

        fn netifInit(netif: ?*c.struct_netif) callconv(.c) c.err_t {
            const n = netif.?;
            n.hwaddr_len = 6;
            @memcpy(n.hwaddr[0..6], &g_options.mac);
            n.mtu = 1500;
            n.flags = c.NETIF_FLAG_BROADCAST | c.NETIF_FLAG_ETHARP | c.NETIF_FLAG_ETHERNET;
            n.name = .{ 'e', '0' };
            n.output = c.etharp_output;
            n.linkoutput = linkOutput;
            return c.ERR_OK;
        }

        fn linkOutput(netif: ?*c.struct_netif, p: ?*c.struct_pbuf) callconv(.c) c.err_t {
            const self: *Self = @ptrCast(@alignCast(netif.?.state));
            const len = c.pbuf_copy_partial(p, &self.frame, self.frame.len, 0);
            return if (g_options.transmit(self.frame[0..len])) c.ERR_OK else c.ERR_MEM;
        }

        // ------------------------------------------------------------- handles

        fn handleOf(self: *Self, s: *Slot) Handle {
            const i: u16 = @intCast((@intFromPtr(s) - @intFromPtr(&self.slots)) / @sizeOf(Slot));
            return (@as(u16, s.gen) << 8) | i;
        }

        fn slotOf(self: *Self, h: Handle) ?*Slot {
            const i = h & 0xff;
            if (i >= slots) return null;
            const s = &self.slots[i];
            if (s.kind == .free or s.gen != @as(u8, @truncate(h >> 8))) return null;
            return s;
        }

        fn claim(self: *Self, pcb: *c.struct_tcp_pcb, kind: @FieldType(Slot, "kind")) ?*Slot {
            for (&self.slots) |*s| {
                if (s.kind != .free) continue;
                s.* = .{ .pcb = pcb, .gen = s.gen +% 1, .kind = kind };
                return s;
            }
            return null;
        }

        fn release(s: *Slot) void {
            const gen = s.gen;
            s.* = .{ .gen = gen };
        }

        /// Every callback finds its slot from the argument lwIP hands back.
        fn wire(self: *Self, pcb: *c.struct_tcp_pcb, s: *Slot) void {
            _ = self;
            c.tcp_arg(pcb, s);
            c.tcp_recv(pcb, onRecv);
            c.tcp_sent(pcb, onSent);
            c.tcp_err(pcb, onErr);
            pcb.flags |= c.TF_NODELAY; // Nagle off, as on qnnet and hosts
        }

        /// The port a callback belongs to. lwIP is a single global stack, so there is one
        /// port per firmware, registered when the node takes its transport.
        fn selfOf(_: *Slot) *Self {
            return active_port.?;
        }

        var active_port: ?*Self = null;

        // ------------------------------------------------------------- the transport

        pub fn transport(self: *Self) Transport {
            active_port = self;
            return .{ .ctx = self, .vtable = &vtable };
        }

        const vtable: Transport.VTable = .{
            .listen = listen,
            .local_port = localPort,
            .connect = connect,
            .send = send,
            .close = close,
        };

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn listen(ctx: *anyopaque, port: u16) ?Handle {
            const self = of(ctx);
            const pcb = c.tcp_new() orelse return null;
            if (c.tcp_bind(pcb, &c.ip_addr_any, port) != c.ERR_OK) {
                _ = c.tcp_close(pcb);
                return null;
            }
            const lpcb = c.tcp_listen_with_backlog(pcb, 4) orelse {
                _ = c.tcp_close(pcb);
                return null;
            };
            const s = self.claim(lpcb, .listener) orelse {
                _ = c.tcp_close(lpcb);
                return null;
            };
            c.tcp_arg(lpcb, s);
            c.tcp_accept(lpcb, onAccept);
            return self.handleOf(s);
        }

        fn localPort(ctx: *anyopaque, h: Handle) u16 {
            const s = of(ctx).slotOf(h) orelse return 0;
            return s.pcb.?.local_port;
        }

        fn connect(ctx: *anyopaque, host: []const u8, port: u16) ?Handle {
            const self = of(ctx);
            const ip = @import("qnnet.zig").parseIp4(host) orelse return null;
            var addr: c.ip_addr_t = .{ .addr = @bitCast(ip) };
            const pcb = c.tcp_new() orelse return null;
            const s = self.claim(pcb, .connecting) orelse {
                _ = c.tcp_close(pcb);
                return null;
            };
            self.wire(pcb, s);
            if (c.tcp_connect(pcb, &addr, port, onConnected) != c.ERR_OK) {
                c.tcp_abort(pcb);
                release(s);
                return null;
            }
            return self.handleOf(s);
        }

        fn send(ctx: *anyopaque, h: Handle, bytes: []const u8) usize {
            const self = of(ctx);
            const s = self.slotOf(h) orelse return 0;
            if (s.kind != .open) return 0;
            const pcb = s.pcb.?;
            var n: usize = @min(bytes.len, pcb.snd_buf);
            if (pcb.snd_queuelen >= c.TCP_SND_QUEUELEN - 1) n = 0;
            if (n > 0 and c.tcp_write(pcb, bytes.ptr, @intCast(n), c.TCP_WRITE_FLAG_COPY) != c.ERR_OK) n = 0;
            if (n > 0) _ = c.tcp_output(pcb);
            if (n < bytes.len) s.want_writable = true;
            return n;
        }

        fn close(ctx: *anyopaque, h: Handle) void {
            const self = of(ctx);
            const s = self.slotOf(h) orelse return;
            const pcb = s.pcb.?;
            c.tcp_arg(pcb, null);
            if (s.kind != .listener) {
                c.tcp_recv(pcb, null);
                c.tcp_sent(pcb, null);
                c.tcp_err(pcb, null);
            }
            if (c.tcp_close(pcb) != c.ERR_OK) c.tcp_abort(pcb);
            release(s);
        }

        // ------------------------------------------------------------- callbacks

        fn onAccept(arg: ?*anyopaque, newpcb: ?*c.struct_tcp_pcb, err: c.err_t) callconv(.c) c.err_t {
            const ls: *Slot = @ptrCast(@alignCast(arg orelse return c.ERR_VAL));
            const self = selfOf(ls);
            const pcb = newpcb orelse return c.ERR_VAL;
            if (err != c.ERR_OK) return c.ERR_VAL;
            const s = self.claim(pcb, .open) orelse {
                c.tcp_abort(pcb);
                return c.ERR_ABRT;
            };
            self.wire(pcb, s);
            self.node.onAccepted(self.handleOf(ls), self.handleOf(s));
            return c.ERR_OK;
        }

        fn onConnected(arg: ?*anyopaque, pcb: ?*c.struct_tcp_pcb, err: c.err_t) callconv(.c) c.err_t {
            _ = pcb;
            const s: *Slot = @ptrCast(@alignCast(arg orelse return c.ERR_OK));
            const self = selfOf(s);
            s.kind = .open;
            self.node.onConnected(self.handleOf(s), err == c.ERR_OK);
            return c.ERR_OK;
        }

        fn onRecv(arg: ?*anyopaque, pcb: ?*c.struct_tcp_pcb, p: ?*c.struct_pbuf, err: c.err_t) callconv(.c) c.err_t {
            const s: *Slot = @ptrCast(@alignCast(arg orelse {
                if (p) |b| _ = c.pbuf_free(b);
                return c.ERR_OK;
            }));
            const self = selfOf(s);
            const h = self.handleOf(s);
            const buf = p orelse {
                // The peer closed: the node hears it, and lwIP finishes the close.
                c.tcp_arg(pcb, null);
                _ = c.tcp_close(pcb);
                release(s);
                self.node.onClosed(h);
                return c.ERR_OK;
            };
            _ = err;
            const total = buf.tot_len;
            var q: ?*c.struct_pbuf = buf;
            while (q) |seg| : (q = seg.next) {
                const data: [*]const u8 = @ptrCast(seg.payload);
                self.node.onData(h, data[0..seg.len]);
                if (self.slotOf(h) == null) break; // closed from inside the callback
            }
            if (self.slotOf(h) != null) c.tcp_recved(pcb, total);
            _ = c.pbuf_free(buf);
            return c.ERR_OK;
        }

        fn onSent(arg: ?*anyopaque, pcb: ?*c.struct_tcp_pcb, len: u16) callconv(.c) c.err_t {
            _ = pcb;
            _ = len;
            const s: *Slot = @ptrCast(@alignCast(arg orelse return c.ERR_OK));
            const self = selfOf(s);
            if (s.want_writable) {
                s.want_writable = false;
                self.node.onWritable(self.handleOf(s));
            }
            return c.ERR_OK;
        }

        fn onErr(arg: ?*anyopaque, err: c.err_t) callconv(.c) void {
            // lwIP has already freed the pcb.
            const s: *Slot = @ptrCast(@alignCast(arg orelse return));
            const self = selfOf(s);
            self.errors += 1;
            self.last_error = err;
            const h = self.handleOf(s);
            const was = s.kind;
            release(s);
            if (was == .connecting) self.node.onConnected(h, false) else self.node.onClosed(h);
        }
    };
}
