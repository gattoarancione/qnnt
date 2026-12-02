//! Stage 1 of the live update on the Teensy 4.1: the image the ROM boots, at the start of
//! flash, which picks a slot and starts the firmware in it. It is never updated over the bus,
//! so it is kept small and does only this:
//!
//!   1. copy itself into OCRAM and run from there, so it can write the slot table while
//!      nothing executes from flash;
//!   2. `boot.choose` -- trial attempts counted before they happen, rollback after three or
//!      on a damaged image, and only an image whose header the table recorded and whose
//!      payload matches it (lib/mcu/update/boot.zig);
//!   3. split FlexRAM half and half, copy the slot's code into ITCM and its data into DTCM,
//!      and leave the choice at the top of OCRAM for the firmware;
//!   4. start the watchdog (8 s, paused while the bootloader halts the core), which the
//!      firmware feeds from its main loop: a firmware that hangs resets, and the attempt
//!      counts;
//!   5. jump to the image's entry.
//!
//! With nothing bootable it blinks the LED in pairs; the button and teensy_loader_cli still
//! work. The signature is not checked here: the running firmware checked it before
//! recording the image (see boot.zig), which keeps this free of Ed25519.
//!
//!     zig build firmware -Dboard=teensy41 -Dapp=loader     # zig-out/firmware/teensy41-loader.hex

const std = @import("std");
const mcu = @import("mcu");
const r = @import("regs.zig");
const reg = r.reg;
const flexspi = @import("flexspi.zig");
const update = mcu.update;
const boot = update.boot;

pub const panic = std.debug.FullPanic(struct {
    fn f(_: []const u8, _: ?usize) noreturn {
        failBlink();
    }
}.f);

// The layout every slot firmware is built for (board.zig, `update`).
const layout: boot.Layout = .{
    .table = .{ .copy0 = 0x1_0000, .copy1 = 0x1_1000 },
    .slots = .{ 0x2_0000, 0x32_0000 },
    .slot_capacity = 0x30_0000,
};
const itcm_end: u32 = 256 * 1024;
const dtcm_start: u32 = 0x2000_0000;
const dtcm_end: u32 = dtcm_start + 256 * 1024;
const handoff_addr: usize = 0x2027_FFC0; // board.zig, Handoff

// ------------------------------------------------------------------ boot image

extern const _flashimagelen: anyopaque;
extern const _estack: anyopaque;

const boot_data linksection(".bootdata") = [3]?*const anyopaque{ @ptrFromInt(0x6000_0000), &_flashimagelen, null };
const hab_csf linksection(".csf") = @as([768]u32, @splat(0));
const flexspi_config linksection(".flashconfig") = @import("boot_headers.zig").flexspi_config;
const ivt linksection(".ivt") = [8]?*const anyopaque{
    @ptrFromInt(0x432000D1),
    @ptrCast(&loaderReset),
    null,
    null,
    @ptrFromInt(0x6000_1020),
    @ptrFromInt(0x6000_1000),
    @ptrCast(&hab_csf),
    null,
};

comptime {
    @export(&boot_data, .{ .name = "boot_data" });
    @export(&hab_csf, .{ .name = "hab_csf" });
    @export(&flexspi_config, .{ .name = "flexspi_config" });
    @export(&ivt, .{ .name = "ivt" });
    @export(&loaderReset, .{ .name = "loaderReset" });
}

/// From flash: take a stack in OCRAM, copy the rest of the loader there, clear .bss, go on.
/// The ROM may leave the MPU and the data cache on: the MPU goes off, and the copied code is
/// cleaned out of the data cache and the instruction cache invalidated, or the core could
/// fetch from OCRAM what the copy has not yet written there.
fn loaderReset() linksection(".startup") callconv(.naked) noreturn {
    asm volatile (
        \\ ldr r0, =_estack
        \\ mov sp, r0
        \\ ldr r0, =_sram
        \\ ldr r1, =_sramload
        \\ ldr r2, =_eram
        \\1:
        \\ cmp r0, r2
        \\ bhs 2f
        \\ ldr r3, [r1], #4
        \\ str r3, [r0], #4
        \\ b 1b
        \\2:
        \\ ldr r0, =_sbss
        \\ ldr r2, =_ebss
        \\ movs r3, #0
        \\3:
        \\ cmp r0, r2
        \\ bhs 4f
        \\ str r3, [r0], #4
        \\ b 3b
        \\4:
        \\ ldr r0, =0xE000ED94
        \\ movs r1, #0
        \\ str r1, [r0]
        \\ ldr r0, =_sram
        \\ ldr r2, =_eram
        \\ ldr r1, =0xE000EF68
        \\5:
        \\ cmp r0, r2
        \\ bhs 6f
        \\ str r0, [r1]
        \\ adds r0, r0, #32
        \\ b 5b
        \\6:
        \\ dsb
        \\ ldr r0, =0xE000EF50
        \\ movs r1, #0
        \\ str r1, [r0]
        \\ dsb
        \\ isb
        \\ ldr r0, =loaderMain
        \\ bx r0
        \\ .ltorg
    );
}

// ------------------------------------------------------------------ flash

fn fRead(_: *anyopaque, addr: u32, out: []u8) update.flash.Error!void {
    flexspi.read(addr, out) catch return error.OutOfRange;
}
fn fErase(_: *anyopaque, addr: u32) update.flash.Error!void {
    flexspi.erase(addr) catch return error.OutOfRange;
}
fn fProgram(_: *anyopaque, addr: u32, bytes: []const u8) update.flash.Error!void {
    flexspi.program(addr, bytes) catch return error.Fault;
}
const vtable: update.flash.Flash.VTable = .{ .read = fRead, .erase = fErase, .program = fProgram };
var dummy: u8 = 0;

// ------------------------------------------------------------------ the decision

fn copyWords(dst: u32, src: u32, len: u32) void {
    const d: [*]allowzero volatile u32 = @ptrFromInt(dst); // ITCM starts at address 0
    const s: [*]const volatile u32 = @ptrFromInt(src);
    var i: u32 = 0;
    while (i < (len + 3) / 4) : (i += 1) d[i] = s[i];
}

/// Faults in the loader flicker the LED fast; nothing bootable blinks it in pairs.
const loader_vectors align(1024) = blk: {
    var t: [16 + 160]?*const anyopaque = @splat(@ptrCast(&faultFlicker));
    t[0] = &_estack;
    t[1] = @ptrCast(&loaderReset);
    break :blk t;
};

fn faultFlicker() callconv(.c) noreturn {
    ledOn();
    while (true) {
        reg(r.GPIO7_DR_TOGGLE).* = 1 << 3;
        delay(600_000);
    }
}

fn ledOn() void {
    r.padMux(r.MUX_B0_03).* = 5;
    r.padMux(r.PAD_B0_03).* = 7 << 3;
    reg(r.GPR27).* = 0xFFFF_FFFF; // GPIO2 through the fast GPIO7
    reg(r.GPIO7_GDIR).* |= 1 << 3;
    reg(r.GPIO7_DR_SET).* = 1 << 3;
}

export fn loaderMain() callconv(.c) noreturn {
    reg(r.SCB_VTOR).* = @intFromPtr(&loader_vectors);
    reg(r.SCB_SHCSR).* |= (1 << 16) | (1 << 17) | (1 << 18);
    asm volatile ("dsb\nisb");
    // The LED on: the loader is running from OCRAM. The firmware leaves it on too.
    ledOn();
    r.reg16(r.WDOG1_WMCR).* = 0; // the power-down counter, which would reset us in 16 s
    const f: update.flash.Flash = .{ .ctx = &dummy, .vtable = &vtable };
    const choice = boot.choose(f, layout) catch failBlink();
    const h = choice.header;

    // Only into the halves of FlexRAM this split gives, whatever the header claims.
    if (h.code_len == 0 or h.code_load + h.code_len > itcm_end) failBlink();
    if (h.data_len != 0 and (h.data_load < dtcm_start or h.data_load + h.data_len > dtcm_end)) failBlink();
    if (h.entry >= itcm_end) failBlink();

    // FlexRAM: banks 0-7 ITCM, 8-15 DTCM, selected by these registers rather than the fuses.
    reg(r.GPR17).* = 0xAAAA_FFFF;
    reg(r.GPR16).* = 0x0020_0007;
    reg(r.GPR14).* = 0x00AA_0000;
    asm volatile ("dsb\nisb");

    const payload = flexspi.base + layout.slots[choice.slot] + update.image.header_size;
    copyWords(h.code_load, payload, h.code_len);
    if (h.data_len != 0) copyWords(h.data_load, payload + h.code_len, h.data_len);

    const ho: *volatile [5]u32 = @ptrFromInt(handoff_addr);
    ho.* = .{ 0x444C4E51, choice.slot, @intFromBool(choice.trial), @truncate(choice.rolled_back_from), @truncate(choice.rolled_back_from >> 32) };
    reg(0xE000EF68).* = handoff_addr; // DCCMVAC: out of the data cache, if the ROM left it on
    asm volatile ("dsb\nisb");

    // The watchdog: WDOG1 clocked, 8 s, paused under the debugger, reset on timeout only.
    reg(r.CCGR3).* |= 3 << 16;
    r.reg16(r.WDOG1_WCR).* = r.WDOG_WCR_WT(16) | r.WDOG_WCR_WDA | r.WDOG_WCR_SRS | r.WDOG_WCR_WDBG | r.WDOG_WCR_WDE;
    r.reg16(r.WDOG1_WSR).* = 0x5555;
    r.reg16(r.WDOG1_WSR).* = 0xAAAA;

    reg(r.ICIALLU).* = 0;
    asm volatile ("dsb\nisb");
    const entry: *const fn () callconv(.c) noreturn = @ptrFromInt(h.entry | 1);
    entry();
}

/// Nothing bootable: the LED blinks in pairs, forever.
fn failBlink() noreturn {
    ledOn();
    while (true) {
        var k: u32 = 0;
        while (k < 4) : (k += 1) {
            reg(r.GPIO7_DR_TOGGLE).* = 1 << 3;
            delay(2_000_000);
        }
        delay(12_000_000);
    }
}

fn delay(n: u32) void {
    var i: u32 = 0;
    while (i < n) : (i += 1) asm volatile ("nop");
}
