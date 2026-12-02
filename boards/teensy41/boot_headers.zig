//! The FlexSPI NOR configuration block the RT1062 boot ROM reads at 0x60000000, shared by a
//! whole flash image (board.zig) and the live-update loader (loader.zig).

/// FlexSPI NOR configuration for the Teensy 4.1's 8 MiB QSPI flash, word for word as
/// PJRC's bootdata.c gives it: quad I/O fast read (0xEB) at 60 MHz.
pub const flexspi_config = blk: {
    var c = [_]u32{0} ** 128;
    c[0] = 0x42464346; // "FCFB"
    c[1] = 0x56010000; // version 1.1.0
    c[3] = 0x00020101; // column address width, data setup/hold, read sample clock source
    c[17] = 0x01060401; // LUT custom sequence, 60 MHz serial clock, quad pads, NOR
    c[20] = 0x00800000; // flash A1 size: 8 MiB
    c[32] = 0x0A1804EB; // LUT[0]: CMD_SDR 0xEB, RADDR_SDR 24 bits on 4 pads
    c[33] = 0x32041EFF; // LUT[1]: MODE8_SDR 0xFF, DUMMY_SDR 4
    c[34] = 0x00002601; // LUT[2]: READ_SDR
    c[112] = 256; // page size
    c[113] = 4096; // sector size
    c[114] = 1; // IP command serial clock
    c[116] = 0x00010000; // block size
    break :blk c;
};

