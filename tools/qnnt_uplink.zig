//! qnnt-uplink: joins a site's qnnt federation to a junction (proposals/junction.md).
//!
//!     qnnt-uplink keygen site-a.id                 once: this site's key pair
//!     qnnt-uplink --junction junction.example.org:2224 --junction-key <its public key> \
//!                 --identity site-a.id --import 'site-b/*' --export 'site-a/*'
//!
//! A qnnt node whose junction uplink has the **site** scope: it offers what the whole
//! site's directory has (every node on it, filtered by `--export`), and brings here only
//! what `--import` names. The engine is the library's (lib/junction/uplink.zig), the same
//! one a node runs for itself when `QNNT_JUNCTION` is set; see there for how it works.
//!
//! The link is a Noise_XX handshake and then encrypted records: the junction must prove
//! the key given as `--junction-key`, or nothing is sent, and the site proves its own,
//! which the junction's key file names and gives rules to.
//!
//! Framing is not recorded in the directory, so topics are TOLD unless they match
//! `--lines`. Topics are `latest` unless they match `--strict`: a latest topic's messages
//! are dropped here, and counted, when the link to the junction cannot keep up, rather than
//! slowing the local publisher; a strict one waits. Procedures whose reply depends on
//! nothing but the request may be shared by the junction between identical requests:
//! `--share`.

const std = @import("std");
const qnnt = @import("qnnt");
const Q = qnnt.Qnnt;
const noise = qnnt.junction.noise;
const proto = qnnt.junction.proto;
const Io = std.Io;

const usage =
    \\usage: qnnt-uplink --junction <host:port> --junction-key <hex> --identity <file> [options]
    \\       qnnt-uplink keygen <file>
    \\
    \\  --junction <host:port>  the junction (default QNNT_JUNCTION)
    \\  --junction-key <hex>    its public key, which it must prove (default QNNT_JUNCTION_KEY)
    \\  --identity <file>       this site's key pair (default QNNT_JUNCTION_IDENTITY;
    \\                          `keygen` makes one, and prints the public key for the junction)
    \\  --import <glob>         remote topics and procedures to bring here (repeatable)
    \\  --export <glob>         local ones to offer (repeatable; default all)
    \\  --lines <glob>          topics that are text lines, not TOLD (repeatable)
    \\  --strict <glob>         topics never dropped for a slow link (repeatable)
    \\  --share <glob>          procedures the junction may answer identical requests to once
    \\  --timeout <ms>          how long a forwarded request may take (default 5000)
    \\
;

const max_globs = 32;
const Globs = struct {
    items: [max_globs][]const u8 = undefined,
    len: usize = 0,

    fn add(g: *Globs, v: []const u8) void {
        if (g.len == max_globs) {
            std.debug.print("uplink: at most {d} globs per option\n", .{max_globs});
            std.process.exit(2);
        }
        g.items[g.len] = v;
        g.len += 1;
    }

    fn slice(g: *const Globs) []const []const u8 {
        return g.items[0..g.len];
    }
};

var host: []const u8 = "";
var port: u16 = proto.default_port;
var junction_key: ?[32]u8 = null;
var identity_path: []const u8 = "";
var imports: Globs = .{};
var exports: Globs = .{};
var lines: Globs = .{};
var strict: Globs = .{};
var share: Globs = .{};
var timeout_ms: u32 = 5000;

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    if (env.get("QNNT_JUNCTION")) |v| setJunction(v);
    if (env.get("QNNT_JUNCTION_KEY")) |v| setJunctionKey(v);
    if (env.get("QNNT_JUNCTION_IDENTITY")) |v| identity_path = v;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var first = true;
    while (args.next()) |arg| {
        defer first = false;
        if (first and std.mem.eql(u8, arg, "keygen")) {
            const out = args.next() orelse {
                std.debug.print("usage: qnnt-uplink keygen <file>\n", .{});
                std.process.exit(2);
            };
            keygen(init.io, out);
            return;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        const Opt = enum { @"--junction", @"--junction-key", @"--identity", @"--import", @"--export", @"--lines", @"--strict", @"--share", @"--timeout" };
        const opt = std.meta.stringToEnum(Opt, arg) orelse {
            std.debug.print("uplink: unknown argument '{s}'\n\n{s}", .{ arg, usage });
            std.process.exit(2);
        };
        const v = args.next() orelse {
            std.debug.print("uplink: {s} needs a value\n", .{arg});
            std.process.exit(2);
        };
        switch (opt) {
            .@"--junction" => setJunction(v),
            .@"--junction-key" => setJunctionKey(v),
            .@"--identity" => identity_path = v,
            .@"--import" => imports.add(v),
            .@"--export" => exports.add(v),
            .@"--lines" => lines.add(v),
            .@"--strict" => strict.add(v),
            .@"--share" => share.add(v),
            .@"--timeout" => timeout_ms = std.fmt.parseInt(u32, v, 10) catch 5000,
        }
    }
    if (host.len == 0 or junction_key == null or identity_path.len == 0) {
        std.debug.print("uplink: --junction, --junction-key and --identity are required\n\n{s}", .{usage});
        std.process.exit(2);
    }
    const me = qnnt.junction.identity.load(identity_path, "uplink") catch |err| {
        std.debug.print("uplink: {s}: {s}\n", .{ identity_path, if (err == error.Malformed) "not an identity file (qnnt-uplink keygen makes one)" else "cannot read it" });
        std.process.exit(1);
    };

    Q.configureFromEnvironment();
    // After the environment, which would have given this node an uplink of its own (node
    // scope, the same variables): this one is the site's.
    Q.setJunction(.{
        .host = host,
        .port = port,
        .junction_key = junction_key.?,
        .me = me,
        .scope = .site,
        .imports = imports.slice(),
        .exports = exports.slice(),
        .lines = lines.slice(),
        .strict = strict.slice(),
        .share = share.slice(),
        .timeout_ms = timeout_ms,
    });
    if (!Q.run()) std.process.exit(1);
    defer Q.deinit();
    Q.installSignalHandlers();
    while (!Q.stopRequested()) Q.sleepMs(200);
}

fn setJunction(v: []const u8) void {
    if (std.mem.lastIndexOfScalar(u8, v, ':')) |colon| {
        host = v[0..colon];
        port = std.fmt.parseInt(u16, v[colon + 1 ..], 10) catch {
            std.debug.print("uplink: '{s}' is not host:port\n", .{v});
            std.process.exit(2);
        };
    } else host = v;
}

fn setJunctionKey(v: []const u8) void {
    junction_key = noise.parseKey(v) orelse {
        std.debug.print("uplink: the junction's key is 64 hex digits, as qnnt-junction prints it at startup\n", .{});
        std.process.exit(2);
    };
}

fn keygen(init_io: Io, path: []const u8) void {
    var secret: [32]u8 = undefined;
    init_io.random(&secret);
    defer std.crypto.secureZero(u8, &secret);
    const kp = qnnt.junction.identity.generate(path, secret) catch |err| {
        std.debug.print("uplink: cannot write {s}: {s}\n", .{ path, if (err == error.Exists) "it exists already, and is not overwritten" else "error" });
        std.process.exit(1);
    };
    var out: [80]u8 = undefined;
    const line = std.fmt.bufPrint(&out, "{x}\n", .{&kp.public}) catch unreachable;
    _ = std.c.write(1, line.ptr, line.len);
    std.debug.print("uplink: wrote {s} (mode 0600); its public key is above, for the junction's key file\n", .{path});
}
