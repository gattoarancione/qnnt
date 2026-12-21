//! A file as NOR flash, for running the live update on a host: the POSIX port's stand-in
//! for a board's chip. It keeps NOR's rules -- an erase sets a 4 KiB sector to 0xFF, a
//! program only clears bits within one page -- and each operation stays busy for a few
//! polls, as a real chip's does, so the background programming path is the one exercised.
//! The file persists, so a "reboot" is a process (or a test) opening it again.

const std = @import("std");
const flash_mod = @import("../update/flash.zig");
const Error = flash_mod.Error;
const S = flash_mod.sector_size;
const P = flash_mod.page_size;

pub const FileFlash = struct {
    fd: std.c.fd_t,
    size: u32,
    latency_polls: u32 = 2,
    busy_polls: u32 = 0,

    /// Open `path`, creating it erased at `size` bytes if it is missing or shorter.
    pub fn open(path: [*:0]const u8, size: u32) error{ Open, Io }!FileFlash {
        const fd = std.c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(std.c.mode_t, 0o644));
        if (fd < 0) return error.Open;
        const self: FileFlash = .{ .fd = fd, .size = size };
        // lseek, not fstat: Zig's libc bindings have no fstat on Linux.
        const end = std.c.lseek(fd, 0, std.c.SEEK.END);
        if (end < 0) return error.Io;
        var at: u32 = @intCast(@min(@as(u64, @intCast(end)), size) / S * S);
        const ff: [S]u8 = @splat(0xFF);
        while (at < size) : (at += S) {
            if (std.c.pwrite(fd, &ff, S, @intCast(at)) != S) return error.Io;
        }
        return self;
    }

    pub fn close(self: *FileFlash) void {
        _ = std.c.close(self.fd);
    }

    pub fn flash(self: *FileFlash) flash_mod.Flash {
        return .{ .ctx = self, .vtable = &sync_vtable };
    }
    pub fn asyncFlash(self: *FileFlash) flash_mod.AsyncFlash {
        return .{ .ctx = self, .vtable = &async_vtable };
    }

    const sync_vtable: flash_mod.Flash.VTable = .{ .read = read, .erase = erase, .program = program };
    const async_vtable: flash_mod.AsyncFlash.VTable = .{ .read = read, .start_erase = startErase, .start_program = startProgram, .busy = busy };

    fn of(ctx: *anyopaque) *FileFlash {
        return @ptrCast(@alignCast(ctx));
    }

    fn pread(self: *FileFlash, addr: u32, out: []u8) Error!void {
        if (@as(u64, addr) + out.len > self.size) return error.OutOfRange;
        if (std.c.pread(self.fd, out.ptr, out.len, @intCast(addr)) != @as(isize, @intCast(out.len))) return error.Fault;
    }
    fn pwrite(self: *FileFlash, addr: u32, bytes: []const u8) Error!void {
        if (std.c.pwrite(self.fd, bytes.ptr, bytes.len, @intCast(addr)) != @as(isize, @intCast(bytes.len))) return error.Fault;
    }

    fn read(ctx: *anyopaque, addr: u32, out: []u8) Error!void {
        return of(ctx).pread(addr, out);
    }
    fn erase(ctx: *anyopaque, addr: u32) Error!void {
        const self = of(ctx);
        const start = addr / S * S;
        if (start + S > self.size) return error.OutOfRange;
        const ff: [S]u8 = @splat(0xFF);
        return self.pwrite(start, &ff);
    }
    fn program(ctx: *anyopaque, addr: u32, bytes: []const u8) Error!void {
        const self = of(ctx);
        if (bytes.len == 0) return;
        if (addr / P != (addr + @as(u32, @intCast(bytes.len)) - 1) / P) return error.Fault;
        var cur: [P]u8 = undefined;
        try self.pread(addr, cur[0..bytes.len]);
        for (cur[0..bytes.len], bytes) |*c, b| c.* &= b;
        return self.pwrite(addr, cur[0..bytes.len]);
    }
    fn startErase(ctx: *anyopaque, addr: u32) Error!void {
        of(ctx).busy_polls = of(ctx).latency_polls;
        return erase(ctx, addr);
    }
    fn startProgram(ctx: *anyopaque, addr: u32, bytes: []const u8) Error!void {
        of(ctx).busy_polls = of(ctx).latency_polls;
        return program(ctx, addr, bytes);
    }
    fn busy(ctx: *anyopaque) bool {
        const self = of(ctx);
        if (self.busy_polls == 0) return false;
        self.busy_polls -= 1;
        return true;
    }
};
