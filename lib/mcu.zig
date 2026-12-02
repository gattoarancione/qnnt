//! qnnt for microcontrollers: a leaf node that publishes and subscribes over TCP in
//! today's wire format, and joins the bus through one gateway's federation port.
//!
//! No threads, no heap, no OS: everything lives in a `Node(config)` sized at compile time,
//! and moves only when the application's main loop calls `poll` and the network port
//! reports events. See proposals/mcu-main-loop.md for the design and lib/mcu/node.zig for
//! the code.
//!
//!     var node: mcu.Node(.{}) = undefined;
//!     try node.init(.{ .node_id = id, .gateway_host = "192.168.1.10", .cluster_key = key,
//!                      .now_us = board.nowUs }, port.transport());
//!     const imu = try node.publisher("robot/imu", .latest);
//!     try node.subscribe("robot/cmd_vel", .frames, onCmdVel, null);
//!     while (true) {
//!         if (imuReady()) node.publish(imu, encodeImu(node.busNowUs())) catch {};
//!         port.pump(&node, node.poll());
//!     }

const node = @import("mcu/node.zig");

pub const Node = node.Node;
pub const Config = node.Config;
pub const Options = node.Options;
pub const Policy = node.Policy;
pub const Kind = node.Kind;
pub const Event = node.Event;
pub const EventHandler = node.EventHandler;
pub const MessageHandler = node.MessageHandler;
pub const Counters = node.Counters;
pub const PublishError = node.PublishError;
pub const SetupError = node.SetupError;
pub const Transport = @import("mcu/transport.zig").Transport;
pub const Handle = @import("mcu/transport.zig").Handle;
pub const ClockStatus = @import("mcu/clock.zig").Status;
pub const proto = @import("proto/proto.zig");
/// qnnet, the Zig TCP/IP stack, and the port that puts the node on it.
pub const qnnet = @import("mcu/net/qnnet.zig");
pub const QnnetPort = @import("mcu/ports/qnnet.zig").QnnetPort;
/// A dotted quad, or null for empty or malformed text: for firmware settings given as text.
pub fn parseIp4(text: []const u8) ?[4]u8 {
    if (text.len == 0) return null;
    return @import("mcu/ports/qnnet.zig").parseIp4(text);
}
/// lwIP, the comparison stack. Only firmware built with lwIP may reference this: it needs
/// lwIP's headers and sources, which `zig build firmware -Dapp=<name>_lwip` adds.
pub const lwip = @import("mcu/ports/lwip.zig");
/// Live update: signed slot images, the A/B slot table, the loader's choice of slot.
pub const update = @import("mcu/update/update.zig");
/// The live update's messages on the bus, for the node and the host tool.
pub const update_wire = @import("mcu/update_wire.zig");
pub const UpdateService = @import("mcu/update_service.zig").UpdateService;
pub const UpdateSender = @import("mcu/update_sender.zig").Sender;
/// A file as NOR flash, for running the live update on a host.
pub const FileFlash = @import("mcu/ports/file_flash.zig").FileFlash;
/// The node's transport on POSIX sockets, for host programs and tests.
pub const PosixPort = @import("mcu/ports/posix.zig").PosixPort;
/// The codec, for encoding what the node publishes.
pub const Told = @import("told");

test "the core neither allocates nor reaches the OS" {
    // The bare-metal build already refuses threads and OS calls. An allocator would still
    // compile there, so the core's own source is checked for one, and for the rest, up to
    // each file's tests. Ports and tests are exempt; they run on hosts.
    const std = @import("std");
    const sources = .{
        .{ "mcu/node.zig", @embedFile("mcu/node.zig") },
        .{ "mcu/ring.zig", @embedFile("mcu/ring.zig") },
        .{ "mcu/parser.zig", @embedFile("mcu/parser.zig") },
        .{ "mcu/clock.zig", @embedFile("mcu/clock.zig") },
        .{ "mcu/transport.zig", @embedFile("mcu/transport.zig") },
        .{ "mcu/net/stack.zig", @embedFile("mcu/net/stack.zig") },
        .{ "mcu/net/tcp.zig", @embedFile("mcu/net/tcp.zig") },
        .{ "mcu/net/checksum.zig", @embedFile("mcu/net/checksum.zig") },
        .{ "mcu/ports/qnnet.zig", @embedFile("mcu/ports/qnnet.zig") },
        .{ "mcu/update/image.zig", @embedFile("mcu/update/image.zig") },
        .{ "mcu/update/table.zig", @embedFile("mcu/update/table.zig") },
        .{ "mcu/update/boot.zig", @embedFile("mcu/update/boot.zig") },
        .{ "mcu/update/flash.zig", @embedFile("mcu/update/flash.zig") },
        .{ "mcu/update/updater.zig", @embedFile("mcu/update/updater.zig") },
        .{ "mcu_c.zig", @embedFile("mcu_c.zig") },
        .{ "proto/fed_entry.zig", @embedFile("proto/fed_entry.zig") },
        .{ "proto/fed_time.zig", @embedFile("proto/fed_time.zig") },
        .{ "proto/node_id.zig", @embedFile("proto/node_id.zig") },
        .{ "proto/uri.zig", @embedFile("proto/uri.zig") },
    };
    const forbidden = [_][]const u8{
        "Allocator", "std.heap", "std.Thread", "std.posix", "std.c.", "std.os.", "Io.Threaded", "std.Io.net", "std.fs",
    };
    inline for (sources) |entry| {
        const name = entry[0];
        const text = entry[1];
        const code = if (std.mem.indexOf(u8, text, "\ntest \"")) |i| text[0..i] else text;
        var lines = std.mem.splitScalar(u8, code, '\n');
        var line_no: usize = 0;
        while (lines.next()) |line| {
            line_no += 1;
            // Prose may name what the code avoids; only code counts.
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
            for (forbidden) |word| {
                if (std.mem.indexOf(u8, line, word) != null) {
                    std.debug.print("{s}:{d}: uses '{s}'\n", .{ name, line_no, word });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test {
    _ = @import("mcu/ring.zig");
    _ = @import("mcu/parser.zig");
    _ = @import("mcu/clock.zig");
    _ = @import("mcu/node.test.zig");
    _ = qnnet;
    _ = @import("mcu/ports/qnnet.zig");
    _ = update;
    _ = update_wire;
    _ = @import("mcu/update_sender.zig");
    _ = @import("mcu/update_service.zig");
}
