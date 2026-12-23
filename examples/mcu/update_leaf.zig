//! A qnnt leaf that takes firmware updates over the bus: the live update on a board.
//! Built as a slot image, booted by the loader, it joins the gateway like `leaf`, runs the
//! update service on `<name>/update`, and confirms itself once healthy.
//!
//!     zig build firmware -Dboard=teensy41 -Dapp=update_leaf -Dslot -Dfw-version=2 \
//!         -Dupdate-pubkey=<hex from qnnt-image keygen> -Dgateway=192.168.2.22 -Dstatic-ip=192.168.2.77
//!     qnnt-image make --elf zig-out/firmware/teensy41-update_leaf-slot --board teensy41 \
//!         --version 2 --key sign.key -o v2.slot
//!     qnnt-flash teensy41 v2.slot --key qemu-federation-key --federation-port 2223
//!
//! With `-Djunction=host:port -Djunction-key=<hex> -Djunction-secret=<hex>` it joins that
//! junction instead of a gateway (proposals/junction.md, phase 4), and is updated through
//! it: `qnnt-flash` then runs with QNNT_JUNCTION set rather than --key.
//!
//! `-Dmisbehave=hang` builds a firmware that stops feeding the watchdog five seconds after
//! boot, and `-Dmisbehave=no-confirm` one that never confirms: both for seeing a rollback.

const std = @import("std");
const board = @import("board");
const mcu = @import("mcu");
const qnnet = mcu.qnnet;
const update = mcu.update;
const app_config = @import("app_config");

pub const panic = board.panic;
comptime {
    _ = board.startup;
}

const Net = qnnet.Stack(.{});
const Tcp = qnnet.Tcp(.{ .connections = 8, .tx_bytes = 4096 }, Net);
const junction = mcu.junctionOptions(app_config.junction, app_config.junction_key, app_config.junction_secret);
const Node = mcu.Node(.{ .max_frame_bytes = 2048, .ring_bytes = 8192, .max_publishers = 2, .max_subscriptions = 1, .junction = junction != null });

/// The handshake's ephemeral keys, from the TRNG.
fn random(out: []u8) void {
    var rest = out;
    while (rest.len != 0) {
        var w: [8]u8 = undefined;
        std.mem.writeInt(u64, &w, board.random64(), .little);
        const n = @min(rest.len, 8);
        @memcpy(rest[0..n], w[0..n]);
        rest = rest[n..];
    }
}
const Dhcp = qnnet.Dhcp(.{ .retry_us = 1_000_000 }, Net);
const Updater = update.Updater(32); // 8 KiB staged: qnnt-flash's window
const Service = mcu.UpdateService(Node, Updater);

var net: Net = undefined;
var tcp: Tcp = undefined;
var node: Node = undefined;
var port: mcu.QnnetPort(Tcp) = undefined;
var dhcp: Dhcp = undefined;
var updater: Updater = undefined;
var service: Service = undefined;
var rx: [qnnet.stack.max_frame + 4]u8 align(4) = undefined;

const public_key: [32]u8 = blk: {
    var k: [32]u8 = undefined;
    if (app_config.update_pubkey.len != 64) @compileError("update_leaf needs -Dupdate-pubkey=<64 hex digits> (qnnt-image keygen prints it)");
    _ = std.fmt.hexToBytes(&k, app_config.update_pubkey) catch @compileError("bad -Dupdate-pubkey");
    break :blk k;
};

fn transmit(_: *anyopaque, frame: []const u8) bool {
    return board.eth.transmit(frame);
}

// The board's flash, as the updater sees it.
const fl = board.update.flash;
fn fRead(_: *anyopaque, addr: u32, out: []u8) update.flash.Error!void {
    fl.read(addr, out) catch return error.OutOfRange;
}
fn fErase(_: *anyopaque, addr: u32) update.flash.Error!void {
    fl.startErase(addr) catch return error.OutOfRange;
}
fn fProgram(_: *anyopaque, addr: u32, bytes: []const u8) update.flash.Error!void {
    fl.startProgram(addr, bytes) catch return error.Fault;
}
fn fBusy(_: *anyopaque) bool {
    return fl.busy();
}
const flash_vtable: update.flash.AsyncFlash.VTable = .{ .read = fRead, .start_erase = fErase, .start_program = fProgram, .busy = fBusy };
var flash_ctx: u8 = 0;

const layout: update.Layout = .{
    .table = .{ .copy0 = board.update.table_copies[0], .copy1 = board.update.table_copies[1] },
    .slots = board.update.slots,
    .slot_capacity = board.update.slot_capacity,
};

fn onEvent(_: ?*anyopaque, event: mcu.Event, topic: []const u8) void {
    board.uart.print("event {s} {s}\r\n", .{ @tagName(event), topic });
}

fn service_network() void {
    while (board.eth.receive(&rx)) |f| {
        if (f.len > 0) net.input(f, board.nowUs());
    }
    const now = board.nowUs();
    tcp.poll(now);
    dhcp.poll(now);
}

/// Wait while still serving USB and the watchdog, so the log reaches the host.
fn settle(us: u64) void {
    const until = board.nowUs() + us;
    while (board.nowUs() < until) board.idle();
}

pub fn appMain() noreturn {
    board.init();
    settle(2_000_000); // time for the host to open the serial port

    const handoff = board.update.booted() orelse {
        board.uart.print("update_leaf v{d}: not booted by the loader -- build with -Dslot and flash the loader\r\n", .{app_config.fw_version});
        while (true) board.idle();
    };
    var hb: [update.image.header_size]u8 = undefined;
    fl.read(layout.slots[handoff.slot], &hb) catch unreachable;
    const header = update.image.Header.decode(&hb) catch @panic("booted slot has no header");
    const choice: update.boot.Choice = .{
        .slot = @intCast(handoff.slot),
        .header = header,
        .trial = handoff.trial != 0,
        .rolled_back_from = handoff.rolledBackFrom(),
    };
    board.uart.print("update_leaf v{d} (image v{d}) from slot {c}{s}{s}\r\n", .{
        app_config.fw_version,                    header.version, @as(u8, 'A') + choice.slot,
        if (choice.trial) ", on trial" else "", if (choice.rolled_back_from != 0) ", rolled back" else "",
    });
    if (choice.rolled_back_from != 0) board.uart.print("  v{d} did not confirm; back on v{d}\r\n", .{ choice.rolled_back_from, header.version });
    if (board.eth_error) |err| {
        board.uart.print("ethernet: {s}\r\n", .{@errorName(err)});
        while (true) board.idle();
    }

    const m = board.eth.mac;
    var dummy: u8 = 0;
    net.init(.{ .ctx = &dummy, .transmit = transmit, .mac = m });
    const seed = board.random64();
    tcp.init(&net, seed);
    dhcp.init(&net, seed ^ 0x5bd1e995);
    port = .{ .tcp = &tcp };

    const fallback = mcu.parseIp4(app_config.static_ip);
    const dhcp_deadline = board.nowUs() + 8_000_000;
    while (!dhcp.bound()) {
        if (fallback != null and board.nowUs() > dhcp_deadline) {
            net.configure(fallback.?, .{ 255, 255, 255, 0 }, @splat(0));
            break;
        }
        service_network();
        board.idle();
    }
    const a = net.ip;
    if (junction) |j|
        board.uart.print("{s} {d}.{d}.{d}.{d}; junction {s}:{d}\r\n", .{ if (dhcp.bound()) "dhcp" else "static", a[0], a[1], a[2], a[3], j.host, j.port })
    else
        board.uart.print("{s} {d}.{d}.{d}.{d}; gateway {s}:2223\r\n", .{ if (dhcp.bound()) "dhcp" else "static", a[0], a[1], a[2], a[3], app_config.gateway });

    node.init(.{
        .node_id = board.uniqueId(),
        .gateway_host = app_config.gateway,
        .cluster_key = app_config.cluster_key,
        .now_us = board.nowUs,
        .random = random,
        .require_gateway_proof = true,
        .on_event = onEvent,
        .junction = junction,
    }, port.transport()) catch @panic("node options");
    tcp.attach(qnnet.tcp.eventsFor(&node));

    updater = Updater.init(.{ .ctx = &flash_ctx, .vtable = &flash_vtable }, .{
        .public_key = public_key,
        .board = board.name,
        .layout = layout,
        .running_slot = choice.slot,
        .running_version = header.version,
    });
    service.init(&node, &updater, .{
        .name = app_config.node_name,
        .booted = choice,
        .auto_confirm = std.mem.eql(u8, app_config.misbehave, "none"), // a misbehaving build never confirms
        .confirm_deadline_us = 30_000_000,
    }, board.nowUs()) catch @panic("update service");

    const hang_at: ?u64 = if (std.mem.eql(u8, app_config.misbehave, "hang")) board.nowUs() + 5_000_000 else null;
    var was_trial = service.onTrial();
    var last_phase: update.updater.Phase = .idle;
    while (true) {
        service_network();
        _ = node.poll();
        if (service.poll() == .reset) {
            board.uart.print("resetting into the update\r\n", .{});
            settle(200_000);
            board.reset();
        }
        if (was_trial and !service.onTrial()) {
            was_trial = false;
            board.uart.print("v{d} healthy: confirmed\r\n", .{header.version});
        }
        const st = updater.status();
        if (st.phase != last_phase) {
            last_phase = st.phase;
            board.uart.print("update: {s}{s}{s} ({d}/{d})\r\n", .{ @tagName(st.phase), if (st.fault != .none) ", " else "", if (st.fault != .none) @tagName(st.fault) else "", st.written, st.total });
        }
        if (hang_at) |t| if (board.nowUs() > t) {
            board.uart.print("misbehaving: hanging, the watchdog will reset\r\n", .{});
            settle(100_000);
            while (true) {}
        };
        board.idle();
    }
}
