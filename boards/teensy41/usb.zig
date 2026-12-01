//! USB serial (CDC-ACM) on the RT1062's USB1 device controller, polled from the main loop.
//!
//! The controller is the ChipIdea/EHCI-style one: a list of endpoint queue heads (dQH), each
//! pointing at transfer descriptors (dTD), primed by a bit per endpoint and direction. One
//! transfer in flight per endpoint keeps it simple: endpoint 3 receives into one buffer and
//! is re-primed when it completes; endpoint 4 sends one buffer at a time from a ring the
//! application writes into. Endpoint 2 is the CDC notification endpoint, configured and
//! never used, as most CDC devices do.
//!
//! Queue heads, descriptors and buffers live in DTCM, which is uncached, so no cache
//! maintenance is needed; Teensy's own core keeps its queue heads there too.
//!
//! The host setting 134 baud reboots into the Teensy bootloader -- Teensyduino's convention,
//! which `teensy_loader_cli -s` uses to flash without pressing the button.
//!
//! The sequences follow PJRC's teensy4/usb.c, which is the reference for the values.
//! NOT YET RUN ON HARDWARE.

const std = @import("std");
const r = @import("regs.zig");
const reg = r.reg;

const vendor_id: u16 = 0x16C0; // Teensyduino's serial VID:PID, so the host and the
const product_id: u16 = 0x0483; // Teensy tools recognise the board as they always have

const Dqh = extern struct {
    config: u32,
    current: u32,
    next: u32,
    status: u32,
    pointer: [5]u32,
    reserved: u32,
    setup0: u32,
    setup1: u32,
    pad: [4]u32,
};

const Dtd = extern struct {
    next: u32,
    status: u32,
    pointer: [5]u32,
    pad: u32,
};

comptime {
    std.debug.assert(@sizeOf(Dqh) == 64);
    std.debug.assert(@sizeOf(Dtd) == 32);
}

const endpoints = 5; // 0, plus 2-4 for CDC (1 unused)
var dqh: [endpoints * 2]Dqh align(4096) = undefined;
var dtd_ep0_data: Dtd align(32) = undefined;
var dtd_ep0_ack: Dtd align(32) = undefined;
var dtd_rx: Dtd align(32) = undefined;
var dtd_tx: Dtd align(32) = undefined;
var ep0_buf: [256]u8 align(32) = undefined;
var rx_buf: [512]u8 align(512) = undefined;
var tx_buf: [512]u8 align(512) = undefined;

var tx_ring: [4096]u8 = undefined;
var tx_head: usize = 0;
var tx_len: usize = 0;
var tx_busy = false;
var tx_dropped: u32 = 0;

var rx_ring: [1024]u8 = undefined;
var rx_head: usize = 0;
var rx_len: usize = 0;

var configured = false;
var high_speed = false;
var dtr = false;
var line_coding: [7]u8 = .{ 0x00, 0xC2, 0x01, 0x00, 0, 0, 8 }; // 115200 8N1
var pending_setup: u64 = 0;
var reboot_at_us: ?u64 = null;
var serial_desc: [2 + 2 * 10]u8 = undefined;

// ------------------------------------------------------------------ descriptors

const device_desc = [18]u8{
    18, 1, 0x00, 0x02, // USB 2.0
    0x02, 0x00, 0x00, 64, // class CDC, ep0 max packet 64
    @truncate(vendor_id), @truncate(vendor_id >> 8),
    @truncate(product_id), @truncate(product_id >> 8),
    0x00, 0x01, // device release 1.00
    1, 2, 3, // manufacturer, product, serial strings
    1, // one configuration
};

const qualifier_desc = [10]u8{ 10, 6, 0x00, 0x02, 0x02, 0x00, 0x00, 64, 1, 0 };

fn configDesc(out: *[67]u8, bulk_size: u16, other_speed: bool) []const u8 {
    const b = [67]u8{
        9, if (other_speed) 7 else 2, 67, 0, 2, 1, 0, 0xC0, 50, // config: 2 interfaces, self-powered, 100 mA
        // Communication interface, with the CDC functional descriptors.
        9, 4, 0, 0, 1, 0x02, 0x02, 0x01, 0,
        5, 0x24, 0x00, 0x10, 0x01, // header, CDC 1.10
        5, 0x24, 0x01, 0x01, 1, // call management
        4, 0x24, 0x02, 0x06, // ACM: line coding and break
        5, 0x24, 0x06, 0, 1, // union: master 0, slave 1
        7, 5, 0x82, 0x03, 16, 0, 64, // endpoint 2 IN, interrupt, 16 bytes
        // Data interface.
        9, 4, 1, 0, 2, 0x0A, 0x00, 0x00, 0,
        7, 5, 0x03, 0x02, @truncate(bulk_size), @truncate(bulk_size >> 8), 0, // endpoint 3 OUT, bulk
        7, 5, 0x84, 0x02, @truncate(bulk_size), @truncate(bulk_size >> 8), 0, // endpoint 4 IN, bulk
    };
    out.* = b;
    return out;
}

fn stringDesc(out: []u8, text: []const u8) []const u8 {
    out[0] = @intCast(2 + text.len * 2);
    out[1] = 3;
    for (text, 0..) |c, i| {
        out[2 + i * 2] = c;
        out[3 + i * 2] = 0;
    }
    return out[0 .. 2 + text.len * 2];
}

// ------------------------------------------------------------------ init

/// Bring the controller up as a device. `mac` seeds the serial number, as Teensy does.
pub fn init(mac: [6]u8) void {
    // The serial number: the fused MAC's low 24 bits in decimal, times ten below ten
    // million (Teensy's workaround for a macOS CDC driver bug).
    var num: u32 = (@as(u32, mac[3]) << 16) | (@as(u32, mac[4]) << 8) | mac[5];
    if (num < 10_000_000) num *= 10;
    var digits: [10]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{num}) catch "0";
    _ = stringDesc(&serial_desc, text);

    // 3.0 V regulator for the PHY, then the controller's clock.
    reg(r.PMU_REG_3P0).* = (0x0F << 8) | (6 << 4) | 1;
    reg(r.CCGR6).* |= 3 << 0;
    reg(r.USB_BURSTSIZE).* = 0x0404;

    // Reset controller and PHY if the ROM left them running.
    reg(r.USBPHY_CTRL_SET).* = 1 << 31;
    reg(r.USB_USBCMD).* |= 1 << 1;
    while (reg(r.USB_USBCMD).* & (1 << 1) != 0) {}
    reg(r.USBPHY_CTRL_CLR).* = 1 << 31;
    busyWait(25_000);

    reg(r.USBPHY_CTRL_CLR).* = 1 << 30; // ungate the PHY clock
    reg(r.USBPHY_PWD).* = 0;
    reg(r.USB_USBMODE).* = 2 | (1 << 3); // device mode, setup lockout off
    @memset(std.mem.asBytes(&dqh), 0);
    dqh[0].config = (64 << 16) | (1 << 15);
    dqh[1].config = 64 << 16;
    reg(r.USB_ENDPOINTLISTADDR).* = @intFromPtr(&dqh);
    reg(r.USB_USBINTR).* = 0; // polled
    reg(r.USB_USBCMD).* = 1; // run
}

fn busyWait(us: u32) void {
    var i: u32 = 0;
    while (i < us * 100) : (i += 1) asm volatile ("nop");
}

// ------------------------------------------------------------------ endpoint 0

fn prime(index: usize, td: *Dtd, data: ?[*]const u8, len: usize, bit: u32) void {
    td.next = 1;
    td.status = (@as(u32, @intCast(len)) << 16) | (1 << 7) | (1 << 15);
    const addr: u32 = if (data) |d| @intFromPtr(d) else 0;
    for (&td.pointer, 0..) |*p, i| p.* = addr + @as(u32, @intCast(i)) * 4096;
    dqh[index].next = @intFromPtr(td);
    dqh[index].status = 0;
    reg(r.USB_ENDPTPRIME).* |= bit;
}

/// Send `data` on endpoint 0 IN, then take the host's zero-length status on OUT.
fn ep0Transmit(data: []const u8) void {
    if (data.len > 0) {
        @memcpy(ep0_buf[0..data.len], data);
        prime(1, &dtd_ep0_data, &ep0_buf, data.len, 1 << 16);
        while (reg(r.USB_ENDPTPRIME).* != 0) {}
    }
    reg(r.USB_ENDPTCOMPLETE).* = (1 << 0) | (1 << 16);
    prime(0, &dtd_ep0_ack, null, 0, 1 << 0);
    while (reg(r.USB_ENDPTPRIME).* != 0) {}
}

/// Take `len` bytes on endpoint 0 OUT (none for a no-data request), then send the
/// zero-length status on IN.
fn ep0Receive(len: usize) void {
    if (len > 0) {
        prime(0, &dtd_ep0_data, &ep0_buf, len, 1 << 0);
        while (reg(r.USB_ENDPTPRIME).* != 0) {}
    }
    reg(r.USB_ENDPTCOMPLETE).* = (1 << 0) | (1 << 16);
    prime(1, &dtd_ep0_ack, null, 0, 1 << 16);
    while (reg(r.USB_ENDPTPRIME).* != 0) {}
}

fn stall0() void {
    reg(r.USB_ENDPTCTRL0).* = (1 << 16) | (1 << 0); // TX and RX stall
}

fn setup(packet: u64) void {
    const request_and_type: u16 = @truncate(packet);
    const value: u16 = @truncate(packet >> 16);
    const index: u16 = @truncate(packet >> 32);
    const length: u16 = @truncate(packet >> 48);
    pending_setup = 0;
    switch (request_and_type) {
        0x0500 => { // SET_ADDRESS: takes effect after the status stage
            ep0Receive(0);
            reg(r.USB_DEVICEADDR).* = (@as(u32, value & 0x7F) << 25) | (1 << 24);
        },
        0x0900 => { // SET_CONFIGURATION
            high_speed = reg(r.USB_PORTSC1).* & (1 << 9) != 0;
            const ctrl2: u32 = 0x00CC0002; // ep2: TX interrupt, RX unused
            const ctrl3: u32 = 0x000200C8; // ep3: RX bulk, TX unused
            const ctrl4: u32 = 0x00C80002; // ep4: TX bulk, RX unused
            reg(r.USB_ENDPTCTRL0 + 2 * 4).* = ctrl2;
            reg(r.USB_ENDPTCTRL0 + 3 * 4).* = ctrl3;
            reg(r.USB_ENDPTCTRL0 + 4 * 4).* = ctrl4;
            const size: u32 = if (high_speed) 512 else 64;
            dqh[2 * 2 + 1] = std.mem.zeroes(Dqh);
            dqh[2 * 2 + 1].config = (16 << 16) | (1 << 29);
            dqh[3 * 2] = std.mem.zeroes(Dqh);
            dqh[3 * 2].config = (size << 16) | (1 << 29);
            dqh[4 * 2 + 1] = std.mem.zeroes(Dqh);
            dqh[4 * 2 + 1].config = (size << 16) | (1 << 29);
            configured = true;
            tx_busy = false;
            primeRx();
            ep0Receive(0);
        },
        0x0880 => ep0Transmit(&.{@intFromBool(configured)}), // GET_CONFIGURATION
        0x0080, 0x0081, 0x0082 => ep0Transmit(&.{ 0, 0 }), // GET_STATUS
        0x0680, 0x0681 => { // GET_DESCRIPTOR
            var cfg: [67]u8 = undefined;
            var str: [64]u8 = undefined;
            const d: []const u8 = switch (value >> 8) {
                1 => &device_desc,
                2 => configDesc(&cfg, if (high_speed) 512 else 64, false),
                6 => &qualifier_desc,
                7 => configDesc(&cfg, if (high_speed) 64 else 512, true),
                3 => switch (value & 0xFF) {
                    0 => &[_]u8{ 4, 3, 0x09, 0x04 }, // English (US)
                    1 => stringDesc(&str, "qnnt"),
                    2 => stringDesc(&str, "qnnt Teensy 4.1"),
                    3 => serial_desc[0..serial_desc[0]],
                    else => return stall0(),
                },
                else => return stall0(),
            };
            _ = index;
            ep0Transmit(d[0..@min(d.len, length)]);
        },
        0x2221 => { // CDC SET_CONTROL_LINE_STATE
            dtr = value & 1 != 0;
            ep0Receive(0);
        },
        0x2321 => ep0Receive(0), // CDC SEND_BREAK
        0x2021 => { // CDC SET_LINE_CODING: seven bytes follow
            if (length != 7) return stall0();
            pending_setup = packet;
            ep0Receive(7);
        },
        0x21A1 => ep0Transmit(&line_coding), // CDC GET_LINE_CODING
        0x0102, 0x0302 => ep0Receive(0), // CLEAR/SET_FEATURE (endpoint halt)
        else => stall0(),
    }
}

/// The data stage of SET_LINE_CODING has arrived.
fn setupComplete(now_us: u64) void {
    if (@as(u16, @truncate(pending_setup)) != 0x2021) return;
    pending_setup = 0;
    @memcpy(&line_coding, ep0_buf[0..7]);
    const baud = std.mem.readInt(u32, line_coding[0..4], .little);
    if (baud == 134) reboot_at_us = now_us + 50_000; // finish the status stage first
}

// ------------------------------------------------------------------ CDC data

fn primeRx() void {
    prime(3 * 2, &dtd_rx, &rx_buf, rx_buf.len, 1 << 3);
}

fn startTx() void {
    if (!configured or tx_busy or tx_len == 0) return;
    const n = @min(tx_len, @min(tx_buf.len, tx_ring.len - tx_head));
    @memcpy(tx_buf[0..n], tx_ring[tx_head .. tx_head + n]);
    tx_head = (tx_head + n) % tx_ring.len;
    tx_len -= n;
    tx_busy = true;
    prime(4 * 2 + 1, &dtd_tx, &tx_buf, n, 1 << (16 + 4));
}

/// Queue bytes for the host. Never blocks: with no host listening, or the ring full, the
/// excess is dropped and counted.
pub fn write(bytes: []const u8) void {
    if (!configured) return;
    for (bytes) |b| {
        if (tx_len == tx_ring.len) {
            tx_dropped += 1;
            continue;
        }
        tx_ring[(tx_head + tx_len) % tx_ring.len] = b;
        tx_len += 1;
    }
    startTx();
}

/// Bytes the host has sent, up to `out.len`.
pub fn read(out: []u8) usize {
    const n = @min(out.len, rx_len);
    for (out[0..n]) |*b| {
        b.* = rx_ring[rx_head];
        rx_head = (rx_head + 1) % rx_ring.len;
    }
    rx_len -= n;
    return n;
}

pub fn ready() bool {
    return configured and dtr;
}

/// Everything the controller has to say: bus resets, setup packets, completed transfers.
pub fn poll(now_us: u64) void {
    if (reboot_at_us) |t| if (now_us >= t) asm volatile ("bkpt #251"); // into the Teensy bootloader

    const status = reg(r.USB_USBSTS).*;
    reg(r.USB_USBSTS).* = status;

    if (status & (1 << 6) != 0) { // bus reset
        reg(r.USB_ENDPTSETUPSTAT).* = reg(r.USB_ENDPTSETUPSTAT).*;
        reg(r.USB_ENDPTCOMPLETE).* = reg(r.USB_ENDPTCOMPLETE).*;
        while (reg(r.USB_ENDPTPRIME).* != 0) {}
        reg(r.USB_ENDPTFLUSH).* = 0xFFFFFFFF;
        configured = false;
        tx_busy = false;
        dtr = false;
    }

    var setup_stat = reg(r.USB_ENDPTSETUPSTAT).*;
    while (setup_stat & 1 != 0) {
        reg(r.USB_ENDPTSETUPSTAT).* = setup_stat;
        // Read the packet under the setup tripwire, so a new one cannot tear it.
        var packet: u64 = 0;
        while (true) {
            reg(r.USB_USBCMD).* |= 1 << 13;
            packet = (@as(u64, dqh[0].setup1) << 32) | dqh[0].setup0;
            if (reg(r.USB_USBCMD).* & (1 << 13) != 0) break;
        }
        reg(r.USB_USBCMD).* &= ~@as(u32, 1 << 13);
        reg(r.USB_ENDPTFLUSH).* = (1 << 16) | (1 << 0);
        while (reg(r.USB_ENDPTFLUSH).* & ((1 << 16) | (1 << 0)) != 0) {}
        setup(packet);
        setup_stat = reg(r.USB_ENDPTSETUPSTAT).*;
    }

    const complete = reg(r.USB_ENDPTCOMPLETE).*;
    if (complete == 0) return;
    reg(r.USB_ENDPTCOMPLETE).* = complete;
    if (complete & (1 << 0) != 0) setupComplete(now_us);
    if (complete & (1 << 3) != 0) {
        // Received: what was asked for, less what the descriptor says remains.
        const remaining = (dtd_rx.status >> 16) & 0x7FFF;
        const got = rx_buf.len - remaining;
        for (rx_buf[0..got]) |b| {
            if (rx_len == rx_ring.len) break;
            rx_ring[(rx_head + rx_len) % rx_ring.len] = b;
            rx_len += 1;
        }
        primeRx();
    }
    if (complete & (1 << (16 + 4)) != 0) {
        tx_busy = false;
        startTx();
    }
}
