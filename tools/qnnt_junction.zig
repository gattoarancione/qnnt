//! qnnt-junction: a public meeting point for qnnt sites that cannot reach each other
//! (proposals/junction.md). Everything it decides is in lib/junction/core.zig; this is the
//! poll loop that moves bytes between the core and its sockets.
//!
//!     qnnt-junction keygen junction.id          once: the junction's key pair
//!     qnnt-junction --identity junction.id --keys junction.keys [--port 2224] [--bind 0.0.0.0]
//!                   [--parent host:port --parent-key <hex>]
//!
//! With `--parent`, this junction is a child in a tree of junctions: it dials the parent as
//! one of its parties, authenticated by this junction's own key, and the parent appears
//! here as an internal party under the parent's public key, which this key file must
//! list. Each side's names are passed to the other within both files' rules
//! (lib/junction/bridge.zig).
//!
//! One thread, non-blocking sockets. Every connection is a Noise_XX handshake: the uplink
//! proves its key, which the key file names and gives rules to, and the junction proves
//! its own, which every uplink pins. Everything after is encrypted. SIGHUP rereads the key
//! file; a rule change closes what it no longer allows.

const std = @import("std");
const qnnt = @import("qnnt");
const junction = qnnt.junction;

const usage =
    \\usage: qnnt-junction --identity <file> --keys <file> [options]
    \\       qnnt-junction keygen <file>
    \\
    \\  --identity <file>      the junction's key pair (`keygen` makes one)
    \\  --keys <file>          each party's name, public key and access rules (proposals/junction.md)
    \\  --port <n>             listening port (default QNNT_JUNCTION_PORT, else 2224)
    \\  --bind <ipv4>          listening address (default 0.0.0.0)
    \\  --max-frame <bytes>    largest message (default 1048576)
    \\  --ring-bytes <bytes>   each topic's ring (default 1048576)
    \\  --ring-messages <n>    each topic's ring, in messages (default 4096)
    \\  --status <s>           a status line every <s> seconds, 0 for none (default 60)
    \\  --parent <host:port>   join a parent junction: junctions in a tree
    \\  --parent-key <hex>     the parent's public key, which it must prove; this key file
    \\                         lists it too, with what the parent may bring in and take out
    \\
    \\SIGHUP rereads the key file.
    \\
;

var reload_requested = std.atomic.Value(bool).init(false);
var stop_requested = std.atomic.Value(bool).init(false);

fn onHup(_: std.posix.SIG) callconv(.c) void {
    reload_requested.store(true, .monotonic);
}

fn onStop(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .monotonic);
}

fn logLine(_: ?*anyopaque, text: []const u8) void {
    std.debug.print("junction: {s}\n", .{text});
}

fn monoUs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.us_per_s + @as(u64, @intCast(ts.nsec)) / 1000;
}

fn readKeys(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !junction.rules.Table {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
        std.debug.print("junction: cannot read {s}: {t}\n", .{ path, err });
        return err;
    };
    defer gpa.free(text);
    var bad: usize = 0;
    return junction.rules.parse(gpa, text, &bad) catch |err| {
        std.debug.print("junction: {s}: line {d} is not `name public-key [publish subscribe serve request transmit receive]`\n", .{ path, bad });
        return err;
    };
}

/// `keygen`: shared with qnnt-uplink, which has the same subcommand.
pub fn keygen(io: std.Io, path: []const u8, who: []const u8) void {
    var secret: [32]u8 = undefined;
    io.random(&secret);
    defer std.crypto.secureZero(u8, &secret);
    const kp = junction.identity.generate(path, secret) catch |err| {
        std.debug.print("{s}: cannot write {s}: {s}\n", .{ who, path, switch (err) {
            error.Exists => "it exists already, and is not overwritten",
            else => "error",
        } });
        std.process.exit(1);
    };
    // The public half on stdout alone, so it can be piped into a key file or a config.
    var out: [80]u8 = undefined;
    const line = std.fmt.bufPrint(&out, "{x}\n", .{&kp.public}) catch unreachable;
    _ = std.c.write(1, line.ptr, line.len);
    std.debug.print("{s}: wrote {s} (mode 0600); its public key is above\n", .{ who, path });
}

fn setNonBlocking(fd: std.c.fd_t) void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
}

fn listen(bind_text: []const u8, port: u16) !std.c.fd_t {
    const ip = std.Io.net.Ip4Address.parse(bind_text, port) catch {
        std.debug.print("junction: --bind takes an IPv4 address, not '{s}'\n", .{bind_text});
        return error.BadAddress;
    };
    const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.Socket;
    errdefer _ = std.c.close(fd);
    const one: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var sa: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ip.bytes) };
    if (std.c.bind(fd, @ptrCast(&sa), @sizeOf(std.c.sockaddr.in)) != 0) {
        std.debug.print("junction: cannot bind {s}:{d} (in use?)\n", .{ bind_text, port });
        return error.Bind;
    }
    if (std.c.listen(fd, 128) != 0) return error.Listen;
    setNonBlocking(fd);
    return fd;
}

const Peer = struct { fd: std.c.fd_t, id: junction.core.ConnId };

/// The link to a parent junction: a TCP connection out, its Noise session, the bridge, and
/// the internal party standing for the parent in this junction's core.
const Parent = struct {
    host: []const u8,
    port: u16,
    key: [32]u8,
    fd: std.c.fd_t = -1,
    connecting: bool = false,
    session: ?junction.bridge.Session = null,
    bridge: ?junction.bridge.Bridge = null,
    down: ?junction.core.ConnId = null,
    retry_at_us: u64 = 0,
    backoff_us: u64 = std.time.us_per_s,
    opened_us: u64 = 0,
    last_rx_us: u64 = 0,
    node_buf: [32]u8 = undefined,

    const Sink = struct {
        p: *Parent,
        pub fn feed(s: *const Sink, bytes: []const u8) void {
            const b = &s.p.bridge.?;
            b.sides[junction.bridge.up].max_frame = s.p.session.?.peer_max_frame;
            b.feed(junction.bridge.up, bytes);
        }
    };

    fn up(p: *const Parent) bool {
        return p.down != null;
    }

    /// Start a connection, if it is time to.
    fn dial(p: *Parent, now: u64) void {
        if (p.fd >= 0 or now < p.retry_at_us) return;
        const addr = qnnt.resolve.resolve(p.host, p.port) catch |err| {
            std.debug.print("junction: parent {s}: {t}\n", .{ p.host, err });
            return p.later(now);
        };
        var ss: std.c.sockaddr.storage = undefined;
        var len: std.c.socklen_t = 0;
        var family: c_uint = 0;
        switch (addr) {
            .ip4 => |a| {
                const sa: *std.c.sockaddr.in = @ptrCast(&ss);
                sa.* = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.bytes) };
                len = @sizeOf(std.c.sockaddr.in);
                family = std.c.AF.INET;
            },
            .ip6 => |a| {
                const sa: *std.c.sockaddr.in6 = @ptrCast(&ss);
                sa.* = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = a.bytes, .flowinfo = 0, .scope_id = 0 };
                len = @sizeOf(std.c.sockaddr.in6);
                family = std.c.AF.INET6;
            },
        }
        const fd = std.c.socket(family, std.c.SOCK.STREAM, 0);
        if (fd < 0) return p.later(now);
        setNonBlocking(fd);
        _ = std.c.connect(fd, @ptrCast(&ss), len);
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &one, @sizeOf(c_int));
        p.fd = fd;
        p.connecting = true;
        p.opened_us = now;
        p.last_rx_us = now;
    }

    fn later(p: *Parent, now: u64) void {
        p.retry_at_us = now + p.backoff_us;
        p.backoff_us = @min(p.backoff_us * 2, 30 * std.time.us_per_s);
    }

    /// The TCP connection is made: the handshake begins.
    fn connected(p: *Parent, gpa: std.mem.Allocator, io: std.Io, core: *junction.Core) void {
        p.connecting = false;
        var soerr: c_int = 0;
        var soerr_len: std.c.socklen_t = @sizeOf(c_int);
        _ = std.c.getsockopt(p.fd, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&soerr), &soerr_len);
        if (soerr != 0) return p.drop(core, "cannot reach it");
        var eph: [32]u8 = undefined;
        io.random(&eph);
        defer std.crypto.secureZero(u8, &eph);
        const node = std.fmt.bufPrint(&p.node_buf, "{x}", .{core.identity.public[0..16]}) catch unreachable;
        p.session = junction.bridge.Session.begin(gpa, core.identity, eph, p.key, node, core.opts.max_frame) catch return p.drop(core, "out of memory");
        p.bridge = junction.bridge.Bridge.init(gpa, core.opts.max_frame, junction.proto.min_max_frame);
    }

    fn drop(p: *Parent, core: *junction.Core, why: []const u8) void {
        const now = core.now_us;
        if (p.up()) std.debug.print("junction: the link to the parent at {s}:{d} is down: {s}\n", .{ p.host, p.port, why }) else std.debug.print("junction: parent {s}:{d}: {s}\n", .{ p.host, p.port, why });
        if (p.down) |id| core.disconnected(id);
        p.down = null;
        if (p.bridge) |*b| b.deinit();
        p.bridge = null;
        if (p.session) |*s| s.deinit();
        p.session = null;
        if (p.fd >= 0) _ = std.c.close(p.fd);
        p.fd = -1;
        p.connecting = false;
        // A link that lasted starts the backoff again; one refused at once does not.
        if (now -| p.opened_us > 10 * std.time.us_per_s) p.backoff_us = std.time.us_per_s;
        p.later(now);
    }

    /// Read what the parent sent, then move bytes between the bridge, the core and the
    /// socket until nothing moves.
    fn service(p: *Parent, core: *junction.Core, readable: bool, buf: []u8) void {
        if (p.session == null) return;
        if (readable) while (true) {
            const n = std.c.read(p.fd, buf.ptr, buf.len);
            if (n > 0) {
                p.last_rx_us = core.now_us;
                const sink: Sink = .{ .p = p };
                p.session.?.receive(buf[0..@intCast(n)], &sink) catch |err| return p.drop(core, switch (err) {
                    error.WrongJunction => "it proved another key than --parent-key; not trusting it",
                    else => "a malformed or unauthenticated record",
                });
                continue;
            }
            if (n == 0) return p.drop(core, if (p.session.?.state == .up) "it closed the connection" else "it refused this junction's key; is it in the parent's key file?");
            if (std.posix.errno(n) != .AGAIN) return p.drop(core, "read failed");
            break;
        };
        const s = &p.session.?;
        const b = &p.bridge.?;
        if (s.state == .up and p.down == null) {
            p.down = core.acceptInternal(p.key, "parent") catch return p.drop(core, "its key is not in this junction's key file, so nothing it offers may come in");
            std.debug.print("junction: joined the parent junction at {s}:{d}\n", .{ p.host, p.port });
            b.start();
        }
        if (p.down) |id| {
            if (core.shouldDrop(id)) return p.drop(core, "its key left this junction's key file");
            var moved = true;
            while (moved) {
                moved = false;
                const from_core = core.pending(id);
                if (from_core.len != 0) {
                    moved = true;
                    const n = from_core.len;
                    b.feed(junction.bridge.down, from_core);
                    core.sent(id, n);
                }
                const to_core = b.output(junction.bridge.down);
                if (to_core.len != 0) {
                    moved = true;
                    core.receive(id, to_core);
                    b.consumed(junction.bridge.down, to_core.len);
                }
            }
            const to_parent = b.output(junction.bridge.up);
            if (to_parent.len != 0) {
                s.send(to_parent) catch return p.drop(core, "out of memory");
                b.consumed(junction.bridge.up, to_parent.len);
            }
        }
        if (b.broken) return p.drop(core, "a frame the link could not read");
        while (true) {
            const out = s.pending();
            if (out.len == 0) break;
            const n = std.c.write(p.fd, out.ptr, out.len);
            if (n <= 0) break;
            s.sent(@intCast(n));
        }
        if (core.now_us -| p.last_rx_us > 30 * std.time.us_per_s) return p.drop(core, "silent for 30 s");
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var keys_path: ?[]const u8 = null;
    var identity_path: ?[]const u8 = null;
    var port: u16 = junction.proto.default_port;
    if (init.environ_map.get("QNNT_JUNCTION_PORT")) |p| port = std.fmt.parseInt(u16, p, 10) catch port;
    var bind_text: []const u8 = "0.0.0.0";
    var opts: junction.core.Options = .{};
    var status_s: u64 = 60;
    var parent_spec: ?[]const u8 = null;
    var parent_key_hex: ?[]const u8 = null;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var first = true;
    while (args.next()) |arg| {
        defer first = false;
        if (first and std.mem.eql(u8, arg, "keygen")) {
            const out = args.next() orelse {
                std.debug.print("usage: qnnt-junction keygen <file>\n", .{});
                std.process.exit(2);
            };
            keygen(io, out, "junction");
            return;
        }
        const Opt = enum { @"--identity", @"--keys", @"--port", @"--bind", @"--max-frame", @"--ring-bytes", @"--ring-messages", @"--status", @"--parent", @"--parent-key", @"--help", @"-h" };
        const opt = std.meta.stringToEnum(Opt, arg) orelse {
            std.debug.print("junction: unknown argument '{s}'\n\n{s}", .{ arg, usage });
            std.process.exit(2);
        };
        if (opt == .@"--help" or opt == .@"-h") {
            std.debug.print("{s}", .{usage});
            return;
        }
        const v = args.next() orelse {
            std.debug.print("junction: {s} needs a value\n", .{arg});
            std.process.exit(2);
        };
        switch (opt) {
            .@"--keys" => keys_path = v,
            .@"--identity" => identity_path = v,
            .@"--port" => port = try std.fmt.parseInt(u16, v, 10),
            .@"--bind" => bind_text = v,
            .@"--max-frame" => opts.max_frame = try std.fmt.parseInt(u32, v, 10),
            .@"--ring-bytes" => opts.ring_bytes = try std.fmt.parseInt(usize, v, 10),
            .@"--ring-messages" => opts.ring_messages = try std.fmt.parseInt(usize, v, 10),
            .@"--status" => status_s = try std.fmt.parseInt(u64, v, 10),
            .@"--parent" => parent_spec = v,
            .@"--parent-key" => parent_key_hex = v,
            else => unreachable,
        }
    }
    const path = keys_path orelse {
        std.debug.print("junction: --keys is required: nobody connects without a key\n\n{s}", .{usage});
        std.process.exit(2);
    };
    const id_path = identity_path orelse {
        std.debug.print("junction: --identity is required: the uplinks check the junction's key\n\n{s}", .{usage});
        std.process.exit(2);
    };
    const me = junction.identity.load(id_path, "junction") catch |err| {
        std.debug.print("junction: {s}: {s}\n", .{ id_path, if (err == error.Malformed) "not an identity file (qnnt-junction keygen makes one)" else "cannot read it" });
        std.process.exit(1);
    };
    var parent: ?Parent = null;
    if (parent_spec) |spec| {
        const colon = std.mem.lastIndexOfScalar(u8, spec, ':') orelse {
            std.debug.print("junction: --parent takes host:port\n", .{});
            std.process.exit(2);
        };
        const key = junction.noise.parseKey(parent_key_hex orelse {
            std.debug.print("junction: --parent needs --parent-key: the parent must prove who it is\n", .{});
            std.process.exit(2);
        }) orelse {
            std.debug.print("junction: --parent-key takes 64 hex digits\n", .{});
            std.process.exit(2);
        };
        parent = .{ .host = spec[0..colon], .port = std.fmt.parseInt(u16, spec[colon + 1 ..], 10) catch {
            std.debug.print("junction: --parent takes host:port\n", .{});
            std.process.exit(2);
        }, .key = key };
    }
    const table = readKeys(gpa, io, path) catch std.process.exit(1);
    const key_count = table.keys.len;

    var seed: [32]u8 = undefined;
    io.random(&seed);
    var csprng = std.Random.DefaultCsprng.init(seed);
    var core = junction.Core.init(gpa, opts, table, me, csprng.random());
    defer core.deinit();
    core.log_fn = logLine;

    const listener = listen(bind_text, port) catch std.process.exit(1);
    defer _ = std.c.close(listener);

    const ign: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &ign, null);
    const hup: std.posix.Sigaction = .{ .handler = .{ .handler = onHup }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.HUP, &hup, null);
    const stop: std.posix.Sigaction = .{ .handler = .{ .handler = onStop }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &stop, null);
    std.posix.sigaction(.TERM, &stop, null);

    std.debug.print("junction: listening on {s}:{d}, {d} key(s) from {s}; its public key, for the uplinks: {x}\n", .{ bind_text, port, key_count, path, &me.public });

    var peers: std.ArrayList(Peer) = .empty;
    defer {
        for (peers.items) |p| _ = std.c.close(p.fd);
        peers.deinit(gpa);
    }
    defer if (parent) |*p| if (p.session != null or p.fd >= 0) p.drop(&core, "stopping");
    var fds: std.ArrayList(std.c.pollfd) = .empty;
    defer fds.deinit(gpa);
    var buf: [64 * 1024]u8 = undefined;
    var last_status = monoUs();

    while (!stop_requested.load(.monotonic)) {
        core.now_us = monoUs();
        if (reload_requested.swap(false, .monotonic)) {
            if (readKeys(gpa, io, path)) |t| {
                std.debug.print("junction: reloaded {s}: {d} key(s)\n", .{ path, t.keys.len });
                core.reload(t);
            } else |_| std.debug.print("junction: reload failed; the old rules stay\n", .{});
        }
        core.tick();

        // Drop what the core has given up on.
        var i: usize = 0;
        while (i < peers.items.len) {
            const p = peers.items[i];
            if (core.shouldDrop(p.id)) {
                _ = std.c.close(p.fd);
                core.disconnected(p.id);
                _ = peers.swapRemove(i);
            } else i += 1;
        }

        fds.clearRetainingCapacity();
        try fds.append(gpa, .{ .fd = listener, .events = std.c.POLL.IN, .revents = 0 });
        for (peers.items) |p| {
            var events: i16 = std.c.POLL.IN;
            if (core.pending(p.id).len != 0) events |= std.c.POLL.OUT;
            try fds.append(gpa, .{ .fd = p.fd, .events = events, .revents = 0 });
        }
        // The parent's link last, and only polled while it has a socket.
        if (parent) |*p| {
            p.dial(core.now_us);
            if (p.fd >= 0) {
                var events: i16 = std.c.POLL.IN;
                if (p.connecting or (p.session != null and p.session.?.pending().len != 0)) events |= std.c.POLL.OUT;
                try fds.append(gpa, .{ .fd = p.fd, .events = events, .revents = 0 });
            }
        }
        const parent_slot = 1 + peers.items.len;
        _ = std.c.poll(fds.items.ptr, @intCast(fds.items.len), 200);
        core.now_us = monoUs();
        if (parent) |*p| if (p.fd >= 0 and fds.items.len > parent_slot) {
            const r = fds.items[parent_slot].revents;
            if (p.connecting and r & (std.c.POLL.OUT | std.c.POLL.ERR | std.c.POLL.HUP) != 0) p.connected(gpa, io, &core);
            if (p.fd >= 0 and !p.connecting) p.service(&core, r & (std.c.POLL.IN | std.c.POLL.HUP | std.c.POLL.ERR) != 0, &buf);
        };

        if (fds.items[0].revents & std.c.POLL.IN != 0) while (true) {
            const fd = std.c.accept(listener, null, null);
            if (fd < 0) break;
            setNonBlocking(fd);
            const nodelay: c_int = 1;
            _ = std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &nodelay, @sizeOf(c_int));
            const id = core.accept() catch {
                _ = std.c.close(fd);
                continue;
            };
            peers.append(gpa, .{ .fd = fd, .id = id }) catch {
                _ = std.c.close(fd);
                core.disconnected(id);
            };
        };

        // `fds[k + 1]` belongs to `peers[k]` for the peers that existed before the accepts.
        for (fds.items[1..parent_slot], 0..) |f, k| {
            const p = peers.items[k];
            if (f.revents & (std.c.POLL.IN | std.c.POLL.HUP | std.c.POLL.ERR) != 0) {
                while (true) {
                    const n = std.c.read(p.fd, &buf, buf.len);
                    if (n > 0) {
                        core.receive(p.id, buf[0..@intCast(n)]);
                        continue;
                    }
                    if (n == 0 or std.posix.errno(n) != .AGAIN) core.disconnected(p.id) else break;
                    // Closed: mark it so the sweep at the top closes the descriptor.
                    break;
                }
            }
            while (true) {
                const out = core.pending(p.id);
                if (out.len == 0) break;
                const n = std.c.write(p.fd, out.ptr, out.len);
                if (n <= 0) break;
                core.sent(p.id, @intCast(n));
            }
        }

        // What the peers just sent toward the parent goes now, not on the next turn.
        if (parent) |*p| if (p.fd >= 0 and !p.connecting) p.service(&core, false, &buf);

        if (status_s != 0 and core.now_us - last_status >= status_s * std.time.us_per_s) {
            last_status = core.now_us;
            const s = core.stats;
            if (parent) |*p| std.debug.print("junction: parent {s}:{d} {s}\n", .{ p.host, p.port, if (p.up()) "joined" else "not joined" });
            std.debug.print("junction: {d} uplink(s), {d} topic(s), {d} in, {d} out, {d} skipped, {d} slow closes, {d} denied, {d} failed handshakes; {d} input(s), {d} transmitted, {d} delivered, {d} superseded\n", .{ peers.items.len, core.topics.count(), s.messages_in, s.messages_out, s.skipped, s.slow_closes, s.denied, s.auth_failures, core.inputs.count(), s.transmitted, s.delivered, s.superseded });
        }
    }
    std.debug.print("junction: stopping\n", .{});
}
