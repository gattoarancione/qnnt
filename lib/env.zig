//! Configuration from the process environment, in one place.
//!
//! This lives in the library rather than in each program because the alternative was four
//! separate implementations — Zig, C, C++ and Python — of the same parsing, which drifted
//! immediately: the Zig demo nodes read nothing at all, and nobody noticed until
//! federation began reporting its own state and every Zig node announced "no cluster key"
//! regardless of the environment.
//!
//! It is an explicit call, not something `run()` does. A library that silently reconfigures
//! itself from process-wide state surprises anything that embeds it — the same reason
//! signal handlers are opt-in here. A program that wants environment configuration says so
//! in one line; a program that does not is unaffected.
//!
//! Variables, all optional:
//!
//!   QNNT_REGISTRY_PORT     the host-local registry port (default 2222)
//!   QNNT_REGISTRY_ROLE     candidate (default) or client: a client is never elected
//!   QNNT_REGISTRY_MIRROR   1 (default) or 0: keep a warm copy of the directory
//!   QNNT_ADVERTISE_ADDR    the address remote subscribers should dial
//!   QNNT_BIND_ADDR         what publisher sockets bind
//!   QNNT_PUBLISHER_PORTS   low-high: take publisher ports from this range, not port 0
//!   QNNT_CLUSTER_KEY       enables federation; required for it
//!   QNNT_FEDERATION_PORT   federation's port (default 2223, 0 disables)
//!   QNNT_PEERS             host[:port],... to dial; host may be an address or a name
//!   QNNT_RT_PRIORITY       SCHED_FIFO priority for worker threads (Linux only)
//!   QNNT_LOCK_MEMORY       1 to pin pages with mlockall (Linux only)
//!   QNNT_MAX_FRAME_BYTES   largest TOLD frame published or accepted (default 16 MiB)
//!   QNNT_HANDLER_STACK_BYTES  stack for per-connection/per-request threads (default:
//!                          std.Thread's 16 MiB; at least 128 KiB, rounded up to a page)
//!   QNNT_LOCAL_SOCKETS     1 (default) or 0: same-host traffic over Unix sockets
//!   QNNT_SOCKET_DIR        where those sockets go (default /tmp/qnnt-<uid>)
//!   QNNT_COALESCE          1 (default) or 0: a scheduled publisher's small messages share writes
//!   QNNT_KEEP_LAST         "glob[=n] ...": subscriptions to these take only the newest n (1)
//!   QNNT_NEVER_BLOCK       "glob ...": publishers of these never wait for a subscriber
//!   QNNT_RING_THRESHOLD    bytes: a local topic moves to a shared-memory ring at its first
//!                          message this large (default 0: never)
//!   QNNT_RING              1 (default) or 0: this node's subscriptions accept a ring
//!   QNNT_RING_QUIET_MS     no large message for this long hands a ring back (default 60000)
//!   QNNT_RING_MAX_BYTES    the largest ring one topic may have (default 64 MiB)
//!   QNNT_JUNCTION          host[:port] of a junction to use for what the directory lacks
//!                          (proposals/junction.md); needs the two below
//!   QNNT_JUNCTION_KEY      the junction's public key, 64 hex digits
//!   QNNT_JUNCTION_IDENTITY this node's identity file (`qnnt-uplink keygen` makes one)
//!   QNNT_JUNCTION_IMPORT   "glob ...": remote names to bring here (default *)
//!   QNNT_JUNCTION_EXPORT   "glob ...": own names to offer (default all of them)
//!   QNNT_JUNCTION_LINES    "glob ...": topics that are text lines, not TOLD
//!   QNNT_JUNCTION_STRICT   "glob ...": topics never dropped for a slow link
//!   QNNT_JUNCTION_SHARE    "glob ...": procedures the junction may share between callers

const std = @import("std");
const builtin = @import("builtin");
const qnnt = @import("qnnt.zig");
const federation = @import("federation.zig");
const junction = @import("junction/junction.zig");

/// Look up a variable, treating an empty value as absent.
///
/// `export QNNT_CLUSTER_KEY` with no value is a plausible thing to type, and it should mean
/// "unset" rather than "set to the empty string" — the latter would be rejected as a
/// zero-length key and read as a configuration error.
fn get(name: [*:0]const u8) ?[]const u8 {
    if (!builtin.link_libc) return null;
    const value = std.c.getenv(name) orelse return null;
    const text = std.mem.span(value);
    return if (text.len == 0) null else text;
}

/// The spellings a person actually types for a flag. Anything else is rejected loudly
/// rather than guessed at, since silently reading "off" as true would disable exactly the
/// safety a node was configured for.
fn parseBool(text: []const u8) ?bool {
    if (eqlAnyOf(text, &.{ "1", "true", "yes", "on" })) return true;
    if (eqlAnyOf(text, &.{ "0", "false", "no", "off" })) return false;
    return null;
}

fn eqlAnyOf(text: []const u8, names: []const []const u8) bool {
    for (names) |name| {
        if (std.ascii.eqlIgnoreCase(text, name)) return true;
    }
    return false;
}

fn parsePort(text: []const u8) ?u16 {
    return std.fmt.parseInt(u16, text, 10) catch null;
}

/// Split a peer spec into host and port, where a port of 0 means "none given".
///
/// Splitting on the last colon is not enough on its own: a bare IPv6 literal is all
/// colons, and `fe80::1` would come apart into the host `fe80:` on port 1. The bracketed
/// form is the standard way to say where the address stops, so:
///
///   [fe80::1]:2223   bracketed, with a port
///   [fe80::1]        bracketed, no port
///   fe80::1          two or more colons and no brackets, so all address, no port
///   10.0.0.9:2223    one colon, so host and port
///   nodeb.local      no colon
fn splitHostPort(spec: []const u8) struct { host: []const u8, port: u16 } {
    if (spec.len != 0 and spec[0] == '[') {
        if (std.mem.indexOfScalar(u8, spec, ']')) |close| {
            const host = spec[1..close];
            const rest = spec[close + 1 ..];
            if (rest.len > 1 and rest[0] == ':') {
                if (parsePort(rest[1..])) |value| return .{ .host = host, .port = value };
            }
            return .{ .host = host, .port = 0 };
        }
    }

    const colons = std.mem.count(u8, spec, ":");
    if (colons == 1) {
        const colon = std.mem.indexOfScalar(u8, spec, ':').?;
        if (parsePort(spec[colon + 1 ..])) |value| return .{ .host = spec[0..colon], .port = value };
    }

    return .{ .host = spec, .port = 0 };
}

// A rejected setting is reported, never dropped in silence. Quietly discarding
// configuration is what made this class of problem invisible.
fn reject(name: []const u8, value: []const u8) void {
    std.debug.print("ignoring {s}={s}: not accepted\n", .{ name, value });
}

/// Apply everything the environment specifies. Call before `run()` — the setters refuse
/// once a node is running — and apply any explicit overrides afterwards.
///
/// Requires libc for `getenv`; without it this does nothing and says so, rather than
/// pretending to have read a configuration it could not see.
pub fn configureFromEnvironment() void {
    if (!builtin.link_libc) {
        // Loud, because the consequence is that NOTHING was configured: a node would come
        // up on its defaults with no cluster key and no peers, and the only symptom is a
        // port that never appears. Zig links no libc by default on Linux, so this is a
        // platform difference, not a rare edge case.
        std.debug.print(
            "qnnt: configureFromEnvironment() did nothing -- this binary is not linked " ++
                "against libc, so getenv is unavailable and EVERY QNNT_* variable was " ++
                "ignored. Build with libc (link_libc = true) or configure explicitly.\n",
            .{},
        );
        return;
    }

    if (get("QNNT_MAX_FRAME_BYTES")) |text| {
        if (std.fmt.parseInt(usize, text, 10)) |value| {
            // Both ends of THIS node. Two nodes on a topic are two settings, so a producer
            // raising its own does not raise its consumers' -- which is worth knowing before
            // wondering why a bigger frame still gets refused.
            if (!qnnt.setMaxFrameBytesFn(value)) reject("QNNT_MAX_FRAME_BYTES", text);
        } else |_| reject("QNNT_MAX_FRAME_BYTES", text);
    }

    if (get("QNNT_HANDLER_STACK_BYTES")) |text| {
        // For a small target, where a burst of connections each reserving the 16 MiB
        // default is what exhausts memory. Only the short-lived threads take it; a worker
        // that lives as long as its topic keeps the default.
        if (std.fmt.parseInt(usize, text, 10)) |value| {
            if (!qnnt.setHandlerStackBytesFn(value)) reject("QNNT_HANDLER_STACK_BYTES", text);
        } else |_| reject("QNNT_HANDLER_STACK_BYTES", text);
    }

    if (get("QNNT_LOCAL_SOCKETS")) |text| {
        if (parseBool(text)) |on| {
            _ = qnnt.setLocalSocketsFn(on);
        } else reject("QNNT_LOCAL_SOCKETS", text);
    }

    if (get("QNNT_COALESCE")) |text| {
        if (parseBool(text)) |on| {
            _ = qnnt.setCoalesceFn(on);
        } else reject("QNNT_COALESCE", text);
    }

    if (get("QNNT_KEEP_LAST")) |text| {
        if (!qnnt.setKeepLastFn(text)) reject("QNNT_KEEP_LAST", text);
    }

    if (get("QNNT_NEVER_BLOCK")) |text| {
        if (!qnnt.setNeverBlockFn(text)) reject("QNNT_NEVER_BLOCK", text);
    }

    if (get("QNNT_RING_THRESHOLD")) |text| {
        const value = std.fmt.parseInt(usize, text, 10) catch null;
        if (value == null or !qnnt.setRingThresholdFn(value.?)) reject("QNNT_RING_THRESHOLD", text);
    }

    if (get("QNNT_RING")) |text| {
        if (parseBool(text)) |on| {
            _ = qnnt.setRingFn(on);
        } else reject("QNNT_RING", text);
    }

    if (get("QNNT_RING_QUIET_MS")) |text| {
        const value = std.fmt.parseInt(u64, text, 10) catch null;
        if (value == null or !qnnt.setRingQuietMsFn(value.?)) reject("QNNT_RING_QUIET_MS", text);
    }

    if (get("QNNT_RING_MAX_BYTES")) |text| {
        const value = std.fmt.parseInt(usize, text, 10) catch null;
        if (value == null or !qnnt.setRingMaxBytesFn(value.?)) reject("QNNT_RING_MAX_BYTES", text);
    }

    if (get("QNNT_SOCKET_DIR")) |text| {
        if (!qnnt.setSocketDirFn(text)) reject("QNNT_SOCKET_DIR", text);
    }

    if (get("QNNT_REGISTRY_PORT")) |text| {
        if (parsePort(text)) |value| {
            if (!qnnt.setRegistryPortFn(value)) reject("QNNT_REGISTRY_PORT", text);
        } else reject("QNNT_REGISTRY_PORT", text);
    }

    if (get("QNNT_REGISTRY_ROLE")) |text| {
        if (std.mem.eql(u8, text, "client")) {
            _ = qnnt.setRegistryRoleFn(.client);
        } else if (std.mem.eql(u8, text, "candidate")) {
            _ = qnnt.setRegistryRoleFn(.candidate);
        } else reject("QNNT_REGISTRY_ROLE", text);
    }

    if (get("QNNT_REGISTRY_MIRROR")) |text| {
        if (parseBool(text)) |on| {
            _ = qnnt.setRegistryMirrorFn(on);
        } else reject("QNNT_REGISTRY_MIRROR", text);
    }

    if (get("QNNT_ADVERTISE_ADDR")) |text| {
        if (!qnnt.setAdvertiseAddressFn(text)) reject("QNNT_ADVERTISE_ADDR", text);
    }

    // Set this on EVERY node on the host, not just one. It says which ports this machine's
    // firewall forwards, so it is a property of the machine; a node without it takes an
    // ephemeral port and is unreachable through that firewall while looking healthy
    // everywhere else.
    if (get("QNNT_PUBLISHER_PORTS")) |text| {
        var low: u16 = 0;
        var high: u16 = 0;
        if (qnnt.parsePublisherPorts(text, &low, &high) and qnnt.setPublisherPortsFn(low, high)) {
            // Nothing to print: the publisher announces the port it actually got, which is
            // the number that goes in a forwarding rule.
        } else {
            reject("QNNT_PUBLISHER_PORTS", text);
        }
    }

    if (get("QNNT_BIND_ADDR")) |text| {
        if (!qnnt.setBindAddressFn(text)) reject("QNNT_BIND_ADDR", text);
    }

    if (get("QNNT_FEDERATION_PORT")) |text| {
        if (parsePort(text)) |value| {
            if (!federation.setPort(value)) reject("QNNT_FEDERATION_PORT", text);
        } else reject("QNNT_FEDERATION_PORT", text);
    }

    if (get("QNNT_CLUSTER_KEY")) |text| {
        // The value itself is never echoed, rejected or not: it is a secret.
        if (!federation.setClusterKey(text)) reject("QNNT_CLUSTER_KEY", "<value withheld>");
    }

    if (get("QNNT_RT_PRIORITY")) |text| {
        if (std.fmt.parseInt(u8, text, 10)) |value| {
            if (!qnnt.Qnnt.setRealtimePriority(value)) reject("QNNT_RT_PRIORITY", text);
        } else |_| reject("QNNT_RT_PRIORITY", text);
    }

    if (get("QNNT_LOCK_MEMORY")) |text| {
        // Anything that plainly means "on"; anything else is a mistake worth naming rather
        // than quietly reading as off.
        if (qnnt.eqlAny(text, &.{ "1", "yes", "true", "on" })) {
            if (!qnnt.Qnnt.setLockMemory(true)) reject("QNNT_LOCK_MEMORY", text);
        } else if (qnnt.eqlAny(text, &.{ "0", "no", "false", "off" })) {
            _ = qnnt.Qnnt.setLockMemory(false);
        } else reject("QNNT_LOCK_MEMORY", text);
    }

    if (get("QNNT_PEERS")) |list| {
        var specs = std.mem.tokenizeScalar(u8, list, ',');
        while (specs.next()) |spec| {
            const trimmed = std.mem.trim(u8, spec, " \t");
            if (trimmed.len == 0) continue;

            const split = splitHostPort(trimmed);
            // A port of 0 means "use the federation port".
            if (!federation.addPeer(split.host, split.port)) reject("QNNT_PEERS", trimmed);
        }
    }

    if (get("QNNT_JUNCTION")) |spec| configureJunction(spec);
}

/// Glob lists from the environment, kept here: the variables' text lives as long as the
/// process, and these slices into it as long as the node's configuration.
const max_env_globs = 32;
var junction_globs: [5][max_env_globs][]const u8 = undefined;

fn globList(slot: usize, name: [*:0]const u8, default: []const []const u8) []const []const u8 {
    const text = get(name) orelse return default;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t,");
    while (it.next()) |g| {
        if (n == max_env_globs) {
            reject(std.mem.span(name), "more than 32 globs");
            break;
        }
        junction_globs[slot][n] = g;
        n += 1;
    }
    return junction_globs[slot][0..n];
}

fn configureJunction(spec: []const u8) void {
    const split = splitHostPort(spec);
    const key_text = get("QNNT_JUNCTION_KEY") orelse {
        std.debug.print("ignoring QNNT_JUNCTION: QNNT_JUNCTION_KEY (the junction's public key) is not set\n", .{});
        return;
    };
    const key = junction.noise.parseKey(key_text) orelse return reject("QNNT_JUNCTION_KEY", key_text);
    const id_path = get("QNNT_JUNCTION_IDENTITY") orelse {
        std.debug.print("ignoring QNNT_JUNCTION: QNNT_JUNCTION_IDENTITY (this node's key pair) is not set\n", .{});
        return;
    };
    const me = junction.identity.load(id_path, "qnnt") catch |err| {
        std.debug.print("ignoring QNNT_JUNCTION: {s}: {s}\n", .{ id_path, if (err == error.Malformed) "not an identity file (qnnt-uplink keygen makes one)" else "cannot read it" });
        return;
    };
    junction.uplink.configure(.{
        .host = split.host,
        .port = if (split.port != 0) split.port else junction.proto.default_port,
        .junction_key = key,
        .me = me,
        .scope = .node,
        .imports = globList(0, "QNNT_JUNCTION_IMPORT", &.{"*"}),
        .exports = globList(1, "QNNT_JUNCTION_EXPORT", &.{}),
        .lines = globList(2, "QNNT_JUNCTION_LINES", &.{}),
        .strict = globList(3, "QNNT_JUNCTION_STRICT", &.{}),
        .share = globList(4, "QNNT_JUNCTION_SHARE", &.{}),
    });
}

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

test "splitHostPort understands v4, v6 and names" {
    const cases = [_]struct { spec: []const u8, host: []const u8, port: u16 }{
        .{ .spec = "10.0.0.9:2223", .host = "10.0.0.9", .port = 2223 },
        .{ .spec = "10.0.0.9", .host = "10.0.0.9", .port = 0 },
        .{ .spec = "nodeb.local:2223", .host = "nodeb.local", .port = 2223 },
        .{ .spec = "nodeb.local", .host = "nodeb.local", .port = 0 },
        // The case the old last-colon split got wrong: no brackets, so it is all address.
        .{ .spec = "fe80::1", .host = "fe80::1", .port = 0 },
        .{ .spec = "::1", .host = "::1", .port = 0 },
        .{ .spec = "[fe80::1]:2223", .host = "fe80::1", .port = 2223 },
        .{ .spec = "[fe80::1]", .host = "fe80::1", .port = 0 },
        // A port that is not a number is not a port; the whole spec stays the host, and
        // fails later as an unresolvable name rather than being silently truncated.
        .{ .spec = "nodeb.local:http", .host = "nodeb.local:http", .port = 0 },
    };

    for (cases) |c| {
        const got = splitHostPort(c.spec);
        try testing.expectEqualStrings(c.host, got.host);
        try testing.expectEqual(c.port, got.port);
    }
}
