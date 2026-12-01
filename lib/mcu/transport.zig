//! What the microcontroller core needs from a network stack, and nothing more.
//!
//! Calls go one way and events the other. The core calls these functions; each returns at
//! once and never blocks. The port reports what happened afterwards by calling the node's
//! `on*` methods -- `onAccepted`, `onConnected`, `onData`, `onWritable`, `onClosed` --
//! from the application's main loop. Nothing here is called from an interrupt.
//!
//! The same interface fits lwIP's raw API, a non-blocking BSD socket layer (the POSIX port
//! the host tests use), and qnnet, the planned Zig stack.

/// A connection or listener, as the port numbers it. Opaque to the core.
pub const Handle = u16;

pub const Transport = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Start listening on `port`, 0 for any. Null when the port cannot be had.
        listen: *const fn (ctx: *anyopaque, port: u16) ?Handle,
        /// The port a listener actually got.
        local_port: *const fn (ctx: *anyopaque, listener: Handle) u16,
        /// Begin connecting to a numeric address. Completion arrives as `onConnected`.
        connect: *const fn (ctx: *anyopaque, host: []const u8, port: u16) ?Handle,
        /// Queue bytes. Returns how many were taken -- the port copies them -- which may
        /// be fewer than offered, or none; `onWritable` says when to offer the rest.
        send: *const fn (ctx: *anyopaque, conn: Handle, bytes: []const u8) usize,
        /// Close a connection or listener. The port does not report it back as `onClosed`.
        close: *const fn (ctx: *anyopaque, handle: Handle) void,
    };

    pub fn listen(t: Transport, port: u16) ?Handle {
        return t.vtable.listen(t.ctx, port);
    }
    pub fn localPort(t: Transport, listener: Handle) u16 {
        return t.vtable.local_port(t.ctx, listener);
    }
    pub fn connect(t: Transport, host: []const u8, port: u16) ?Handle {
        return t.vtable.connect(t.ctx, host, port);
    }
    pub fn send(t: Transport, conn: Handle, bytes: []const u8) usize {
        return t.vtable.send(t.ctx, conn, bytes);
    }
    pub fn close(t: Transport, handle: Handle) void {
        t.vtable.close(t.ctx, handle);
    }
};
