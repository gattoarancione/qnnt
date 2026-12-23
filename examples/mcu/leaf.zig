//! A qnnt leaf on a microcontroller, end to end: qnnet takes an address by DHCP and carries
//! the node's TCP, the node
//! joins the bus through the gateway's federation port with signed time, publishes
//! `mcu/imu` at 100 Hz once someone subscribes, and receives `host/cmd` from the gateway.
//! Everything worth knowing goes to the UART, which docker/qemu/run.sh reads.
//!
//!     zig build firmware -Dapp=leaf && zig build qemu-gateway && docker/qemu.sh leaf
//!
//! Built with `-Djunction=host:port -Djunction-key=<hex> -Djunction-secret=<hex>` it joins
//! that junction instead (proposals/junction.md, phase 4), with the same topics:
//! `docker/qemu.sh junction` builds and checks it.

const std = @import("std");
const board = @import("board");
const mcu = @import("mcu");
const qnnet = mcu.qnnet;

pub const panic = board.panic;
comptime {
    _ = board.startup;
}

const app_config = @import("app_config");
const gateway = app_config.gateway;
const cluster_key = "qemu-federation-key";

const Net = qnnet.Stack(.{});
const Tcp = qnnet.Tcp(.{ .connections = 8, .tx_bytes = 4096 }, Net);
const junction = mcu.junctionOptions(app_config.junction, app_config.junction_key, app_config.junction_secret);
const Node = mcu.Node(.{ .max_frame_bytes = 256, .ring_bytes = 4096, .max_subscribers_per_topic = 2, .junction = junction != null });
const Dhcp = qnnet.Dhcp(.{ .retry_us = 1_000_000 }, Net);

var net: Net = undefined;
var tcp: Tcp = undefined;
var node: Node = undefined;
var port: mcu.QnnetPort(Tcp) = undefined;
var dhcp: Dhcp = undefined;
var rx: [qnnet.stack.max_frame + 4]u8 align(4) = undefined;

fn transmit(_: *anyopaque, frame: []const u8) bool {
    return board.eth.transmit(frame);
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

/// The handshake's ephemeral keys. The QEMU model has no TRNG, so this is ChaCha20 keyed
/// from what differs between boots -- the MAC, the boot time, the node id -- which is
/// unpredictable enough for a test and nothing more. A real board feeds its hardware
/// generator here, as update_leaf does on the Teensy.
var csprng: std.Random.ChaCha = undefined;
fn random(out: []u8) void {
    csprng.fill(out);
}

fn onEvent(_: ?*anyopaque, event: mcu.Event, topic: []const u8) void {
    board.uart.print("event {s} {s}\r\n", .{ @tagName(event), topic });
}

pub fn appMain() noreturn {
    board.init();
    const m = board.eth.mac;
    board.uart.print("qnnt leaf on {s}\r\n", .{board.name});

    var dummy: u8 = 0;
    net.init(.{ .ctx = &dummy, .transmit = transmit, .mac = m });

    // No TRNG in the model: secrets come from the MAC and the boot time. A real board feeds
    // its hardware generator here.
    const seed = std.mem.readInt(u48, &m, .little) ^ board.nowUs();
    tcp.init(&net, seed);
    dhcp.init(&net, seed ^ 0x5bd1e995);
    port = .{ .tcp = &tcp };

    // An address first: the node has nothing to say until it can be reached. With a static
    // fallback configured, DHCP gets eight seconds.
    const fallback = mcu.parseIp4(app_config.static_ip);
    const dhcp_deadline = board.nowUs() + 8_000_000;
    while (!dhcp.bound()) {
        if (fallback != null and board.nowUs() > dhcp_deadline) {
            net.configure(fallback.?, .{ 255, 255, 255, 0 }, @splat(0));
            break;
        }
        while (board.eth.receive(&rx)) |f| {
            if (f.len > 0) net.input(f, board.nowUs());
        }
        const now = board.nowUs();
        tcp.poll(now);
        dhcp.poll(now);
        board.idle();
    }
    const a = net.ip;
    board.uart.print("{s}: bound {d}.{d}.{d}.{d}, router {d}.{d}.{d}.{d}\r\n", .{ if (dhcp.bound()) "dhcp" else "static", a[0], a[1], a[2], a[3], net.gateway[0], net.gateway[1], net.gateway[2], net.gateway[3] });

    var seed_bytes: [32]u8 = @splat(0);
    std.mem.writeInt(u64, seed_bytes[0..8], seed, .little);
    std.mem.writeInt(u64, seed_bytes[8..16], board.nowUs(), .little);
    @memcpy(seed_bytes[16..32], &board.uniqueId());
    csprng = .init(seed_bytes);
    node.init(.{
        .node_id = board.uniqueId(),
        .gateway_host = gateway,
        .cluster_key = cluster_key,
        .now_us = board.nowUs,
        .random = random,
        .require_gateway_proof = true,
        .on_event = onEvent,
        .junction = junction,
    }, port.transport()) catch @panic("node options");
    tcp.attach(qnnet.tcp.eventsFor(&node));

    const imu = node.publisher("mcu/imu", .latest) catch @panic("publisher");
    node.subscribe("host/cmd", .text, onCmd, null) catch @panic("subscribe");
    if (junction) |j|
        board.uart.print("qnnet up, node started; junction {s}:{d}\r\n", .{ j.host, j.port })
    else
        board.uart.print("qnnet up, node started; gateway {s}:2223\r\n", .{gateway});

    var frame_mem: [256]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var seq: u64 = 0;
    var next_publish: u64 = 0;
    var synced_reported = false;

    while (true) {
        while (board.eth.receive(&rx)) |f| {
            if (f.len > 0) net.input(f, board.nowUs());
        }
        const now = board.nowUs();
        tcp.poll(now);
        dhcp.poll(now);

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
