//! The leaf of examples/mcu/leaf.zig on lwIP instead of qnnet: the same node, topics and
//! UART reports, so the two stacks can be compared on one board. lwIP takes the address by
//! DHCP and carries the node's TCP; the node
//! joins the bus through the gateway's federation port with signed time, publishes
//! `mcu/imu` at 100 Hz once someone subscribes, and receives `host/cmd` from the gateway.
//! Everything worth knowing goes to the UART, which docker/qemu/run.sh reads.
//!
//!     zig build firmware -Dapp=leaf_lwip && zig build qemu-gateway && docker/qemu.sh leaf --stack lwip

const std = @import("std");
const board = @import("board");
const mcu = @import("mcu");

pub const panic = board.panic;
comptime {
    _ = board.startup;
}

const gateway = "192.168.77.1";
const cluster_key = "qemu-federation-key";

const Node = mcu.Node(.{ .max_frame_bytes = 256, .ring_bytes = 4096, .max_subscribers_per_topic = 2 });
const Port = mcu.lwip.LwipPort(Node, 16);

var node: Node = undefined;
var port: Port = undefined;
var rx: [1518]u8 align(4) = undefined;

fn transmit(frame: []const u8) bool {
    return board.eth.transmit(frame);
}

fn nowMs() u32 {
    return @truncate(board.nowUs() / 1000);
}

// What arrives on host/cmd, checked for order: "cmd N\n".
var cmds: u32 = 0;
var cmd_gaps: u32 = 0;
var last_cmd: u32 = 0;

fn onCmd(_: ?*anyopaque, _: []const u8, msg: []const u8) void {
    const text = std.mem.trimEnd(u8, msg, "\n");
    if (!std.mem.startsWith(u8, text, "cmd ")) return;
    const n = std.fmt.parseInt(u32, text[4..], 10) catch return;
    if (last_cmd != 0 and n != last_cmd + 1) cmd_gaps += 1;
    last_cmd = n;
    cmds += 1;
    if (cmds % 50 == 0) board.uart.print("host/cmd: {d} received, {d} gaps\r\n", .{ cmds, cmd_gaps });
}

fn onEvent(_: ?*anyopaque, event: mcu.Event, topic: []const u8) void {
    board.uart.print("event {s} {s} (lwip errors {d}, last {d})\r\n", .{ @tagName(event), topic, port.errors, port.last_error });
}

pub fn appMain() noreturn {
    board.init();
    const m = board.eth.mac;
    board.uart.print("qnnt leaf on {s}\r\n", .{board.name});

    // No TRNG in the model: the seed comes from the MAC and the boot time.
    const seed = std.mem.readInt(u48, &m, .little) ^ board.nowUs();
    port.init(&node, .{ .mac = m, .transmit = transmit, .now_ms = nowMs, .seed = seed });

    // An address first: the node has nothing to say until it can be reached.
    while (!port.bound()) {
        while (board.eth.receive(&rx)) |f| {
            if (f.len > 0) port.input(f);
        }
        port.poll();
        board.idle();
    }
    const a = port.address();
    const r = port.router();
    board.uart.print("dhcp: bound {d}.{d}.{d}.{d}, router {d}.{d}.{d}.{d} (lwip)\r\n", .{ a[0], a[1], a[2], a[3], r[0], r[1], r[2], r[3] });

    node.init(.{
        .node_id = board.uniqueId(),
        .gateway_host = gateway,
        .cluster_key = cluster_key,
        .now_us = board.nowUs,
        .require_gateway_proof = true,
        .on_event = onEvent,
    }, port.transport()) catch @panic("node options");

    const imu = node.publisher("mcu/imu", .latest) catch @panic("publisher");
    node.subscribe("host/cmd", .text, onCmd, null) catch @panic("subscribe");
    board.uart.print("lwip up, node started; gateway {s}:2223\r\n", .{gateway});

    var frame_mem: [256]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var seq: u64 = 0;
    var next_publish: u64 = 0;
    var synced_reported = false;

    while (true) {
        while (board.eth.receive(&rx)) |f| {
            if (f.len > 0) port.input(f);
        }
        port.poll();
        const now = board.nowUs();

        if (node.subscriberCount(imu) > 0 and now >= next_publish) {
            next_publish = now + 10_000;
            seq += 1;
            var fba = std.heap.FixedBufferAllocator.init(&scratch);
            var list = std.ArrayList(u8).initBuffer(&frame_mem);
            var enc = mcu.Told.Encoder.init(fba.allocator(), &list);
            if (enc.beginObject()) |o| {
                enc.writeKey("seq") catch {};
                enc.writeUint(seq) catch {};
                enc.writeKey("t") catch {};
                enc.writeUint(node.busNowUs()) catch {};
                enc.end(o) catch {};
                node.publish(imu, list.items) catch {};
            } else |_| {}
        }

        _ = node.poll();
        if (!synced_reported and node.timeStatus().synced) {
            synced_reported = true;
            const st = node.timeStatus();
            board.uart.print("time synced: offset {d} us, bound {d} us, gateway proved {}\r\n", .{ st.offset_us, st.error_bound_us, node.gatewayProved() });
        }
        board.idle();
    }
}
