//! Board support for Arm's MPS2 with the AN386 image (Cortex-M4) and the AN500 image
//! (Cortex-M7), as QEMU's mps2-an386 and mps2-an500 emulate them. Memory, UART and clocks
//! are the same; the LAN9118 is not -- 0x40200000 on AN386, 0xa0000000 on AN500, as
//! QEMU's `info mtree` shows -- so its address comes from the build (`board_config`).
//!
//! An application imports this as `board`, provides `pub fn appMain() noreturn`, and
//! re-exports `board.panic`:
//!
//!     const board = @import("board");
//!     pub const panic = board.panic;
//!     comptime { _ = board.startup; }
//!     pub fn appMain() noreturn { board.init(); ... }

const std = @import("std");
const root = @import("root");
const Lan9118 = @import("lan9118.zig").Lan9118;

const board_config = @import("board_config");
pub const name = board_config.name;
pub const cpu_hz: u32 = 25_000_000;

// ------------------------------------------------------------------ startup

extern const _estack: anyopaque;
extern var _sdata: u8;
extern var _edata: u8;
extern const _sidata: u8;
extern var _sbss: u8;
extern var _ebss: u8;

const Handler = *const fn () callconv(.c) void;

fn defaultHandler() callconv(.c) void {
    while (true) {}
}

fn hardFault() callconv(.c) void {
    uart.writeAll("\r\n*** HardFault\r\n");
    while (true) {}
}

/// Cortex-M vector table: the initial stack pointer, then the exception handlers.
export const vector_table linksection(".vectors") = [_]?*const anyopaque{
    &_estack,
    @ptrCast(&resetHandler),
    @ptrCast(&defaultHandler), // NMI
    @ptrCast(&hardFault),
    @ptrCast(&hardFault), // MemManage
    @ptrCast(&hardFault), // BusFault
    @ptrCast(&hardFault), // UsageFault
    null, null, null, null,
    @ptrCast(&defaultHandler), // SVCall
    @ptrCast(&defaultHandler), // DebugMon
    null,
    @ptrCast(&defaultHandler), // PendSV
    @ptrCast(&sysTick),
};

/// Referenced by the application so the vector table and reset handler are compiled at
/// all: Zig analyses declarations lazily, and an export nothing names is never emitted.
pub const startup = .{ &vector_table, &resetHandler };

export fn resetHandler() callconv(.c) noreturn {
    // .data from its load address, .bss to zero: what a board without a loader needs.
    const data_len = @intFromPtr(&_edata) - @intFromPtr(&_sdata);
    @memcpy(@as([*]u8, @ptrCast(&_sdata))[0..data_len], @as([*]const u8, @ptrCast(&_sidata))[0..data_len]);
    const bss_len = @intFromPtr(&_ebss) - @intFromPtr(&_sbss);
    @memset(@as([*]u8, @ptrCast(&_sbss))[0..bss_len], 0);

    // The FPU: the build is hard-float, so it must be on before any floating-point code.
    const cpacr: *volatile u32 = @ptrFromInt(0xE000_ED88);
    cpacr.* |= 0xF << 20;
    asm volatile ("dsb\nisb");

    root.appMain();
}

// ------------------------------------------------------------------ clock

var ticks_ms: u32 = 0;
const syst_csr: *volatile u32 = @ptrFromInt(0xE000_E010);
const syst_rvr: *volatile u32 = @ptrFromInt(0xE000_E014);
const syst_cvr: *volatile u32 = @ptrFromInt(0xE000_E018);
const reload: u32 = cpu_hz / 1000 - 1;

fn sysTick() callconv(.c) void {
    @atomicStore(u32, &ticks_ms, @atomicLoad(u32, &ticks_ms, .monotonic) +% 1, .monotonic);
}

/// Microseconds since boot, from SysTick: a millisecond interrupt plus the counter within.
pub fn nowUs() u64 {
    while (true) {
        const ms = @atomicLoad(u32, &ticks_ms, .monotonic);
        const cv = syst_cvr.*;
        if (@atomicLoad(u32, &ticks_ms, .monotonic) != ms) continue; // ticked meanwhile
        return @as(u64, ms) * 1000 + (reload - cv) / (cpu_hz / 1_000_000);
    }
}

/// Sleep until the next interrupt: at most a millisecond, the SysTick period.
pub fn idle() void {
    asm volatile ("wfi");
}

// ------------------------------------------------------------------ UART

pub const uart = struct {
    // CMSDK APB UART0.
    const data: *volatile u32 = @ptrFromInt(0x4000_4000);
    const state: *volatile u32 = @ptrFromInt(0x4000_4004);
    const ctrl: *volatile u32 = @ptrFromInt(0x4000_4008);
    const bauddiv: *volatile u32 = @ptrFromInt(0x4000_4010);

    fn init() void {
        bauddiv.* = cpu_hz / 115200;
        ctrl.* = 1; // TX enable
    }

    pub fn writeAll(bytes: []const u8) void {
        for (bytes) |b| {
            while (state.* & 1 != 0) {} // TX buffer full
            data.* = b;
        }
    }

    fn drain(w: *std.Io.Writer, chunks: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        writeAll(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (chunks[0 .. chunks.len - 1]) |c| {
            writeAll(c);
            n += c.len;
        }
        const last = chunks[chunks.len - 1];
        for (0..splat) |_| writeAll(last);
        return n + last.len * splat;
    }

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .{ .buffer = &buf, .vtable = &.{ .drain = drain } };

    pub fn print(comptime fmt: []const u8, args: anytype) void {
        writer.print(fmt, args) catch {};
        writer.flush() catch {};
    }
};

// ------------------------------------------------------------------ Ethernet

pub var eth: Lan9118 = .{ .base = board_config.eth_base };

/// Clocks, UART and the network controller. Halts with a message if the controller is
/// missing, which on QEMU means the machine was started without a NIC.
pub fn init() void {
    syst_rvr.* = reload;
    syst_cvr.* = 0;
    syst_csr.* = 0b111; // processor clock, interrupt, enable
    uart.init();
    eth.init() catch |err| {
        uart.print("lan9118: {s}\r\n", .{@errorName(err)});
        while (true) {}
    };
}

/// The firmware's 16-byte node id. The model has no unique-id register, so it is derived
/// from the MAC address QEMU assigned, which a test can choose per instance.
pub fn uniqueId() [16]u8 {
    var id: [16]u8 = @splat(0);
    @memcpy(id[0..4], "qemu");
    @memcpy(id[10..16], &eth.mac);
    return id;
}

// ------------------------------------------------------------------ panic

fn panicFn(msg: []const u8, ret_addr: ?usize) noreturn {
    _ = ret_addr;
    uart.writeAll("\r\n*** panic: ");
    uart.writeAll(msg);
    uart.writeAll("\r\n");
    while (true) {}
}

pub const panic = std.debug.FullPanic(panicFn);
