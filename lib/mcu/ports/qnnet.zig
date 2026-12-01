//! The microcontroller core's transport on qnnet: the core's five calls map onto qnnet's
//! TCP one for one, and qnnet's events onto the node's `on*` methods.
//!
//!     var port: QnnetPort(@TypeOf(tcp)) = .{ .tcp = &tcp };
//!     try node.init(options, port.transport());
//!     tcp.attach(qnnet.tcp.eventsFor(&node));
//!     // main loop: frames into net.input, then tcp.poll(now) and node.poll()

const std = @import("std");
const Transport = @import("../transport.zig").Transport;
const Handle = @import("../transport.zig").Handle;

pub fn QnnetPort(comptime TcpType: type) type {
    return struct {
        const Self = @This();

        tcp: *TcpType,

        pub fn transport(self: *Self) Transport {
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
            return of(ctx).tcp.listen(port);
        }
        fn localPort(ctx: *anyopaque, h: Handle) u16 {
            return of(ctx).tcp.localPort(h);
        }
        fn connect(ctx: *anyopaque, host: []const u8, port: u16) ?Handle {
            return of(ctx).tcp.connect(parseIp4(host) orelse return null, port);
        }
        fn send(ctx: *anyopaque, h: Handle, bytes: []const u8) usize {
            return of(ctx).tcp.send(h, bytes);
        }
        fn close(ctx: *anyopaque, h: Handle) void {
            of(ctx).tcp.close(h);
        }
    };
}

pub fn parseIp4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    for (&out) |*b| b.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    return out;
}

test "dotted quads parse, and nothing else does" {
    try std.testing.expectEqual([4]u8{ 192, 168, 77, 1 }, parseIp4("192.168.77.1").?);
    try std.testing.expect(parseIp4("192.168.77") == null);
    try std.testing.expect(parseIp4("192.168.77.256") == null);
    try std.testing.expect(parseIp4("gateway.local") == null);
}
