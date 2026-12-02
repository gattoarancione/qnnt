//! The Teensy 4.1's 8 MiB QSPI flash, written through FlexSPI IP commands, for the live
//! update: sector erase (0x20) and quad page program (0x32), each preceded by write enable
//! (0x06), and the status register (0x05) polled for the end. These are the sequences
//! PJRC's teensy4/eeprom.c uses for its EEPROM emulation, on LUT sequence 15, which the
//! boot configuration leaves free.
//!
//! Teensy's code waits for each operation with interrupts off; here an operation is started
//! and `busy` polled, so the main loop goes on during a 30-400 ms erase. That is safe only
//! because nothing runs from flash meanwhile: a slot firmware lives entirely in ITCM and
//! DTCM, and the loader in OCRAM. Reads are memory-mapped at 0x60000000 and valid only while
//! not busy; at the end of each operation the FlexSPI read buffer is reset and the data cache
//! lines of the range invalidated, so a read sees the new contents.
//!
//! Addresses are offsets from the start of the flash. No library calls: the loader runs
//! this code while the flash is busy, and a memcpy could live anywhere.

const r = @import("regs.zig");
const reg = r.reg;

pub const base: u32 = 0x6000_0000;
pub const size: u32 = 8 * 1024 * 1024;
/// The top 256 KiB are Teensy's: EEPROM emulation, and the last 4 KiB the restore program.
pub const usable: u32 = size - 256 * 1024;

const sector: u32 = 4096;
const page: u32 = 256;

var pending: ?struct { start: u32, len: u32 } = null;

fn ipCommand(seq_words: [2]u32, addr: u32, len: u32) void {
    reg(r.FLEXSPI_LUTKEY).* = r.FLEXSPI_LUTKEY_VALUE;
    reg(r.FLEXSPI_LUTCR).* = r.FLEXSPI_LUTCR_UNLOCK;
    reg(r.FLEXSPI_LUT60).* = seq_words[0];
    reg(r.FLEXSPI_LUT60 + 4).* = seq_words[1];
    reg(r.FLEXSPI_LUT60 + 8).* = 0;
    reg(r.FLEXSPI_LUT60 + 12).* = 0;
    reg(r.FLEXSPI_IPCR0).* = addr & 0x00FF_FFFF;
    reg(r.FLEXSPI_IPCR1).* = r.FLEXSPI_IPCR1_ISEQID(15) | (len & 0xFFFF);
    reg(r.FLEXSPI_IPCMD).* = r.FLEXSPI_IPCMD_TRG;
}

fn waitDone() void {
    while (reg(r.FLEXSPI_INTR).* & r.FLEXSPI_INTR_IPCMDDONE == 0) {}
    reg(r.FLEXSPI_INTR).* = r.FLEXSPI_INTR_IPCMDDONE;
}

fn writeEnable() void {
    ipCommand(.{ r.lut(r.LUT_CMD_SDR, 0, 0x06), 0 }, 0, 0);
    waitDone();
}

/// Begin erasing the 4 KiB sector holding `off`.
pub fn startErase(off: u32) error{OutOfRange}!void {
    if (off >= usable) return error.OutOfRange;
    const start = off & ~(sector - 1);
    writeEnable();
    ipCommand(.{ r.lut(r.LUT_CMD_SDR, 0, 0x20) | (r.lut(r.LUT_RADDR_SDR, 0, 24) << 16), 0 }, start, 0);
    waitDone();
    pending = .{ .start = start, .len = sector };
}

/// Begin programming up to one page, within one page.
pub fn startProgram(off: u32, bytes: []const u8) error{ OutOfRange, Fault }!void {
    if (bytes.len == 0) return;
    if (off + bytes.len > usable) return error.OutOfRange;
    if (off / page != (off + @as(u32, @intCast(bytes.len)) - 1) / page) return error.Fault;
    writeEnable();
    reg(r.FLEXSPI_IPTXFCR).* = r.FLEXSPI_IPTXFCR_CLRIPTXF;
    ipCommand(.{
        r.lut(r.LUT_CMD_SDR, 0, 0x32) | (r.lut(r.LUT_RADDR_SDR, 0, 24) << 16),
        r.lut(r.LUT_WRITE_SDR, 2, 1),
    }, off, @intCast(bytes.len));
    // Feed the transmit FIFO eight bytes at a time as it asks, until the command is done.
    var i: usize = 0;
    while (true) {
        const n = reg(r.FLEXSPI_INTR).*;
        if (n & r.FLEXSPI_INTR_IPCMDDONE != 0) break;
        if (n & r.FLEXSPI_INTR_IPTXWE != 0) {
            var w: usize = 0;
            while (w < 2) : (w += 1) {
                var word: u32 = 0xFFFF_FFFF;
                var b: usize = 0;
                while (b < 4) : (b += 1) {
                    if (i < bytes.len) {
                        word &= ~(@as(u32, 0xFF) << @intCast(b * 8));
                        word |= @as(u32, bytes[i]) << @intCast(b * 8);
                        i += 1;
                    }
                }
                reg(r.FLEXSPI_TFDR0 + w * 4).* = word;
            }
            reg(r.FLEXSPI_INTR).* = r.FLEXSPI_INTR_IPTXWE;
        }
    }
    reg(r.FLEXSPI_INTR).* = r.FLEXSPI_INTR_IPCMDDONE | r.FLEXSPI_INTR_IPTXWE;
    pending = .{ .start = off, .len = @intCast(bytes.len) };
}

fn status() u8 {
    reg(r.FLEXSPI_IPRXFCR).* = r.FLEXSPI_IPRXFCR_CLRIPRXF;
    ipCommand(.{ r.lut(r.LUT_CMD_SDR, 0, 0x05) | (r.lut(r.LUT_READ_SDR, 0, 1) << 16), 0 }, 0, 1);
    waitDone();
    return @truncate(reg(r.FLEXSPI_RFDR0).*);
}

/// Whether the operation started last is still running. When it has just finished, the
/// read path is made to see its result.
pub fn busy() bool {
    const p = pending orelse return false;
    if (status() & 1 != 0) return true;
    pending = null;
    // Stale data out of FlexSPI's AHB read buffer, then out of the core's data cache.
    reg(r.FLEXSPI_MCR0).* |= r.FLEXSPI_MCR0_SWRESET;
    while (reg(r.FLEXSPI_MCR0).* & r.FLEXSPI_MCR0_SWRESET != 0) {}
    var a = (base + p.start) & ~@as(u32, 31);
    while (a < base + p.start + p.len) : (a += 32) reg(r.DCIMVAC).* = a;
    asm volatile ("dsb\nisb");
    return false;
}

pub fn read(off: u32, out: []u8) error{OutOfRange}!void {
    if (off + out.len > size) return error.OutOfRange;
    const src: [*]const volatile u8 = @ptrFromInt(base + off);
    for (out, 0..) |*b, i| b.* = src[i];
}

/// Synchronous versions, for the loader and the rare blocking write.
pub fn erase(off: u32) error{OutOfRange}!void {
    try startErase(off);
    while (busy()) {}
}
pub fn program(off: u32, bytes: []const u8) error{ OutOfRange, Fault }!void {
    try startProgram(off, bytes);
    while (busy()) {}
}
