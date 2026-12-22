//! Federating the registry across hosts.
//!
//! The registry on its own is host-local: nodes on one host elect one of themselves to
//! hold the directory. This file extends that to a set of hosts, each configured with the
//! addresses of its peers, exchanging directory contents and propagating changes.
//!
//! It sits beside `qnnt.zig` rather than inside it because it is a separable concern with
//! its own protocol, listener and workers. It is not independent, though: it reads and
//! writes the same directory and shares the node's worker and shutdown machinery, which
//! it reaches through the declarations `qnnt.zig` marks as its internal surface. The
//! traffic the other way is deliberately narrow -- `qnnt.zig` calls only `start`,
//! `notifyChange`, `entryIsServable` and `writePeerList` from here.
//!
//! Three properties shape the design:
//!
//!  * The registry listener stays on loopback. Federation gets its OWN listener with a
//!    small verb set that cannot inspect or mutate the local directory the way `list` and
//!    `unpub` can. Exposing `unpub` to a network is a denial primitive; exposing `pub` is
//!    a traffic-hijack primitive, since the directory is trusted.
//!
//!  * Identity is a NodeId, never an address. Entries carry a port and an OPTIONAL host;
//!    when the host is absent the receiver substitutes the address it reached the sender
//!    on. That is what lets a node bind 0.0.0.0, or sit behind a gateway that picks its
//!    public address, without ever knowing its own address.
//!
//!  * Deletion is by expiry, not tombstones. Publishers already refresh every probe
//!    interval, so an entry whose origin goes quiet ages out on its own. `unpub` needs no
//!    distributed delete: it simply stops being refreshed.

const std = @import("std");
const qnnt = @import("qnnt.zig");

const Io = std.Io;
const net = std.Io.net;
const Stream = net.Stream;

const allocator = @import("alloc.zig").allocator;
const NodeId = qnnt.NodeId;
const TopicEntry = qnnt.TopicEntry;
const Reply = qnnt.Reply;
const resolve = @import("resolve.zig");
const atomic64 = @import("atomic64.zig");
const proto = @import("proto/proto.zig");
const fed_time = proto.fed_time;
const topics = @import("topics.zig");

const max_peers = 32;
const fed_sync_interval_ms = 5_000;

/// Federation's own port, separate from the registry's so the registry can stay loopback.
pub const default_port = 2223;

// A remote entry stops being handed out once this stale, because pointing a subscriber at
// an unreachable host just makes it retry, and is dropped entirely after `forget`.
const fed_serve_until_us: u64 = 30 * std.time.us_per_s;
/// Readable from qnnt.zig, which needs it to decide how often a standby must take a FULL
/// mirror: merging is what refreshes a mirrored entry's lease, so the full pull has to
/// happen well inside this window or a warm copy goes cold without saying so.
pub const serve_until_us = fed_serve_until_us;
const fed_forget_after_us: u64 = 300 * std.time.us_per_s;

const Peer = struct {
    // Wide enough for a hostname, not just an address literal: peers may be named, and the
    // name is kept verbatim so it is re-resolved on every dial attempt.
    host: [resolve.max_host_len]u8 = @splat(0),
    host_len: usize = 0,
    port: u16 = 0,

    /// Reached only through `live`, never as `peer.status` directly.
    status: Status = .{},

    /// Clock samples against this peer, from the signed time exchange. Touched only by the
    /// peer's own connector thread; what `peers` shows is published through `status`.
    clock: fed_time.Filter = .{},

    // Status, for the `peers` command. Written by that peer's connector, read by a
    // registry client handler, so they are atomics rather than plain fields.
    const Status = struct {
        connected: std.atomic.Value(bool) = .init(false),
        last_sync_us: atomic64.Value = .init(0),
        learned: atomic64.Value = .init(0),
        attempts: atomic64.Value = .init(0),
        clock_state: std.atomic.Value(ClockState) = .init(.unknown),
        /// The peer's clock minus ours, as an i64 in u64 bits; valid when `.measured`.
        clock_offset_us: atomic64.Value = .init(0),
        clock_bound_us: atomic64.Value = .init(0),
    };

    const ClockState = enum(u8) {
        /// Not connected yet, or no exchange has completed.
        unknown,
        /// The peer answered the handshake with a bare `ok`: a build that predates the
        /// time exchange, so it neither gives the time nor proves it holds the key.
        unsupported,
        measured,
    };

    fn hostText(p: *const Peer) []const u8 {
        return p.host[0..p.host_len];
    }

    /// The status counters, after checking that `p` is a slot of `fed_peers` rather than a
    /// copy of one. A copy's counters are a snapshot that nobody else updates, and on a
    /// 32-bit CPU worse: an Atomic64 copied while another thread held its lock is born
    /// locked, and the first use of it spins forever. Checked on every host, so a copy
    /// fails on a 64-bit build too rather than only where the lock exists.
    fn live(p: *Peer) *Status {
        std.debug.assert(isSlot(p));
        return &p.status;
    }

    fn isSlot(p: *const Peer) bool {
        const at = @intFromPtr(p);
        const base = @intFromPtr(&fed_peers);
        return at >= base and at < base + @sizeOf(@TypeOf(fed_peers)) and
            (at - base) % @sizeOf(Peer) == 0;
    }
};

var fed_peers: [max_peers]Peer = @splat(.{});
var peer_count: usize = 0;
var federation_port: u16 = default_port;

// The cluster key is the switch. Federation runs when one is set and not otherwise,
// because the alternative -- an unauthenticated directory reachable from a network -- lets
// anyone redirect a topic's subscribers. Requiring a port as well was the wrong shape: it
// meant the common case (one key, default port) started nothing and said nothing.
var cluster_key: [64]u8 = @splat(0);
var cluster_key_len: usize = 0;

const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

// Bumped whenever the directory changes structurally, and used as a futex word so peer
// connectors wake at once instead of waiting out the anti-entropy interval.
//
// Only *structural* changes count: a new topic, a moved endpoint, an unpub, or an entry
// learned from one peer that the others have not seen. Ordinary refreshes and subscriber
// counts deliberately do not, because every publisher refreshes every probe interval and
// signalling those would turn a 5 s round into a continuous push storm. Anti-entropy
// carries them instead, and 5 s is comfortably inside the 30 s a remote entry is served
// for, so liveness never lapses.
var fed_change_seq: std.atomic.Value(u32) = .init(0);

// Entries applied from peers that dialed US. They belong to no configured peer -- we never
// chose to talk to them -- so they cannot be attributed in the per-peer counters, and
// leaving them out entirely made `peers` report "learned 0" on a node whose whole
// directory had arrived that way.
var inbound_applied: atomic64.Value = .init(0);

pub fn notifyChange() void {
    // `enabled()`, not the port: with a port but no key nothing is waiting on this word,
    // so the bump and the futexWake syscall were spent on nobody -- and federation off is
    // the common case, with every publisher refresh landing here.
    if (!enabled()) return;
    _ = fed_change_seq.fetchAdd(1, .monotonic);
    qnnt.io.futexWake(u32, &fed_change_seq.raw, std.math.maxInt(u32));
}

// Wait for the next change, the anti-entropy deadline, or shutdown -- whichever comes
// first. `observed` must be read BEFORE the work that precedes the wait, so a change
// landing during that work is not slept through: the futex returns immediately when the
// word has already moved on.
fn waitForChangeOrDeadline(observed: u32, ms: u64) bool {
    if (qnnt.isShuttingDown()) return false;
    qnnt.io.futexWaitTimeout(u32, &fed_change_seq.raw, observed, .{ .duration = .{
        .raw = Io.Duration.fromMilliseconds(@intCast(ms)),
        .clock = .awake,
    } }) catch {};
    return !qnnt.isShuttingDown();
}

/// Port for the federation listener; defaults to `default_port`. Passing 0 disables
/// federation outright, whatever key is set.
pub fn setPort(port: u16) bool {
    if (qnnt.node_running) return false;
    federation_port = port;
    return true;
}

/// Pre-shared key shared by every node in the cluster. Required for federation.
pub fn setClusterKey(key: []const u8) bool {
    if (qnnt.node_running or key.len == 0 or key.len > cluster_key.len) return false;
    @memcpy(cluster_key[0..key.len], key);
    cluster_key_len = key.len;
    return true;
}

/// Back to "federation off, no peers, default port": for tests outside this file, which
/// cannot reach the globals. Only while no node runs.
pub fn resetForTests() void {
    std.debug.assert(!qnnt.node_running);
    cluster_key_len = 0;
    peer_count = 0;
    federation_port = default_port;
}

/// Add a peer to dial.
///
/// `host` is an IPv4 or IPv6 literal, or a hostname -- resolved through libc, so /etc/hosts,
/// resolv.conf, mDNS and search domains all apply. A name is stored as written and resolved
/// again on every dial attempt, so a peer that changes address, or a name that does not
/// resolve until the network comes up, needs no restart. Resolution failures are reported by
/// the connector, named: `UnknownHost` for a name that does not exist,
/// `TemporaryResolveFailure` for one worth retrying.
///
/// Peer lists need not be symmetric or complete: an entry learned from one peer is
/// re-advertised to the others with its origin preserved, so a chain converges too.
pub fn addPeer(host: []const u8, port: u16) bool {
    if (qnnt.node_running or peer_count == max_peers or host.len == 0) return false;
    if (host.len > fed_peers[0].host.len) return false;

    // Built in its slot rather than copied in, so no Peer is ever copied; see Peer.live.
    const peer = &fed_peers[peer_count];
    peer.* = .{};
    @memcpy(peer.host[0..host.len], host);
    peer.host_len = host.len;
    peer.port = if (port == 0) federation_port else port;
    peer_count += 1;
    return true;
}

/// Whether federation will actually run: a key to authenticate with, and a port to listen
/// on. Asked by `bindText`, so a node with no key keeps its sockets on loopback and
/// exposes nothing.
pub fn enabled() bool {
    return cluster_key_len != 0 and federation_port != 0;
}

// ---------------------------------------------------------------- applying entries

// One entry as it travels between hosts. `host` empty means "you decide": the receiver
// fills in the address it reached the sender on, which is the whole NAT story. The line
// format, both ways, is in lib/proto/fed_entry.zig, shared with the microcontroller core.
const RemoteEntry = proto.FedEntry;

/// The fields of a `fed-entry` line after its verb.
const parseFedEntry = proto.FedEntry.parseFields;

// Returns true if the directory changed, which is what phase 4's push-on-change will key
// off. `observed_host` is the address we reached the sender on, used when the entry
// declines to name one.
/// Merge one entry a peer told us about. True when the directory actually changed.
///
/// The epoch bump is here rather than at the three call sites because forgetting it at one
/// of them is invisible: the entry is in the directory, `qnnt-ls` shows it, and only the
/// things that poll for CHANGE -- a pattern subscription, a standby's mirror -- quietly
/// never see it.
fn applyRemoteEntry(entry: RemoteEntry, observed_host: []const u8) !bool {
    const outcome = try applyRemoteEntryLocked(entry, observed_host);
    // Outside the lock. It only bumps a counter today, but the directory mutex is the one
    // lock everything here contends for and nothing that can be done outside it should be
    // done inside it.
    if (outcome != .unchanged) qnnt.bumpDirectoryEpoch();
    // The topic's publisher is somewhere else now. A publisher that restarts cleanly has
    // closed its connections, so this node's subscribers are already re-resolving; one that
    // rebooted -- a microcontroller after a reset, a host after a power cut -- never said
    // so, and a subscriber blocked reading a half-open connection would wait for ever.
    if (outcome == .moved) qnnt.breakSubscriptionsTo(entry.topic);
    return outcome != .unchanged;
}

const Outcome = enum { unchanged, changed, moved };

fn applyRemoteEntryLocked(entry: RemoteEntry, observed_host: []const u8) !Outcome {
    // Never take our own entries back from a peer: we are authoritative for them, and
    // accepting them would let a stale copy overwrite the live one.
    if (std.mem.eql(u8, &entry.origin, &qnnt.node_id)) return .unchanged;

    const host = if (entry.host.len == 0) observed_host else entry.host;
    var endpoint = resolve.parseLiteral(host, entry.port) catch return .unchanged;
    endpoint.setPort(entry.port);

    const now_us: u64 = @intCast(qnnt.nowMicrosFn());

    qnnt.directory_mutex.lockUncancelable(qnnt.io);
    defer qnnt.directory_mutex.unlock(qnnt.io);

    const gop = try qnnt.directory.getOrPut(entry.topic);
    if (!gop.found_existing) {
        gop.key_ptr.* = allocator.dupe(u8, entry.topic) catch |err| {
            _ = qnnt.directory.remove(entry.topic);
            return err;
        };
        gop.value_ptr.* = .{
            .endpoint = endpoint,
            .first_us = now_us,
            .last_us = now_us,
            .peers = .empty,
            .peers_us = if (entry.subs > 0) now_us else 0,
            .pending = .empty,
            .origin = entry.origin,
            .version = entry.version,
            .learned_us = now_us,
            .conflict_us = 0,
            // Learned from a peer, so its port is on THAT host and says nothing about what
            // is bound here. The publisher port allocator has to know the difference.
            .local = false,
            .kind = entry.kind,
            .stream = entry.stream,
        };
        // Subscriber detail is not federated -- only the count, recorded by padding the
        // peer list with placeholders. Detail stays with the host that owns it and is
        // fetched on demand, rather than multiplying every sync by the subscriber count.
        try setRemoteSubCount(gop.value_ptr, entry.subs, endpoint);
        return .changed;
    }

    const held = gop.value_ptr;
    const moved = !std.meta.eql(held.endpoint, endpoint);

    // Same origin: accept only a newer version. Comparing versions from one origin is
    // safe whatever the clock skew between hosts, and it is also what stops an update
    // circulating around a mesh forever.
    //
    // One exception: a LOWER version once the held entry has expired. That is what an
    // origin whose clock went backwards looks like -- a host stepped by NTP, or a
    // microcontroller that rebooted without a real-time clock and keeps its NodeId --
    // and refusing it held the topic against its own live owner until the forget window,
    // five minutes later. Strictly lower, never equal: an expired entry still served by a
    // host that learned it later comes back at the SAME version, and taking that would
    // renew a dead publisher's lease hop after hop, which is what expiry exists to end.
    if (std.mem.eql(u8, &held.origin, &entry.origin)) {
        const restarted = entry.version < held.version and !entryIsServable(held, now_us);
        if (entry.version <= held.version and !restarted) return .unchanged;
        held.endpoint = endpoint;
        held.version = entry.version;
        held.last_us = now_us;
        held.learned_us = now_us;
        held.kind = entry.kind;
        held.stream = entry.stream;
        try setRemoteSubCount(held, entry.subs, endpoint);
        return if (moved) .moved else .changed;
    }

    // A different origin already holds this topic. First registration wins -- but only
    // against a claimant that is still there. An entry past its serve window is one whose
    // origin has stopped refreshing it, so it is not a rival any more, and preferring it
    // black-holes the topic until the forget window expires: a publisher that restarts
    // gets a new NodeId, so its own topic is held against it by the corpse of its previous
    // process, and remote subscribers are told "expired" for minutes while a live
    // publisher announces itself unheard.
    if (!entryIsServable(held, now_us)) {
        held.origin = entry.origin;
        held.endpoint = endpoint;
        held.version = entry.version;
        held.last_us = now_us;
        held.learned_us = now_us;
        held.conflict_us = now_us;
        held.local = false;
        held.kind = entry.kind;
        held.stream = entry.stream;
        try setRemoteSubCount(held, entry.subs, endpoint);
        return if (moved) .moved else .changed;
    }

    // Both are live: first wins, and the clash is recorded so `list` shows it rather than
    // silently hiding a publisher.
    held.conflict_us = now_us;
    return .unchanged;
}

// The count is all that federates, so the list is filled with placeholders carrying the
// publisher's endpoint. `subs <topic>` on a remote topic proxies to the owner for detail.
fn setRemoteSubCount(entry: *TopicEntry, count: u32, endpoint: net.IpAddress) !void {
    entry.peers.clearRetainingCapacity();
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        try entry.peers.append(allocator, .{
            .address = endpoint,
            .connected_us = 0,
            .messages = 0,
        });
    }
    entry.peers_us = @intCast(qnnt.nowMicrosFn());
}

// ---------------------------------------------------------------- serialising

/// Serialise the directory as `fed-entry` lines.
///
/// Public because the host-local mirror uses it too: a standby pulling the directory from
/// the elected registry wants exactly what a federation peer wants, and for the same
/// reasons -- origin preserved so the standby never claims authorship, version so a merge
/// can be ordered, and unservable entries skipped so a dead address is not taught onward.
pub fn writeFedEntries(buffer: *std.ArrayList(u8)) !void {
    return writeFedEntriesMatching(buffer, null);
}

fn matchesAny(globs: []const []const u8, topic: []const u8) bool {
    for (globs) |glob| if (topics.globMatch(glob, topic)) return true;
    return false;
}

/// As `writeFedEntries`, keeping only topics that match one of `patterns` (globs, as for
/// pattern subscriptions). Null keeps everything.
fn writeFedEntriesMatching(buffer: *std.ArrayList(u8), patterns: ?[]const []const u8) !void {
    qnnt.directory_mutex.lockUncancelable(qnnt.io);
    defer qnnt.directory_mutex.unlock(qnnt.io);

    const now_us: u64 = @intCast(qnnt.nowMicrosFn());

    var it = qnnt.directory.iterator();
    while (it.next()) |kv| {
        const entry = kv.value_ptr;

        // Never pass on an entry we would refuse to serve. Without this a registry keeps
        // re-teaching peers an address it already considers expired, and because a peer
        // hearing it for the first time starts its own lease from now, a dead publisher's
        // address can be handed out indefinitely -- each hop renewing what the lease was
        // there to end. `sub` has always applied this test; gossip has to apply it too.
        if (!entryIsServable(entry, now_us)) continue;
        if (patterns) |globs| if (!matchesAny(globs, kv.key_ptr.*)) continue;

        // Ours: name a host only if one was configured. Left empty, the peer substitutes
        // the address it reached us on -- which is the address that works for it, and is
        // knowable even when our own public address is not.
        const is_local = std.mem.eql(u8, &entry.origin, &qnnt.node_id);
        var host_buf: [resolve.max_host_text]u8 = undefined;
        const host: []const u8 = if (is_local)
            (if (qnnt.advertise_len == 0) "" else qnnt.advertiseText())
        else
            // Learned from someone else: pass on the address we resolved for them, since
            // our own connection address says nothing about a third party.
            // Host only: the port travels as its own field. Formatting the whole address
            // and trimming at the last colon used to leave an IPv6 address as "[::1]",
            // which the receiving side's parser then rejected -- third-party IPv6 entries
            // never propagated.
            resolve.hostText(entry.endpoint, &host_buf);

        // The 7th field is the entry kind, appended rather than inserted: a peer running
        // an older build reads six fields and ignores the rest, and the parser defaults a
        // missing one to `.topic`. So responders propagate to peers that understand them
        // and are simply invisible to those that do not, in both directions.
        const line: RemoteEntry = .{
            .origin = entry.origin,
            .version = entry.version,
            .topic = kv.key_ptr.*,
            .host = host, // empty is written as "-"
            .port = entry.endpoint.getPort(),
            .subs = std.math.cast(u32, entry.peers.items.len) orelse std.math.maxInt(u32),
            .kind = entry.kind,
            // The 8th, appended the same way: an older peer drops it, and its subscribers,
            // which would not say `hello` anyway, never miss it.
            .stream = entry.stream,
        };
        try buffer.print(allocator, "{f}\n", .{line});
    }
}

/// Merge a block of `fed-entry` lines into the directory. Returns how many changed it.
///
/// The host-local mirror's receiving half. It is the same parse-and-merge the federation
/// exchange does, so a standby inherits the whole merge policy for free: it will not take
/// back its own entries, a newer version from one origin wins, and a rival origin cannot
/// steal a live topic. What it is NOT is a second copy of that policy.
pub fn applyMirrorEntries(text: []const u8, observed_host: []const u8) u64 {
    var applied: u64 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, qnnt.comment_prefix)) continue;
        var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
        const verb = it.next() orelse continue;

        // The holder's publisher port range, so a standby that takes the role can still
        // arbitrate. Adopted only when this node has none of its own: a locally configured
        // range is the operator's statement about this machine's firewall and is never
        // overridden by what a peer happens to be running.
        if (qnnt.eqlAny(verb, &.{"mirror-ports"})) {
            const low = std.fmt.parseInt(u16, it.next() orelse continue, 10) catch continue;
            const high = std.fmt.parseInt(u16, it.next() orelse continue, 10) catch continue;
            if (!qnnt.publisherPortsConfigured()) _ = qnnt.setPublisherPortsFn(low, high);
            continue;
        }

        if (!qnnt.eqlAny(verb, &.{"fed-entry"})) continue;
        const entry = parseFedEntry(&it) orelse continue;
        if (applyRemoteEntry(entry, observed_host) catch false) applied += 1;
    }
    return applied;
}

// ---------------------------------------------------------------- listener side

const max_sync_patterns = 16;

/// This host's real clock in microseconds: the clock entry versions come from, and the one
/// a time exchange hands out.
fn realNowUs() u64 {
    return @intCast(@max(0, qnnt.nowMicrosFn()));
}

/// The gateway's half of a time exchange: `t2` from when the request arrived, `t3` now,
/// just before the reply is written, signed over both nonces.
fn signedTime(session: *const FedSession, client_nonce: fed_time.Nonce) fed_time.Reply {
    const t3 = realNowUs();
    return fed_time.reply(cluster_key[0..cluster_key_len], session.nonce, client_nonce, session.request_us, @max(t3, session.request_us));
}

const FedSession = struct {
    authenticated: bool = false,
    nonce: [16]u8 = @splat(0),
    /// This host's real clock when the line being answered arrived: `t2` of a time
    /// exchange. Taken by the reader, before parsing, so it is as close to the wire as
    /// this side gets.
    request_us: u64 = 0,
    observed_host: [46]u8 = @splat(0),
    observed_len: usize = 0,

    fn observed(s: *const FedSession) []const u8 {
        return s.observed_host[0..s.observed_len];
    }
};

fn fedCommand(session: *FedSession, command: []const u8) !Reply {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, command, " \t\r\n");
    const verb = it.next() orelse return qnnt.ownedReply(&buffer);

    // Nothing but authentication is served until authentication succeeds. The verb set
    // here is deliberately tiny: no `list`, no `unpub`, no human commands.
    if (!session.authenticated) {
        if (!qnnt.eqlAny(verb, &.{"fed-auth"})) return qnnt.errorReply(&buffer, "unauthenticated");

        const mac_text = it.next() orelse return qnnt.errorReply(&buffer, "usage: fed-auth <hmac>");
        var expected: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&expected, &session.nonce, cluster_key[0..cluster_key_len]);

        var got: [Hmac.mac_length]u8 = undefined;
        if (mac_text.len != got.len * 2) return qnnt.errorReply(&buffer, "bad mac");
        _ = std.fmt.hexToBytes(&got, mac_text) catch return qnnt.errorReply(&buffer, "bad mac");

        // Constant-time, so a wrong key cannot be recovered a byte at a time by timing.
        if (!std.crypto.timing_safe.eql([Hmac.mac_length]u8, expected, got)) {
            return qnnt.errorReply(&buffer, "bad mac");
        }
        session.authenticated = true;

        // A peer that sent its own nonce wants the time, signed: a bare `ok` otherwise,
        // which is all an older peer reads. See lib/proto/fed_time.zig.
        if (fed_time.parseClientNonce(&it)) |client_nonce| {
            try buffer.print(allocator, "ok {f}\n", .{signedTime(session, client_nonce)});
        } else {
            try buffer.print(allocator, "ok\n", .{});
        }
        return qnnt.ownedReply(&buffer);
    }

    if (qnnt.eqlAny(verb, &.{"fed-hello"})) {
        var id_buf: [32]u8 = undefined;
        try buffer.print(allocator, "fed-hello {s}\n", .{qnnt.formatNodeId(&id_buf, qnnt.node_id)});
        // Reflexive hint: tells a node behind a gateway how it appears from here, which
        // is the only way it can learn its own public address.
        try buffer.print(allocator, "# observed {s}\n", .{session.observed()});
    } else if (qnnt.eqlAny(verb, &.{"fed-sync"})) {
        try writeFedEntries(&buffer);
    } else if (qnnt.eqlAny(verb, &.{"fed-sync-for"})) {
        // Only the entries a peer asked for, by glob: a microcontroller leaf wants the few
        // topics it subscribes to, not the whole directory every round over a slow link.
        var patterns: [max_sync_patterns][]const u8 = undefined;
        var count: usize = 0;
        while (it.next()) |pattern| {
            if (count == patterns.len) return qnnt.errorReply(&buffer, "fed-sync-for takes at most 16 patterns");
            patterns[count] = pattern;
            count += 1;
        }
        if (count == 0) return qnnt.errorReply(&buffer, "usage: fed-sync-for <glob> [<glob> ...]");
        try writeFedEntriesMatching(&buffer, patterns[0..count]);
    } else if (qnnt.eqlAny(verb, &.{fed_time.refresh_verb})) {
        const client_nonce = fed_time.parseNonceHex(it.next() orelse "") orelse
            return qnnt.errorReply(&buffer, "usage: fed-time <nonce, 32 hex digits>");
        try buffer.print(allocator, "{s} {f}\n", .{ fed_time.refresh_verb, signedTime(session, client_nonce) });
    } else if (qnnt.eqlAny(verb, &.{"fed-entry"})) {
        const entry = parseFedEntry(&it) orelse return qnnt.errorReply(&buffer, "malformed fed-entry");
        // Counted, because this is the only evidence a node has that a peer which dialled
        // *in* is teaching it anything: such a peer is not in its own peer list and so has
        // no row of its own in `peers`. Without the increment the command claimed nothing
        // had been applied while the directory was visibly full of that peer's entries.
        if (applyRemoteEntry(entry, session.observed()) catch false) {
            _ = inbound_applied.fetchAdd(1, .monotonic);
            // And wake our own connectors, so what a peer pushed to us is relayed onward
            // at once instead of waiting for the anti-entropy deadline.
            //
            // Without this the only notifications came from a node's OWN outbound
            // exchanges and its own publishers, so a host that learned an entry by being
            // pushed to sat on it until its 5s timer. One hop hid that -- in a star or a
            // mesh every host hears the publisher directly and nothing needs relaying --
            // but a chain paid it per hop.
            //
            // Traced in containers on a five-host ring, publisher to third host:
            //
            //   without   5119ms   1252ms   5597ms     <- the 5s deadline, not a wake
            //   with       767ms   1050ms   1162ms
            //
            // It also explains the topology harness's own numbers: a ring converged in
            // 2.7s where a star and a mesh took 0.4s, which was read at the time as the
            // cost of relaying rather than as a missing notification.
            notifyChange();
        }
        try buffer.print(allocator, "ok\n", .{});
    } else if (qnnt.eqlAny(verb, &.{"ping"})) {
        try buffer.print(allocator, "pong\n", .{});
    } else {
        try buffer.print(allocator, "error: unknown federation command '{s}'\n", .{verb});
    }

    return qnnt.ownedReply(&buffer);
}

fn handleFederationClient(client: Stream) !void {
    defer client.close(qnnt.io);
    if (!qnnt.trackSocket(client.socket, .stream)) return;
    defer qnnt.untrackSocket(client.socket);

    var session: FedSession = .{};

    // Whoever connected is, by definition, reachable at this address from here. It is the
    // fallback host for any entry they send without naming one.
    var host_buf: [46]u8 = undefined;
    const peer_text = std.fmt.bufPrint(&host_buf, "{f}", .{client.socket.address}) catch "";
    const colon = std.mem.lastIndexOfScalar(u8, peer_text, ':') orelse peer_text.len;
    session.observed_len = @min(colon, session.observed_host.len);
    @memcpy(session.observed_host[0..session.observed_len], peer_text[0..session.observed_len]);

    var rbuf: [4096]u8 = undefined;
    var reader = client.reader(qnnt.io, &rbuf);
    var writer = client.writer(qnnt.io, &.{});

    // A fresh nonce per connection, so a captured mac cannot be replayed.
    qnnt.io.random(&session.nonce);
    // "fed-nonce " + 32 hex + newline: 43 bytes. Sized at 64 rather than the hex length,
    // which was the original bug -- bufPrint failed and the connection closed mute.
    var nonce_hex: [64]u8 = undefined;
    try writer.interface.writeAll(try std.fmt.bufPrint(&nonce_hex, "fed-nonce {x}\n", .{session.nonce}));
    try writer.interface.writeAll(qnnt.response_terminator);

    while (!qnnt.isShuttingDown()) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => return, // peer gone, cleanly or not
            error.StreamTooLong => {
                try writer.interface.writeAll("error: line too long\n");
                try writer.interface.writeAll(qnnt.response_terminator);
                _ = reader.interface.discardDelimiterInclusive('\n') catch return;
                continue;
            },
        };

        session.request_us = realNowUs();
        const reply = try fedCommand(&session, line);
        defer allocator.free(reply.text);
        try writer.interface.writeAll(reply.text);

        // ALWAYS terminated, unlike the registry port. There, an empty reply means "you
        // pressed Enter, I have nothing to say" and staying silent is a courtesy to a
        // human. Here an empty reply is a real answer -- "I hold no entries" -- and
        // withholding the terminator leaves the peer blocked forever waiting for it.
        // That courtesy leaking into a machine protocol is exactly what hung the first
        // federation between two nodes that both started with empty directories.
        try writer.interface.writeAll(qnnt.response_terminator);
    }
}

fn listenerRun() void {
    while (!qnnt.isShuttingDown()) {
        const addr: net.IpAddress = net.IpAddress.parse(qnnt.bindText(), federation_port) catch |err| {
            std.debug.print("federation address parse failed: {}\n", .{err});
            return;
        };

        // SO_REUSEADDR here too, for the same reason as the registry: a restart must not
        // be locked out by a TIME_WAIT socket left by the previous listener.
        var server = qnnt.listenExclusiveOn(addr) catch |err| {
            std.debug.print(
                "federation listen on {s}:{d} failed: {} -- another node here already " ++
                    "holds it; give each one its own QNNT_FEDERATION_PORT\n",
                .{ qnnt.bindText(), federation_port, err },
            );
            if (!qnnt.sleepMsInterruptible(qnnt.registry_probe_interval_ms)) return;
            continue;
        };
        defer server.deinit(qnnt.io);

        if (!qnnt.trackSocket(server.socket, .listener)) return;
        defer qnnt.untrackSocket(server.socket);

        std.debug.print("federation listening on {s}:{d}\n", .{ qnnt.bindText(), federation_port });

        while (true) {
            const client = server.accept(qnnt.io) catch {
                if (qnnt.isShuttingDown()) return;
                break;
            };
            if (qnnt.isShuttingDown()) {
                client.close(qnnt.io);
                return;
            }
            if (!qnnt.spawnHandler(handleFederationClient, .{client})) {
                client.close(qnnt.io);
                if (qnnt.isShuttingDown()) return;
            }
        }
    }
}

// ---------------------------------------------------------------- connector side

fn peerConnectorRun(index: usize) void {
    const peer = &fed_peers[index];

    var backoff_ms: u64 = 500;
    var announced_failure = false;

    while (!qnnt.isShuttingDown()) {
        _ = peer.live().attempts.fetchAdd(1, .monotonic);

        // One connection, many exchanges. Reconnecting per round would put a connect and
        // a TIME_WAIT socket on every change, which is exactly the churn that once left
        // the registry port unbindable.
        if (serveePeer(peer, &announced_failure)) |_| {
            backoff_ms = 500;
        } else |err| {
            peer.live().connected.store(false, .monotonic);
            if (!announced_failure) {
                std.debug.print("federation: {s}:{d} unreachable ({}); retrying\n", .{
                    peer.hostText(), peer.port, err,
                });
                announced_failure = true;
            }
            if (!qnnt.sleepMsInterruptible(backoff_ms)) return;
            backoff_ms = @min(backoff_ms * 2, 30_000);
        }
    }
}

const SyncError = resolve.Error || error{
    ConnectFailed,
    ShuttingDown,
    NoNonce,
    AuthRejected,
    HelloFailed,
    PushRejected,
    SyncFailed,
    TimeFailed,
};

// Connect, authenticate, then exchange until the connection breaks or we are asked to
// stop. Returns an error naming the step that failed, which is what the caller logs.
fn serveePeer(peer: *Peer, announced_failure: *bool) SyncError!void {
    // Resolved per attempt, not once at configuration time, so a peer that moves is
    // followed. This blocks the connector thread for as long as the system resolver takes.
    const addr = try resolve.resolve(peer.hostText(), peer.port);
    var conn = addr.connect(qnnt.io, .{ .mode = .stream }) catch return error.ConnectFailed;
    defer conn.close(qnnt.io);

    if (!qnnt.trackSocket(conn.socket, .stream)) return error.ShuttingDown;
    defer qnnt.untrackSocket(conn.socket);

    var rbuf: [8192]u8 = undefined;
    var reader = conn.reader(qnnt.io, &rbuf);
    var writer = conn.writer(qnnt.io, &.{});

    // The address we dialed is the address that works for us, so it is what we attribute
    // this peer's own entries to when they decline to name a host.
    //
    // It has to be the RESOLVED address in numeric form, never the configured text: this
    // string is written into the directory as an entry's host and every node that reads it
    // back -- including nodes that never heard the name -- parses it as a literal. A
    // hostname here would make the peer's entries undialable everywhere.
    var observed_buf: [resolve.max_host_text]u8 = undefined;
    const observed = resolve.hostText(addr, &observed_buf);

    const auth = try authenticate(&reader.interface, &writer.interface);
    recordClock(peer, auth.clock);

    writer.interface.writeAll("fed-hello\n") catch return error.HelloFailed;
    _ = readFedLine(&reader.interface) orelse return error.HelloFailed;
    drainToTerminator(&reader.interface);

    // Announce a first connection and a recovery, but not every reconnect in a flapping
    // loop -- the failure side is already rate-limited the same way.
    if (announced_failure.* or peer.live().last_sync_us.load(.monotonic) == 0) {
        // Naming the resolved address too, when the peer was configured as a name: which
        // address a name landed on is the first thing worth knowing when a peer that
        // "should" be reachable is not.
        if (std.mem.eql(u8, observed, peer.hostText())) {
            std.debug.print("federation: synced with {s}:{d}\n", .{ peer.hostText(), peer.port });
        } else {
            std.debug.print("federation: synced with {s}:{d} ({s})\n", .{
                peer.hostText(), peer.port, observed,
            });
        }
        announced_failure.* = false;
    }

    while (!qnnt.isShuttingDown()) {
        // Read the change counter BEFORE exchanging, so a change arriving during the
        // exchange makes the wait below return at once rather than being slept through.
        const observed_seq = fed_change_seq.load(.monotonic);

        try exchangeWithPeer(peer, &reader.interface, &writer.interface, observed);
        if (auth.clock != null) {
            var client_nonce: fed_time.Nonce = undefined;
            qnnt.io.random(&client_nonce);
            const s = try refreshTime(&reader.interface, &writer.interface, cluster_key[0..cluster_key_len], auth.server_nonce, client_nonce, &realNowUs);
            recordClock(peer, s);
        }

        peer.live().connected.store(true, .monotonic);
        peer.live().last_sync_us.store(@intCast(qnnt.nowMicrosFn()), .monotonic);

        // Wakes on the next local change, on the anti-entropy deadline, or on shutdown.
        if (!waitForChangeOrDeadline(observed_seq, fed_sync_interval_ms)) return;
    }
}

const AuthOutcome = struct {
    server_nonce: fed_time.Nonce,
    /// The first clock sample, or null when the peer predates the time exchange.
    clock: ?fed_time.Sample,
};

fn authenticate(reader: *Io.Reader, writer: *Io.Writer) SyncError!AuthOutcome {
    var client_nonce: fed_time.Nonce = undefined;
    qnnt.io.random(&client_nonce);
    return authenticateWith(reader, writer, cluster_key[0..cluster_key_len], client_nonce, &realNowUs);
}

/// The connector's half of the handshake, with the key, our nonce and our clock passed in
/// so a test can script the gateway's side and skew its clock.
///
/// We prove the key as always, and send a nonce of our own. A gateway that knows the time
/// exchange answers with its clock signed over both nonces, which proves IT holds the key
/// too, and gives the first sample. A bare `ok` is an older gateway and is accepted as
/// before. A signature that does not verify is refused: whoever sent it either lacks the
/// key or altered the reply.
fn authenticateWith(
    reader: *Io.Reader,
    writer: *Io.Writer,
    key: []const u8,
    client_nonce: fed_time.Nonce,
    now: *const fn () u64,
) SyncError!AuthOutcome {
    const nonce_line = readFedLine(reader) orelse return error.NoNonce;
    var it = std.mem.tokenizeAny(u8, nonce_line, " \t\r\n");
    if (!qnnt.eqlAny(it.next() orelse return error.NoNonce, &.{"fed-nonce"})) return error.NoNonce;
    const server_nonce = fed_time.parseNonceHex(it.next() orelse return error.NoNonce) orelse return error.NoNonce;
    drainToTerminator(reader);

    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, &server_nonce, key);

    var line: [200]u8 = undefined;
    const auth = std.fmt.bufPrint(&line, "fed-auth {x} cn={x}\n", .{ mac, client_nonce }) catch return error.AuthRejected;
    const t1 = now();
    writer.writeAll(auth) catch return error.AuthRejected;

    const reply_line = readFedLine(reader) orelse return error.AuthRejected;
    const t4 = now();
    var reply_it = std.mem.tokenizeAny(u8, reply_line, " \t\r\n");
    const ok = std.mem.eql(u8, reply_it.next() orelse "", "ok");
    const clock: ?fed_time.Sample = if (!ok) null else if (fed_time.Reply.parseFields(&reply_it)) |r| blk: {
        if (!fed_time.verify(key, server_nonce, client_nonce, r)) {
            drainToTerminator(reader);
            return error.AuthRejected;
        }
        break :blk fed_time.sample(t1, r, t4);
    } else null;
    drainToTerminator(reader);
    if (!ok) return error.AuthRejected;
    return .{ .server_nonce = server_nonce, .clock = clock };
}

/// One `fed-time` exchange on an authenticated connection. An error reply means the peer
/// stopped answering it, which only a downgrade mid-connection could cause; a signature
/// that does not verify is refused as in the handshake.
fn refreshTime(
    reader: *Io.Reader,
    writer: *Io.Writer,
    key: []const u8,
    server_nonce: fed_time.Nonce,
    client_nonce: fed_time.Nonce,
    now: *const fn () u64,
) SyncError!fed_time.Sample {
    var line: [80]u8 = undefined;
    const request = std.fmt.bufPrint(&line, "{s} {x}\n", .{ fed_time.refresh_verb, client_nonce }) catch return error.TimeFailed;
    const t1 = now();
    writer.writeAll(request) catch return error.TimeFailed;

    const reply_line = readFedLine(reader) orelse return error.TimeFailed;
    const t4 = now();
    var it = std.mem.tokenizeAny(u8, reply_line, " \t\r\n");
    const verb_ok = std.mem.eql(u8, it.next() orelse "", fed_time.refresh_verb);
    const r = if (verb_ok) fed_time.Reply.parseFields(&it) else null;
    drainToTerminator(reader);
    const reply = r orelse return error.TimeFailed;
    if (!fed_time.verify(key, server_nonce, client_nonce, reply)) return error.TimeFailed;
    return fed_time.sample(t1, reply, t4);
}

/// Fold a sample into the peer's filter and publish the best one for `peers`. Null means
/// the peer has no time to give.
fn recordClock(peer: *Peer, sample: ?fed_time.Sample) void {
    const status = peer.live();
    const s = sample orelse {
        status.clock_state.store(.unsupported, .monotonic);
        return;
    };
    peer.clock.add(s);
    const best = peer.clock.best() orelse return;
    status.clock_offset_us.store(@bitCast(best.offset_us), .monotonic);
    status.clock_bound_us.store(best.errorBoundUs(), .monotonic);
    status.clock_state.store(.measured, .monotonic);
}

// Push what we hold, then pull what they hold. Both directions every round, so neither
// side needs the pushes to have been delivered reliably.
fn exchangeWithPeer(
    peer: *Peer,
    reader: *Io.Reader,
    writer: *Io.Writer,
    observed: []const u8,
) SyncError!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    writeFedEntries(&out) catch return error.PushRejected;

    var lines = std.mem.tokenizeScalar(u8, out.items, '\n');
    while (lines.next()) |entry_line| {
        writer.writeAll(entry_line) catch return error.PushRejected;
        writer.writeAll("\n") catch return error.PushRejected;
        if (!expectOk(reader)) return error.PushRejected;
    }

    writer.writeAll("fed-sync\n") catch return error.SyncFailed;
    var learned: u64 = 0;
    while (true) {
        const line = readFedLineRaw(reader) orelse return error.SyncFailed;
        if (std.mem.startsWith(u8, line, qnnt.comment_prefix)) {
            if (std.mem.startsWith(u8, line, "# end")) break;
            continue;
        }
        var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
        if (!qnnt.eqlAny(it.next() orelse continue, &.{"fed-entry"})) continue;
        const entry = parseFedEntry(&it) orelse continue;
        if (applyRemoteEntry(entry, observed) catch false) learned += 1;
    }

    if (learned > 0) {
        _ = peer.live().learned.fetchAdd(learned, .monotonic);
        // Something new arrived, so the OTHER peers have not seen it either. Relaying is
        // what lets a partial peer list converge; it cannot loop, because a peer that
        // already holds this version rejects it and relays nothing further.
        notifyChange();
    }
}

// Reads the next line that is not commentary, so the '#' convention works the same way
// on the federation port as it does for a human on the registry port.
fn readFedLine(reader: *Io.Reader) ?[]const u8 {
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch return null;
        if (!std.mem.startsWith(u8, line, qnnt.comment_prefix)) return line;
    }
}

fn readFedLineRaw(reader: *Io.Reader) ?[]const u8 {
    return reader.takeDelimiterInclusive('\n') catch null;
}

// Consumes through the reply terminator, so the next read starts on a reply boundary.
fn drainToTerminator(reader: *Io.Reader) void {
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch return;
        if (std.mem.startsWith(u8, line, "# end")) return;
    }
}

fn expectOk(reader: *Io.Reader) bool {
    const line = readFedLine(reader) orelse return false;
    const ok = std.mem.startsWith(u8, line, "ok");
    drainToTerminator(reader);
    return ok;
}

// ---------------------------------------------------------------- expiry

// Remote entries age out; local ones keep the existing behaviour of going stale but still
// being served, because a local publisher going quiet is the local operator's business.
fn sweepRun() void {
    while (!qnnt.isShuttingDown()) {
        if (!qnnt.sleepMsInterruptible(1000)) return;

        const now_us: u64 = @intCast(qnnt.nowMicrosFn());

        qnnt.directory_mutex.lockUncancelable(qnnt.io);
        defer qnnt.directory_mutex.unlock(qnnt.io);

        var doomed: [64][]const u8 = undefined;
        var doomed_count: usize = 0;

        var it = qnnt.directory.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, &kv.value_ptr.origin, &qnnt.node_id)) continue;
            if (now_us -| kv.value_ptr.learned_us > fed_forget_after_us) {
                if (doomed_count < doomed.len) {
                    doomed[doomed_count] = kv.key_ptr.*;
                    doomed_count += 1;
                }
            }
        }

        // Removed after iterating: mutating a hash map mid-iteration invalidates it.
        for (doomed[0..doomed_count]) |key| {
            if (qnnt.directory.fetchRemove(key)) |kv| {
                var entry = kv.value;
                entry.peers.deinit(allocator);
                entry.pending.deinit(allocator);
                allocator.free(kv.key);
            }
        }
    }
}

/// True when a remote entry is too stale to hand out. Local entries are always served.
// Federation state, on the loopback interface only. Whether a peer is reachable, and how
// much it has taught us, is the first thing to look at when a topic fails to appear.
pub fn writePeerList(buffer: *std.ArrayList(u8)) !void {
    // Gated on `enabled()`, not on the port. The cluster key became the switch and the
    // port gained a default, which left this testing a condition that can no longer be
    // false: a node with no key reported "listening on 2223" while nothing was listening.
    // `status` was already right, which is why only `peers` lied.
    if (!enabled()) {
        if (cluster_key_len == 0) {
            try buffer.print(allocator,
                "# federation disabled: no cluster key (set QNNT_CLUSTER_KEY to enable it)\n",
                .{});
        } else {
            try buffer.print(allocator, "# federation disabled: port set to 0\n", .{});
        }
        // Still worth showing: a peer list configured before the key was forgotten is
        // exactly the mistake this command should make visible.
        if (peer_count != 0) {
            try buffer.print(allocator, "# {d} peer(s) configured but not dialled\n", .{peer_count});
        }
        return;
    }

    if (peer_count == 0) {
        try buffer.print(allocator, "# listening on {d}, no peers configured to dial\n", .{federation_port});
        try buffer.print(allocator, "# {d} entr(ies) applied from peers that dialed us\n", .{
            inbound_applied.load(.monotonic),
        });
        return;
    }

    const now_us: u64 = @intCast(qnnt.nowMicrosFn());
    try buffer.print(allocator, "# peer                  state      last sync  learned  attempts  clock (peer - us)\n", .{});

    for (fed_peers[0..peer_count]) |*peer| {
        var addr_buf: [64]u8 = undefined;
        const addr = std.fmt.bufPrint(&addr_buf, "{s}:{d}", .{ peer.hostText(), peer.port }) catch "?";

        const status = peer.live();
        const last = status.last_sync_us.load(.monotonic);
        var age_buf: [16]u8 = undefined;
        const since = if (last == 0) "never" else qnnt.formatAge(&age_buf, now_us -| last);

        try buffer.appendSlice(allocator, "  ");
        try qnnt.writePadded(buffer, addr, 22);
        try buffer.appendSlice(allocator, "  ");
        try qnnt.writePadded(buffer, if (status.connected.load(.monotonic)) "connected" else "down", 9);
        try buffer.appendSlice(allocator, "  ");
        try qnnt.writePadded(buffer, since, 9);
        var clock_buf: [48]u8 = undefined;
        try buffer.print(allocator, "  {d:>7}  {d:>8}  {s}\n", .{
            status.learned.load(.monotonic),
            status.attempts.load(.monotonic),
            clockText(&clock_buf, status),
        });
    }

    // Counted apart from the per-peer figures above: in a mutual mesh most entries arrive
    // pushed by the other side, on a connection we did not initiate.
    try buffer.print(allocator, "# plus {d} entr(ies) applied from peers that dialed us\n", .{
        inbound_applied.load(.monotonic),
    });
}

/// `+1.234ms ±0.080ms`: how far the peer's clock is ahead of ours, and the bound on that.
/// `n/a` for a peer too old to say, `-` before the first exchange.
fn clockText(buf: []u8, status: *Peer.Status) []const u8 {
    return switch (status.clock_state.load(.monotonic)) {
        .unknown => "-",
        .unsupported => "n/a (older peer)",
        .measured => formatClock(
            buf,
            @bitCast(status.clock_offset_us.load(.monotonic)),
            status.clock_bound_us.load(.monotonic),
        ),
    };
}

fn formatClock(buf: []u8, offset_us: i64, bound_us: u64) []const u8 {
    const sign: u8 = if (offset_us < 0) '-' else '+';
    const mag = @abs(offset_us);
    return std.fmt.bufPrint(buf, "{c}{d}.{d:0>3}ms \u{00b1}{d}.{d:0>3}ms", .{
        sign, mag / 1000, mag % 1000, bound_us / 1000, bound_us % 1000,
    }) catch "?";
}

/// The federation port in effect, or 0 when federation is off. For `status`.
pub fn currentPort() u16 {
    return federation_port;
}

/// Wakes every connector parked on the change futex. Called by  so shutdown
/// does not have to wait out an anti-entropy interval.
pub fn wakeForShutdown() void {
    qnnt.io.futexWake(u32, &fed_change_seq.raw, std.math.maxInt(u32));
}

pub fn entryIsServable(entry: *const TopicEntry, now_us: u64) bool {
    if (std.mem.eql(u8, &entry.origin, &qnnt.node_id)) return true;
    return now_us -| entry.learned_us <= fed_serve_until_us;
}

pub fn start() void {
    // Always says which way it went. Silence was the actual failure mode: with a key but
    // no port the previous version returned without a word, so federation neither ran nor
    // explained itself, and the only symptom was a port that never appeared.
    if (federation_port == 0) {
        std.debug.print("federation disabled (port explicitly set to 0)\n", .{});
        return;
    }

    if (cluster_key_len == 0) {
        std.debug.print(
            "federation disabled: no cluster key. Set one to enable it -- an " ++
                "unauthenticated directory on a network lets anyone redirect a topic's " ++
                "subscribers.\n",
            .{},
        );
        return;
    }

    std.debug.print("federation enabled: port {d}, {d} peer(s) to dial, binding {s}\n", .{
        federation_port,
        peer_count,
        qnnt.bindText(),
    });

    if (!qnnt.spawnWorker(listenerRun, .{})) {
        std.debug.print("failed to start the federation listener\n", .{});
        return;
    }
    if (!qnnt.spawnWorker(sweepRun, .{})) {
        std.debug.print("failed to start the federation sweeper\n", .{});
    }
    for (0..peer_count) |i| {
        if (!qnnt.spawnWorker(peerConnectorRun, .{i})) {
            std.debug.print("failed to start connector for peer {d}\n", .{i});
        }
    }
}


// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

test "first-wins holds against a live rival, yields to a stale one" {
    const Q = @import("qnnt.zig").Qnnt;

    try testing.expect(Q.setRegistryPort(22304));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin_a: NodeId = @splat(0xAA);
    const origin_b: NodeId = @splat(0xBB);
    const topic = "test/takeover";

    const from_a: RemoteEntry = .{
        .origin = origin_a, .version = 1, .topic = topic,
        .host = "10.0.0.8", .port = 9001, .subs = 0,
    };
    const from_b: RemoteEntry = .{
        .origin = origin_b, .version = 1, .topic = topic,
        .host = "10.0.0.9", .port = 9002, .subs = 0,
    };

    // A claims it first.
    try testing.expect(try applyRemoteEntry(from_a, "10.0.0.8"));

    // B loses while A's entry is still being refreshed: two live claimants, first wins.
    try testing.expect(!try applyRemoteEntry(from_b, "10.0.0.9"));
    try testing.expectEqual(@as(u16, 9001), heldPort(topic));

    // Rewind A's lease past the serve window, which is what a node that has gone away
    // looks like from here. No sleeping: the condition is a timestamp, so move it.
    {
        qnnt.directory_mutex.lockUncancelable(qnnt.io);
        defer qnnt.directory_mutex.unlock(qnnt.io);
        const held = qnnt.directory.getPtr(topic).?;
        held.learned_us -= fed_serve_until_us + 1;
    }

    // Same announcement from B, and now it takes over: A is no longer a rival.
    try testing.expect(try applyRemoteEntry(from_b, "10.0.0.9"));
    try testing.expectEqual(@as(u16, 9002), heldPort(topic));

    qnnt.directory_mutex.lockUncancelable(qnnt.io);
    defer qnnt.directory_mutex.unlock(qnnt.io);
    try testing.expectEqualSlices(u8, &origin_b, &qnnt.directory.getPtr(topic).?.origin);
}

fn heldPort(topic: []const u8) u16 {
    qnnt.directory_mutex.lockUncancelable(qnnt.io);
    defer qnnt.directory_mutex.unlock(qnnt.io);
    return qnnt.directory.getPtr(topic).?.endpoint.getPort();
}

test "a peer's status is reachable only from its slot, not from a copy" {
    try testing.expect(addPeer("10.0.0.9", 0));
    defer peer_count = 0;

    const slot = &fed_peers[0];
    try testing.expect(slot.isSlot());
    try testing.expect(fed_peers[max_peers - 1].isSlot());
    _ = slot.live().attempts.fetchAdd(1, .monotonic);

    // What live() refuses: the copy reads a snapshot, and its updates go nowhere.
    var copy = fed_peers[0];
    try testing.expect(!copy.isSlot());
    _ = copy.status.attempts.fetchAdd(1, .monotonic);
    try testing.expectEqual(@as(u64, 1), slot.live().attempts.load(.monotonic));

    // An address inside the array that is not the start of a slot is not one either.
    const inside: *const Peer = @ptrFromInt(@intFromPtr(slot) + @alignOf(Peer));
    try testing.expect(!inside.isSlot());
}

test "peers reports why federation is off, rather than a port it is not listening on" {
    // The bug this pins: the cluster key became the switch and the port gained a default,
    // which left `writePeerList` testing `federation_port == 0` -- a condition that can no
    // longer be true. A node with no key reported "listening on 2223" while nothing was.
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);

    // No key: disabled, and it must say so.
    try testing.expect(!enabled());
    try writePeerList(&buffer);
    try testing.expect(std.mem.indexOf(u8, buffer.items, "no cluster key") != null);
    try testing.expect(std.mem.indexOf(u8, buffer.items, "listening on") == null);

    // Peers configured without a key is the mistake worth surfacing, so it is named.
    buffer.clearRetainingCapacity();
    try testing.expect(addPeer("10.0.0.9", 0));
    try writePeerList(&buffer);
    try testing.expect(std.mem.indexOf(u8, buffer.items, "1 peer(s) configured") != null);

    // With a key it is enabled, and the listing describes the peer rather than the reason.
    buffer.clearRetainingCapacity();
    try testing.expect(setClusterKey("a-key"));
    try testing.expect(enabled());
    try writePeerList(&buffer);
    try testing.expect(std.mem.indexOf(u8, buffer.items, "10.0.0.9") != null);
    try testing.expect(std.mem.indexOf(u8, buffer.items, "disabled") == null);

    // Leave the module as it was found: these are globals shared with the other tests.
    cluster_key_len = 0;
    peer_count = 0;
}

test "a mirrored block is parsed and merged, and junk in it is skipped not fatal" {
    // The host-local mirror's receiving half. A standby feeds whatever the holder sent
    // straight in here, so it has to tolerate the banner, the terminator, blank lines and
    // anything a future firmware adds -- and still apply the entries it does understand.
    const Q = @import("qnnt.zig").Qnnt;

    try testing.expect(Q.setRegistryPort(22306));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0xC1);
    var id_buf: [32]u8 = undefined;
    const origin_text = qnnt.formatNodeId(&id_buf, origin);

    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(allocator);
    try block.print(allocator,
        \\# qnnt registry, type 'help' for commands
        \\# end
        \\fed-entry {s} 7 mirror/one 10.0.0.4 9101 0
        \\fed-entry {s} 7 mirror/two - 9102 3
        \\fed-entry not-a-node-id 7 mirror/bad 10.0.0.4 9103 0
        \\garbage line that is not an entry at all
        \\
        \\# end
        \\
    , .{ origin_text, origin_text });

    // Two good entries; the malformed one and the noise are skipped rather than aborting
    // the block, because a standby that discarded a whole mirror over one bad line would
    // silently keep an empty directory.
    try testing.expectEqual(@as(u64, 2), applyMirrorEntries(block.items, "127.0.0.1"));
    try testing.expectEqual(@as(u16, 9101), heldPort("mirror/one"));
    try testing.expectEqual(@as(u16, 9102), heldPort("mirror/two"));
    try testing.expect(qnnt.directory.getPtr("mirror/bad") == null);

    // An empty host means "you decide", and the receiver fills in the address it was
    // reached on -- loopback, for a mirror pulled from the holder on this host.
    {
        qnnt.directory_mutex.lockUncancelable(qnnt.io);
        defer qnnt.directory_mutex.unlock(qnnt.io);
        var host_buf: [resolve.max_host_text]u8 = undefined;
        const held = qnnt.directory.getPtr("mirror/two").?;
        try testing.expectEqualStrings("127.0.0.1", resolve.hostText(held.endpoint, &host_buf));
    }

    // Re-applying the same version changes nothing: a standby pulls every couple of
    // seconds, and a mirror that reported every entry as new every time would make
    // `notifyChange` fire continuously.
    try testing.expectEqual(@as(u64, 0), applyMirrorEntries(block.items, "127.0.0.1"));
}

test "a standby will not mirror an entry that claims to be its own" {
    // The safety property the mirror inherits from applyRemoteEntry, and the one that
    // matters most: this node is authoritative for the topics it publishes. If a holder
    // handed back an entry bearing our own NodeId -- because we published it a moment ago
    // -- accepting it would let a copy of our own registration, possibly a stale one,
    // overwrite the live one we are still refreshing.
    const Q = @import("qnnt.zig").Qnnt;

    try testing.expect(Q.setRegistryPort(22307));
    try testing.expect(Q.run());
    defer Q.deinit();

    var id_buf: [32]u8 = undefined;
    const mine = qnnt.formatNodeId(&id_buf, qnnt.node_id);

    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(allocator);
    try block.print(allocator, "fed-entry {s} 99 mirror/mine 10.0.0.9 9200 0\n", .{mine});

    try testing.expectEqual(@as(u64, 0), applyMirrorEntries(block.items, "127.0.0.1"));
    try testing.expect(qnnt.directory.getPtr("mirror/mine") == null);
}

/// The fields a merge test needs to assert on, read under the lock in one go.
const Held = struct {
    port: u16,
    origin: NodeId,
    version: u64,
    learned_us: u64,
    conflict_us: u64,
    /// Registered here rather than learned from a peer -- what the publisher port allocator
    /// keys on, so a merge test can assert that a learned entry never claims to be local.
    local: bool,
    subs: usize,
};

fn heldEntry(topic: []const u8) ?Held {
    qnnt.directory_mutex.lockUncancelable(qnnt.io);
    defer qnnt.directory_mutex.unlock(qnnt.io);
    const entry = qnnt.directory.getPtr(topic) orelse return null;
    return .{
        .port = entry.endpoint.getPort(),
        .origin = entry.origin,
        .version = entry.version,
        .learned_us = entry.learned_us,
        .conflict_us = entry.conflict_us,
        .local = entry.local,
        .subs = entry.peers.items.len,
    };
}

test "same origin: a newer version is taken, an older or equal one is not" {
    // The rule that stops an update circulating a mesh for ever. Section 16's ring
    // topology relies on it: A's change reaches E both ways round the loop, and whichever
    // copy arrives second must be recognised as one already held and relayed no further.
    // Comparing versions from ONE origin is safe whatever the clock skew between hosts,
    // which is why the comparison is never made across origins.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22310));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0x11);
    const topic = "merge/version/order";

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 100, .topic = topic,
        .host = "10.0.0.1", .port = 7001, .subs = 0,
    }, "10.0.0.1"));
    try testing.expectEqual(@as(u16, 7001), heldEntry(topic).?.port);

    // Older: refused, and the endpoint must not move.
    try testing.expect(!try applyRemoteEntry(.{
        .origin = origin, .version = 99, .topic = topic,
        .host = "10.0.0.2", .port = 7002, .subs = 0,
    }, "10.0.0.2"));
    try testing.expectEqual(@as(u16, 7001), heldEntry(topic).?.port);

    // Equal: also refused. This is the case that actually fires in a ring, where the same
    // version arrives twice; accepting it would report a change and relay it onward again.
    try testing.expect(!try applyRemoteEntry(.{
        .origin = origin, .version = 100, .topic = topic,
        .host = "10.0.0.2", .port = 7002, .subs = 0,
    }, "10.0.0.2"));
    try testing.expectEqual(@as(u16, 7001), heldEntry(topic).?.port);

    // Newer: taken, and the endpoint follows.
    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 101, .topic = topic,
        .host = "10.0.0.2", .port = 7002, .subs = 0,
    }, "10.0.0.2"));
    try testing.expectEqual(@as(u16, 7002), heldEntry(topic).?.port);
    try testing.expectEqual(@as(u64, 101), heldEntry(topic).?.version);
}

test "same origin: a lower version retakes an expired entry, an equal one never does" {
    // An origin whose clock went backwards -- a microcontroller rebooted without a
    // real-time clock, a host stepped by NTP -- announces versions below the one held.
    // While the held entry is live that is still refused; once it has expired, the lower
    // version is the owner coming back and must be taken. The SAME version must still be
    // refused after expiry, or a host re-gossiping a dead entry would renew it for ever.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22320));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0x12);
    const topic = "merge/version/restart";

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 5_000_000, .topic = topic,
        .host = "10.0.0.1", .port = 7101, .subs = 0,
    }, "10.0.0.1"));

    // Rebooted, clock near zero, while the old entry is still live: refused.
    const rebooted: RemoteEntry = .{
        .origin = origin, .version = 1_000, .topic = topic,
        .host = "10.0.0.7", .port = 7107, .subs = 0,
    };
    try testing.expect(!try applyRemoteEntry(rebooted, "10.0.0.7"));
    try testing.expectEqual(@as(u16, 7101), heldEntry(topic).?.port);

    // The old entry's lease runs out.
    {
        qnnt.directory_mutex.lockUncancelable(qnnt.io);
        defer qnnt.directory_mutex.unlock(qnnt.io);
        qnnt.directory.getPtr(topic).?.learned_us -= fed_serve_until_us + 1;
    }

    // The dead entry gossiped back at its own version: still refused, still expired.
    try testing.expect(!try applyRemoteEntry(.{
        .origin = origin, .version = 5_000_000, .topic = topic,
        .host = "10.0.0.1", .port = 7101, .subs = 0,
    }, "10.0.0.1"));

    // The rebooted owner: taken, endpoint and version follow, and the lease is fresh.
    try testing.expect(try applyRemoteEntry(rebooted, "10.0.0.7"));
    const held = heldEntry(topic).?;
    try testing.expectEqual(@as(u16, 7107), held.port);
    try testing.expectEqual(@as(u64, 1_000), held.version);

    // And from then on the ordinary rule applies again from the new, lower base.
    try testing.expect(!try applyRemoteEntry(rebooted, "10.0.0.7"));
    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 2_000, .topic = topic,
        .host = "10.0.0.7", .port = 7108, .subs = 0,
    }, "10.0.0.7"));
    try testing.expectEqual(@as(u16, 7108), heldEntry(topic).?.port);
}

test "accepting an update refreshes the lease, so a live entry cannot expire" {
    // `entryIsServable` measures from `learned_us`, so an accepted update has to move it.
    // If it did not, an entry being refreshed perfectly well by its origin would stop
    // being served thirty seconds in, and the topic would go dark while its publisher was
    // still announcing it -- with nothing in the logs to say why.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22311));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0x22);
    const topic = "merge/lease/refresh";

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 1, .topic = topic,
        .host = "10.0.0.3", .port = 7003, .subs = 0,
    }, "10.0.0.3"));

    // Age it to the edge of the serve window, as a quiet origin would look.
    {
        qnnt.directory_mutex.lockUncancelable(qnnt.io);
        defer qnnt.directory_mutex.unlock(qnnt.io);
        qnnt.directory.getPtr(topic).?.learned_us -= fed_serve_until_us - 1;
    }
    const aged = heldEntry(topic).?.learned_us;

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 2, .topic = topic,
        .host = "10.0.0.3", .port = 7003, .subs = 0,
    }, "10.0.0.3"));

    try testing.expect(heldEntry(topic).?.learned_us > aged);
    {
        qnnt.directory_mutex.lockUncancelable(qnnt.io);
        defer qnnt.directory_mutex.unlock(qnnt.io);
        const now_us: u64 = @intCast(qnnt.nowMicrosFn());
        try testing.expect(entryIsServable(qnnt.directory.getPtr(topic).?, now_us));
    }
}

test "a live rival is recorded as a conflict and changes nothing" {
    // First registration wins, but the loser is not discarded silently: `conflict_us` is
    // what makes `list` show CONFLICT instead of hiding a second publisher that believes
    // it owns the topic. Two hosts each publishing the same name is a configuration
    // mistake, and one that is invisible until something says so.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22312));
    try testing.expect(Q.run());
    defer Q.deinit();

    const first: NodeId = @splat(0x33);
    const rival: NodeId = @splat(0x44);
    const topic = "merge/conflict/live";

    try testing.expect(try applyRemoteEntry(.{
        .origin = first, .version = 5, .topic = topic,
        .host = "10.0.0.4", .port = 7004, .subs = 0,
    }, "10.0.0.4"));
    try testing.expectEqual(@as(u64, 0), heldEntry(topic).?.conflict_us);

    // A rival with a HIGHER version still loses: versions order updates from one origin,
    // they do not arbitrate between two.
    try testing.expect(!try applyRemoteEntry(.{
        .origin = rival, .version = 9999, .topic = topic,
        .host = "10.0.0.5", .port = 7005, .subs = 0,
    }, "10.0.0.5"));

    const after = heldEntry(topic).?;
    try testing.expectEqual(@as(u16, 7004), after.port);
    try testing.expectEqualSlices(u8, &first, &after.origin);
    try testing.expectEqual(@as(u64, 5), after.version);
    try testing.expect(after.conflict_us > 0);
}

test "an empty host means the receiver decides; the port always comes from the entry" {
    // The NAT story. A node that binds 0.0.0.0, or sits behind a gateway that picks its
    // public address, cannot name an address that works for anyone else -- so it names
    // none, and the receiver substitutes the address it was reached on. The port never
    // travels in the host field, so a host text carrying one must not override it.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22313));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0x55);

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 1, .topic = "merge/host/observed",
        .host = "", .port = 7006, .subs = 0,
    }, "203.0.113.7"));

    // A named host is taken as given: a third party's address says nothing about the
    // connection we learned it over.
    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 1, .topic = "merge/host/explicit",
        .host = "198.51.100.9", .port = 7007, .subs = 0,
    }, "203.0.113.7"));

    var buf: [resolve.max_host_text]u8 = undefined;
    qnnt.directory_mutex.lockUncancelable(qnnt.io);
    defer qnnt.directory_mutex.unlock(qnnt.io);
    const observed = qnnt.directory.getPtr("merge/host/observed").?;
    const explicit = qnnt.directory.getPtr("merge/host/explicit").?;
    try testing.expectEqualStrings("203.0.113.7", resolve.hostText(observed.endpoint, &buf));
    try testing.expectEqual(@as(u16, 7006), observed.endpoint.getPort());
    try testing.expectEqualStrings("198.51.100.9", resolve.hostText(explicit.endpoint, &buf));
    try testing.expectEqual(@as(u16, 7007), explicit.endpoint.getPort());
}

test "an entry whose host cannot be parsed is refused, not stored half-formed" {
    // A peer sending nonsense must not leave a directory entry pointing nowhere, because
    // an unparseable address stored anyway would be handed to subscribers as if it worked.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22314));
    try testing.expect(Q.run());
    defer Q.deinit();

    try testing.expect(!try applyRemoteEntry(.{
        .origin = @splat(0x66), .version = 1, .topic = "merge/host/garbage",
        .host = "not-an-address", .port = 7008, .subs = 0,
    }, "10.0.0.6"));
    try testing.expect(heldEntry("merge/host/garbage") == null);
}

test "subscriber counts federate as counts, and replace rather than accumulate" {
    // Only the count crosses a federation link; the detail stays with the host that owns
    // it and is proxied on demand. The count is carried as placeholder peers, so an update
    // has to REPLACE the list -- appending would make a topic's subscriber count climb
    // every sync until it was meaningless.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22315));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0x77);
    const topic = "merge/subs/count";

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 1, .topic = topic,
        .host = "10.0.0.7", .port = 7009, .subs = 3,
    }, "10.0.0.7"));
    try testing.expectEqual(@as(usize, 3), heldEntry(topic).?.subs);

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 2, .topic = topic,
        .host = "10.0.0.7", .port = 7009, .subs = 1,
    }, "10.0.0.7"));
    try testing.expectEqual(@as(usize, 1), heldEntry(topic).?.subs);

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 3, .topic = topic,
        .host = "10.0.0.7", .port = 7009, .subs = 0,
    }, "10.0.0.7"));
    try testing.expectEqual(@as(usize, 0), heldEntry(topic).?.subs);
}

test "parseFedEntry rejects a malformed line instead of inventing fields" {
    // Every one of these arrives from the network. A parser that filled in a default for a
    // missing field would put an entry in the directory that nobody sent.
    const good = "aa" ** 16 ++ " 42 some/topic 10.0.0.8 7010 2";
    var it = std.mem.tokenizeAny(u8, good, " \t\r\n");
    const parsed = parseFedEntry(&it).?;
    try testing.expectEqual(@as(u64, 42), parsed.version);
    try testing.expectEqualStrings("some/topic", parsed.topic);
    try testing.expectEqual(@as(u16, 7010), parsed.port);
    try testing.expectEqual(@as(u32, 2), parsed.subs);

    const bad = [_][]const u8{
        "notahexnodeid 42 some/topic 10.0.0.8 7010 2", // origin is not 32 hex characters
        "aa" ** 16 ++ " notanumber some/topic 10.0.0.8 7010 2", // version
        "aa" ** 16 ++ " 42 some/topic 10.0.0.8 notaport 2", // port
        "aa" ** 16 ++ " 42 some/topic 10.0.0.8", // truncated
        "aa" ** 15 ++ " 42 some/topic 10.0.0.8 7010 2", // origin one byte short
        "", // nothing at all
    };
    for (bad) |line| {
        var bad_it = std.mem.tokenizeAny(u8, line, " \t\r\n");
        try testing.expect(parseFedEntry(&bad_it) == null);
    }
}

test "what writeFedEntries emits is what parseFedEntry reads back" {
    // The two halves of the wire format live in different functions and are edited at
    // different times. A column added to one and not the other would not fail to compile;
    // it would silently stop entries propagating, which is exactly the failure that is
    // hard to see from either end.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22316));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0x88);
    try testing.expect(try applyRemoteEntry(.{
        .origin = origin, .version = 4242, .topic = "merge/roundtrip/topic",
        .host = "10.0.0.9", .port = 7011, .subs = 5,
    }, "10.0.0.9"));

    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    try writeFedEntries(&buffer);

    var found = false;
    var lines = std.mem.splitScalar(u8, buffer.items, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "merge/roundtrip/topic") == null) continue;
        var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
        try testing.expect(qnnt.eqlAny(it.next().?, &.{"fed-entry"}));
        const back = parseFedEntry(&it).?;
        try testing.expectEqualSlices(u8, &origin, &back.origin);
        try testing.expectEqual(@as(u64, 4242), back.version);
        try testing.expectEqualStrings("merge/roundtrip/topic", back.topic);
        try testing.expectEqualStrings("10.0.0.9", back.host);
        try testing.expectEqual(@as(u16, 7011), back.port);
        try testing.expectEqual(@as(u32, 5), back.subs);
        found = true;
    }
    try testing.expect(found);
}

test "learning an entry from a peer moves the directory version" {
    // The bug this exists for: applying a remote entry changed the directory but left the
    // epoch alone, so everything that polls for CHANGE rather than for content never saw
    // it. A `subscribePattern` re-lists only when the epoch moves, which made every topic
    // reached through federation invisible to every glob subscription on the receiving
    // host -- the gateways in examples/can/ each saw only their own traffic.
    var origin: qnnt.NodeId = @splat(0);
    origin[0] = 0x51;

    const before = qnnt.directory_epoch.load(.monotonic);
    try testing.expect(try applyRemoteEntry(.{
        .origin = origin,
        .version = 1,
        .topic = "merge/epoch/topic",
        .host = "10.0.0.11",
        .port = 7100,
        .subs = 0,
    }, "10.0.0.11"));
    const after_insert = qnnt.directory_epoch.load(.monotonic);
    try testing.expect(after_insert > before);

    // An entry that changes nothing must not move it either, or a standby would re-pull the
    // whole directory on every anti-entropy round and the epoch would be worthless.
    try testing.expect(!try applyRemoteEntry(.{
        .origin = origin,
        .version = 1,
        .topic = "merge/epoch/topic",
        .host = "10.0.0.11",
        .port = 7100,
        .subs = 0,
    }, "10.0.0.11"));
    try testing.expectEqual(after_insert, qnnt.directory_epoch.load(.monotonic));

    // A newer version of the same entry is a real change and moves it again.
    try testing.expect(try applyRemoteEntry(.{
        .origin = origin,
        .version = 2,
        .topic = "merge/epoch/topic",
        .host = "10.0.0.12",
        .port = 7100,
        .subs = 0,
    }, "10.0.0.12"));
    try testing.expect(qnnt.directory_epoch.load(.monotonic) > after_insert);
}

test "an entry learned from a peer is never counted as holding a local port" {
    // The publisher port range is a HOST resource, and the allocator decides what is free
    // by looking at the directory. A peer running the same range would otherwise fill ours
    // with ports that are bound on ITS machine, and this host would report itself out of
    // ports while every one of them was free.
    var origin: qnnt.NodeId = @splat(0);
    origin[0] = 0x77;

    try testing.expect(try applyRemoteEntry(.{
        .origin = origin,
        .version = 1,
        .topic = "ports/from/peer",
        .host = "10.0.0.20",
        .port = 2300,
        .subs = 0,
    }, "10.0.0.20"));

    const held = heldEntry("ports/from/peer").?;
    try testing.expectEqual(@as(u16, 2300), held.port);
    try testing.expect(!held.local);
}

test "the mirror carries a port range only to a node that has none" {
    // A standby inherits the holder's range so the registry role can move without it being
    // lost -- `qnnt-ls` and `qnnt-cat` start real nodes and can win the election.
    _ = qnnt.setPublisherPortsFn(0, 0);
    try testing.expect(!qnnt.publisherPortsConfigured());

    _ = applyMirrorEntries("mirror-ports 24100 24199\n", "127.0.0.1");
    try testing.expect(qnnt.publisherPortsConfigured());
    try testing.expectEqual(@as(u16, 24100), qnnt.publisher_port_low);
    try testing.expectEqual(@as(u16, 24199), qnnt.publisher_port_high);

    // But a locally configured range is the operator's statement about THIS machine's
    // firewall, and is never overridden by what some other node happens to be running.
    try testing.expect(qnnt.setPublisherPortsFn(24200, 24299));
    _ = applyMirrorEntries("mirror-ports 24100 24199\n", "127.0.0.1");
    try testing.expectEqual(@as(u16, 24200), qnnt.publisher_port_low);
    try testing.expectEqual(@as(u16, 24299), qnnt.publisher_port_high);

    _ = qnnt.setPublisherPortsFn(0, 0);
}

test "the entry kind survives the wire, and a peer that omits it still federates" {
    // The compatibility claim, in both directions. A build that predates procedures sends
    // six fields; this one must read that as a stream rather than rejecting the line, or a
    // mixed cluster would stop sharing topics the moment one host was upgraded.
    const old_style = "bb" ** 16 ++ " 7 legacy/topic 10.0.0.4 7100 0";
    var old_it = std.mem.tokenizeAny(u8, old_style, " \t\r\n");
    const legacy = parseFedEntry(&old_it).?;
    try testing.expectEqual(qnnt.EntryKind.topic, legacy.kind);
    try testing.expectEqualStrings("legacy/topic", legacy.topic);

    const with_kind = "bb" ** 16 ++ " 7 remote/proc 10.0.0.4 7101 0 1";
    var new_it = std.mem.tokenizeAny(u8, with_kind, " \t\r\n");
    try testing.expectEqual(qnnt.EntryKind.responder, parseFedEntry(&new_it).?.kind);
    const receiver = "bb" ** 16 ++ " 7 arm/targets 10.0.0.4 7103 0 2 2";
    var receiver_it = std.mem.tokenizeAny(u8, receiver, " \t\r\n");
    const rx = parseFedEntry(&receiver_it).?;
    try testing.expectEqual(qnnt.EntryKind.receiver, rx.kind);
    try testing.expectEqual(@as(u8, 2), rx.stream);

    // A kind this build does not know comes from a peer NEWER than it. The entry is still a
    // real endpoint worth holding, so it degrades to a stream rather than being dropped.
    const from_the_future = "bb" ** 16 ++ " 7 future/thing 10.0.0.4 7102 0 9";
    var future_it = std.mem.tokenizeAny(u8, from_the_future, " \t\r\n");
    try testing.expectEqual(qnnt.EntryKind.topic, parseFedEntry(&future_it).?.kind);
}

test "a responder learned from a peer stays a responder in the directory" {
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(Q.setRegistryPort(22317));
    try testing.expect(Q.run());
    defer Q.deinit();

    try testing.expect(try applyRemoteEntry(.{
        .origin = @splat(0x77), .version = 9, .topic = "remote/arm/home",
        .host = "10.0.0.11", .port = 7200, .subs = 0, .kind = .responder,
    }, "10.0.0.11"));

    // It must come back out of `rpc-find` and NOT out of `sub`: a federated procedure is
    // still a procedure, and the kind is the only thing that says so on this host.
    var buf: [512]u8 = undefined;
    const found = try Q.registryCommand("rpc-find remote/arm/home", &buf);
    try testing.expect(std.mem.indexOf(u8, found, "10.0.0.11") != null);

    var buf2: [512]u8 = undefined;
    const as_topic = try Q.registryCommand("sub remote/arm/home", &buf2);
    try testing.expect(std.mem.indexOf(u8, as_topic, "not a topic") != null);
}

// ---------------------------------------------------------------- time exchange tests

const time_test_key = "time-test-key";

fn testSession() FedSession {
    var session: FedSession = .{};
    session.nonce = @splat(0x5a);
    return session;
}

test "the handshake signs the time for a peer that sends a nonce, and stays bare for one that does not" {
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(setClusterKey(time_test_key));
    defer cluster_key_len = 0;
    try testing.expect(Q.setRegistryPort(22321));
    try testing.expect(Q.run());
    defer Q.deinit();

    var mac: [Hmac.mac_length]u8 = undefined;
    const sn: fed_time.Nonce = @splat(0x5a);
    Hmac.create(&mac, &sn, time_test_key);
    const cn: fed_time.Nonce = @splat(0xc3);

    // An older peer: the reply is exactly what it always was.
    {
        var session = testSession();
        var line: [200]u8 = undefined;
        const reply = try fedCommand(&session, try std.fmt.bufPrint(&line, "fed-auth {x}\n", .{mac}));
        defer allocator.free(reply.text);
        try testing.expectEqualStrings("ok\n", reply.text);
        try testing.expect(session.authenticated);
    }

    // A peer that sends its nonce: the time, signed over both nonces.
    {
        var session = testSession();
        session.request_us = realNowUs();
        var line: [200]u8 = undefined;
        const reply = try fedCommand(&session, try std.fmt.bufPrint(&line, "fed-auth {x} cn={x}\n", .{ mac, cn }));
        defer allocator.free(reply.text);
        var it = std.mem.tokenizeAny(u8, reply.text, " \t\r\n");
        try testing.expectEqualStrings("ok", it.next().?);
        const r = fed_time.Reply.parseFields(&it).?;
        try testing.expect(fed_time.verify(time_test_key, sn, cn, r));
        try testing.expectEqual(session.request_us, r.t2_us);
        try testing.expect(r.t3_us >= r.t2_us);
    }

    // A wrong mac is refused before any time is given out.
    {
        var session = testSession();
        var line: [200]u8 = undefined;
        var bad = mac;
        bad[0] ^= 1;
        const reply = try fedCommand(&session, try std.fmt.bufPrint(&line, "fed-auth {x} cn={x}\n", .{ bad, cn }));
        defer allocator.free(reply.text);
        try testing.expect(std.mem.startsWith(u8, reply.text, "error: bad mac"));
        try testing.expect(!session.authenticated);
    }
}

test "fed-time is answered only after authentication, signed for the nonce it was sent" {
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(setClusterKey(time_test_key));
    defer cluster_key_len = 0;
    try testing.expect(Q.setRegistryPort(22322));
    try testing.expect(Q.run());
    defer Q.deinit();

    var session = testSession();
    const cn: fed_time.Nonce = @splat(0x77);
    var line: [80]u8 = undefined;
    const request = try std.fmt.bufPrint(&line, "fed-time {x}\n", .{cn});

    {
        const reply = try fedCommand(&session, request);
        defer allocator.free(reply.text);
        try testing.expect(std.mem.startsWith(u8, reply.text, "error: unauthenticated"));
    }

    session.authenticated = true;
    session.request_us = realNowUs();
    {
        const reply = try fedCommand(&session, request);
        defer allocator.free(reply.text);
        var it = std.mem.tokenizeAny(u8, reply.text, " \t\r\n");
        try testing.expectEqualStrings("fed-time", it.next().?);
        const r = fed_time.Reply.parseFields(&it).?;
        try testing.expect(fed_time.verify(time_test_key, session.nonce, cn, r));
        // Not for any other nonce: that is what makes a captured reply useless to replay.
        try testing.expect(!fed_time.verify(time_test_key, session.nonce, @splat(0x78), r));
    }
    {
        const reply = try fedCommand(&session, "fed-time nothex\n");
        defer allocator.free(reply.text);
        try testing.expect(std.mem.startsWith(u8, reply.text, "error: usage: fed-time"));
    }
}

test "fed-sync-for returns only the entries matching its globs" {
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(setClusterKey(time_test_key));
    defer cluster_key_len = 0;
    try testing.expect(Q.setRegistryPort(22323));
    try testing.expect(Q.run());
    defer Q.deinit();

    const origin: NodeId = @splat(0x31);
    for ([_][]const u8{ "robot/cmd_vel", "robot/imu", "cam/front", "cam/rear" }, 0..) |topic, i| {
        try testing.expect(try applyRemoteEntry(.{
            .origin = origin, .version = 1, .topic = topic,
            .host = "10.0.0.5", .port = @intCast(7200 + i), .subs = 0,
        }, "10.0.0.5"));
    }

    var session = testSession();
    session.authenticated = true;

    const reply = try fedCommand(&session, "fed-sync-for robot/cmd_vel cam/*\n");
    defer allocator.free(reply.text);
    try testing.expect(std.mem.indexOf(u8, reply.text, " robot/cmd_vel ") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, " cam/front ") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, " cam/rear ") != null);
    try testing.expect(std.mem.indexOf(u8, reply.text, " robot/imu ") == null);

    // Every line it returns is one an ordinary fed-sync reader parses.
    var lines = std.mem.tokenizeScalar(u8, reply.text, '\n');
    var count: usize = 0;
    while (lines.next()) |l| : (count += 1) try testing.expect(proto.FedEntry.parseLine(l) != null);
    try testing.expectEqual(@as(usize, 3), count);

    const usage = try fedCommand(&session, "fed-sync-for\n");
    defer allocator.free(usage.text);
    try testing.expect(std.mem.startsWith(u8, usage.text, "error: usage: fed-sync-for"));
}

// The connector's side, against a scripted gateway whose clock runs `test_skew_us` ahead.
// `test_clock` is our clock: each call advances it, so t1 and t4 differ by a known amount.

const test_skew_us: u64 = 5_000_000;
var test_clock_us: u64 = 0;
fn testNow() u64 {
    test_clock_us += 250; // each step of the exchange takes a quarter of a millisecond
    return test_clock_us;
}

const ScriptedGateway = struct {
    script: [1024]u8 = undefined,
    len: usize = 0,
    sent: [512]u8 = undefined,

    fn add(g: *ScriptedGateway, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(g.script[g.len..], fmt, args) catch unreachable;
        g.len += out.len;
    }
};

const test_sn: fed_time.Nonce = @splat(0x5a);
const test_cn: fed_time.Nonce = @splat(0xc3);

fn runHandshake(g: *ScriptedGateway) SyncError!AuthOutcome {
    var reader: Io.Reader = .fixed(g.script[0..g.len]);
    var writer: Io.Writer = .fixed(&g.sent);
    return authenticateWith(&reader, &writer, time_test_key, test_cn, &testNow);
}

test "the connector measures an injected clock offset within its bound, and proves its key" {
    test_clock_us = 1_000_000;
    var g: ScriptedGateway = .{};
    g.add("fed-nonce {x}\n# end\n", .{test_sn});
    // Our clock reads 1_000_250 at t1 and 1_000_500 at t4. The gateway saw the request
    // 100 µs after t1 on our clock, and replied 30 µs later, on a clock 5 s ahead.
    const t2 = 1_000_250 + 100 + test_skew_us;
    g.add("ok {f}\n# end\n", .{fed_time.reply(time_test_key, test_sn, test_cn, t2, t2 + 30)});

    const out = try runHandshake(&g);
    try testing.expectEqualSlices(u8, &test_sn, &out.server_nonce);
    const s = out.clock.?;
    try testing.expect(@abs(s.offset_us - @as(i64, test_skew_us)) <= s.errorBoundUs());
    try testing.expectEqual(@as(u64, 220), s.delay_us);

    // What we sent: the mac over the gateway's nonce, then our own nonce.
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, &test_sn, time_test_key);
    var want: [200]u8 = undefined;
    const want_line = try std.fmt.bufPrint(&want, "fed-auth {x} cn={x}\n", .{ mac, test_cn });
    try testing.expect(std.mem.startsWith(u8, &g.sent, want_line));
}

test "an older gateway's bare ok is accepted with no clock" {
    test_clock_us = 0;
    var g: ScriptedGateway = .{};
    g.add("fed-nonce {x}\n# end\nok\n# end\n", .{test_sn});
    const out = try runHandshake(&g);
    try testing.expect(out.clock == null);
}

test "a tampered or replayed time reply is refused, and so is a refusal" {
    // Tampered: the time moved after signing.
    {
        test_clock_us = 0;
        var g: ScriptedGateway = .{};
        var r = fed_time.reply(time_test_key, test_sn, test_cn, 9_000_000, 9_000_010);
        r.t2_us -= 1_000;
        g.add("fed-nonce {x}\n# end\nok {f}\n# end\n", .{ test_sn, r });
        try testing.expectError(error.AuthRejected, runHandshake(&g));
    }
    // Replayed: a genuine reply captured from an exchange with a different client nonce.
    {
        test_clock_us = 0;
        var g: ScriptedGateway = .{};
        const captured = fed_time.reply(time_test_key, test_sn, @splat(0x01), 9_000_000, 9_000_010);
        g.add("fed-nonce {x}\n# end\nok {f}\n# end\n", .{ test_sn, captured });
        try testing.expectError(error.AuthRejected, runHandshake(&g));
    }
    // Signed with another key: an impostor that does not hold ours.
    {
        test_clock_us = 0;
        var g: ScriptedGateway = .{};
        const forged = fed_time.reply("not-the-key", test_sn, test_cn, 9_000_000, 9_000_010);
        g.add("fed-nonce {x}\n# end\nok {f}\n# end\n", .{ test_sn, forged });
        try testing.expectError(error.AuthRejected, runHandshake(&g));
    }
    // The gateway refused our mac.
    {
        test_clock_us = 0;
        var g: ScriptedGateway = .{};
        g.add("fed-nonce {x}\n# end\nerror: bad mac\n# end\n", .{test_sn});
        try testing.expectError(error.AuthRejected, runHandshake(&g));
    }
}

test "a refresh measures again, and an error or bad signature fails it" {
    const cn2: fed_time.Nonce = @splat(0x99);
    {
        test_clock_us = 50_000_000;
        var g: ScriptedGateway = .{};
        const t2 = 50_000_250 + 40 + test_skew_us;
        g.add("fed-time {f}\n# end\n", .{fed_time.reply(time_test_key, test_sn, cn2, t2, t2 + 10)});
        var reader: Io.Reader = .fixed(g.script[0..g.len]);
        var writer: Io.Writer = .fixed(&g.sent);
        const s = try refreshTime(&reader, &writer, time_test_key, test_sn, cn2, &testNow);
        try testing.expect(@abs(s.offset_us - @as(i64, test_skew_us)) <= s.errorBoundUs());
        var want: [80]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, &g.sent, try std.fmt.bufPrint(&want, "fed-time {x}\n", .{cn2})));
    }
    {
        var g: ScriptedGateway = .{};
        g.add("error: unknown federation command 'fed-time'\n# end\n", .{});
        var reader: Io.Reader = .fixed(g.script[0..g.len]);
        var writer: Io.Writer = .fixed(&g.sent);
        try testing.expectError(error.TimeFailed, refreshTime(&reader, &writer, time_test_key, test_sn, cn2, &testNow));
    }
    {
        var g: ScriptedGateway = .{};
        // Signed for the handshake's nonce, not this refresh's: a replay.
        g.add("fed-time {f}\n# end\n", .{fed_time.reply(time_test_key, test_sn, test_cn, 1, 2)});
        var reader: Io.Reader = .fixed(g.script[0..g.len]);
        var writer: Io.Writer = .fixed(&g.sent);
        try testing.expectError(error.TimeFailed, refreshTime(&reader, &writer, time_test_key, test_sn, cn2, &testNow));
    }
}

test "the clock column reads as an offset with its bound" {
    var buf: [48]u8 = undefined;
    try testing.expectEqualStrings("+5000.000ms \u{00b1}0.110ms", formatClock(&buf, 5_000_000, 110));
    try testing.expectEqualStrings("-1.234ms \u{00b1}0.005ms", formatClock(&buf, -1_234, 5));
    try testing.expectEqualStrings("+0.000ms \u{00b1}0.000ms", formatClock(&buf, 0, 0));
}

test "two ends of a real connection exchange signed time, and peers shows it" {
    // The node federates with itself: its connector dials its own listener, so the whole
    // handshake and a refresh cross a real TCP connection. Its own entries are refused as
    // always; the clock it measures against itself must be within the bound of zero.
    const Q = @import("qnnt.zig").Qnnt;
    try testing.expect(setClusterKey(time_test_key));
    try testing.expect(setPort(22324));
    try testing.expect(addPeer("127.0.0.1", 22324));
    defer {
        cluster_key_len = 0;
        peer_count = 0;
        federation_port = default_port;
    }
    try testing.expect(Q.setRegistryPort(22325));
    try testing.expect(Q.run());
    defer Q.deinit();

    const status = fed_peers[0].live();
    var waited_ms: u32 = 0;
    while (status.clock_state.load(.monotonic) != .measured and waited_ms < 5000) : (waited_ms += 20) {
        _ = qnnt.sleepMsInterruptible(20);
    }
    try testing.expectEqual(Peer.ClockState.measured, status.clock_state.load(.monotonic));

    const offset: i64 = @bitCast(status.clock_offset_us.load(.monotonic));
    const bound = status.clock_bound_us.load(.monotonic);
    // One clock on both ends: the true offset is zero, so the estimate must be within the
    // bound of it. One microsecond of slack for the rounding of the halved round trip.
    try testing.expect(@abs(offset) <= bound + 1);
    try testing.expect(bound < 50_000); // loopback: well under 50 ms

    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    try writePeerList(&buffer);
    try testing.expect(std.mem.indexOf(u8, buffer.items, "clock (peer - us)") != null);
    try testing.expect(std.mem.indexOf(u8, buffer.items, "ms \u{00b1}") != null);
}
