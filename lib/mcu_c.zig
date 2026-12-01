//! The C ABI of the microcontroller core: include/qnnt_mcu.h.
//!
//! One node, built with the default `mcu.Config` -- the limits the header names -- because
//! a C caller cannot instantiate a Zig generic, and a microcontroller runs one node. Every
//! C callback is reached through a Zig trampoline here, so the core itself never sees a C
//! calling convention.

const std = @import("std");
const mcu = @import("mcu.zig");

const config: mcu.Config = .{};
const Node = mcu.Node(config);

comptime {
    // The header's numbers are this build's; keep them from drifting apart.
    std.debug.assert(config.max_publishers == 2);
    std.debug.assert(config.max_subscribers_per_topic == 2);
    std.debug.assert(config.max_subscriptions == 2);
    std.debug.assert(config.max_frame_bytes == 1024);
    std.debug.assert(config.max_topic_len == 64);
}

const ok: c_int = 0;
const bad_argument: c_int = -1;
const no_slot: c_int = -2;
const listen_failed: c_int = -3;
const too_large: c_int = -4;
const would_block: c_int = -5;
const not_ready: c_int = -6;

pub const CTransport = extern struct {
    ctx: ?*anyopaque,
    listen: *const fn (?*anyopaque, u16, *u16) callconv(.c) c_int,
    local_port: *const fn (?*anyopaque, u16) callconv(.c) u16,
    connect: *const fn (?*anyopaque, [*]const u8, usize, u16, *u16) callconv(.c) c_int,
    send: *const fn (?*anyopaque, u16, [*]const u8, usize) callconv(.c) usize,
    close: *const fn (?*anyopaque, u16) callconv(.c) void,
};

pub const COptions = extern struct {
    node_id: [16]u8,
    gateway_host: ?[*:0]const u8,
    gateway_port: u16,
    cluster_key: ?[*]const u8,
    cluster_key_len: usize,
    publisher_port_min: u16,
    publisher_port_max: u16,
    now_us: ?*const fn () callconv(.c) u64,
    random: ?*const fn ([*]u8, usize) callconv(.c) void,
    boot_counter: u32,
    require_gateway_proof: c_int,
    on_event: ?*const fn (?*anyopaque, c_int, [*]const u8, usize) callconv(.c) void,
    event_ctx: ?*anyopaque,
};

pub const CTimeStatus = extern struct {
    synced: c_int,
    error_bound_us: u64,
    last_sample_age_us: u64,
    offset_us: i64,
};

const CMessageFn = *const fn (?*anyopaque, [*]const u8, usize, [*]const u8, usize) callconv(.c) void;

var node: Node = undefined;
var ready = false;
var c_transport: CTransport = undefined;
var c_options: COptions = undefined;
var handlers: [config.max_subscriptions]struct { f: CMessageFn, ctx: ?*anyopaque } = undefined;
var handler_count: usize = 0;

// -- trampolines ------------------------------------------------------------------------

fn tNow() u64 {
    return c_options.now_us.?();
}
fn tRandom(out: []u8) void {
    c_options.random.?(out.ptr, out.len);
}
fn tEvent(_: ?*anyopaque, event: mcu.Event, topic: []const u8) void {
    if (c_options.on_event) |f| f(c_options.event_ctx, @intFromEnum(event), topic.ptr, topic.len);
}
fn tMessage(ctx: ?*anyopaque, topic: []const u8, msg: []const u8) void {
    const i = @intFromPtr(ctx) - 1;
    handlers[i].f(handlers[i].ctx, topic.ptr, topic.len, msg.ptr, msg.len);
}

fn tListen(_: *anyopaque, port: u16) ?mcu.Handle {
    var h: u16 = 0;
    return if (c_transport.listen(c_transport.ctx, port, &h) == 0) h else null;
}
fn tLocalPort(_: *anyopaque, h: mcu.Handle) u16 {
    return c_transport.local_port(c_transport.ctx, h);
}
fn tConnect(_: *anyopaque, host: []const u8, port: u16) ?mcu.Handle {
    var h: u16 = 0;
    return if (c_transport.connect(c_transport.ctx, host.ptr, host.len, port, &h) == 0) h else null;
}
fn tSend(_: *anyopaque, h: mcu.Handle, bytes: []const u8) usize {
    return @min(bytes.len, c_transport.send(c_transport.ctx, h, bytes.ptr, bytes.len));
}
fn tClose(_: *anyopaque, h: mcu.Handle) void {
    c_transport.close(c_transport.ctx, h);
}

const vtable: mcu.Transport.VTable = .{
    .listen = tListen,
    .local_port = tLocalPort,
    .connect = tConnect,
    .send = tSend,
    .close = tClose,
};
var vtable_ctx: u8 = 0;

// -- exports ----------------------------------------------------------------------------

export fn qnnt_mcu_init(options: ?*const COptions, transport: ?*const CTransport) c_int {
    const o = options orelse return bad_argument;
    const t = transport orelse return bad_argument;
    if (o.now_us == null or o.gateway_host == null or o.cluster_key == null) return bad_argument;
    c_options = o.*;
    c_transport = t.*;
    handler_count = 0;
    ready = false;
    node.init(.{
        .node_id = o.node_id,
        .gateway_host = std.mem.span(o.gateway_host.?),
        .gateway_port = if (o.gateway_port == 0) 2223 else o.gateway_port,
        .cluster_key = o.cluster_key.?[0..o.cluster_key_len],
        .publisher_ports = .{ o.publisher_port_min, o.publisher_port_max },
        .now_us = tNow,
        .random = if (o.random != null) tRandom else null,
        .boot_counter = o.boot_counter,
        .require_gateway_proof = o.require_gateway_proof != 0,
        .on_event = tEvent,
    }, .{ .ctx = &vtable_ctx, .vtable = &vtable }) catch return bad_argument;
    ready = true;
    return ok;
}

export fn qnnt_mcu_publisher(topic: ?[*:0]const u8, policy: c_int) c_int {
    if (!ready) return not_ready;
    const t = topic orelse return bad_argument;
    const p: mcu.Policy = switch (policy) {
        0 => .latest,
        1 => .strict,
        else => return bad_argument,
    };
    const h = node.publisher(std.mem.span(t), p) catch |err| return switch (err) {
        error.NoSlot => no_slot,
        error.ListenFailed => listen_failed,
        error.TopicTooLong, error.BadTopic => bad_argument,
    };
    return h;
}

export fn qnnt_mcu_publish(publisher: c_int, message: ?[*]const u8, len: usize) c_int {
    if (!ready) return not_ready;
    if (publisher < 0 or publisher > 255) return bad_argument;
    const bytes: []const u8 = if (len == 0) &.{} else (message orelse return bad_argument)[0..len];
    node.publish(@intCast(publisher), bytes) catch |err| return switch (err) {
        error.TooLarge => too_large,
        error.WouldBlock => would_block,
        error.BadHandle => bad_argument,
    };
    return ok;
}

export fn qnnt_mcu_subscriber_count(publisher: c_int) u32 {
    if (!ready or publisher < 0 or publisher > 255) return 0;
    return node.subscriberCount(@intCast(publisher));
}

export fn qnnt_mcu_subscribe(topic: ?[*:0]const u8, kind: c_int, handler: ?CMessageFn, ctx: ?*anyopaque) c_int {
    if (!ready) return not_ready;
    const t = topic orelse return bad_argument;
    const f = handler orelse return bad_argument;
    const k: mcu.Kind = switch (kind) {
        0 => .text,
        1 => .frames,
        else => return bad_argument,
    };
    if (handler_count == handlers.len) return no_slot;
    handlers[handler_count] = .{ .f = f, .ctx = ctx };
    // The index travels as the context pointer, offset by one so it is never null.
    node.subscribe(std.mem.span(t), k, tMessage, @ptrFromInt(handler_count + 1)) catch |err| return switch (err) {
        error.NoSlot => no_slot,
        error.TopicTooLong, error.BadTopic, error.ListenFailed => bad_argument,
    };
    handler_count += 1;
    return ok;
}

export fn qnnt_mcu_poll() u64 {
    if (!ready) return 0;
    return node.poll();
}

export fn qnnt_mcu_on_accepted(listener: u16, conn: u16) void {
    if (ready) node.onAccepted(listener, conn);
}
export fn qnnt_mcu_on_connected(conn: u16, success: c_int) void {
    if (ready) node.onConnected(conn, success != 0);
}
export fn qnnt_mcu_on_data(conn: u16, bytes: ?[*]const u8, len: usize) void {
    if (!ready or len == 0) return;
    node.onData(conn, (bytes orelse return)[0..len]);
}
export fn qnnt_mcu_on_writable(conn: u16) void {
    if (ready) node.onWritable(conn);
}
export fn qnnt_mcu_on_closed(conn: u16) void {
    if (ready) node.onClosed(conn);
}

export fn qnnt_mcu_bus_now_us() u64 {
    return if (ready) node.busNowUs() else 0;
}

export fn qnnt_mcu_time_status_get(out: ?*CTimeStatus) void {
    const o = out orelse return;
    if (!ready) {
        o.* = .{ .synced = 0, .error_bound_us = std.math.maxInt(u64), .last_sample_age_us = std.math.maxInt(u64), .offset_us = 0 };
        return;
    }
    const s = node.timeStatus();
    o.* = .{
        .synced = @intFromBool(s.synced),
        .error_bound_us = s.error_bound_us,
        .last_sample_age_us = s.last_sample_age_us,
        .offset_us = s.offset_us,
    };
}

export fn qnnt_mcu_gateway_up() c_int {
    return @intFromBool(ready and node.gatewayUp());
}
