//! Live update for the microcontroller node: signed slot images, an A/B slot table that
//! survives a power cut at any point, and the loader's choice of what to boot, with
//! trial boots and automatic rollback. See proposals/mcu-main-loop.md, "Live update on the
//! Teensy". Pure logic over a `Flash` interface; boards provide the flash.

pub const flash = @import("flash.zig");
pub const image = @import("image.zig");
pub const table = @import("table.zig");
pub const boot = @import("boot.zig");
pub const updater = @import("updater.zig");

pub const Flash = flash.Flash;
pub const Header = image.Header;
pub const Layout = boot.Layout;
pub const AsyncFlash = flash.AsyncFlash;
pub const Updater = updater.Updater;

test {
    _ = flash;
    _ = image;
    _ = table;
    _ = boot;
    _ = @import("boot.test.zig");
    _ = updater;
    _ = @import("updater.test.zig");
}
