//! Board support for PJRC's Teensy 4.1 (NXP i.MX RT1062, Cortex-M7), in Zig, booting
//! straight from the ROM with no Teensyduino core underneath.
//!
//! The same interface as boards/mps2_an386, so the same firmware runs on both: `init`,
//! `nowUs`, `idle`, `uart.print` (here the USB serial port), `eth` (the on-chip Ethernet
//! with its DP83825I PHY), `uniqueId`, `startup`, `panic`.
//!
//! Written against PJRC's Teensy core (teensy4/: bootdata.c, startup.c, clockspeed.c,
//! usb.c, imxrt.h) for the values and sequences, and, for the Ethernet pins and PHY
//! bring-up, the board facts QNEthernet's driver relies on; run on a Teensy 4.1. See
//! boards/teensy41/README.md.
//!
//! Two ways to build a firmware. The default is a whole flash image, booted by the ROM.
//! With `-Dslot`, it is a slot image for the live update: booted by the loader
//! (loader.zig), linked entirely into ITCM and DTCM so it never runs from flash, which is
//! what lets it program flash in the background.

const std = @import("std");
const root = @import("root");
const r = @import("regs.zig");
const reg = r.reg;
pub const usb = @import("usb.zig");
const Enet = @import("enet.zig").Enet;
const board_config = @import("board_config");
pub const slot_mode = board_config.slot;

pub const name = "teensy41";
pub const cpu_hz: u32 = 600_000_000;

// ------------------------------------------------------------------ boot image

extern const _flexram_bank_config: anyopaque;
extern const _estack: anyopaque;
extern const _flashimagelen: anyopaque;
extern var _stext: u32;
extern var _etext: u32;
extern const _stextload: u32;
extern var _sdata: u32;
extern var _edata: u32;
extern const _sdataload: u32;
extern var _sbss: u32;
extern var _ebss: u32;

/// The boot data: where the image starts, how long it is (a linker symbol whose address is
/// the length), no plugin.
const boot_data linksection(".bootdata") = [3]?*const anyopaque{ @ptrFromInt(0x6000_0000), &_flashimagelen, null };

/// Room for a HAB signature, which also marks the end of the image.
const hab_csf linksection(".csf") = @as([768]u32, @splat(0));

/// The image vector table the ROM looks for at 0x60001000.
const ivt linksection(".ivt") = [8]?*const anyopaque{
    @ptrFromInt(0x432000D1), // tag 0xD1, length 0x20, version 0x43
    @ptrCast(&resetHandler),
    null, // reserved
    null, // no DCD
    @ptrFromInt(0x6000_1020), // boot data, immediately after this table
    @ptrFromInt(0x6000_1000), // this table's own address
    @ptrCast(&hab_csf),
    null,
};

/// FlexSPI NOR configuration for the flash, as the ROM reads it (boot_headers.zig).
const flexspi_config linksection(".flashconfig") = @import("boot_headers.zig").flexspi_config;

/// Referenced by the application so these are compiled at all; see boards/mps2_an386.
pub const startup = if (slot_mode) .{ &vector_table, &slotReset } else .{ &ivt, &boot_data, &flexspi_config, &hab_csf, &vector_table, &resetHandler };

// A whole flash image carries the ROM's headers and the copying reset handler; a slot image
// carries neither -- the loader owns the start of flash, and has copied the slot into place.
comptime {
    if (slot_mode) {
        @export(&slotReset, .{ .name = "slotReset" });
    } else {
        @export(&boot_data, .{ .name = "boot_data" });
        @export(&hab_csf, .{ .name = "hab_csf" });
        @export(&ivt, .{ .name = "ivt" });
        @export(&flexspi_config, .{ .name = "flexspi_config" });
        @export(&resetHandler, .{ .name = "resetHandler" });
    }
}

/// A slot image's entry, jumped to by the loader with the code and data already in ITCM and
/// DTCM and FlexRAM split for them: take the stack, clear .bss, go on.
fn slotReset() callconv(.naked) noreturn {
    asm volatile (
        \\ ldr r0, =_estack
        \\ mov sp, r0
        \\ ldr r0, =_sbss
        \\ ldr r2, =_ebss
        \\ movs r3, #0
        \\1:
        \\ cmp r0, r2
        \\ bhs 2f
        \\ str r3, [r0], #4
        \\ b 1b
        \\2:
        \\ dsb
        \\ isb
        \\ ldr r0, =start2
        \\ bx r0
        \\ .ltorg
    );
}

/// Runs from flash: split FlexRAM between ITCM and DTCM, take the stack, copy the code
/// and data into place, clear .bss, and go on in ITCM. Assembly, because until it is done
/// there is no RAM to run anything else in.
fn resetHandler() linksection(".startup") callconv(.naked) noreturn {
    asm volatile (
        \\ ldr r0, =0x400AC044
        \\ ldr r1, =_flexram_bank_config
        \\ str r1, [r0]
        \\ ldr r0, =0x400AC040
        \\ ldr r1, =0x00200007
        \\ str r1, [r0]
        \\ ldr r0, =0x400AC038
        \\ ldr r1, =0x00AA0000
        \\ str r1, [r0]
        \\ ldr r0, =_estack
        \\ mov sp, r0
        \\ dsb
        \\ ldr r0, =_stext
        \\ ldr r1, =_stextload
        \\ ldr r2, =_etext
        \\1:
        \\ cmp r0, r2
        \\ bhs 2f
        \\ ldr r3, [r1], #4
        \\ str r3, [r0], #4
        \\ b 1b
        \\2:
        \\ ldr r0, =_sdata
        \\ ldr r1, =_sdataload
        \\ ldr r2, =_edata
        \\3:
        \\ cmp r0, r2
        \\ bhs 4f
        \\ ldr r3, [r1], #4
        \\ str r3, [r0], #4
        \\ b 3b
        \\4:
        \\ ldr r0, =_sbss
        \\ ldr r2, =_ebss
        \\ movs r3, #0
        \\5:
        \\ cmp r0, r2
        \\ bhs 6f
        \\ str r3, [r0], #4
        \\ b 5b
        \\6:
        \\ dsb
        \\ isb
        \\ ldr r0, =start2
        \\ bx r0
        \\ .ltorg
    );
}

const Handler = *const fn () callconv(.c) void;

fn defaultHandler() callconv(.c) void {
    faultBlink();
}

/// The vector table, in DTCM: an M7 takes it from VTOR, which needs 1 KiB alignment.
export const vector_table align(1024) linksection(".vectors") = blk: {
    var t: [16 + 160]?*const anyopaque = @splat(@ptrCast(&defaultHandler));
    t[0] = &_estack;
    t[1] = if (slot_mode) @ptrCast(&slotReset) else @ptrCast(&resetHandler);
    break :blk t;
};

export fn start2() callconv(.c) noreturn {
    // What the loader chose, read before the caches come on (it wrote with them off).
    if (slot_mode) {
        const h: *const volatile Handoff = @ptrFromInt(handoff_addr);
        booted_from = h.*;
    }
    reg(r.SCB_CPACR).* = 0x00F00000; // the FPU: the build is hard-float
    asm volatile ("dsb\nisb");
    reg(r.SCB_VTOR).* = @intFromPtr(&vector_table);
    reg(r.SCB_SHCSR).* |= (1 << 16) | (1 << 17) | (1 << 18); // MemManage, BusFault, UsageFault

    // Bandgap-based bias currents, and the PLL fractional dividers, as Teensy's startup.
    reg(r.PMU_MISC0_SET).* = 1 << 3;
    reg(r.PFD_528).* = 0x2018101B;
    reg(r.PFD_480).* = 0x13110D0C;
    // PIT and GPT from the 24 MHz oscillator, whatever the CPU runs at.
    reg(r.CSCMR1).* = (reg(r.CSCMR1).* & ~@as(u32, 0x3F)) | (1 << 6);
    // GPIO1-4 through the fast GPIO6-9 ports.
    reg(r.GPR26).* = 0xFFFFFFFF;
    reg(r.GPR27).* = 0xFFFFFFFF;
    reg(r.GPR28).* = 0xFFFFFFFF;
    reg(r.GPR29).* = 0xFFFFFFFF;

    configureCache();
    usbPllStart();
    setArmClock(cpu_hz);
    root.appMain();
}

// ------------------------------------------------------------------ MPU and caches

fn mpuRegion(n: u32, base: u32, rasr: u32) void {
    reg(r.MPU_RBAR).* = base | (1 << 4) | n;
    reg(r.MPU_RASR).* = rasr;
}

const XN: u32 = 1 << 28;
fn ap(n: u32) u32 {
    return n << 24;
}
fn tex(n: u32) u32 {
    return n << 19;
}
const C: u32 = 1 << 17;
const B: u32 = 1 << 16;
fn size(log2: u32) u32 {
    return ((log2 - 1) << 1) | 1;
}
const read_only = ap(7);
const read_write = ap(3);
const no_access = ap(0);
const mem_cache_wt = tex(0) | C;
const mem_cache_wbwa = tex(1) | C | B;
const mem_nocache = tex(1);
const dev_nocache = tex(2);

/// Regions as Teensy's startup sets them: TCMs uncached, OCRAM and flash cached
/// write-back, peripherals as device memory, and traps for NULL and stack overflow.
fn configureCache() void {
    reg(r.MPU_CTRL).* = 0;
    mpuRegion(0, 0x0000_0000, tex(0) | no_access | XN | size(32));
    mpuRegion(1, 0x0000_0000, mem_nocache | read_only | size(19)); // ITCM 512K
    mpuRegion(2, 0x0000_0000, dev_nocache | no_access | size(5)); // NULL trap, 32 B
    mpuRegion(3, 0x0020_0000, mem_cache_wt | read_only | size(17)); // boot ROM 128K
    mpuRegion(4, 0x2000_0000, mem_nocache | read_write | XN | size(19)); // DTCM 512K
    mpuRegion(5, @intFromPtr(&_ebss), tex(0) | no_access | XN | size(5)); // stack floor
    mpuRegion(6, 0x2020_0000, mem_cache_wbwa | read_write | XN | size(20)); // OCRAM 1M
    mpuRegion(7, 0x4000_0000, dev_nocache | read_write | XN | size(26)); // peripherals 64M
    mpuRegion(8, 0x6000_0000, mem_cache_wbwa | read_only | size(24)); // flash 16M
    reg(r.MPU_CTRL).* = 1;
    asm volatile ("dsb\nisb");
    reg(r.ICIALLU).* = 0;
    asm volatile ("dsb\nisb");
    reg(r.SCB_CCR).* |= (1 << 17) | (1 << 16); // I and D caches on
}

// ------------------------------------------------------------------ clocks

const pll_usb1_enable: u32 = 1 << 13;
const pll_usb1_power: u32 = 1 << 12;
const pll_usb1_lock: u32 = 1 << 31;
const pll_usb1_en_usb_clks: u32 = 1 << 6;
const pll_usb1_bypass: u32 = 1 << 16;
const pll_usb1_div_select: u32 = 1 << 1;

/// USB PLL (PLL3) at 480 MHz with its clocks out, step by step, as Teensy's startup.
fn usbPllStart() void {
    while (true) {
        const n = reg(r.PLL_USB1).*;
        if (n & pll_usb1_div_select != 0) {
            reg(r.PLL_USB1_CLR).* = 0xC000;
            reg(r.PLL_USB1_SET).* = pll_usb1_bypass;
            reg(r.PLL_USB1_CLR).* = pll_usb1_power | pll_usb1_div_select | pll_usb1_enable | pll_usb1_en_usb_clks;
            continue;
        }
        if (n & pll_usb1_enable == 0) {
            reg(r.PLL_USB1_SET).* = pll_usb1_enable;
            continue;
        }
        if (n & pll_usb1_power == 0) {
            reg(r.PLL_USB1_SET).* = pll_usb1_power;
            continue;
        }
        if (n & pll_usb1_lock == 0) continue;
        if (n & pll_usb1_bypass != 0) {
            reg(r.PLL_USB1_CLR).* = pll_usb1_bypass;
            continue;
        }
        if (n & pll_usb1_en_usb_clks == 0) {
            reg(r.PLL_USB1_SET).* = pll_usb1_en_usb_clks;
            continue;
        }
        return;
    }
}

/// The ARM core clock, after Teensy's set_arm_clock: raise the core voltage first, park
/// the core on the USB PLL while the ARM PLL is reprogrammed, set the dividers, return.
fn setArmClock(frequency: u32) void {
    var cbcdr = reg(r.CBCDR).*;
    var cbcmr = reg(r.CBCMR).*;
    var dcdc = reg(r.DCDC_REG3).*;
    const millivolts: u32 = if (frequency <= 528_000_000) 1175 else 1250;
    const trg: u32 = (millivolts - 800) / 25;

    reg(r.CCGR6).* |= 3 << 6; // DCDC clock
    if (dcdc & 0x1F < trg) {
        dcdc = (dcdc & ~@as(u32, 0x1F)) | trg;
        reg(r.DCDC_REG3).* = dcdc;
        while (reg(r.DCDC_REG0).* & (1 << 31) == 0) {}
    }

    const periph_clk_sel: u32 = 1 << 25;
    if (cbcdr & periph_clk_sel == 0) {
        // Run from PLL3 / 4 = 120 MHz while the ARM PLL changes.
        cbcdr = (cbcdr & ~@as(u32, 0x7 << 27)) | (3 << 27);
        reg(r.CBCDR).* = cbcdr;
        cbcmr = (cbcmr & ~@as(u32, 0x3 << 12)) | (0 << 12);
        reg(r.CBCMR).* = cbcmr;
        while (reg(r.CDHIPR).* & (1 << 3) != 0) {}
        cbcdr |= periph_clk_sel;
        reg(r.CBCDR).* = cbcdr;
        while (reg(r.CDHIPR).* & (1 << 5) != 0) {}
    }

    var div_arm: u32 = 1;
    var div_ahb: u32 = 1;
    while (frequency * div_arm * div_ahb < 648_000_000) {
        if (div_arm < 8) {
            div_arm += 1;
        } else if (div_ahb < 5) {
            div_ahb += 1;
            div_arm = 1;
        } else break;
    }
    const mult = std.math.clamp((frequency * div_arm * div_ahb + 6_000_000) / 12_000_000, 54, 108);
    const actual = mult * 12_000_000 / div_arm / div_ahb;

    const lock: u32 = 1 << 31;
    const enable: u32 = 1 << 13;
    const powerdown: u32 = 1 << 12;
    reg(r.PLL_ARM).* = powerdown;
    reg(r.PLL_ARM).* = enable | mult;
    while (reg(r.PLL_ARM).* & lock == 0) {}

    reg(r.CACRR).* = div_arm - 1;
    while (reg(r.CDHIPR).* & (1 << 16) != 0) {}
    cbcdr = (cbcdr & ~@as(u32, 0x7 << 10)) | ((div_ahb - 1) << 10);
    reg(r.CBCDR).* = cbcdr;
    while (reg(r.CDHIPR).* & (1 << 1) != 0) {}
    const div_ipg: u32 = @min((actual + 149_999_999) / 150_000_000, 4);
    cbcdr = (cbcdr & ~@as(u32, 0x3 << 8)) | ((div_ipg - 1) << 8);
    reg(r.CBCDR).* = cbcdr;

    // Back onto the ARM PLL.
    reg(r.CBCDR).* = reg(r.CBCDR).* & ~periph_clk_sel;
    while (reg(r.CDHIPR).* & (1 << 5) != 0) {}
}

// ------------------------------------------------------------------ microseconds

var gpt_last: u32 = 0;
var gpt_high: u64 = 0;

fn gptStart() void {
    reg(r.CCGR1).* |= (3 << 20) | (3 << 22); // GPT1 bus and serial clocks
    reg(r.GPT1_CR).* = 0;
    reg(r.GPT1_CR).* = 1 << 15; // software reset
    while (reg(r.GPT1_CR).* & (1 << 15) != 0) {}
    reg(r.GPT1_PR).* = 24 - 1; // 24 MHz peripheral clock / 24 = 1 MHz
    // CLKSRC 1 (peripheral clock), free-running, reset counter on enable, enable.
    reg(r.GPT1_CR).* = (1 << 6) | (1 << 9) | (1 << 1) | (1 << 0);
}

/// Microseconds since `init`: GPT1's 32-bit count at 1 MHz, extended to 64 bits. Needs
/// calling at least every 71 minutes, which any main loop does.
pub fn nowUs() u64 {
    const cnt = reg(r.GPT1_CNT).*;
    if (cnt < gpt_last) gpt_high += 1 << 32;
    gpt_last = cnt;
    return gpt_high | cnt;
}

/// Service the USB serial port, and feed the watchdog the loader starts. Called every loop
/// iteration; the core spins rather than sleeping until an interrupt-driven USB path exists.
pub fn idle() void {
    usb.poll(nowUs());
    feedWatchdog();
}

/// Harmless when the watchdog is off, as it is in a whole flash image.
pub fn feedWatchdog() void {
    r.reg16(r.WDOG1_WSR).* = 0x5555;
    r.reg16(r.WDOG1_WSR).* = 0xAAAA;
}

/// A full system reset: the ROM runs again, and with it the loader.
pub fn reset() noreturn {
    asm volatile ("dsb");
    reg(r.SCB_AIRCR).* = r.AIRCR_SYSRESETREQ;
    while (true) {}
}

// ------------------------------------------------------------------ live update

/// What the loader leaves at the top of OCRAM for the slot it boots. Shared with loader.zig.
pub const Handoff = extern struct {
    magic: u32,
    slot: u32,
    trial: u32,
    rolled_back_from_lo: u32,
    rolled_back_from_hi: u32,

    pub const expected: u32 = 0x444C4E51; // "QNLD"

    pub fn rolledBackFrom(h: Handoff) u64 {
        return (@as(u64, h.rolled_back_from_hi) << 32) | h.rolled_back_from_lo;
    }
};
pub const handoff_addr: usize = 0x2027_FFC0;
var booted_from: Handoff = .{ .magic = 0, .slot = 0, .trial = 0, .rolled_back_from_lo = 0, .rolled_back_from_hi = 0 };

/// The flash and its layout, for a slot firmware's updater; see loader.zig.
pub const update = struct {
    pub const flash = @import("flexspi.zig");
    pub const table_copies = [2]u32{ 0x1_0000, 0x1_1000 };
    pub const slots = [2]u32{ 0x2_0000, 0x32_0000 };
    pub const slot_capacity: u32 = 0x30_0000;

    /// The loader's choice for this boot, or null when not booted by it.
    pub fn booted() ?Handoff {
        if (!slot_mode or booted_from.magic != Handoff.expected) return null;
        return booted_from;
    }
};

// ------------------------------------------------------------------ LED, pin 13

pub const led = struct {
    pub fn init() void {
        r.padMux(r.MUX_B0_03).* = 5; // GPIO2_IO03, reached as GPIO7 bit 3
        r.padMux(r.PAD_B0_03).* = 7 << 3; // drive strength 7
        reg(r.GPIO7_GDIR).* |= 1 << 3;
    }
    pub fn set(on: bool) void {
        if (on) reg(r.GPIO7_DR_SET).* = 1 << 3 else reg(r.GPIO7_DR_CLEAR).* = 1 << 3;
    }
    pub fn toggle() void {
        reg(r.GPIO7_DR_TOGGLE).* = 1 << 3;
    }
};

fn faultBlink() noreturn {
    led.init();
    while (true) {
        led.toggle();
        var i: u32 = 0;
        while (i < 6_000_000) : (i += 1) asm volatile ("nop");
    }
}

// ------------------------------------------------------------------ randomness

/// 64 bits from the TRNG. The sequence QNEthernet's entropy code uses on this chip (a fact
/// about the hardware): reset to defaults in program mode with any error cleared, start
/// the generator, then read ENT15 once to throw away whatever was there -- that is what
/// clears ENT_VAL and starts a fresh generation -- and wait for it. Without that discard
/// the same stale value comes back on every boot.
pub fn random64() u64 {
    reg(r.CCGR6).* |= 3 << 12;
    const mctl = reg(r.TRNG_MCTL);
    const prgm: u32 = 1 << 16;
    const err: u32 = 1 << 12;
    const ent_val: u32 = 1 << 10;
    const rst_def: u32 = 1 << 6;
    mctl.* = prgm | err | rst_def;
    mctl.* = 2; // run; sample mode: von Neumann with the raw checker
    while (true) {
        _ = reg(r.TRNG_ENT0 + 15 * 4).*;
        while (mctl.* & (ent_val | err) == 0) {}
        if (mctl.* & err != 0) {
            mctl.* = err | 2; // clear the error and go again
            continue;
        }
        const hi = reg(r.TRNG_ENT0).*;
        const lo = reg(r.TRNG_ENT0 + 4).*;
        return (@as(u64, hi) << 32) | lo;
    }
}

// ------------------------------------------------------------------ identity

/// The MAC address PJRC programs into the fuses.
pub fn fusedMac() [6]u8 {
    const m1 = reg(r.OCOTP_MAC1).*;
    const m0 = reg(r.OCOTP_MAC0).*;
    return .{ @truncate(m1 >> 8), @truncate(m1), @truncate(m0 >> 24), @truncate(m0 >> 16), @truncate(m0 >> 8), @truncate(m0) };
}

/// A stable 16-byte node id: "teensy41", then the fused MAC.
pub fn uniqueId() [16]u8 {
    var id: [16]u8 = @splat(0);
    @memcpy(id[0..8], "teensy41");
    @memcpy(id[10..16], &fusedMac());
    return id;
}

// ------------------------------------------------------------------ UART: USB serial

pub const uart = struct {
    pub fn writeAll(bytes: []const u8) void {
        usb.write(bytes);
    }
    pub fn print(comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        usb.write(std.fmt.bufPrint(&buf, fmt, args) catch return);
    }
};

// ------------------------------------------------------------------ Ethernet

pub var eth: Enet = .{};
/// Why Ethernet did not come up, if it did not. Recorded rather than fatal, so bring-up can
/// go step by step: the LED and USB serial work whatever the PHY does.
pub var eth_error: ?anyerror = null;

/// Timer, LED, USB serial, Ethernet.
pub fn init() void {
    gptStart();
    led.init();
    led.set(true);
    usb.init(fusedMac());
    eth.init(fusedMac(), nowUs) catch |err| {
        eth_error = err;
    };
}

// ------------------------------------------------------------------ panic

fn panicFn(msg: []const u8, ret_addr: ?usize) noreturn {
    _ = ret_addr;
    uart.writeAll("\r\n*** panic: ");
    uart.writeAll(msg);
    uart.writeAll("\r\n");
    const until = nowUs() + 2_000_000;
    while (nowUs() < until) idle();
    faultBlink();
}

pub const panic = std.debug.FullPanic(panicFn);
