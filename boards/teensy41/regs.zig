//! i.MX RT1062 register addresses and fields used by the Teensy 4.1 board package.
//!
//! Taken from the RT1062 reference manual's register map as PJRC's imxrt.h (Teensy core,
//! teensy4/) encodes it; that header was the source for every number here, so a value can
//! be checked against it by name.

pub fn reg(addr: usize) *volatile u32 {
    return @ptrFromInt(addr);
}

// IOMUXC general purpose registers.
pub const gpr = 0x400AC000;
pub const GPR1 = gpr + 0x004;
pub const GPR14 = gpr + 0x038;
pub const GPR16 = gpr + 0x040;
pub const GPR17 = gpr + 0x044;
pub const GPR26 = gpr + 0x068;
pub const GPR27 = gpr + 0x06C;
pub const GPR28 = gpr + 0x070;
pub const GPR29 = gpr + 0x074;
pub const GPR1_ENET1_CLK_SEL: u32 = 1 << 13;
pub const GPR1_ENET1_TX_CLK_DIR: u32 = 1 << 17;
pub const GPR1_ENET_IPG_CLK_S_EN: u32 = 1 << 23;

// Pads: mux and pad control, and the daisy-chain input selects (IOMUXC + 0x400).
pub const iomuxc = 0x401F8000;
pub fn padMux(off: usize) *volatile u32 {
    return reg(iomuxc + off);
}
pub const MUX_B0_03 = 0x148;
pub const PAD_B0_03 = 0x338;
pub const MUX_B0_14 = 0x174;
pub const PAD_B0_14 = 0x364;
pub const MUX_B0_15 = 0x178;
pub const PAD_B0_15 = 0x368;
pub const MUX_B1_04 = 0x18C;
pub const PAD_B1_04 = 0x37C;
pub const MUX_B1_05 = 0x190;
pub const PAD_B1_05 = 0x380;
pub const MUX_B1_06 = 0x194;
pub const PAD_B1_06 = 0x384;
pub const MUX_B1_07 = 0x198;
pub const PAD_B1_07 = 0x388;
pub const MUX_B1_08 = 0x19C;
pub const PAD_B1_08 = 0x38C;
pub const MUX_B1_09 = 0x1A0;
pub const PAD_B1_09 = 0x390;
pub const MUX_B1_10 = 0x1A4;
pub const PAD_B1_10 = 0x394;
pub const MUX_B1_11 = 0x1A8;
pub const PAD_B1_11 = 0x398;
pub const MUX_B1_14 = 0x1B4;
pub const PAD_B1_14 = 0x3A4;
pub const MUX_B1_15 = 0x1B8;
pub const PAD_B1_15 = 0x3A8;
pub const SEL_ENET_IPG_CLK_RMII = 0x400 + 0x02C;
pub const SEL_ENET_MDIO = 0x400 + 0x030;
pub const SEL_ENET0_RXDATA = 0x400 + 0x034;
pub const SEL_ENET1_RXDATA = 0x400 + 0x038;
pub const SEL_ENET_RXEN = 0x400 + 0x03C;
pub const SEL_ENET_RXERR = 0x400 + 0x040;

// Clock control.
pub const ccm = 0x400FC000;
pub const CACRR = ccm + 0x010;
pub const CBCDR = ccm + 0x014;
pub const CBCMR = ccm + 0x018;
pub const CSCMR1 = ccm + 0x01C;
pub const CDHIPR = ccm + 0x048;
pub const CCGR0 = ccm + 0x068;
pub const CCGR1 = ccm + 0x06C;
pub const CCGR6 = ccm + 0x080;

pub const ccm_analog = 0x400D8000;
pub const PLL_ARM = ccm_analog + 0x000;
pub const PLL_USB1 = ccm_analog + 0x010;
pub const PLL_USB1_SET = ccm_analog + 0x014;
pub const PLL_USB1_CLR = ccm_analog + 0x018;
pub const PLL_ENET = ccm_analog + 0x0E0;
pub const PLL_ENET_SET = ccm_analog + 0x0E4;
pub const PLL_ENET_CLR = ccm_analog + 0x0E8;
pub const PFD_480 = ccm_analog + 0x0F0;
pub const PFD_528 = ccm_analog + 0x100;
pub const PMU_REG_3P0 = ccm_analog + 0x120;
pub const PMU_MISC0_SET = ccm_analog + 0x154;

pub const DCDC_REG0 = 0x40080000;
pub const DCDC_REG3 = 0x4008000C;

// Cortex-M7 system control.
pub const SCB_VTOR = 0xE000ED08;
pub const SCB_CCR = 0xE000ED14;
pub const SCB_SHCSR = 0xE000ED24;
pub const SCB_CPACR = 0xE000ED88;
pub const MPU_CTRL = 0xE000ED94;
pub const MPU_RBAR = 0xE000ED9C;
pub const MPU_RASR = 0xE000EDA0;
pub const ICIALLU = 0xE000EF50;

// GPT1, the microsecond clock.
pub const gpt1 = 0x401EC000;
pub const GPT1_CR = gpt1 + 0x000;
pub const GPT1_PR = gpt1 + 0x004;
pub const GPT1_CNT = gpt1 + 0x024;

// GPIO7: GPIO2 through the fast bus, once GPR27 routes it there.
pub const gpio7 = 0x42004000;
pub const GPIO7_DR = gpio7 + 0x00;
pub const GPIO7_GDIR = gpio7 + 0x04;
pub const GPIO7_DR_SET = gpio7 + 0x84;
pub const GPIO7_DR_CLEAR = gpio7 + 0x88;
pub const GPIO7_DR_TOGGLE = gpio7 + 0x8C;

// Fuses: the MAC address PJRC programs, also the source of the USB serial number.
pub const OCOTP_MAC0 = 0x401F4400 + 0x220;
pub const OCOTP_MAC1 = 0x401F4400 + 0x230;

// TRNG.
pub const trng = 0x400CC000;
pub const TRNG_MCTL = trng + 0x000;
pub const TRNG_ENT0 = trng + 0x040;

// USB1 (device controller) and its PHY.
pub const usb1 = 0x402E0000;
pub const USB_USBCMD = usb1 + 0x140;
pub const USB_USBSTS = usb1 + 0x144;
pub const USB_USBINTR = usb1 + 0x148;
pub const USB_DEVICEADDR = usb1 + 0x154;
pub const USB_ENDPOINTLISTADDR = usb1 + 0x158;
pub const USB_BURSTSIZE = usb1 + 0x160;
pub const USB_PORTSC1 = usb1 + 0x184;
pub const USB_USBMODE = usb1 + 0x1A8;
pub const USB_ENDPTSETUPSTAT = usb1 + 0x1AC;
pub const USB_ENDPTPRIME = usb1 + 0x1B0;
pub const USB_ENDPTFLUSH = usb1 + 0x1B4;
pub const USB_ENDPTCOMPLETE = usb1 + 0x1BC;
pub const USB_ENDPTCTRL0 = usb1 + 0x1C0;
pub const usbphy1 = 0x400D9000;
pub const USBPHY_PWD = usbphy1 + 0x000;
pub const USBPHY_CTRL_SET = usbphy1 + 0x034;
pub const USBPHY_CTRL_CLR = usbphy1 + 0x038;

// ENET, and its IEEE 1588 timer block at +0x400.
pub const enet = 0x402D8000;
pub const ENET_EIR = enet + 0x004;
pub const ENET_EIMR = enet + 0x008;
pub const ENET_RDAR = enet + 0x010;
pub const ENET_TDAR = enet + 0x014;
pub const ENET_ECR = enet + 0x024;
pub const ENET_MMFR = enet + 0x040;
pub const ENET_MSCR = enet + 0x044;
pub const ENET_RCR = enet + 0x084;
pub const ENET_TCR = enet + 0x0C4;
pub const ENET_PALR = enet + 0x0E4;
pub const ENET_PAUR = enet + 0x0E8;
pub const ENET_IAUR = enet + 0x118;
pub const ENET_IALR = enet + 0x11C;
pub const ENET_GAUR = enet + 0x120;
pub const ENET_GALR = enet + 0x124;
pub const ENET_TFWR = enet + 0x144;
pub const ENET_RDSR = enet + 0x180;
pub const ENET_TDSR = enet + 0x184;
pub const ENET_MRBR = enet + 0x188;
pub const ENET_RSFL = enet + 0x190;
pub const ENET_TACC = enet + 0x1C0;
pub const ENET_RACC = enet + 0x1C4;

// Live update: system reset, data cache maintenance, the watchdog, and FlexSPI IP commands.
pub const SCB_AIRCR = 0xE000ED0C;
pub const AIRCR_SYSRESETREQ: u32 = 0x05FA0004;
pub const DCIMVAC = 0xE000EF5C; // invalidate one data cache line by address
pub const CCGR3 = ccm + 0x074;

pub fn reg16(addr: usize) *volatile u16 {
    return @ptrFromInt(addr);
}
pub const wdog1 = 0x400B8000;
pub const WDOG1_WCR = wdog1 + 0x0; // 16-bit
pub const WDOG1_WSR = wdog1 + 0x2;
pub const WDOG1_WRSR = wdog1 + 0x4;
pub const WDOG1_WMCR = wdog1 + 0x8;
pub const WDOG_WCR_WDBG: u16 = 1 << 1; // suspended while the debugger (the bootloader) halts the core
pub const WDOG_WCR_WDE: u16 = 1 << 2;
pub const WDOG_WCR_SRS: u16 = 1 << 4; // 1: no software reset
pub const WDOG_WCR_WDA: u16 = 1 << 5; // 1: no WDOG_B assertion
pub fn WDOG_WCR_WT(half_seconds: u16) u16 {
    return (half_seconds - 1) << 8;
}

pub const flexspi = 0x402A8000;
pub const FLEXSPI_MCR0 = flexspi + 0x000;
pub const FLEXSPI_INTR = flexspi + 0x014;
pub const FLEXSPI_LUTKEY = flexspi + 0x018;
pub const FLEXSPI_LUTCR = flexspi + 0x01C;
pub const FLEXSPI_IPCR0 = flexspi + 0x0A0;
pub const FLEXSPI_IPCR1 = flexspi + 0x0A4;
pub const FLEXSPI_IPCMD = flexspi + 0x0B0;
pub const FLEXSPI_IPRXFCR = flexspi + 0x0B8;
pub const FLEXSPI_IPTXFCR = flexspi + 0x0BC;
pub const FLEXSPI_RFDR0 = flexspi + 0x100;
pub const FLEXSPI_TFDR0 = flexspi + 0x180;
pub const FLEXSPI_LUT60 = flexspi + 0x2F0;
pub const FLEXSPI_MCR0_SWRESET: u32 = 1 << 0;
pub const FLEXSPI_INTR_IPCMDDONE: u32 = 1 << 0;
pub const FLEXSPI_INTR_IPTXWE: u32 = 1 << 6;
pub const FLEXSPI_LUTKEY_VALUE: u32 = 0x5AF05AF0;
pub const FLEXSPI_LUTCR_UNLOCK: u32 = 1 << 1;
pub fn FLEXSPI_IPCR1_ISEQID(n: u32) u32 {
    return (n & 0xF) << 16;
}
pub const FLEXSPI_IPCMD_TRG: u32 = 1 << 0;
pub const FLEXSPI_IPRXFCR_CLRIPRXF: u32 = 1 << 0;
pub const FLEXSPI_IPTXFCR_CLRIPTXF: u32 = 1 << 0;
/// One LUT instruction: opcode, pad count (0: one pad, 2: four), operand.
pub fn lut(opcode: u32, pads: u32, operand: u32) u32 {
    return ((opcode & 0x3F) << 10) | ((pads & 3) << 8) | (operand & 0xFF);
}
pub const LUT_CMD_SDR = 0x01;
pub const LUT_RADDR_SDR = 0x02;
pub const LUT_WRITE_SDR = 0x08;
pub const LUT_READ_SDR = 0x09;
