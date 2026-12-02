//! Bring-up step three on a board whose network is not known in advance: take an address by
//! DHCP, or after eight seconds without an answer a static fallback, then answer ARP and
//! ping, reporting over the log (USB serial on Teensy) what it got and what it sees.
//!
//!     zig build firmware -Dboard=teensy41 -Dapp=net_hello

const std = @import("std");
const board = @import("board");
const qnnet = @import("qnnet");

pub const panic = board.panic;
comptime {
    _ = board.startup;
}

/// Used only when no DHCP server answers: a free address on the bench network.
const fallback: qnnet.Ip4 = .{ 192, 168, 2, 77 };

const Net = qnnet.Stack(.{});
var net: Net = undefined;
var dhcp: qnnet.Dhcp(.{ .retry_us = 1_000_000 }, Net) = undefined;
var rx: [1518]u8 align(4) = undefined;

fn transmit(_: *anyopaque, frame: []const u8) bool {
    return board.eth.transmit(frame);
}

fn service() void {
    while (board.eth.receive(&rx)) |f| {
        if (f.len > 0) net.input(f, board.nowUs());
    }
    const now = board.nowUs();
    net.poll(now);
    dhcp.poll(now);
    board.idle();
}

pub fn appMain() noreturn {
    board.init();
    // Let the host open the serial port before anything worth reading is said.
    const settle = board.nowUs() + 3_000_000;
    while (board.nowUs() < settle) board.idle();

    if (board.eth_error) |err| {
        board.uart.print("ethernet: {s}\r\n", .{@errorName(err)});
        while (true) board.idle();
    }
    var dummy: u8 = 0;
    net.init(.{ .ctx = &dummy, .transmit = transmit, .mac = board.eth.mac });
    dhcp.init(&net, board.random64());
    board.uart.print("net_hello on {s}: link {s}, asking DHCP\r\n", .{ board.name, if (board.eth.linkUp()) "up" else "down" });

    const deadline = board.nowUs() + 8_000_000;
    while (!dhcp.bound() and board.nowUs() < deadline) service();
    if (dhcp.bound()) {
        const a = net.ip;
        const g = net.gateway;
        board.uart.print("dhcp: {d}.{d}.{d}.{d}, router {d}.{d}.{d}.{d}\r\n", .{ a[0], a[1], a[2], a[3], g[0], g[1], g[2], g[3] });
    } else {
        net.configure(fallback, .{ 255, 255, 255, 0 }, @splat(0));
        board.uart.print("no DHCP answer: static {d}.{d}.{d}.{d}/24\r\n", .{ fallback[0], fallback[1], fallback[2], fallback[3] });
    }

    var replies: u32 = 0;
    var frames: u32 = 0;
    var next_report: u64 = 0;
    while (true) {
        service();
        const now = board.nowUs();
        if (now >= next_report) {
            next_report = now + 2_000_000;
            if (net.counters.echo_replies != replies or net.counters.frames_in != frames) {
                replies = net.counters.echo_replies;
                frames = net.counters.frames_in;
                board.uart.print("frames in {d}, out {d}, echo replies {d}, rx errors {d}\r\n", .{
                    frames, net.counters.frames_out, replies, board.eth.rx_errors,
                });
            }
        }
    }
}
