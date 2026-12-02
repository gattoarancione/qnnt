//! Built by `zig build test` for a bare-metal Cortex-M7, never run: the loader's decision and
//! the table logic through a C-shaped flash interface, as a board's stage 1 will call them.
//! Its size is what a never-updated loader costs.

const flash_mod = @import("flash.zig");
const boot = @import("boot.zig");

pub const CFlash = extern struct {
    ctx: ?*anyopaque,
    read: *const fn (?*anyopaque, u32, [*]u8, usize) callconv(.c) c_int,
    erase: *const fn (?*anyopaque, u32) callconv(.c) c_int,
    program: *const fn (?*anyopaque, u32, [*]const u8, usize) callconv(.c) c_int,
};

fn cf(ctx: *anyopaque) *const CFlash {
    return @ptrCast(@alignCast(ctx));
}
fn rd(ctx: *anyopaque, addr: u32, out: []u8) flash_mod.Error!void {
    if (cf(ctx).read(cf(ctx).ctx, addr, out.ptr, out.len) != 0) return error.Fault;
}
fn er(ctx: *anyopaque, addr: u32) flash_mod.Error!void {
    if (cf(ctx).erase(cf(ctx).ctx, addr) != 0) return error.Fault;
}
fn pg(ctx: *anyopaque, addr: u32, bytes: []const u8) flash_mod.Error!void {
    if (cf(ctx).program(cf(ctx).ctx, addr, bytes.ptr, bytes.len) != 0) return error.Fault;
}
const vtable: flash_mod.Flash.VTable = .{ .read = rd, .erase = er, .program = pg };

/// The Teensy layout the plan proposes, as offsets from the start of flash.
const layout: boot.Layout = .{
    .table = .{ .copy0 = 0x10000, .copy1 = 0x11000 },
    .slots = .{ 0x20000, 0x320000 },
    .slot_capacity = 0x300000,
};

export fn qnnt_update_choose(flash: *const CFlash, slot: *u8, entry: *u32) c_int {
    const f: flash_mod.Flash = .{ .ctx = @constCast(flash), .vtable = &vtable };
    const c = boot.choose(f, layout) catch return -1;
    slot.* = c.slot;
    entry.* = c.header.entry;
    return if (c.trial) 1 else 0;
}
