//! NOR flash as the update code sees it: 4 KiB sectors erased to 0xFF, 256-byte pages
//! programmed by clearing bits. Addresses are offsets from the start of the flash.
//!
//! `Flash` is the interface the loader and the updater use; a board backs it with its
//! real chip (on Teensy, FlexSPI IP commands). `SimFlash` is the test double: it keeps NOR's
//! rules -- programming can only clear bits, an unerased page stays dirty -- and can cut the
//! power after any number of operations, leaving that one half done.

const std = @import("std");

pub const sector_size = 4096;
pub const page_size = 256;

pub const Error = error{ PowerCut, OutOfRange, Fault };

pub const Flash = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (ctx: *anyopaque, addr: u32, out: []u8) Error!void,
        /// Erase the 4 KiB sector containing `addr`.
        erase: *const fn (ctx: *anyopaque, addr: u32) Error!void,
        /// Program up to one page, within one page.
        program: *const fn (ctx: *anyopaque, addr: u32, bytes: []const u8) Error!void,
    };

    pub fn read(f: Flash, addr: u32, out: []u8) Error!void {
        return f.vtable.read(f.ctx, addr, out);
    }
    pub fn erase(f: Flash, addr: u32) Error!void {
        return f.vtable.erase(f.ctx, addr);
    }
    pub fn program(f: Flash, addr: u32, bytes: []const u8) Error!void {
        return f.vtable.program(f.ctx, addr, bytes);
    }

    /// Erase what `len` bytes at `addr` cover and program them, page by page. Synchronous:
    /// for the loader and for tests. The running node programs in the background instead.
    pub fn write(f: Flash, addr: u32, bytes: []const u8) Error!void {
        std.debug.assert(addr % sector_size == 0);
        var s: u32 = 0;
        while (s < bytes.len) : (s += sector_size) try f.erase(addr + s);
        var off: u32 = 0;
        while (off < bytes.len) {
            const n: u32 = @intCast(@min(page_size, bytes.len - off));
            try f.program(addr + off, bytes[off .. off + n]);
            off += n;
        }
    }
};

/// Flash in memory, for tests. Not for firmware: it is sized at compile time.
pub fn SimFlash(comptime size: u32) type {
    return struct {
        const Self = @This();

        mem: [size]u8 = @splat(0xFF),
        /// Operations left before the power goes; null means it never does.
        budget: ?u32 = null,
        ops: u32 = 0,
        prng: std.Random.DefaultPrng = .init(1),

        pub fn flash(self: *Self) Flash {
            return .{ .ctx = self, .vtable = &vtable };
        }

        const vtable: Flash.VTable = .{ .read = read, .erase = erase, .program = program };

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        /// Count an operation; true when this is the one the power dies during.
        fn cut(self: *Self) bool {
            self.ops += 1;
            const b = self.budget orelse return false;
            if (b == 0) return true;
            self.budget = b - 1;
            return false;
        }

        fn read(ctx: *anyopaque, addr: u32, out: []u8) Error!void {
            const self = of(ctx);
            if (@as(u64, addr) + out.len > size) return error.OutOfRange;
            @memcpy(out, self.mem[addr .. addr + out.len]);
        }

        fn erase(ctx: *anyopaque, addr: u32) Error!void {
            const self = of(ctx);
            const start = addr - addr % sector_size;
            if (start + sector_size > size) return error.OutOfRange;
            const sector = self.mem[start .. start + sector_size];
            if (self.cut()) {
                // Interrupted mid-erase: the sector holds neither the old data nor 0xFF.
                const r = self.prng.random();
                for (sector) |*b| {
                    if (r.boolean()) b.* = 0xFF else b.* &= r.int(u8);
                }
                return error.PowerCut;
            }
            @memset(sector, 0xFF);
        }

        fn program(ctx: *anyopaque, addr: u32, bytes: []const u8) Error!void {
            const self = of(ctx);
            if (@as(u64, addr) + bytes.len > size) return error.OutOfRange;
            if (addr / page_size != (addr + @as(u32, @intCast(bytes.len)) - 1) / page_size) return error.Fault;
            var n = bytes.len;
            const interrupted = self.cut();
            if (interrupted) n = self.prng.random().uintLessThan(usize, bytes.len + 1);
            // NOR: programming clears bits and never sets them.
            for (bytes[0..n], 0..) |b, i| self.mem[addr + i] &= b;
            if (interrupted) return error.PowerCut;
        }
    };
}

test "programming clears bits only, and erasing restores them" {
    var sim: SimFlash(2 * sector_size) = .{};
    const f = sim.flash();
    try f.program(0, &.{ 0xF0, 0x0F });
    try f.program(0, &.{ 0x3C, 0xFF });
    var b: [2]u8 = undefined;
    try f.read(0, &b);
    try std.testing.expectEqualSlices(u8, &.{ 0x30, 0x0F }, &b);
    try f.erase(10);
    try f.read(0, &b);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF }, &b);
    try std.testing.expectError(error.Fault, f.program(250, &[_]u8{0} ** 10)); // crosses a page
}

test "the power goes after the budgeted number of operations" {
    var sim: SimFlash(sector_size) = .{ .budget = 2 };
    const f = sim.flash();
    try f.erase(0);
    try f.program(0, "ok");
    try std.testing.expectError(error.PowerCut, f.program(16, "lost"));
}
