//! The RT1062's 10/100 Ethernet MAC (ENET) with the Teensy 4.1's DP83825I PHY over RMII.
//!
//! The same face as the MPS2 board's LAN9118 driver -- `init`, `transmit`, `receive`, `mac`
//! -- so qnnet and the node run on it unchanged.
//!
//! Board facts, the ones the Teensy 4.1's wiring dictates: RMII on pads B1_04..B1_11
//! (mux alternative 3), the 50 MHz reference clock driven out on B1_10 (alternative 6, with
//! input loopback), MDIO/MDC on B1_15/B1_14, the PHY's power on B0_15 and its reset on
//! B0_14 as GPIO7 bits 15 and 14, the PHY at MDIO address 0 with ID 0x2000:0xA14x. These are
//! what QNEthernet's driver relies on; that code is AGPL and none of it is used here.
//!
//! Legacy 8-byte buffer descriptors, byte-swapped to little-endian (ECR.DBSWP). The
//! enhanced descriptors carry IEEE 1588 timestamps; they come once this runs on a board,
//! where their layout can be verified. Buffers and descriptors are in DTCM, uncached.
//!
//! NOT YET RUN ON HARDWARE.

const std = @import("std");
const r = @import("regs.zig");
const reg = r.reg;

const rx_count = 8;
const tx_count = 4;
const buf_size = 1536; // a multiple of 16, as MRBR requires

const Bd = extern struct {
    length: u16,
    flags: u16,
    buffer: u32,
};

const rx_empty: u16 = 1 << 15;
const rx_wrap: u16 = 1 << 13;
const rx_last: u16 = 1 << 11;
const rx_errors: u16 = (1 << 5) | (1 << 4) | (1 << 2) | (1 << 1) | (1 << 0); // LG NO CR OV TR
const tx_ready: u16 = 1 << 15;
const tx_wrap: u16 = 1 << 13;
const tx_last: u16 = 1 << 11;
const tx_crc: u16 = 1 << 10;

var rx_bds: [rx_count]Bd align(64) = undefined;
var tx_bds: [tx_count]Bd align(64) = undefined;
var rx_bufs: [rx_count][buf_size]u8 align(64) = undefined;
var tx_bufs: [tx_count][buf_size]u8 align(64) = undefined;

pub const Error = error{ NoPhy, PllTimeout };

// Pad settings: field values for drive strength, speed, pulls and slew, as the board needs.
const pad_gpio_output: u32 = 0x0038;
const pad_mdio: u32 = 0xF829;
const pad_rmii: u32 = 0xB0E9;
const pad_rmii_clock: u32 = 0x0031;
// Pull-ups and pull-downs that hold the PHY's strap pins while it comes out of reset: the
// DP83825I reads its address and mode from its RX pins then.
const pad_strap_pullup: u32 = 0xF038;
const pad_strap_pulldown: u32 = 0x3038;
const mux_gpio: u32 = 5;
const mux_mdio: u32 = 0;
const mux_rmii: u32 = 3;
const mux_rmii_clock: u32 = 6 | 0x10; // ENET_REF_CLK, with SION so it is also an input

const phy_addr: u32 = 0;
const phy_bmsr: u32 = 0x01;
const phy_idr1: u32 = 0x02;
const phy_idr2: u32 = 0x03;
const phy_rcsr: u32 = 0x17;
const phy_ledcr: u32 = 0x18;

pub const Enet = struct {
    mac: [6]u8 = @splat(0),
    rx_next: usize = 0,
    tx_next: usize = 0,
    rx_errors: u32 = 0,
    tx_full: u32 = 0,
    /// What the PHY's ID registers read during init, for diagnosing a NoPhy.
    phy_id1: u16 = 0,
    phy_id2: u16 = 0,

    /// Clocks, pads, PHY power and reset, then the MAC. Fails when no PHY answers, which
    /// on a Teensy 4.0 or a 4.1 without its PHY populated is the expected outcome.
    pub fn init(self: *Enet, mac: [6]u8, now_us: *const fn () u64) Error!void {
        self.mac = mac;

        // ENET PLL (PLL6) at 50 MHz, the RMII reference.
        reg(r.CCGR1).* |= 3 << 10;
        reg(r.PLL_ENET_SET).* = 1 << 16; // bypass while changing
        reg(r.PLL_ENET_CLR).* = (3 << 14) | (3 << 2) | 3; // bypass source, dividers
        reg(r.PLL_ENET_SET).* = (1 << 21) | (1 << 13) | 1; // 25 MHz ref out, enable, 50 MHz
        reg(r.PLL_ENET_CLR).* = 1 << 12; // power up
        const deadline = now_us() + 100_000;
        while (reg(r.PLL_ENET).* & (1 << 31) == 0) {
            if (now_us() > deadline) return error.PllTimeout;
        }
        reg(r.PLL_ENET_CLR).* = 1 << 16;
        // The MAC drives the reference clock out to the PHY.
        reg(r.GPR1).* = (reg(r.GPR1).* & ~r.GPR1_ENET1_CLK_SEL) | r.GPR1_ENET_IPG_CLK_S_EN | r.GPR1_ENET1_TX_CLK_DIR;

        // Strap pins first, pads only (their mux stays as reset left it): RXD0, CRS_DV and
        // RX_ER low, RXD1 high, held while the PHY powers up and comes out of reset. The
        // RMII function goes onto these pins only afterwards, or the PHY latches whatever
        // the RMII pads' pulls say instead -- another address, another mode.
        r.padMux(r.PAD_B1_04).* = pad_strap_pulldown;
        r.padMux(r.PAD_B1_06).* = pad_strap_pulldown;
        r.padMux(r.PAD_B1_05).* = pad_strap_pullup;
        r.padMux(r.PAD_B1_11).* = pad_strap_pulldown;

        // PHY power and reset lines: off, and reset not asserted, while the rest is set.
        r.padMux(r.PAD_B0_15).* = pad_gpio_output;
        r.padMux(r.PAD_B0_14).* = pad_gpio_output;
        r.padMux(r.MUX_B0_15).* = mux_gpio;
        r.padMux(r.MUX_B0_14).* = mux_gpio;
        reg(r.GPIO7_GDIR).* |= (1 << 15) | (1 << 14);
        reg(r.GPIO7_DR_CLEAR).* = 1 << 15;
        reg(r.GPIO7_DR_SET).* = 1 << 14;

        // MDIO open drain with a pull-up; MDC push-pull.
        r.padMux(r.PAD_B1_15).* = pad_mdio;
        r.padMux(r.PAD_B1_14).* = pad_rmii;
        r.padMux(r.MUX_B1_15).* = mux_mdio;
        r.padMux(r.MUX_B1_14).* = mux_mdio;
        r.padMux(r.SEL_ENET_MDIO).* = 2;
        r.padMux(r.PAD_B1_10).* = pad_rmii_clock;
        r.padMux(r.MUX_B1_10).* = mux_rmii_clock;

        // Reset the MAC (which also clears MSCR), then the MDIO clock, then the PHY:
        // power on, a 25 µs reset pulse, and time to wake.
        reg(r.ENET_ECR).* = 1;
        while (reg(r.ENET_ECR).* & 1 != 0) {}
        reg(r.ENET_MSCR).* = 9 << 1;
        reg(r.GPIO7_DR_SET).* = 1 << 15;
        waitUs(now_us, 50_000);
        reg(r.GPIO7_DR_CLEAR).* = 1 << 14;
        waitUs(now_us, 25);
        reg(r.GPIO7_DR_SET).* = 1 << 14;
        waitUs(now_us, 2_000);
        self.phy_id1 = mdioRead(phy_idr1);
        self.phy_id2 = mdioRead(phy_idr2);
        if (self.phy_id1 != 0x2000 or self.phy_id2 & 0xFFF0 != 0xA140) return error.NoPhy;

        // Now the RMII function onto the data pins.
        inline for (.{ r.PAD_B1_04, r.PAD_B1_05, r.PAD_B1_06, r.PAD_B1_07, r.PAD_B1_08, r.PAD_B1_09, r.PAD_B1_11 }) |p| r.padMux(p).* = pad_rmii;
        inline for (.{ r.MUX_B1_04, r.MUX_B1_05, r.MUX_B1_06, r.MUX_B1_07, r.MUX_B1_08, r.MUX_B1_09, r.MUX_B1_11 }) |m| r.padMux(m).* = mux_rmii;
        r.padMux(r.SEL_ENET_IPG_CLK_RMII).* = 1;
        r.padMux(r.SEL_ENET0_RXDATA).* = 1;
        r.padMux(r.SEL_ENET1_RXDATA).* = 1;
        r.padMux(r.SEL_ENET_RXEN).* = 1;
        r.padMux(r.SEL_ENET_RXERR).* = 1;

        // RMII with the 50 MHz reference, short elastic buffer; link LED active high.
        mdioWrite(phy_rcsr, (1 << 7) | 1);
        mdioWrite(phy_ledcr, (1 << 9) | (1 << 7));

        // Descriptor rings.
        for (&rx_bds, 0..) |*bd, i| {
            bd.* = .{ .length = 0, .flags = rx_empty | (if (i == rx_count - 1) rx_wrap else 0), .buffer = @intFromPtr(&rx_bufs[i]) };
        }
        for (&tx_bds, 0..) |*bd, i| {
            bd.* = .{ .length = 0, .flags = if (i == tx_count - 1) tx_wrap else 0, .buffer = @intFromPtr(&tx_bufs[i]) };
        }
        self.rx_next = 0;
        self.tx_next = 0;

        // The MAC: RMII, full duplex, store and forward, our address, everything else off.
        reg(r.ENET_EIMR).* = 0;
        reg(r.ENET_EIR).* = 0xFFFFFFFF;
        reg(r.ENET_RCR).* = (1518 << 16) | (1 << 8) | (1 << 2) | (1 << 5); // MAX_FL, RMII, MII_MODE, flow control
        reg(r.ENET_TCR).* = 1 << 2; // full duplex
        reg(r.ENET_PALR).* = (@as(u32, mac[0]) << 24) | (@as(u32, mac[1]) << 16) | (@as(u32, mac[2]) << 8) | mac[3];
        reg(r.ENET_PAUR).* = (@as(u32, mac[4]) << 24) | (@as(u32, mac[5]) << 16) | 0x8808;
        reg(r.ENET_IAUR).* = 0;
        reg(r.ENET_IALR).* = 0;
        reg(r.ENET_GAUR).* = 0;
        reg(r.ENET_GALR).* = 0;
        reg(r.ENET_TFWR).* = 1 << 8; // store and forward
        reg(r.ENET_RSFL).* = 0;
        reg(r.ENET_TACC).* = 0;
        reg(r.ENET_RACC).* = 0;
        reg(r.ENET_MRBR).* = buf_size;
        reg(r.ENET_RDSR).* = @intFromPtr(&rx_bds);
        reg(r.ENET_TDSR).* = @intFromPtr(&tx_bds);
        reg(r.ENET_ECR).* = 0x7000_0000 | (1 << 8) | (1 << 1); // reserved ones, DBSWP, ETHEREN
        reg(r.ENET_RDAR).* = 1 << 24;
    }

    /// Whether the PHY reports a link.
    pub fn linkUp(self: *Enet) bool {
        _ = self;
        return mdioRead(phy_bmsr) & (1 << 2) != 0;
    }

    /// Queue one frame (no FCS: the MAC appends it). False when every descriptor is busy.
    pub fn transmit(self: *Enet, frame: []const u8) bool {
        const bd = &tx_bds[self.tx_next];
        if (@atomicLoad(u16, &bd.flags, .acquire) & tx_ready != 0) {
            self.tx_full += 1;
            return false;
        }
        @memcpy(tx_bufs[self.tx_next][0..frame.len], frame);
        bd.length = @intCast(frame.len);
        const wrap = bd.flags & tx_wrap;
        @atomicStore(u16, &bd.flags, tx_ready | tx_last | tx_crc | wrap, .release);
        reg(r.ENET_TDAR).* = 1 << 24;
        self.tx_next = (self.tx_next + 1) % tx_count;
        return true;
    }

    /// Copy the next received frame into `buf`, FCS stripped. Null when none is waiting;
    /// an errored frame comes back empty and is counted.
    pub fn receive(self: *Enet, buf: []u8) ?[]u8 {
        const bd = &rx_bds[self.rx_next];
        const flags = @atomicLoad(u16, &bd.flags, .acquire);
        if (flags & rx_empty != 0) return null;
        const len: usize = bd.length;
        var out: ?[]u8 = buf[0..0];
        if (flags & rx_errors != 0 or flags & rx_last == 0 or len < 4 or len - 4 > buf.len) {
            self.rx_errors += 1;
        } else {
            @memcpy(buf[0 .. len - 4], rx_bufs[self.rx_next][0 .. len - 4]);
            out = buf[0 .. len - 4];
        }
        @atomicStore(u16, &bd.flags, rx_empty | (flags & rx_wrap), .release);
        reg(r.ENET_RDAR).* = 1 << 24;
        self.rx_next = (self.rx_next + 1) % rx_count;
        return out;
    }
};

fn waitUs(now_us: *const fn () u64, us: u64) void {
    const until = now_us() + us;
    while (now_us() < until) {}
}

fn mdioWait() void {
    var spins: u32 = 0;
    while (reg(r.ENET_EIR).* & (1 << 23) == 0 and spins < 1_000_000) : (spins += 1) {}
    reg(r.ENET_EIR).* = 1 << 23;
}

fn mdioRead(regaddr: u32) u16 {
    reg(r.ENET_EIR).* = 1 << 23;
    reg(r.ENET_MMFR).* = (1 << 30) | (2 << 28) | (phy_addr << 23) | (regaddr << 18) | (2 << 16);
    mdioWait();
    return @truncate(reg(r.ENET_MMFR).*);
}

fn mdioWrite(regaddr: u32, data: u16) void {
    reg(r.ENET_EIR).* = 1 << 23;
    reg(r.ENET_MMFR).* = (1 << 30) | (1 << 28) | (phy_addr << 23) | (regaddr << 18) | (2 << 16) | data;
    mdioWait();
}
