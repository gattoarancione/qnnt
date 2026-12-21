//! The shared-memory record ring a local topic moves to once its messages are large:
//! proposals/adaptive-local-transport.md, "The ring". One per topic, written once by the
//! publisher and read in place by every local subscriber on it, so a large message costs
//! one copy however many read it.
//!
//! A segment is a control block, whole pages, then the data: a power of two of bytes
//! holding records back to back. Records are released in the order they were written, by
//! each reader advancing its position, so the ring needs no allocator and no reference
//! counts. A reader maps the data read-only; only the control block, where its position
//! lives, is writable to it.
//!
//! Positions are u32 and wrap: `head -% pos` is how far a reader is behind. That bounds a
//! ring at 2 GiB and keeps the shared layout the same on 32-bit targets, which have no
//! 64-bit atomics to share.
//!
//! This file holds no policy -- when to move a topic, and what to do about a reader that
//! is gone, are lib/qnnt.zig's. It does hold the descriptor passing the move needs.

const std = @import("std");
const builtin = @import("builtin");

const c = std.c;
const posix = std.posix;

/// Rings need memfd (Linux) or shm_open (Darwin), and descriptor passing.
pub const supported = builtin.os.tag == .linux or builtin.os.tag.isDarwin();

pub const magic: u32 = 0x47524E51; // "QNRG"
pub const layout_version: u32 = 1;

/// Readers one ring can hold. Further subscribers stay on their sockets.
pub const max_slots = 60;

/// A record: length u32, flags u32, seq u64, count u32, reserved u32; then the payload,
/// padded to 8 bytes.
pub const record_header = 24;

/// Where a record would not fit before the end of the data: readers go on from offset 0.
pub const wrap_marker: u32 = 0xFFFF_FFFF;

/// The last record of a ring: the topic carries on over each reader's socket.
pub const flag_to_socket: u32 = 2;

pub const min_capacity: u32 = 4 << 20;
pub const max_capacity: u32 = 1 << 31;

/// Slot states. The publisher claims and frees slots; a reader only ever marks its own
/// `left`, so a reader that exits cleanly stops holding the ring at once.
pub const slot_free: u32 = 0;
pub const slot_live: u32 = 1;
pub const slot_left: u32 = 2;

pub const Slot = extern struct {
    pos: u32,
    sleeping: u32,
    state: u32,
    _pad: [52]u8,
};

/// The start of the segment. Every field another process writes has a cache line of its
/// own, so a reader advancing never contends with the publisher's head or another reader.
pub const Control = extern struct {
    magic: u32,
    version: u32,
    capacity: u32,
    _pad0: [52]u8,
    head: u32,
    _pad1: [60]u8,
    publisher_sleeping: u32,
    _pad2: [124]u8,
    slots: [max_slots]Slot,
};

comptime {
    std.debug.assert(@sizeOf(Control) == 4096);
    std.debug.assert(@offsetOf(Control, "head") == 64);
    std.debug.assert(@offsetOf(Control, "publisher_sleeping") == 128);
    std.debug.assert(@offsetOf(Control, "slots") == 256);
}

pub fn recordSpace(len: usize) usize {
    return std.mem.alignForward(usize, record_header + len, 8);
}

/// The ring for a message of `len` bytes: 8 of the largest record, at least `min_capacity`.
/// Null when that would exceed `limit`, or the record would not fit in half of it.
pub fn capacityFor(len: usize, limit: usize) ?u32 {
    const want = std.math.ceilPowerOfTwo(usize, @max(8 * recordSpace(len), min_capacity)) catch return null;
    const cap = @min(want, @min(limit, max_capacity));
    if (cap < min_capacity or !std.math.isPowerOfTwo(cap)) return null;
    if (recordSpace(len) > cap / 2) return null;
    return @intCast(cap);
}

pub fn controlBytes() u32 {
    return @intCast(std.mem.alignForward(usize, @sizeOf(Control), std.heap.pageSize()));
}

fn load(p: *const u32) u32 {
    return @atomicLoad(u32, p, .seq_cst);
}

fn store(p: *u32, v: u32) void {
    @atomicStore(u32, p, v, .seq_cst);
}

// ---------------------------------------------------------------- the segment

var segment_counter: std.atomic.Value(u32) = .init(0);

/// A segment with no name: memfd on Linux, which /dev/shm's size does not bound (64 MB in a
/// container); shm_open on Darwin, unlinked at once, so nothing outlives the last mapping.
fn createSegment(bytes: usize) !c.fd_t {
    const fd: c.fd_t = switch (builtin.os.tag) {
        .linux => c.memfd_create("qnnt-ring", c.MFD.CLOEXEC),
        else => blk: {
            var name_buf: [32]u8 = undefined; // Darwin allows 31
            const name = std.fmt.bufPrintZ(&name_buf, "/qnnt.{d}.{d}", .{
                c.getpid(),
                segment_counter.fetchAdd(1, .monotonic),
            }) catch unreachable;
            const flags: c_int = @bitCast(c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true });
            const fd = c.shm_open(name, flags, @as(c_uint, 0o600));
            if (fd >= 0) {
                _ = c.shm_unlink(name);
                _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            }
            break :blk fd;
        },
    };
    if (fd < 0) return error.SegmentFailed;
    errdefer _ = c.close(fd);
    if (c.ftruncate(fd, @intCast(bytes)) != 0) return error.SegmentFailed;
    return fd;
}

fn segmentSize(fd: c.fd_t) ?u64 {
    if (builtin.os.tag == .linux) {
        // Zig's libc bindings have no fstat on Linux; the end of a memfd is its size.
        const end = c.lseek(fd, 0, c.SEEK.END);
        if (end < 0) return null;
        return @intCast(end);
    }
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return null;
    return std.math.cast(u64, st.size);
}

// ---------------------------------------------------------------- the publisher's side

pub const Writer = struct {
    /// Kept open to hand to subscribers that join while the topic is on this ring.
    fd: c.fd_t,
    map: []align(std.heap.page_size_min) u8,
    ctl: *Control,
    data: [*]u8,
    capacity: u32,
    control_bytes: u32,
    /// The publisher's own copy: it is the only writer.
    head: u32 = 0,
    /// Who holds each slot, by the caller's id for its subscriber; 0 is nobody. The
    /// publisher's record, not the shared one, so a reader cannot claim a slot.
    owners: [max_slots]u64 = @splat(0),

    pub fn create(capacity: u32) !Writer {
        std.debug.assert(std.math.isPowerOfTwo(capacity));
        const control_bytes = controlBytes();
        const total = @as(usize, control_bytes) + capacity;
        const fd = try createSegment(total);
        errdefer _ = c.close(fd);
        const map = posix.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0) catch return error.SegmentFailed;
        const ctl: *Control = @ptrCast(map.ptr);
        ctl.magic = magic;
        ctl.version = layout_version;
        ctl.capacity = capacity;
        return .{
            .fd = fd,
            .map = map,
            .ctl = ctl,
            .data = map.ptr + control_bytes,
            .capacity = capacity,
            .control_bytes = control_bytes,
        };
    }

    pub fn destroy(w: *Writer) void {
        posix.munmap(w.map);
        _ = c.close(w.fd);
        w.* = undefined;
    }

    /// A slot for subscriber `owner`, starting at the current head: it reads what is
    /// written from now on. Null when the ring is full of readers.
    pub fn claim(w: *Writer, owner: u64) ?u16 {
        std.debug.assert(owner != 0);
        for (&w.owners, 0..) |*o, i| {
            if (o.* != 0) continue;
            const slot = &w.ctl.slots[i];
            store(&slot.pos, w.head);
            store(&slot.sleeping, 0);
            store(&slot.state, slot_live);
            o.* = owner;
            return @intCast(i);
        }
        return null;
    }

    /// Stop counting `owner`'s position: it is gone. True if it held a slot here.
    pub fn free(w: *Writer, owner: u64) bool {
        for (&w.owners, 0..) |*o, i| {
            if (o.* != owner) continue;
            store(&w.ctl.slots[i].state, slot_free);
            o.* = 0;
            return true;
        }
        return false;
    }

    pub fn readers(w: *const Writer) usize {
        var n: usize = 0;
        for (w.owners) |o| n += @intFromBool(o != 0);
        return n;
    }

    /// How far the furthest-behind reader is, in bytes. A reader that left holds nothing; a
    /// position that makes no sense counts as a full ring, so a broken reader can stall the
    /// publisher as a stalled one can, but never make it overwrite unread records.
    pub fn used(w: *const Writer) u32 {
        var most: u32 = 0;
        for (w.owners, 0..) |o, i| {
            if (o == 0) continue;
            const slot = &w.ctl.slots[i];
            if (load(&slot.state) == slot_left) continue;
            const behind = w.head -% load(&slot.pos);
            most = @max(most, if (behind > w.capacity or behind % 8 != 0) w.capacity else behind);
        }
        return most;
    }

    /// Bytes a record of `len` takes from here, the gap to the end included if it must wrap.
    pub fn spaceAt(w: *const Writer, len: usize) usize {
        const need = recordSpace(len);
        const off = w.head & (w.capacity - 1);
        const contig = w.capacity - off;
        return if (contig < need) need + contig else need;
    }

    pub fn hasRoom(w: *const Writer, len: usize) bool {
        return w.spaceAt(len) <= w.capacity - w.used();
    }

    /// Write one record of `parts` joined. The caller has seen `hasRoom`.
    pub fn write(w: *Writer, seq: u64, count: u32, flags: u32, parts: []const []const u8) void {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        const need = recordSpace(len);
        var off = w.head & (w.capacity - 1);
        const contig = w.capacity - off;
        if (contig < need) {
            std.mem.writeInt(u32, w.data[off..][0..4], wrap_marker, .little);
            w.head +%= contig;
            off = 0;
        }
        const rec = w.data[off..][0..need];
        std.mem.writeInt(u32, rec[0..4], @intCast(len), .little);
        std.mem.writeInt(u32, rec[4..8], flags, .little);
        std.mem.writeInt(u64, rec[8..16], seq, .little);
        std.mem.writeInt(u32, rec[16..20], count, .little);
        std.mem.writeInt(u32, rec[20..24], 0, .little);
        var at: usize = record_header;
        for (parts) |p| {
            @memcpy(rec[at..][0..p.len], p);
            at += p.len;
        }
        w.head +%= @intCast(need);
        // Sequentially consistent, as are the sleeping flags: a reader that set its flag
        // and then found nothing new is then certain to be seen sleeping here.
        store(&w.ctl.head, w.head);
    }

    /// The reader in `slot` has said it is gone.
    pub fn left(w: *const Writer, slot: usize) bool {
        return w.owners[slot] != 0 and load(&w.ctl.slots[slot].state) == slot_left;
    }

    /// Readers asleep on an empty ring, to be woken through their sockets.
    pub fn sleeping(w: *const Writer, slot: usize) bool {
        return w.owners[slot] != 0 and load(&w.ctl.slots[slot].sleeping) != 0;
    }

    pub fn setPublisherSleeping(w: *Writer, on: bool) void {
        store(&w.ctl.publisher_sleeping, @intFromBool(on));
    }

    /// Every reader has read everything: a retired ring can go.
    pub fn drained(w: *const Writer) bool {
        return w.used() == 0;
    }
};

// ---------------------------------------------------------------- a subscriber's side

pub const Record = struct {
    payload: []const u8,
    seq: u64,
    count: u32,
    flags: u32,
    /// The position just past it, to release it.
    next: u32,
};

pub const Reader = struct {
    ctl_map: []align(std.heap.page_size_min) u8,
    data_map: []align(std.heap.page_size_min) u8,
    ctl: *Control,
    data: [*]const u8,
    capacity: u32,
    slot: *Slot,
    pos: u32,

    /// Map the segment `fd` as offered. Everything the offer says is checked against the
    /// segment itself before it is trusted.
    pub fn map(fd: c.fd_t, capacity: u32, control_bytes: u32, slot: u16) !Reader {
        if (capacity < min_capacity or capacity > max_capacity or !std.math.isPowerOfTwo(capacity)) return error.BadOffer;
        if (control_bytes < @sizeOf(Control) or control_bytes % std.heap.pageSize() != 0) return error.BadOffer;
        if (slot >= max_slots) return error.BadOffer;
        const size = segmentSize(fd) orelse return error.BadOffer;
        if (size < @as(u64, control_bytes) + capacity) return error.BadOffer;

        const ctl_map = posix.mmap(null, control_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0) catch return error.MapFailed;
        errdefer posix.munmap(ctl_map);
        const data_map = posix.mmap(null, capacity, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, control_bytes) catch return error.MapFailed;
        errdefer posix.munmap(data_map);

        const ctl: *Control = @ptrCast(ctl_map.ptr);
        if (ctl.magic != magic or ctl.version != layout_version or ctl.capacity != capacity) return error.BadOffer;
        const s = &ctl.slots[slot];
        const pos = load(&s.pos);
        if (pos % 8 != 0) return error.BadOffer;
        return .{
            .ctl_map = ctl_map,
            .data_map = data_map,
            .ctl = ctl,
            .data = data_map.ptr,
            .capacity = capacity,
            .slot = s,
            .pos = pos,
        };
    }

    /// Say it is gone, so the publisher stops waiting for it, and unmap.
    pub fn unmap(r: *Reader) void {
        store(&r.slot.state, slot_left);
        posix.munmap(r.data_map);
        posix.munmap(r.ctl_map);
        r.* = undefined;
    }

    pub fn head(r: *const Reader) u32 {
        return load(&r.ctl.head);
    }

    /// The record at the reader's position, or null when there is none yet. Wrap markers are
    /// stepped over. Anything that does not fit what was published is `error.Corrupt`.
    pub fn peek(r: *Reader) !?Record {
        while (true) {
            const h = r.head();
            const avail = h -% r.pos;
            if (avail == 0) return null;
            if (avail > r.capacity) return error.Corrupt;
            const off = r.pos & (r.capacity - 1);
            const contig = r.capacity - off;
            const len = std.mem.readInt(u32, r.data[off..][0..4], .little);
            if (len == wrap_marker) {
                if (contig > avail) return error.Corrupt;
                r.pos +%= contig;
                continue;
            }
            if (len > r.capacity) return error.Corrupt;
            const need = recordSpace(len);
            if (need > contig or need > avail) return error.Corrupt;
            const rec = r.data[off..][0..need];
            return .{
                .payload = rec[record_header..][0..len],
                .flags = std.mem.readInt(u32, rec[4..8], .little),
                .seq = std.mem.readInt(u64, rec[8..16], .little),
                .count = std.mem.readInt(u32, rec[16..20], .little),
                .next = r.pos +% @as(u32, @intCast(need)),
            };
        }
    }

    /// Done with everything before `next`. True when the publisher is asleep waiting for
    /// room, and should be woken through the socket.
    pub fn release(r: *Reader, next: u32) bool {
        r.pos = next;
        store(&r.slot.pos, next);
        return load(&r.ctl.publisher_sleeping) != 0;
    }

    /// Announce sleep, then look once more: a record published before the flag was seen is
    /// found here, and one published after it comes with a bell.
    pub fn sleep(r: *Reader) bool {
        store(&r.slot.sleeping, 1);
        if (r.head() != r.pos) {
            store(&r.slot.sleeping, 0);
            return false;
        }
        return true;
    }

    pub fn wake(r: *Reader) void {
        store(&r.slot.sleeping, 0);
    }
};

// ---------------------------------------------------------------- descriptor passing

const cmsg_align: usize = if (builtin.os.tag == .linux) @sizeOf(usize) else 4;

fn cmsgAlign(n: usize) usize {
    return std.mem.alignForward(usize, n, cmsg_align);
}

const cmsg_header = cmsgAlign(@sizeOf(c.cmsghdr));
const max_fds_per_read = 4;
const cmsg_space = cmsg_header + cmsgAlign(max_fds_per_read * @sizeOf(c.fd_t));

extern "c" fn recvmsg(sockfd: c.fd_t, msg: *c.msghdr, flags: c_int) isize;

const nosignal: u32 = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;

/// Send `bytes` with `fd` attached to the first of them, then the rest if the first send
/// took only part. Blocking, like every strict write.
pub fn sendWithFd(sock: c.fd_t, bytes: []const u8, fd: c.fd_t) !void {
    var ctl: [cmsg_header + cmsgAlign(@sizeOf(c.fd_t))]u8 align(8) = @splat(0);
    const h: *c.cmsghdr = @ptrCast(&ctl);
    h.len = @intCast(cmsg_header + @sizeOf(c.fd_t));
    h.level = c.SOL.SOCKET;
    h.type = c.SCM.RIGHTS;
    @memcpy(ctl[cmsg_header..][0..@sizeOf(c.fd_t)], std.mem.asBytes(&fd));
    var iov = [_]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: c.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &ctl,
        .controllen = @intCast(ctl.len),
        .flags = 0,
    };
    var sent: usize = while (true) {
        const rc = c.sendmsg(sock, &msg, nosignal);
        if (rc >= 0) break @intCast(rc);
        if (posix.errno(rc) != .INTR) return error.WriteFailed;
    };
    while (sent < bytes.len) {
        const rc = c.send(sock, bytes[sent..].ptr, bytes.len - sent, nosignal);
        if (rc < 0) {
            if (posix.errno(rc) == .INTR) continue;
            return error.WriteFailed;
        }
        sent += @intCast(rc);
    }
}

/// Descriptors that came with a read, in arrival order. More than it holds are closed.
pub const Fds = struct {
    items: [4]c.fd_t = undefined,
    len: usize = 0,

    fn push(f: *Fds, fd: c.fd_t) void {
        if (f.len == f.items.len) {
            _ = c.close(fd);
            return;
        }
        f.items[f.len] = fd;
        f.len += 1;
    }

    pub fn take(f: *Fds) ?c.fd_t {
        if (f.len == 0) return null;
        const fd = f.items[0];
        std.mem.copyForwards(c.fd_t, f.items[0 .. f.len - 1], f.items[1..f.len]);
        f.len -= 1;
        return fd;
    }

    pub fn closeAll(f: *Fds) void {
        while (f.take()) |fd| _ = c.close(fd);
    }
};

/// One blocking read, keeping any descriptors that arrived with it. 0 at end of stream.
pub fn recvWithFds(sock: c.fd_t, buf: []u8, fds: *Fds) !usize {
    var ctl: [cmsg_space]u8 align(8) = undefined;
    var iov = [_]posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
    var msg: c.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &ctl,
        .controllen = @intCast(ctl.len),
        .flags = 0,
    };
    const flags: c_int = if (builtin.os.tag == .linux) 0x40000000 else 0; // MSG_CMSG_CLOEXEC
    const n: usize = while (true) {
        msg.controllen = @intCast(ctl.len);
        const rc = recvmsg(sock, &msg, flags);
        if (rc >= 0) break @intCast(rc);
        if (posix.errno(rc) != .INTR) return error.ReadFailed;
    };
    var at: usize = 0;
    const end: usize = @intCast(msg.controllen);
    while (at + cmsg_header <= end) {
        const h: *align(1) const c.cmsghdr = @ptrCast(&ctl[at]);
        const len: usize = @intCast(h.len);
        if (len < cmsg_header or at + len > end) break;
        if (h.level == c.SOL.SOCKET and h.type == c.SCM.RIGHTS) {
            var i: usize = cmsg_header;
            while (i + @sizeOf(c.fd_t) <= len) : (i += @sizeOf(c.fd_t)) {
                fds.push(std.mem.readInt(c.fd_t, ctl[at + i ..][0..@sizeOf(c.fd_t)], builtin.cpu.arch.endian()));
            }
        }
        at += cmsgAlign(len);
    }
    // Linux marked them close-on-exec as they arrived; Darwin has no flag for that.
    if (builtin.os.tag != .linux) for (fds.items[0..fds.len]) |fd| {
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    };
    return n;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "capacity: eight of the largest record, a power of two, within the limit" {
    try testing.expectEqual(@as(?u32, 4 << 20), capacityFor(16 * 1024, 64 << 20));
    // Eight 1 MiB records and their headers are just over 8 MiB.
    try testing.expectEqual(@as(?u32, 16 << 20), capacityFor(1 << 20, 64 << 20));
    try testing.expectEqual(@as(?u32, 8 << 20), capacityFor((1 << 20) - 64, 64 << 20));
    try testing.expectEqual(@as(?u32, 64 << 20), capacityFor(8 << 20, 64 << 20)); // 8 MiB frames
    try testing.expectEqual(@as(?u32, 32 << 20), capacityFor(8 << 20, 32 << 20)); // capped: 4 per ring
    try testing.expectEqual(@as(?u32, null), capacityFor(20 << 20, 32 << 20)); // over half
    try testing.expectEqual(@as(?u32, null), capacityFor(1024, 1 << 20)); // limit under the minimum
}

test "records go round the ring in order, wrapping, and the reader holds the writer back" {
    if (!supported) return error.SkipZigTest;
    var w = try Writer.create(min_capacity);
    defer w.destroy();
    const slot = w.claim(7).?;
    var r = try Reader.map(w.fd, w.capacity, w.control_bytes, slot);
    defer r.unmap();

    try testing.expectEqual(@as(?Record, null), try r.peek());
    try testing.expect(r.sleep()); // nothing there: it may sleep
    w.write(1, 1, 0, &.{"x"});
    try testing.expect(w.sleeping(slot)); // and the writer sees it asleep
    r.wake();

    // 600 KiB records: the seventh does not fit before the end and wraps.
    const big = try testing.allocator.alloc(u8, 600 * 1024);
    defer testing.allocator.free(big);
    var seq: u64 = 2;
    var got: u64 = 1;
    const first = (try r.peek()).?;
    try testing.expectEqualStrings("x", first.payload);
    _ = r.release(first.next);
    var wrapped = false;
    while (seq < 40) : (seq += 1) {
        @memset(big, @truncate(seq));
        if (!w.hasRoom(big.len)) {
            // Full: the writer must not go on until the reader takes some.
            try testing.expect(w.used() > w.capacity - w.spaceAt(big.len));
            const rec = (try r.peek()).?;
            try testing.expectEqual(got + 1, rec.seq);
            try testing.expect(std.mem.allEqual(u8, rec.payload, @truncate(rec.seq)));
            _ = r.release(rec.next);
            got += 1;
        }
        try testing.expect(w.hasRoom(big.len));
        const before = w.head;
        w.write(seq, 1, 0, &.{ big[0..100], big[100..] });
        if (w.head -% before > recordSpace(big.len)) wrapped = true;
    }
    try testing.expect(wrapped);
    while (try r.peek()) |rec| {
        try testing.expectEqual(got + 1, rec.seq);
        try testing.expectEqual(big.len, rec.payload.len);
        try testing.expect(std.mem.allEqual(u8, rec.payload, @truncate(rec.seq)));
        _ = r.release(rec.next);
        got += 1;
    }
    try testing.expectEqual(@as(u64, 39), got);
    try testing.expect(w.drained());
}

test "a reader that left, or was freed, no longer holds the ring" {
    if (!supported) return error.SkipZigTest;
    var w = try Writer.create(min_capacity);
    defer w.destroy();
    const a = w.claim(1).?;
    const b = w.claim(2).?;
    try testing.expect(a != b);
    w.write(1, 1, 0, &.{"hello"});
    try testing.expect(!w.drained());

    var ra = try Reader.map(w.fd, w.capacity, w.control_bytes, a);
    ra.unmap(); // left without reading
    try testing.expect(!w.drained()); // b still holds it
    try testing.expect(w.free(2));
    try testing.expect(w.drained());
    try testing.expectEqual(@as(usize, 1), w.readers()); // a's slot is the caller's to free
    try testing.expect(w.free(1));
    try testing.expect(!w.free(1));
}

test "a reader refuses an offer that does not match the segment" {
    if (!supported) return error.SkipZigTest;
    var w = try Writer.create(min_capacity);
    defer w.destroy();
    try testing.expectError(error.BadOffer, Reader.map(w.fd, w.capacity * 2, w.control_bytes, 0)); // larger than the segment
    try testing.expectError(error.BadOffer, Reader.map(w.fd, w.capacity, w.control_bytes, max_slots));
    try testing.expectError(error.BadOffer, Reader.map(w.fd, w.capacity + 8, w.control_bytes, 0));
    try testing.expectError(error.BadOffer, Reader.map(w.fd, w.capacity, 100, 0));
}

test "a corrupt head or record is refused, not followed" {
    if (!supported) return error.SkipZigTest;
    var w = try Writer.create(min_capacity);
    defer w.destroy();
    const slot = w.claim(1).?;
    var r = try Reader.map(w.fd, w.capacity, w.control_bytes, slot);
    defer r.unmap();
    w.write(1, 1, 0, &.{"abc"});
    std.mem.writeInt(u32, w.data[0..4], 1 << 30, .little); // a length past the ring
    try testing.expectError(error.Corrupt, r.peek());
    std.mem.writeInt(u32, w.data[0..4], 3, .little);
    store(&w.ctl.head, w.head +% (w.capacity + 8)); // further ahead than a ring holds
    try testing.expectError(error.Corrupt, r.peek());
}

test "a descriptor passes over a Unix socket with the bytes it was sent with" {
    if (!supported) return error.SkipZigTest;
    var sv: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sv));
    defer for (sv) |fd| {
        _ = c.close(fd);
    };
    var w = try Writer.create(min_capacity);
    defer w.destroy();
    w.write(5, 1, 0, &.{"through the descriptor"});
    const slot = w.claim(3).?;

    try c_write(sv[0], "before");
    try sendWithFd(sv[0], "offer", w.fd);
    var fds: Fds = .{};
    defer fds.closeAll();
    var buf: [64]u8 = undefined;
    var got: usize = 0;
    while (got < "beforeoffer".len) got += try recvWithFds(sv[1], buf[got..], &fds);
    try testing.expectEqualStrings("beforeoffer", buf[0..got]);
    const fd = fds.take().?;
    defer _ = c.close(fd);
    var r = try Reader.map(fd, w.capacity, w.control_bytes, slot);
    defer r.unmap();
    // Claimed after the write: it starts at the head, and sees only what follows.
    try testing.expectEqual(@as(?Record, null), try r.peek());
    w.write(6, 1, 0, &.{"after"});
    try testing.expectEqualStrings("after", (try r.peek()).?.payload);
}

fn c_write(fd: c.fd_t, bytes: []const u8) !void {
    if (c.write(fd, bytes.ptr, bytes.len) != bytes.len) return error.WriteFailed;
}
