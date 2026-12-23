//! qnnt-junction: a public meeting point for qnnt sites that cannot reach each other
//! (proposals/junction.md). Everything it decides is in lib/junction/core.zig; this is the
//! poll loop that moves bytes between the core and its sockets.
//!
//!     qnnt-junction keygen junction.id          once: the junction's key pair
//!     qnnt-junction --identity junction.id --keys junction.keys [--port 2224] [--bind 0.0.0.0]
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
        const Opt = enum { @"--identity", @"--keys", @"--port", @"--bind", @"--max-frame", @"--ring-bytes", @"--ring-messages", @"--status", @"--help", @"-h" };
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
        _ = std.c.poll(fds.items.ptr, @intCast(fds.items.len), 200);
        core.now_us = monoUs();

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
        for (fds.items[1..], 0..) |f, k| {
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

        if (status_s != 0 and core.now_us - last_status >= status_s * std.time.us_per_s) {
            last_status = core.now_us;
            const s = core.stats;
            std.debug.print("junction: {d} uplink(s), {d} topic(s), {d} in, {d} out, {d} skipped, {d} slow closes, {d} denied, {d} failed handshakes\n", .{ peers.items.len, core.topics.count(), s.messages_in, s.messages_out, s.skipped, s.slow_closes, s.denied, s.auth_failures });
        }
    }
    std.debug.print("junction: stopping\n", .{});
}
