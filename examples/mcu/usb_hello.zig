//! Bring-up step two: the USB serial port. The board enumerates as a CDC serial device
//! ("qnnt Teensy 4.1"), prints its fused MAC address, node id and a TRNG sample, then
//! echoes what it is sent. Open it with any terminal; setting 134 baud reboots it into the
//! Teensy bootloader, so `teensy_loader_cli -s` flashes it without a button press.
//!
//!     zig build firmware -Dboard=teensy41 -Dapp=usb_hello
//!     teensy_loader_cli --mcu=TEENSY41 -w -v zig-out/firmware/teensy41-usb_hello.hex
//!     screen /dev/cu.usbmodem* 115200

const board = @import("board");

pub const panic = board.panic;
comptime {
    _ = board.startup;
}

pub fn appMain() noreturn {
    board.init();
    var said_hello = false;
    var buf: [64]u8 = undefined;
    while (true) {
        board.idle();
        if (board.usb.ready() and !said_hello) {
            said_hello = true;
            const m = board.fusedMac();
            board.uart.print("qnnt on {s}: mac {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, trng {x:0>16}\r\n", .{
                board.name, m[0], m[1], m[2], m[3], m[4], m[5], board.random64(),
            });
            if (board.eth_error) |err| {
                board.uart.print("ethernet: {s} (PHY id {x:0>4}:{x:0>4})\r\n", .{ @errorName(err), board.eth.phy_id1, board.eth.phy_id2 });
            } else {
                board.uart.print("ethernet: PHY found, link {s}\r\n", .{if (board.eth.linkUp()) "up" else "down"});
            }
        }
        const n = board.usb.read(&buf);
        if (n > 0) board.uart.writeAll(buf[0..n]);
    }
}
