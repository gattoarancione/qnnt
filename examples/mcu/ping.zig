//! The first firmware: boots, says so on the UART, brings up the network controller, takes
//! a static address and answers ARP and ping through qnnet. It is the toolchain proof of
//! phase 4 -- a Zig image on a Cortex-M board putting real frames on a real network.
//!
//!     zig build firmware -Dboard=mps2_an386 -Dapp=ping
//!     docker/qemu.sh ping

const std = @import("std");
const board = @import("board");
const qnnet = @import("qnnet");

pub const panic = board.panic;
comptime {
    _ = board.startup;
}

/// The address the QEMU harness expects (docker/qemu/run.sh puts the bridge at .1).
const address: qnnet.Ip4 = .{ 192, 168, 77, 2 };

var net: qnnet.Stack(.{}) = undefined;
var rx: [qnnet.stack.max_frame + 4]u8 align(4) = undefined;

fn transmit(_: *anyopaque, frame: []const u8) bool {
    return board.eth.transmit(frame);
}

pub fn appMain() noreturn {
    board.init();
    const m = board.eth.mac;
    board.uart.print("qnnt firmware on {s}: mac {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\n", .{
        board.name, m[0], m[1], m[2], m[3], m[4], m[5],
    });

    var dummy: u8 = 0;
    net.init(.{ .ctx = &dummy, .transmit = transmit, .mac = m });
    net.configure(address, .{ 255, 255, 255, 0 }, .{ 192, 168, 77, 1 });
    board.uart.print("qnnet up: {d}.{d}.{d}.{d}/24, announced\r\n", .{ address[0], address[1], address[2], address[3] });

    var last_report: u64 = 0;
    var replies_reported: u32 = 0;
    while (true) {
        while (board.eth.receive(&rx)) |frame| {
            if (frame.len > 0) net.input(frame, board.nowUs());
        }
        const now = board.nowUs();
        if (net.counters.echo_replies != replies_reported and now - last_report > 200_000) {
            replies_reported = net.counters.echo_replies;
            last_report = now;
            board.uart.print("echo replies: {d}\r\n", .{replies_reported});
        }
        board.idle();
    }
}
