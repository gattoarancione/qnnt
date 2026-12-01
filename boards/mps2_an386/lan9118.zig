//! SMSC LAN9118 (LAN9220-compatible) Ethernet controller, as on the MPS2 boards and in
//! QEMU's model of them. Programmed I/O through FIFOs, no DMA, which makes it the simplest
//! real Ethernet device to drive -- the right place to bring qnnet up.
//!
//! Register map and sequences after the LAN9118 datasheet (SMSC DS00002266) and the
//! layout QEMU's hw/net/lan9118.c implements.

const std = @import("std");

const Reg = enum(u32) {
    rx_data = 0x00,
    tx_data = 0x20,
    rx_status = 0x40,
    tx_status = 0x48,
    id_rev = 0x50,
    irq_cfg = 0x54,
    int_sts = 0x58,
    int_en = 0x5c,
    byte_test = 0x64,
    rx_cfg = 0x6c,
    tx_cfg = 0x70,
    hw_cfg = 0x74,
    rx_fifo_inf = 0x7c,
    tx_fifo_inf = 0x80,
    mac_csr_cmd = 0xa4,
    mac_csr_data = 0xa8,
};

/// Registers behind MAC_CSR_CMD/DATA.
const MacReg = enum(u8) { mac_cr = 1, addrh = 2, addrl = 3 };

const mac_cr_rxen: u32 = 1 << 2;
const mac_cr_txen: u32 = 1 << 3;
const mac_cr_fdpx: u32 = 1 << 20;
const tx_cfg_tx_on: u32 = 1 << 1;
const hw_cfg_srst: u32 = 1 << 0;
const csr_busy: u32 = 1 << 31;
const csr_read: u32 = 1 << 30;

pub const Error = error{ NotFound, ResetTimeout };

pub const Lan9118 = struct {
    base: usize,
    mac: [6]u8 = undefined,
    rx_errors: u32 = 0,
    tx_full: u32 = 0,

    fn reg(self: *const Lan9118, r: Reg) *volatile u32 {
        return @ptrFromInt(self.base + @intFromEnum(r));
    }

    fn read(self: *const Lan9118, r: Reg) u32 {
        return self.reg(r).*;
    }

    fn write(self: *const Lan9118, r: Reg, v: u32) void {
        self.reg(r).* = v;
    }

    fn macRead(self: *const Lan9118, r: MacReg) u32 {
        self.write(.mac_csr_cmd, csr_busy | csr_read | @intFromEnum(r));
        while (self.read(.mac_csr_cmd) & csr_busy != 0) {}
        return self.read(.mac_csr_data);
    }

    fn macWrite(self: *const Lan9118, r: MacReg, v: u32) void {
        self.write(.mac_csr_data, v);
        self.write(.mac_csr_cmd, csr_busy | @intFromEnum(r));
        while (self.read(.mac_csr_cmd) & csr_busy != 0) {}
    }

    /// Reset the chip, take the MAC address it was given (QEMU's `-nic ...,mac=`), and turn
    /// the transmitter and receiver on.
    pub fn init(self: *Lan9118) Error!void {
        // The byte-order test register reads this exact pattern on a working bus.
        if (self.read(.byte_test) != 0x87654321) return error.NotFound;

        self.write(.hw_cfg, hw_cfg_srst);
        var spins: u32 = 0;
        while (self.read(.hw_cfg) & hw_cfg_srst != 0) : (spins += 1) {
            if (spins > 1_000_000) return error.ResetTimeout;
        }

        const lo = self.macRead(.addrl);
        const hi = self.macRead(.addrh);
        self.mac = .{
            @truncate(lo),       @truncate(lo >> 8), @truncate(lo >> 16), @truncate(lo >> 24),
            @truncate(hi),       @truncate(hi >> 8),
        };

        self.write(.tx_cfg, tx_cfg_tx_on);
        self.macWrite(.mac_cr, mac_cr_txen | mac_cr_rxen | mac_cr_fdpx);
    }

    /// Queue one frame (no FCS: the chip appends it). False when the TX FIFO lacks room.
    pub fn transmit(self: *Lan9118, frame: []const u8) bool {
        const words = (frame.len + 3) / 4;
        // TX_FIFO_INF[15:0]: free bytes in the data FIFO; the two command words count too.
        if (self.read(.tx_fifo_inf) & 0xffff < words * 4 + 8) {
            self.tx_full += 1;
            return false;
        }
        const len: u32 = @intCast(frame.len);
        // Command A: first and last segment, buffer size. Command B: tag and packet length.
        self.write(.tx_data, (1 << 13) | (1 << 12) | len);
        self.write(.tx_data, (len << 16) | len);
        var i: usize = 0;
        while (i < frame.len) : (i += 4) {
            var w: [4]u8 = @splat(0);
            const n = @min(4, frame.len - i);
            @memcpy(w[0..n], frame[i .. i + n]);
            self.write(.tx_data, std.mem.readInt(u32, &w, .little));
        }
        // Drain the transmit status FIFO so it never fills; the status itself is not used.
        while (self.read(.tx_fifo_inf) >> 16 & 0xff != 0) _ = self.read(.tx_status);
        return true;
    }

    /// Copy the next received frame into `buf`, FCS stripped. Null when none is waiting.
    pub fn receive(self: *Lan9118, buf: []u8) ?[]u8 {
        // RX_FIFO_INF[23:16]: status words waiting, one per frame.
        if (self.read(.rx_fifo_inf) >> 16 & 0xff == 0) return null;
        const status = self.read(.rx_status);
        const len: usize = (status >> 16) & 0x3fff; // includes the 4-byte FCS
        const words = (len + 3) / 4;
        const errored = status & (1 << 15) != 0 or len < 4 or len - 4 > buf.len;
        var i: usize = 0;
        while (i < words) : (i += 1) {
            const w = self.read(.rx_data);
            if (errored) continue;
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, w, .little);
            const at = i * 4;
            const n = @min(4, (len - 4) -| at);
            @memcpy(buf[at .. at + n], bytes[0..n]);
        }
        if (errored) {
            self.rx_errors += 1;
            return buf[0..0];
        }
        return buf[0 .. len - 4];
    }
};
