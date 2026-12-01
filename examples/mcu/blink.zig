//! Bring-up step one on a new board: the LED. On Teensy 4.1 a steady 1 Hz blink means the
//! boot header was accepted, FlexRAM, caches and the 600 MHz clock came up, and the
//! microsecond timer counts at the right rate. A fast flicker instead is the fault handler.
//!
//!     zig build firmware -Dboard=teensy41 -Dapp=blink
//!     teensy_loader_cli --mcu=TEENSY41 -w -v zig-out/firmware/teensy41-blink.hex

const board = @import("board");

pub const panic = board.panic;
comptime {
    _ = board.startup;
}

pub fn appMain() noreturn {
    board.init();
    var next: u64 = 0;
    while (true) {
        const now = board.nowUs();
        if (now >= next) {
            next = now + 500_000;
            board.led.toggle();
            board.uart.print("blink at {d} ms\r\n", .{now / 1000});
        }
        board.idle();
    }
}
