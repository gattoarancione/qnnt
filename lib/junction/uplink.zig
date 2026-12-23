//! The uplink: one node's connection to a junction (proposals/junction.md), inside the
//! library. Two scopes, one engine:
//!
//!   * **node** (phase 3): `QNNT_JUNCTION` and a key make any node use the junction for
//!     what its own directory does not have. It exports this node's own publishers and
//!     responders, and imports whatever the junction offers that its key may have (`*`
//!     by default): a remote topic becomes a local relay publisher, a remote procedure a
//!     local relay responder. Subscribers, queues, events, `qnnt-cat` and every binding
//!     then work unchanged, because to them it is all local.
//!   * **site** (`qnnt-uplink`): the same, but it exports the whole directory -- every
//!     node on the site -- and imports only what `--import` names.
//!
//! What both share:
//!
//!   * **Nothing goes up that nobody wants.** A topic is subscribed to locally only while
//!     the junction says `want`; a relay asks for data only while it has local subscribers.
//!   * **The directory comes first.** A remote name the directory already has from someone
//!     else is not relayed; it is kept in mind, and relayed if the local one goes away.
//!   * **No loops.** Relays are never exported, the junction never sends a party its own
//!     names, and a site uplink skips names a node on its host already relays.
//!   * **Receive/transmit crosses too.** A local receiver is offered with its contract;
//!     each transmitter the junction attaches to it becomes a local transmitter here,
//!     returning credit as the receiver takes its messages. A remote receiver becomes a
//!     local relay receiver with the same contract; each local transmitter that attaches
//!     to it becomes a transmitter at the junction, and the relay's handler forwards a
//!     message only once the junction has granted credit for it, so the receiver's pace
//!     reaches the transmitter across both hops. Busy, preempted and expired come back
//!     to the local transmitter as the remote receiver's own answers would.
//!   * **Routes are on record.** Each relayed or exported name gets a route note in the
//!     registry, refreshed every second, so `qnnt-ls --routes` can show it.
//!
//! One uplink per process, like one node per process. The link is Noise_XX then encrypted
//! records (proto/noise.zig), with a reader thread, a writer thread draining one queue,
//! and the loop that keeps declarations in step with the directory.

const std = @import("std");
const qnnt = @import("../qnnt.zig");
const Q = qnnt.Qnnt;
const proto = @import("../proto/junction.zig");
const noise = @import("../proto/noise.zig");
const topics = @import("../topics.zig");
const resolve = @import("../resolve.zig");
const Io = std.Io;

const gpa = @import("../alloc.zig").allocator;

pub const Scope = enum { node, site };

pub const Config = struct {
    host: []const u8,
    port: u16 = proto.default_port,
    /// The junction's public key, which it must prove.
    junction_key: [noise.key_len]u8,
    /// This party's key pair.
    me: noise.KeyPair,
    scope: Scope = .node,
    /// Remote names to bring here.
    imports: []const []const u8 = &.{"*"},
    /// Local names to offer; empty means all of them in scope.
    exports: []const []const u8 = &.{},
    /// Topics that are text lines rather than TOLD; framing is not in the directory.
    lines: []const []const u8 = &.{},
    /// Topics never dropped for a slow link.
    strict: []const []const u8 = &.{},
    /// Procedures the junction may answer identical requests to once.
    share: []const []const u8 = &.{},
    timeout_ms: u32 = 5000,
};

fn matchAny(globs: []const []const u8, name: []const u8) bool {
    for (globs) |g| if (topics.globMatch(g, name)) return true;
    return false;
}

var config: ?Config = null;
var via_buf: [300]u8 = undefined;
var via: []const u8 = "";

/// Set before `run()`; null turns the uplink off.
pub fn configure(c: ?Config) void {
    config = c;
    if (c) |cc| via = std.fmt.bufPrint(&via_buf, "{s}:{d}", .{ cc.host, cc.port }) catch "junction";
}

pub fn configured() bool {
    return config != null;
}

fn io() Io {
    return qnnt.io;
}

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("uplink: " ++ fmt ++ "\n", args);
}

// ---------------------------------------------------------------- the link

/// Everything sent goes through one queue and one writer thread, so the library threads
/// that hand messages in never write to the socket themselves.
const queue_cap = 4 << 20;

var link: struct {
    fd: std.c.fd_t = -1,
    alive: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    queue: std.ArrayList(u8) = .empty,
    max_frame: u32 = proto.min_max_frame,
    next_ch: std.atomic.Value(u32) = .init(1),
    last_rx_us: std.atomic.Value(i64) = .init(0),
    dropped: std.atomic.Value(u64) = .init(0),
    /// Each used by one thread once the session runs: `send` by the writer, `recv` by
    /// the reader.
    transport: noise.Transport = .{ .send = .{}, .recv = .{} },
    /// What the handshake read past `jct-ok`, for the reader.
    carry: std.ArrayList(u8) = .empty,
    carry_plain: std.ArrayList(u8) = .empty,
    /// Set when the junction has answered the first round of declarations: every match
    /// and offer it had for them has been handled.
    synced: std.atomic.Value(bool) = .init(false),
    sync_ping_sent: bool = false,
} = .{};

fn newChannel() u32 {
    while (true) {
        const ch = link.next_ch.fetchAdd(1, .monotonic) & ~proto.junction_channel_bit;
        if (ch != 0) return ch;
    }
}

const Wait = enum { wait, drop };

/// Queue one frame. `drop` gives up when the queue is full (and counts it); `wait` waits
/// for room. False when the link is down or the frame was dropped.
fn enqueue(frame_type: proto.FrameType, ch: u32, payload: []const u8, how: Wait) bool {
    const h = proto.header(frame_type, ch, payload.len);
    while (true) {
        if (!link.alive.load(.monotonic)) return false;
        link.mutex.lockUncancelable(io());
        if (link.queue.items.len + h.len + payload.len <= queue_cap or link.queue.items.len == 0) {
            link.queue.appendSlice(gpa, &h) catch {
                link.mutex.unlock(io());
                return false;
            };
            link.queue.appendSlice(gpa, payload) catch {
                link.queue.shrinkRetainingCapacity(link.queue.items.len - h.len);
                link.mutex.unlock(io());
                return false;
            };
            link.mutex.unlock(io());
            link.cond.signal(io());
            return true;
        }
        link.mutex.unlock(io());
        if (how == .drop) {
            _ = link.dropped.fetchAdd(1, .monotonic);
            return false;
        }
        Q.sleepMs(1);
    }
}

fn sendLine(line: proto.Line) bool {
    var buf: [proto.header_len + 600]u8 = undefined;
    const bytes = proto.encodeLine(&buf, line) orelse return false;
    return enqueue(.line, 0, bytes[proto.header_len..], .wait);
}

fn writerLoop() void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    while (true) {
        link.mutex.lockUncancelable(io());
        while (link.queue.items.len == 0 and link.alive.load(.monotonic)) link.cond.waitUncancelable(io(), &link.mutex);
        std.mem.swap(std.ArrayList(u8), &out, &link.queue);
        link.mutex.unlock(io());
        if (!link.alive.load(.monotonic)) return;
        // Sealed into records: one per 64 KiB of frames, whatever the frames' sizes.
        wire.clearRetainingCapacity();
        var plain = out.items;
        while (plain.len != 0) {
            const n = @min(plain.len, proto.max_record_plain);
            const at = wire.items.len;
            wire.resize(gpa, at + proto.record_header + n + noise.tag_len) catch return endLink("out of memory");
            wire.items[at..][0..proto.record_header].* = proto.recordHeader(n + noise.tag_len);
            _ = link.transport.send.encrypt("", plain[0..n], wire.items[at + proto.record_header ..]) catch return endLink("the session's nonces ran out");
            plain = plain[n..];
        }
        var off: usize = 0;
        while (off < wire.items.len) {
            const n = std.c.write(link.fd, wire.items[off..].ptr, wire.items.len - off);
            if (n <= 0) {
                if (n < 0 and std.posix.errno(n) == .INTR) continue;
                endLink("the junction stopped reading");
                return;
            }
            off += @intCast(n);
        }
        out.clearRetainingCapacity();
    }
}

fn endLink(why: []const u8) void {
    if (!link.alive.swap(false, .monotonic)) return;
    if (!Q.stopRequested()) log("link to the junction lost: {s}", .{why});
    _ = std.c.shutdown(link.fd, std.c.SHUT.RDWR);
    link.cond.broadcast(io());
}

// ---------------------------------------------------------------- session state
//
// One mutex over all of it. The reader thread, the sync loop, the library's subscription
// threads and its responder threads all touch it, briefly.

var state_mutex: Io.Mutex = .init;

const Export = struct {
    name: []u8,
    ch: u32,
    kind: enum { topic, procedure, receiver },
    /// A receiver's, from the directory; its schema is `schema_buf`.
    contract: proto.Contract = .{},
    schema_buf: []u8 = &.{},
    framing: proto.Framing = .told,
    policy: proto.Policy = .latest,
    subscribed: bool = false,
    /// Node scope: taken from this process's own `publish` calls, not subscribed to.
    tapped: bool = false,
    refused: bool = false,
    seen: bool = true,
};

const Import = struct {
    name: []u8,
    wanted: bool = false,
    /// False while the directory has the name from someone else: matched, not relayed.
    relayed: bool = false,
};

var exports: std.StringHashMap(*Export) = .init(gpa);
var export_by_ch: std.AutoHashMap(u32, *Export) = .init(gpa);
/// Remote topics by the channel their data arrives on.
var imports: std.AutoHashMap(u32, *Import) = .init(gpa);
/// Names this uplink republished here, which it must never export back.
var republished: std.StringHashMap(void) = .init(gpa);
/// Remote procedures served here, by name.
var imported_procs: std.StringHashMap(*ImportProc) = .init(gpa);
/// Remote procedures offered but served here by someone else: relayed if that goes.
var deferred_procs: std.StringHashMap(void) = .init(gpa);
/// A call whose payload is the next data frame on its channel.
var call_awaiting: std.AutoHashMap(u32, *Export) = .init(gpa);
/// Requests forwarded for a local requester, by the channel of their `req`.
var forwarded: std.AutoHashMap(u32, *Forward) = .init(gpa);
/// Kinds learned from the registry, so each name is asked about once (site scope).
var kinds: std.StringHashMap(Kind) = .init(gpa);
/// Names a node-scope uplink on this host relays, which a site uplink must not export.
var relayed_elsewhere: std.StringHashMap(void) = .init(gpa);
/// Remote receivers relayed here, and those offered while the directory has the name from
/// someone else, waiting: both by name.
var relays: std.StringHashMap(*Relay) = .init(gpa);
var deferred_rx: std.StringHashMap(*Relay) = .init(gpa);
/// Transmitters at the junction for local transmitters to a relay, by their channel.
var tx_links: std.AutoHashMap(u32, *TxLink) = .init(gpa);
/// Remote transmitters attached to a local receiver, by the channel they arrive on; and
/// those stopped, for the session loop to join.
var feeds: std.AutoHashMap(u32, *Feed) = .init(gpa);
var feeds_ended: std.ArrayList(*Feed) = .empty;

const Kind = enum { topic, procedure, receiver, other };

fn lock() void {
    state_mutex.lockUncancelable(io());
}
fn unlock() void {
    state_mutex.unlock(io());
}

// ---------------------------------------------------------------- the registry

fn registry(cmd: []const u8, buf: []u8) ?[]const u8 {
    return Q.registryCommand(cmd, buf) catch null;
}

fn firstLineIsUri(reply: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, reply, "\r\n");
    while (lines.next()) |l| {
        if (l[0] == '#') continue;
        return std.mem.startsWith(u8, l, "tcp://");
    }
    return false;
}

/// Names the registry lists as stale: registered by a process that stopped refreshing them,
/// most often one killed before it could unregister. The registry keeps such an entry,
/// and resolves it, so the uplink must not defer to it. Read once a second.
var stale_names: std.StringHashMap(void) = .init(gpa);

fn readStale() void {
    var buf: [256 * 1024]u8 = undefined;
    const text = registry("list", &buf) orelse return;
    var it = stale_names.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    stale_names.clearRetainingCapacity();
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        // Rows are indented, for a terminal.
        const l = std.mem.trim(u8, raw, " \t");
        if (l.len == 0 or l[0] == '#') continue;
        const name_end = std.mem.indexOfAny(u8, l, " \t") orelse continue;
        const trimmed = l;
        const state_start = (std.mem.lastIndexOfAny(u8, trimmed, " \t") orelse continue) + 1;
        if (!std.mem.eql(u8, trimmed[state_start..], "stale")) continue;
        const key = gpa.dupe(u8, l[0..name_end]) catch continue;
        stale_names.put(key, {}) catch gpa.free(key);
    }
}

/// Whether the directory has `name` as that kind, live, from anyone.
fn inDirectory(name: []const u8, procedure: bool) bool {
    return inDirectoryAs(name, if (procedure) "rpc-find" else "sub");
}

/// The same, by the registry verb that resolves the kind: `sub`, `rpc-find`, `rx-find`.
fn inDirectoryAs(name: []const u8, verb: []const u8) bool {
    if (stale_names.contains(name)) return false;
    var buf: [1024]u8 = undefined;
    var cmd: [320]u8 = undefined;
    const text = std.fmt.bufPrint(&cmd, "{s} {s}", .{ verb, name }) catch return false;
    return firstLineIsUri(registry(text, &buf) orelse return false);
}

/// A local receiver's contract, from its `rx-find` answer; the schema is copied into
/// `schema_out`. Null if the directory does not have it as a receiver.
fn receiverContract(name: []const u8, schema_out: []u8) ?proto.Contract {
    var buf: [1024]u8 = undefined;
    var cmd: [320]u8 = undefined;
    const text = std.fmt.bufPrint(&cmd, "rx-find {s}", .{name}) catch return null;
    const reply = registry(text, &buf) orelse return null;
    if (!firstLineIsUri(reply)) return null;
    // One token a line; the address lines carry no `key=` the contract knows.
    var lines = std.mem.tokenizeAny(u8, reply, "\r\n");
    var c = proto.Contract.parseTokens(&lines) orelse return null;
    if (c.schema.len > schema_out.len) return null;
    @memcpy(schema_out[0..c.schema.len], c.schema);
    c.schema = schema_out[0..c.schema.len];
    return c;
}

fn classify(name: []const u8) Kind {
    if (kinds.get(name)) |k| return k;
    var k: Kind = .other;
    if (inDirectory(name, true)) k = .procedure else if (inDirectoryAs(name, "rx-find")) k = .receiver else if (inDirectory(name, false)) k = .topic;
    if (gpa.dupe(u8, name)) |key| kinds.put(key, k) catch gpa.free(key) else |_| {}
    return k;
}

/// Route notes for `names`, in as few registry commands as fit.
fn noteRoutes(dir: []const u8, names: []const []const u8) void {
    var cmd: [1000]u8 = undefined;
    var reply: [256]u8 = undefined;
    var i: usize = 0;
    while (i < names.len) {
        var w: std.Io.Writer = .fixed(&cmd);
        w.print("route {s} {s}", .{ dir, via }) catch return;
        const line_first = i;
        while (i < names.len) : (i += 1) {
            if (w.end + 1 + names[i].len > cmd.len) break;
            w.print(" {s}", .{names[i]}) catch break;
        }
        if (i == line_first) i += 1; // a name too long for a line: skipped
        _ = registry(w.buffered(), &reply);
    }
}

/// Names a node on this host relays from a junction or offers to one itself, for a site
/// uplink to leave alone: relaying a relay back would loop, and offering what a node
/// offers already would be refused as a conflict.
fn readRelayedElsewhere() void {
    var buf: [64 * 1024]u8 = undefined;
    const text = registry("routes", &buf) orelse return;
    var it = relayed_elsewhere.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    relayed_elsewhere.clearRetainingCapacity();
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |l| {
        if (l[0] == '#') continue;
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        const name = f.next() orelse continue;
        _ = f.next() orelse continue;
        if (republished.contains(name) or imported_procs.contains(name) or exports.contains(name)) continue;
        const key = gpa.dupe(u8, name) catch continue;
        relayed_elsewhere.put(key, {}) catch gpa.free(key);
    }
}

// ---------------------------------------------------------------- exports

fn onTopicText(_: []const u8, msg: []const u8, ctx: ?*anyopaque) void {
    forwardExport(@ptrCast(@alignCast(ctx.?)), msg);
}

fn onTopicFrame(_: []const u8, frame: qnnt.Told.Frame, ctx: ?*anyopaque) void {
    forwardExport(@ptrCast(@alignCast(ctx.?)), frame.raw);
}

fn onTap(ctx: ?*anyopaque, data: []const u8) void {
    forwardExport(@ptrCast(@alignCast(ctx.?)), data);
}

fn forwardExport(e: *Export, msg: []const u8) void {
    if (msg.len > link.max_frame) {
        log("a {d}-byte message on {s} is over the link's {d}-byte limit; not sent", .{ msg.len, e.name, link.max_frame });
        return;
    }
    _ = enqueue(.data, e.ch, msg, if (e.policy == .strict) .wait else .drop);
}

const max_names = 1024;

/// Declare what is in scope and the junction has not been told of; take back what is gone.
fn syncExports(cfg: *const Config) void {
    var names: [max_names][]const u8 = undefined;
    var procedure: [max_names]bool = @splat(false);
    var receiver: [max_names]bool = @splat(false);
    var name_buf: [64 * 1024]u8 = undefined;
    var n: usize = 0;
    switch (cfg.scope) {
        .site => {
            n = Q.listTopics(&names, &name_buf) catch return;
        },
        .node => {
            var owned: [max_names]qnnt.OwnedName = undefined;
            n = qnnt.ownedNamesFn(&owned, &name_buf);
            for (owned[0..n], 0..) |o, i| {
                names[i] = o.name;
                procedure[i] = o.procedure;
                receiver[i] = o.receiver;
            }
        },
    }

    lock();
    defer unlock();
    if (cfg.scope == .site) readRelayedElsewhere();
    var it = exports.valueIterator();
    while (it.next()) |e| e.*.seen = false;
    for (names[0..n], 0..) |name, i| {
        if (republished.contains(name) or imported_procs.contains(name) or relays.contains(name) or relayed_elsewhere.contains(name)) continue;
        if (cfg.exports.len != 0 and !matchAny(cfg.exports, name)) continue;
        if (exports.get(name)) |e| {
            e.seen = true;
            continue;
        }
        const kind: Kind = switch (cfg.scope) {
            .site => classify(name),
            .node => if (procedure[i]) .procedure else if (receiver[i]) .receiver else .topic,
        };
        if (kind == .other) continue;
        var schema: [64]u8 = undefined;
        const terms: proto.Contract = if (kind == .receiver) receiverContract(name, &schema) orelse continue else .{};
        const e = gpa.create(Export) catch continue;
        e.* = .{ .name = gpa.dupe(u8, name) catch {
            gpa.destroy(e);
            continue;
        }, .ch = newChannel(), .kind = switch (kind) {
            .topic => .topic,
            .procedure => .procedure,
            else => .receiver,
        } };
        if (kind == .receiver) {
            e.schema_buf = gpa.dupe(u8, terms.schema) catch {
                gpa.free(e.name);
                gpa.destroy(e);
                continue;
            };
            e.contract = terms;
            e.contract.schema = e.schema_buf;
            _ = sendLine(.{ .rx = .{ .ch = e.ch, .name = e.name, .contract = e.contract } });
        } else if (kind == .topic) {
            e.framing = if (matchAny(cfg.lines, name)) .lines else .told;
            e.policy = if (matchAny(cfg.strict, name)) .strict else .latest;
            _ = sendLine(.{ .@"pub" = .{ .ch = e.ch, .topic = e.name, .framing = e.framing, .policy = e.policy } });
        } else {
            _ = sendLine(.{ .serve = .{ .ch = e.ch, .procedure = e.name, .share = matchAny(cfg.share, name) } });
        }
        exports.put(e.name, e) catch {};
        export_by_ch.put(e.ch, e) catch {};
    }
    // Gone from scope: gone from the junction.
    var gone: std.ArrayList(*Export) = .empty;
    defer gone.deinit(gpa);
    it = exports.valueIterator();
    while (it.next()) |e| if (!e.*.seen) gone.append(gpa, e.*) catch {};
    for (gone.items) |e| {
        if (!e.refused) _ = sendLine(.{ .close = .{ .ch = e.ch } });
        if (kinds.fetchRemove(e.name)) |kv| gpa.free(kv.key);
        dropExport(e);
    }
}

fn dropExport(e: *Export) void {
    if (e.subscribed) _ = Q.removeSubscriber(e.name);
    if (e.tapped) qnnt.setPublishTap(e.name, null);
    if (e.kind == .receiver) endFeedsOf(e.ch);
    _ = exports.remove(e.name);
    _ = export_by_ch.remove(e.ch);
    gpa.free(e.schema_buf);
    gpa.free(e.name);
    gpa.destroy(e);
}

fn setWanted(e: *Export, wanted: bool) void {
    if (e.kind != .topic) return;
    if (e.tapped or (wanted and config != null and config.?.scope == .node)) {
        // This node's own topic: its messages are taken as it publishes them, whole, so
        // neither a socket nor a guess at the framing is needed.
        if (e.tapped == wanted) return;
        qnnt.setPublishTap(e.name, if (wanted) .{ .call = onTap, .ctx = e } else null);
        e.tapped = wanted;
        return;
    }
    if (e.subscribed == wanted) return;
    if (wanted) {
        const ok = if (e.framing == .lines) Q.subscribe(e.name, onTopicText, e) else Q.subscribeFrames(e.name, onTopicFrame, e);
        e.subscribed = ok;
    } else {
        _ = Q.removeSubscriber(e.name);
        e.subscribed = false;
    }
}

// ---------------------------------------------------------------- calls from the junction
//
// Served by a few worker threads with blocking requests, not with `requestBegin`: that
// one's replies come back through `pollReplies`, which belongs to the application.

const CallJob = struct { ch: u32, name: []u8, payload: []u8 };
const call_workers = 2;
const max_queued_calls = 256;

var calls_mutex: Io.Mutex = .init;
var calls_cond: Io.Condition = .init;
var calls_queue: std.ArrayList(CallJob) = .empty;
var calls_stop = std.atomic.Value(bool).init(false);

fn queueCall(ch: u32, name: []const u8, payload: []const u8) void {
    const job: CallJob = .{
        .ch = ch,
        .name = gpa.dupe(u8, name) catch return refuse(ch, "failed"),
        .payload = gpa.dupe(u8, payload) catch return refuse(ch, "failed"),
    };
    calls_mutex.lockUncancelable(io());
    const full = calls_queue.items.len >= max_queued_calls;
    if (!full) calls_queue.append(gpa, job) catch {};
    calls_mutex.unlock(io());
    if (full) {
        gpa.free(job.name);
        gpa.free(job.payload);
        return refuse(ch, "busy");
    }
    calls_cond.signal(io());
}

fn refuse(ch: u32, reason: []const u8) void {
    _ = sendLine(.{ .close = .{ .ch = ch, .reason = reason } });
}

fn callWorker() void {
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    reply.resize(gpa, Q.maxFrameBytes()) catch return;
    while (true) {
        calls_mutex.lockUncancelable(io());
        while (calls_queue.items.len == 0 and !calls_stop.load(.monotonic)) calls_cond.waitUncancelable(io(), &calls_mutex);
        if (calls_stop.load(.monotonic)) {
            calls_mutex.unlock(io());
            return;
        }
        const job = calls_queue.orderedRemove(0);
        calls_mutex.unlock(io());
        defer {
            gpa.free(job.name);
            gpa.free(job.payload);
        }
        const timeout = if (config) |c| c.timeout_ms else 5000;
        var len: usize = 0;
        const status = Q.request(job.name, job.payload, timeout, reply.items, &len);
        switch (status) {
            .ok => _ = enqueue(.data, job.ch, reply.items[0..len], .wait),
            else => refuse(job.ch, @tagName(status)),
        }
    }
}

// ---------------------------------------------------------------- imports

fn relayTopic(imp: *Import) void {
    if (republished.contains(imp.name)) {
        imp.relayed = true;
        return;
    }
    if (!Q.runPublisher(imp.name, null, null, null)) return;
    const key = gpa.dupe(u8, imp.name) catch return;
    republished.put(key, {}) catch gpa.free(key);
    imp.relayed = true;
    log("{s} now published here, from the junction", .{imp.name});
}

fn importTopic(cfg: *const Config, ch: u32, name: []const u8) void {
    const imp = gpa.create(Import) catch return;
    imp.* = .{ .name = gpa.dupe(u8, name) catch {
        gpa.destroy(imp);
        return;
    } };
    imports.put(ch, imp) catch {
        gpa.free(imp.name);
        gpa.destroy(imp);
        return;
    };
    // Published here already, by this site or another node: the directory comes first.
    const here = republished.contains(name) or
        (!exports.contains(name) and inDirectory(name, false)) or
        (cfg.scope == .site and exports.contains(name));
    if (here and !republished.contains(name)) return;
    relayTopic(imp);
}

fn dropImport(ch: u32, unpublish: bool) void {
    const kv = imports.fetchRemove(ch) orelse return;
    const imp = kv.value;
    if (unpublish and imp.relayed) {
        // Another channel may carry the same topic again (a strict restart); only a topic
        // no longer arriving on any is taken down.
        var still = false;
        var it = imports.valueIterator();
        while (it.next()) |other| if (std.mem.eql(u8, other.*.name, imp.name)) {
            still = true;
        };
        if (!still) if (republished.fetchRemove(imp.name)) |r| {
            _ = Q.removePublisher(imp.name);
            gpa.free(r.key);
        };
    }
    gpa.free(imp.name);
    gpa.destroy(imp);
}

/// Matches the directory had from someone else: relayed now if that one went away.
fn retryDeferred() void {
    var it = imports.valueIterator();
    while (it.next()) |ip| {
        const imp = ip.*;
        if (imp.relayed or exports.contains(imp.name)) continue;
        if (!inDirectory(imp.name, false)) relayTopic(imp);
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var di = deferred_procs.keyIterator();
    while (di.next()) |k| if (!inDirectory(k.*, true)) names.append(gpa, k.*) catch {};
    for (names.items) |name| {
        _ = deferred_procs.remove(name);
        relayProc(name);
        gpa.free(name);
    }
    var waiting: std.ArrayList(*Relay) = .empty;
    defer waiting.deinit(gpa);
    var ri = deferred_rx.valueIterator();
    while (ri.next()) |r| if (!inDirectoryAs(r.*.name, "rx-find")) waiting.append(gpa, r.*) catch {};
    for (waiting.items) |r| {
        _ = deferred_rx.remove(r.name);
        startRelay(r);
    }
}

/// Want while the republished topic has local subscribers; quiet when it has none.
fn syncWants() void {
    lock();
    defer unlock();
    var it = imports.iterator();
    while (it.next()) |kv| {
        const imp = kv.value_ptr.*;
        const wanted = imp.relayed and Q.subscriberCount(imp.name) > 0;
        if (wanted == imp.wanted) continue;
        imp.wanted = wanted;
        _ = sendLine(if (wanted) .{ .want = kv.key_ptr.* } else .{ .quiet = kv.key_ptr.* });
    }
}

const Forward = struct {
    reply: std.ArrayList(u8) = .empty,
    have_reply: bool = false,
    expect_data: bool = false,
    ended: bool = false,
};

const ImportProc = struct {
    name: []u8,
    /// The reply handed back to the library, which writes it after the handler returns;
    /// requests to one responder come one at a time, so one buffer per procedure is enough.
    buf: std.ArrayList(u8) = .empty,
};

fn onImportedRequest(procedure: []const u8, request: []const u8, ctx: ?*anyopaque) ?[]const u8 {
    const ip: *ImportProc = @ptrCast(@alignCast(ctx.?));
    if (!link.alive.load(.monotonic)) return null;
    const timeout_ms = if (config) |c| c.timeout_ms else 5000;
    var f: Forward = .{};
    const ch = newChannel();
    lock();
    forwarded.put(ch, &f) catch {
        unlock();
        return null;
    };
    unlock();
    defer {
        lock();
        _ = forwarded.remove(ch);
        unlock();
        f.reply.deinit(gpa);
    }
    if (!sendLine(.{ .req = .{ .ch = ch, .target = procedure, .mode = .first, .timeout_ms = timeout_ms } })) return null;
    if (!enqueue(.data, ch, request, .wait)) return null;
    const deadline = Q.nowMicros() + @as(i64, timeout_ms) * 1000 + 500_000;
    while (Q.nowMicros() < deadline and link.alive.load(.monotonic) and !Q.stopRequested()) {
        lock();
        const done = f.have_reply or f.ended;
        unlock();
        if (done) break;
        Q.sleepMs(2);
    }
    lock();
    defer unlock();
    if (!f.have_reply) return null;
    ip.buf.clearRetainingCapacity();
    ip.buf.appendSlice(gpa, f.reply.items) catch return null;
    return ip.buf.items;
}

fn importProc(name: []const u8) void {
    if (imported_procs.contains(name) or deferred_procs.contains(name)) return;
    if (exports.contains(name)) return; // served here, and exported: the junction never offers it back
    if (inDirectory(name, true)) {
        const key = gpa.dupe(u8, name) catch return;
        deferred_procs.put(key, {}) catch gpa.free(key);
        return;
    }
    relayProc(name);
}

fn relayProc(name: []const u8) void {
    const ip = gpa.create(ImportProc) catch return;
    ip.* = .{ .name = gpa.dupe(u8, name) catch {
        gpa.destroy(ip);
        return;
    } };
    if (!Q.addResponder(ip.name, onImportedRequest, ip)) {
        gpa.free(ip.name);
        gpa.destroy(ip);
        return;
    }
    imported_procs.put(ip.name, ip) catch {};
    log("{s} now served here, through the junction", .{name});
}

fn dropImportedProc(name: []const u8) void {
    if (deferred_procs.fetchRemove(name)) |kv| gpa.free(kv.key);
    const kv = imported_procs.fetchRemove(name) orelse return;
    // Outside the lock: removing a responder joins its thread, which may be waiting for it.
    unlock();
    _ = Q.removeResponder(kv.value.name);
    lock();
    kv.value.buf.deinit(gpa);
    gpa.free(kv.value.name);
    gpa.destroy(kv.value);
}

/// Whether `name` is a procedure this uplink serves here, waiting up to `timeout_ms` for
/// the first answer from the junction if the link is still young. For `request`, which
/// would otherwise report `no_procedure` for a name the junction was about to offer.
pub fn awaitProcedure(name: []const u8, timeout_ms: u64) bool {
    if (!awaitSync(timeout_ms)) return false;
    lock();
    defer unlock();
    return imported_procs.contains(name);
}

/// Wait up to `timeout_ms` for the junction to have answered this link's first round of
/// declarations; false when there is no uplink, no link yet, or the time ran out.
pub fn awaitSync(timeout_ms: u64) bool {
    if (config == null) return false;
    const deadline = Q.nowMicros() + @as(i64, @intCast(timeout_ms)) * 1000;
    while (!link.synced.load(.monotonic)) {
        if (Q.nowMicros() >= deadline or Q.stopRequested()) return false;
        Q.sleepMs(10);
    }
    return true;
}

// ---------------------------------------------------------------- receive/transmit: a local receiver
//
// Each transmitter the junction attaches to a local receiver is a `Feed`: a local
// transmitter, and a thread that hands it the messages as they arrive and returns credit
// to the junction as the receiver takes them. The junction never sends more than it was
// granted, so the queue is bounded by the receiver's window.
//
// Credit goes back only for what the receiver has room for. A strict `transmit` waits for
// that room itself. A keep_last one never waits: it would hold the message and drop older
// ones here, after they crossed the link. So a keep_last feed leaves a message queued
// until the local transmitter has credit, and the junction, granted nothing meanwhile,
// keeps the newest and supersedes the rest before they are sent.

const Feed = struct {
    ch: u32,
    /// The export's channel: its feeds end with it.
    rx_ch: u32,
    name: []u8,
    schema: []u8,
    priority: u8,
    window: u16,
    keep_last: bool,
    mutex: Io.Mutex = .init,
    queue: std.ArrayList([]u8) = .empty,
    beats: u32 = 0,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
};

fn startFeed(e: *Export, a: proto.Attach) void {
    if (feeds.contains(a.ch)) return;
    const f = gpa.create(Feed) catch return refuse(a.ch, "failed");
    f.* = .{
        .ch = a.ch,
        .rx_ch = e.ch,
        .name = gpa.dupe(u8, e.name) catch {
            gpa.destroy(f);
            return refuse(a.ch, "failed");
        },
        .schema = gpa.dupe(u8, e.contract.schema) catch {
            gpa.free(f.name);
            gpa.destroy(f);
            return refuse(a.ch, "failed");
        },
        .priority = a.priority,
        .window = e.contract.credit,
        .keep_last = e.contract.delivery == .keep_last,
    };
    feeds.put(a.ch, f) catch return freeFeed(f);
    f.thread = std.Thread.spawn(.{}, feedLoop, .{f}) catch {
        _ = feeds.remove(a.ch);
        refuse(a.ch, "failed");
        return freeFeed(f);
    };
}

fn feedLoop(f: *Feed) void {
    defer f.done.store(true, .monotonic);
    const tx = Q.openTransmitter(f.name, .{ .priority = f.priority, .schema = f.schema }) orelse {
        log("{s}: cannot open a transmitter for the junction's", .{f.name});
        return refuse(f.ch, "failed");
    };
    defer tx.close();
    const grant_at: u32 = @max(1, f.window / 2);
    var consumed: u32 = 0;
    while (!f.stop.load(.monotonic) and !Q.stopRequested()) {
        // keep_last: only what the receiver has room for now (see above).
        const room = !f.keep_last or tx.availableCredit() != 0;
        f.mutex.lockUncancelable(io());
        const beats = f.beats;
        f.beats = 0;
        const msg: ?[]u8 = if (room and f.queue.items.len != 0) f.queue.orderedRemove(0) else null;
        const left = f.queue.items.len;
        f.mutex.unlock(io());
        if (beats != 0) _ = tx.heartbeat();
        const m = msg orelse {
            if (consumed != 0) {
                _ = sendLine(.{ .grant = .{ .ch = f.ch, .n = consumed } });
                consumed = 0;
            }
            Q.sleepMs(1);
            continue;
        };
        defer gpa.free(m);
        // Strict waits for the receiver's credit as long as it takes, a second at a time
        // so a stop is seen; keep_last never waits. Any other failure loses this message,
        // as it would a direct transmitter's.
        while (true) {
            tx.transmit(m, 1000) catch |err| {
                if (err == error.TimedOut and !f.stop.load(.monotonic) and !Q.stopRequested()) continue;
            };
            break;
        }
        consumed += 1;
        if (consumed >= grant_at or left == 0) {
            _ = sendLine(.{ .grant = .{ .ch = f.ch, .n = consumed } });
            consumed = 0;
        }
    }
}

fn feedData(f: *Feed, payload: []const u8) void {
    const copy = gpa.dupe(u8, payload) catch return;
    f.mutex.lockUncancelable(io());
    defer f.mutex.unlock(io());
    f.queue.append(gpa, copy) catch gpa.free(copy);
}

/// Stop a feed; the session loop joins it. Under the state lock.
fn endFeed(ch: u32) void {
    const kv = feeds.fetchRemove(ch) orelse return;
    kv.value.stop.store(true, .monotonic);
    feeds_ended.append(gpa, kv.value) catch {};
}

fn endFeedsOf(rx_ch: u32) void {
    var chans: std.ArrayList(u32) = .empty;
    defer chans.deinit(gpa);
    var it = feeds.valueIterator();
    while (it.next()) |f| if (f.*.rx_ch == rx_ch) chans.append(gpa, f.*.ch) catch {};
    for (chans.items) |ch| endFeed(ch);
}

fn freeFeed(f: *Feed) void {
    for (f.queue.items) |m| gpa.free(m);
    f.queue.deinit(gpa);
    gpa.free(f.name);
    gpa.free(f.schema);
    gpa.destroy(f);
}

/// Join the feeds that have stopped, or with `all`, every one, stopping them first.
fn reapFeeds(all: bool) void {
    var done: std.ArrayList(*Feed) = .empty;
    defer done.deinit(gpa);
    lock();
    if (all) {
        var chans: std.ArrayList(u32) = .empty;
        defer chans.deinit(gpa);
        var it = feeds.keyIterator();
        while (it.next()) |ch| chans.append(gpa, ch.*) catch {};
        for (chans.items) |ch| endFeed(ch);
    }
    var i: usize = 0;
    while (i < feeds_ended.items.len) {
        const f = feeds_ended.items[i];
        if (all or f.done.load(.monotonic)) {
            done.append(gpa, f) catch {};
            _ = feeds_ended.swapRemove(i);
        } else i += 1;
    }
    unlock();
    for (done.items) |f| {
        if (f.thread) |t| t.join();
        freeFeed(f);
    }
}

// ---------------------------------------------------------------- receive/transmit: a remote receiver
//
// A `Relay` is a local receiver standing in for one behind the junction, with its
// contract. Each local transmitter attached to it gets a transmitter of its own at the
// junction (`TxLink`), at its priority. The relay's handler forwards a message only
// against the junction's credit, waiting for it, so the local transmitter is held back
// by the remote receiver's pace through the relay's own window.

const Relay = struct {
    name: []u8,
    contract: proto.Contract,
    schema_buf: []u8,
    hooks: qnnt.ReceiverRelay = undefined,
    /// By the local transmitter's connection id. Only the relay's thread adds and removes.
    links: std.AutoHashMap(u64, *TxLink),
    /// The junction said busy: transmitters at or below the holder's priority are refused
    /// here, as the remote receiver would refuse them, until then.
    busy_prio: u8 = 0,
    busy_until_us: i64 = 0,
    busy_text: [80]u8 = undefined,
    busy_len: usize = 0,
    started: bool = false,
};

const TxLink = struct {
    id: u64,
    ch: u32,
    credit: u64 = 0,
    /// False once the junction closed it: the local transmitter is let go.
    live: bool = true,
    kick: ?[]const u8 = null,
};

var relay_dropped = std.atomic.Value(u64).init(0);

fn relayOptions(c: proto.Contract) qnnt.ReceiverOptions {
    const limit: u32 = @intCast(@min(Q.maxFrameBytes(), std.math.maxInt(u32)));
    return .{
        .max_bytes = if (c.max == 0) 0 else @min(c.max, limit),
        .schema = c.schema,
        .credit = c.credit,
        .mode = if (c.mode == .exclusive) .exclusive else .shared,
        .lease_ms = c.lease_ms,
        .delivery = if (c.delivery == .keep_last) .keep_last else .strict,
        .keep = c.keep,
    };
}

fn relayAdmit(ctx: ?*anyopaque, priority: u8) ?[]const u8 {
    const r: *Relay = @ptrCast(@alignCast(ctx.?));
    lock();
    defer unlock();
    if (Q.nowMicros() < r.busy_until_us and priority <= r.busy_prio) return r.busy_text[0..r.busy_len];
    return null;
}

fn relayAttached(ctx: ?*anyopaque, id: u64, priority: u8) void {
    const r: *Relay = @ptrCast(@alignCast(ctx.?));
    lock();
    defer unlock();
    const l = gpa.create(TxLink) catch return;
    l.* = .{ .id = id, .ch = newChannel() };
    r.links.put(id, l) catch return gpa.destroy(l);
    tx_links.put(l.ch, l) catch {};
    _ = sendLine(.{ .tx = .{ .ch = l.ch, .name = r.name, .priority = priority, .schema = r.contract.schema } });
}

fn relayHeartbeat(ctx: ?*anyopaque, id: u64) void {
    const r: *Relay = @ptrCast(@alignCast(ctx.?));
    lock();
    defer unlock();
    const l = r.links.get(id) orelse return;
    if (l.live) _ = sendLine(.{ .beat = l.ch });
}

fn relayDetached(ctx: ?*anyopaque, id: u64) void {
    const r: *Relay = @ptrCast(@alignCast(ctx.?));
    lock();
    defer unlock();
    const kv = r.links.fetchRemove(id) orelse return;
    const l = kv.value;
    if (l.live) _ = sendLine(.{ .close = .{ .ch = l.ch } });
    _ = tx_links.remove(l.ch);
    gpa.destroy(l);
}

fn relayKick(ctx: ?*anyopaque, id: u64) ?[]const u8 {
    const r: *Relay = @ptrCast(@alignCast(ctx.?));
    lock();
    defer unlock();
    const l = r.links.get(id) orelse return null;
    const why = l.kick orelse return null;
    l.kick = null;
    return why;
}

fn onRelayMessage(_: []const u8, frame: qnnt.Told.Frame, from: *const qnnt.TransmitterInfo, ctx: ?*anyopaque) void {
    const r: *Relay = @ptrCast(@alignCast(ctx.?));
    while (true) {
        lock();
        const l = r.links.get(from.id) orelse return unlock();
        if (!l.live or !link.alive.load(.monotonic)) {
            unlock();
            _ = relay_dropped.fetchAdd(1, .monotonic);
            return;
        }
        if (l.credit != 0) {
            l.credit -= 1;
            const ch = l.ch;
            unlock();
            _ = enqueue(.data, ch, frame.raw, .wait);
            return;
        }
        unlock();
        if (Q.stopRequested()) return;
        Q.sleepMs(1);
    }
}

/// The junction ended this local transmitter's stand-in there; it hears why the way it
/// would from the receiver itself.
fn txLinkClosed(l: *TxLink, reason: []const u8) void {
    l.live = false;
    _ = tx_links.remove(l.ch);
    if (std.mem.startsWith(u8, reason, "busy")) {
        // Refused at the junction: let it go and refuse it here until the holder may have
        // gone, so it retries on its usual cycle and is told busy, as directly.
        var it = relays.valueIterator();
        while (it.next()) |rp| if (rp.*.links.get(l.id) == l) {
            const r = rp.*;
            const prio_text = std.mem.trim(u8, reason[4..], " ");
            r.busy_prio = std.fmt.parseInt(u8, prio_text, 10) catch 255;
            r.busy_until_us = Q.nowMicros() + std.time.us_per_s;
            const text = std.fmt.bufPrint(&r.busy_text, "busy {s} is held through the junction by priority {d}", .{ r.name[0..@min(r.name.len, 32)], r.busy_prio }) catch "busy";
            r.busy_len = text.len;
        };
        l.kick = "preempted";
    } else if (std.mem.eql(u8, reason, "expired")) {
        l.kick = "expired";
    } else {
        l.kick = "preempted";
    }
}

fn importRx(name: []const u8, terms: proto.Contract) void {
    if (relays.contains(name) or deferred_rx.contains(name)) return;
    if (exports.contains(name)) return; // ours, offered there: never offered back
    const r = gpa.create(Relay) catch return;
    r.* = .{
        .name = gpa.dupe(u8, name) catch {
            gpa.destroy(r);
            return;
        },
        .contract = terms,
        .schema_buf = gpa.dupe(u8, terms.schema) catch {
            gpa.free(r.name);
            gpa.destroy(r);
            return;
        },
        .links = .init(gpa),
    };
    r.contract.schema = r.schema_buf;
    r.hooks = .{ .ctx = r, .admit = relayAdmit, .attached = relayAttached, .heartbeat = relayHeartbeat, .detached = relayDetached, .kick = relayKick };
    if (inDirectoryAs(name, "rx-find")) {
        deferred_rx.put(r.name, r) catch freeRelay(r);
        return;
    }
    startRelay(r);
}

fn startRelay(r: *Relay) void {
    if (!qnnt.addReceiverRelay(r.name, relayOptions(r.contract), onRelayMessage, r, &r.hooks)) return freeRelay(r);
    r.started = true;
    relays.put(r.name, r) catch {};
    log("{s} now receives here, through the junction", .{r.name});
}

fn freeRelay(r: *Relay) void {
    var it = r.links.valueIterator();
    while (it.next()) |l| {
        _ = tx_links.remove(l.*.ch);
        gpa.destroy(l.*);
    }
    r.links.deinit();
    gpa.free(r.schema_buf);
    gpa.free(r.name);
    gpa.destroy(r);
}

/// Under the lock, which it lets go while the relay's thread is joined: its hooks take it.
fn dropRelay(name: []const u8) void {
    if (deferred_rx.fetchRemove(name)) |kv| return freeRelay(kv.value);
    const kv = relays.fetchRemove(name) orelse return;
    const r = kv.value;
    // Not live any more: a handler waiting for credit gives up.
    var it = r.links.valueIterator();
    while (it.next()) |l| l.*.live = false;
    unlock();
    _ = Q.removeReceiver(r.name);
    lock();
    freeRelay(r);
}

// ---------------------------------------------------------------- the reader

fn readerLoop(cfg: *const Config) void {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    var in: std.ArrayList(u8) = .empty;
    defer in.deinit(gpa);
    raw.appendSlice(gpa, link.carry.items) catch return endLink("out of memory");
    in.appendSlice(gpa, link.carry_plain.items) catch return endLink("out of memory");
    var buf: [64 * 1024]u8 = undefined;
    var first = true;
    while (link.alive.load(.monotonic)) {
        if (!first) {
            const n = std.c.read(link.fd, &buf, buf.len);
            if (n <= 0) {
                // AGAIN: the receive timeout, there so this loop sees a stop.
                if (n < 0) switch (std.posix.errno(n)) {
                    .INTR, .AGAIN => continue,
                    else => {},
                };
                endLink(if (n == 0) "the junction closed the connection" else "read failed");
                return;
            }
            link.last_rx_us.store(Q.nowMicros(), .monotonic);
            raw.appendSlice(gpa, buf[0..@intCast(n)]) catch return endLink("out of memory");
        }
        first = false;
        var roff: usize = 0;
        while (true) {
            const rec = (proto.decodeRecord(raw.items[roff..], proto.max_record) catch return endLink("a malformed record")) orelse break;
            roff += rec.size;
            const at = in.items.len;
            in.resize(gpa, at + rec.body.len) catch return endLink("out of memory");
            const plain = link.transport.recv.decrypt("", rec.body, in.items[at..]) catch return endLink("a record failed to authenticate");
            in.shrinkRetainingCapacity(at + plain.len);
        }
        const rrest = raw.items.len - roff;
        std.mem.copyForwards(u8, raw.items[0..rrest], raw.items[roff..]);
        raw.shrinkRetainingCapacity(rrest);

        var off: usize = 0;
        while (true) {
            const f = (proto.decode(in.items[off..], link.max_frame) catch return endLink("a malformed frame")) orelse break;
            off += f.size;
            switch (f.type) {
                .line => if (proto.Line.parse(f.payload)) |l| handleLine(cfg, l),
                .data => handleData(f.channel, f.payload),
                _ => {},
            }
        }
        const rest = in.items.len - off;
        std.mem.copyForwards(u8, in.items[0..rest], in.items[off..]);
        in.shrinkRetainingCapacity(rest);
    }
}

fn handleLine(cfg: *const Config, line: proto.Line) void {
    lock();
    defer unlock();
    switch (line) {
        .want, .quiet => |ch| if (export_by_ch.get(ch)) |e| setWanted(e, line == .want),
        .match => |m| importTopic(cfg, m.ch, m.topic),
        .skipped => |s| if (imports.get(s.ch)) |imp| {
            log("{s}: the junction skipped {d} message(s) for a slow link", .{ imp.name, s.n });
        } else if (feeds.get(s.ch)) |f| {
            log("{s}: the junction kept only the newest; {d} older message(s) superseded", .{ f.name, s.n });
        },
        .attach => |a| if (export_by_ch.get(a.rx_ch)) |e| if (e.kind == .receiver) startFeed(e, a),
        .grant => |g| if (tx_links.get(g.ch)) |l| {
            l.credit += g.n;
        },
        .beat => |ch| if (feeds.get(ch)) |f| {
            f.mutex.lockUncancelable(io());
            f.beats += 1;
            f.mutex.unlock(io());
        },
        .close => |c| {
            if (export_by_ch.get(c.ch)) |e| {
                log("the junction closed {s}: {s}", .{ e.name, if (c.reason.len == 0) "closed" else c.reason });
                // Refused (denied, conflict): stays declared here so it is not offered again.
                e.refused = true;
                setWanted(e, false);
            } else if (imports.contains(c.ch)) {
                // `slow` comes with a new match; anything else means the topic is gone there.
                dropImport(c.ch, !std.mem.eql(u8, c.reason, "slow"));
            } else if (call_awaiting.fetchRemove(c.ch)) |_| {} else if (forwarded.get(c.ch)) |f| {
                f.ended = true;
            } else if (feeds.contains(c.ch)) {
                endFeed(c.ch);
            } else if (tx_links.get(c.ch)) |l| {
                txLinkClosed(l, c.reason);
            }
        },
        .offer => |o| if (o.contract) |terms| importRx(o.procedure, terms) else importProc(o.procedure),
        .withdraw => |o| if (relays.contains(o.procedure) or deferred_rx.contains(o.procedure)) dropRelay(o.procedure) else dropImportedProc(o.procedure),
        .call => |c| if (export_by_ch.get(c.serve_ch)) |e| call_awaiting.put(c.call_ch, e) catch {},
        .from => |fr| if (forwarded.get(fr.ch)) |f| {
            f.expect_data = true;
        },
        .end => |e| if (forwarded.get(e.ch)) |f| {
            f.ended = true;
        },
        .ping => _ = sendLine(.{ .pong = .{} }),
        .pong => if (link.sync_ping_sent) link.synced.store(true, .monotonic),
        else => {},
    }
}

fn handleData(ch: u32, payload: []const u8) void {
    lock();
    if (imports.get(ch)) |imp| {
        if (!imp.relayed) return unlock();
        const name = imp.name;
        unlock();
        Q.publish(name, payload) catch {};
        return;
    }
    defer unlock();
    if (feeds.get(ch)) |f| return feedData(f, payload);
    if (call_awaiting.fetchRemove(ch)) |kv| {
        queueCall(ch, kv.value.name, payload);
        return;
    }
    if (forwarded.get(ch)) |f| if (f.expect_data and !f.have_reply) {
        f.reply.appendSlice(gpa, payload) catch return;
        f.have_reply = true;
    };
}

// ---------------------------------------------------------------- a session

/// Read until `acc` holds a whole record; its body, valid until `acc` changes.
fn readRecord(acc: *std.ArrayList(u8), consumed: *usize, cap: usize) error{ Closed, Malformed }![]const u8 {
    var buf: [4096]u8 = undefined;
    var timeouts: u32 = 0;
    while (true) {
        if (proto.decodeRecord(acc.items[consumed.*..], cap) catch return error.Malformed) |rec| {
            consumed.* += rec.size;
            return rec.body;
        }
        const n = std.c.read(link.fd, &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .AGAIN) {
            // A second each: the handshake gets ten.
            timeouts += 1;
            if (timeouts >= 10 or Q.stopRequested()) return error.Closed;
            continue;
        }
        if (n <= 0) return error.Closed;
        acc.appendSlice(gpa, buf[0..@intCast(n)]) catch return error.Closed;
    }
}

/// Noise_XX as the initiator, then the junction's `jct-ok`, read here so a refusal is
/// reported as one rather than as a dropped session.
fn handshake(cfg: *const Config) bool {
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(gpa);
    var used: usize = 0;
    var eph: [32]u8 = undefined;
    io().random(&eph);
    defer std.crypto.secureZero(u8, &eph);
    var hs = noise.Handshake.init(.initiator, proto.prologue, cfg.me, noise.KeyPair.fromSecret(eph) catch return false);
    var msg: [proto.record_header + proto.preauth_max_record]u8 = undefined;

    const m1 = hs.writeMessage("", msg[proto.record_header..]) catch return false;
    msg[0..proto.record_header].* = proto.recordHeader(m1.len);
    if (std.c.write(link.fd, &msg, proto.record_header + m1.len) != proto.record_header + m1.len) return false;

    const m2 = readRecord(&acc, &used, proto.preauth_max_record) catch |err| {
        log("{s}", .{if (err == error.Malformed)
            "the junction answered in another protocol version (phase 1's?); this uplink speaks version 2"
        else
            "the junction closed the connection during the handshake"});
        return false;
    };
    var payload: [proto.preauth_max_record]u8 = undefined;
    _ = hs.readMessage(m2, &payload) catch {
        log("the junction's handshake message did not authenticate", .{});
        return false;
    };
    const theirs = hs.remoteStatic().?;
    if (!std.crypto.timing_safe.eql([32]u8, theirs, cfg.junction_key)) {
        // Before saying who this party is: an impostor learns nothing.
        log("the junction at {s} proved the key {x}, not the one configured; not trusting it", .{ via, &theirs });
        return false;
    }

    var node_buf: [32]u8 = undefined;
    const node = Q.nodeIdText(&node_buf);
    const max_frame: u32 = @intCast(@min(Q.maxFrameBytes(), std.math.maxInt(u32)));
    var auth_buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&auth_buf);
    (proto.Line{ .auth = .{ .node = node, .max_frame = max_frame } }).format(&w) catch return false;
    const m3 = hs.writeMessage(w.buffered(), msg[proto.record_header..]) catch return false;
    msg[0..proto.record_header].* = proto.recordHeader(m3.len);
    if (std.c.write(link.fd, &msg, proto.record_header + m3.len) != proto.record_header + m3.len) return false;
    link.transport = hs.split();

    const sealed = readRecord(&acc, &used, proto.max_record) catch {
        log("the junction refused this key {x}; is it in the junction's key file?", .{&cfg.me.public});
        return false;
    };
    const first = gpa.alloc(u8, sealed.len) catch return false;
    defer gpa.free(first);
    const plain = link.transport.recv.decrypt("", sealed, first) catch return false;
    const f = (proto.decode(plain, proto.min_max_frame) catch return false) orelse return false;
    const ok = (if (f.type == .line) proto.Line.parse(f.payload) else null) orelse return false;
    if (ok != .ok) return false;
    link.max_frame = @max(proto.min_max_frame, ok.ok.max_frame);
    log("joined the junction at {s}, which knows this {s} as '{s}'", .{ via, @tagName(cfg.scope), ok.ok.name });
    // Whatever came after jct-ok, in that record or behind it, is the reader's.
    link.carry.clearRetainingCapacity();
    link.carry_plain.clearRetainingCapacity();
    link.carry_plain.appendSlice(gpa, plain[f.size..]) catch return false;
    link.carry.appendSlice(gpa, acc.items[used..]) catch return false;
    return true;
}

/// A TCP connection with a deadline, so a junction that does not answer cannot hold a
/// node's shutdown for the minute or more a blocking connect may take.
fn connect(cfg: *const Config) ?std.c.fd_t {
    const addr = resolve.resolve(cfg.host, cfg.port) catch |err| {
        log("cannot resolve {s}: {t}", .{ cfg.host, err });
        return null;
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
    if (fd < 0) return null;
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock);
    // In progress, or failed at once: either way poll and SO_ERROR decide.
    _ = std.c.connect(fd, @ptrCast(&ss), len);
    var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.OUT, .revents = 0 }};
    var waited: u32 = 0;
    while (waited < 5000 and !Q.stopRequested()) : (waited += 200) {
        if (std.c.poll(&pfd, 1, 200) > 0) break;
    }
    var soerr: c_int = 0;
    var soerr_len: std.c.socklen_t = @sizeOf(c_int);
    _ = std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&soerr), &soerr_len);
    if (pfd[0].revents & std.c.POLL.OUT == 0 or soerr != 0) {
        if (!Q.stopRequested()) log("cannot reach {s}", .{via});
        _ = std.c.close(fd);
        return null;
    }
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags);
    const one: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &one, @sizeOf(c_int));
    if (@hasDecl(std.c.SO, "NOSIGPIPE")) _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    // Reads wake at least once a second, so a session notices a stop without the socket
    // being shut from outside.
    const tv: std.c.timeval = .{ .sec = 1, .usec = 0 };
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(std.c.timeval));
    return fd;
}

/// One connected session, until the link drops or the node stops.
fn session(cfg: *const Config, fd: std.c.fd_t) void {
    link.fd = fd;
    link.queue.clearRetainingCapacity();
    link.max_frame = proto.min_max_frame;
    link.synced.store(false, .monotonic);
    link.sync_ping_sent = false;
    if (!handshake(cfg)) {
        _ = std.c.close(fd);
        return;
    }
    link.alive.store(true, .monotonic);
    link.last_rx_us.store(Q.nowMicros(), .monotonic);
    const writer = std.Thread.spawn(.{}, writerLoop, .{}) catch return;
    const reader = std.Thread.spawn(.{}, readerLoop, .{cfg}) catch {
        endLink("no thread");
        writer.join();
        return;
    };

    for (cfg.imports) |g| {
        _ = sendLine(.{ .sub = .{ .ch = newChannel(), .glob = g, .lazy = true } });
        _ = sendLine(.{ .procs = .{ .ch = newChannel(), .glob = g } });
        _ = sendLine(.{ .receivers = .{ .ch = newChannel(), .glob = g } });
    }
    syncExports(cfg);
    // Answered after every match and offer for the lines above: when its pong comes back,
    // the junction has told this party all it had.
    link.sync_ping_sent = true;
    _ = sendLine(.ping);

    var last_sync: i64 = Q.nowMicros();
    var last_ping: i64 = Q.nowMicros();
    var last_drop_report: u64 = 0;
    while (link.alive.load(.monotonic) and !Q.stopRequested()) {
        const now = Q.nowMicros();
        if (now - last_sync >= std.time.us_per_s) {
            last_sync = now;
            syncExports(cfg);
            lock();
            readStale();
            retryDeferred();
            unlock();
            refreshRoutes();
            const d = link.dropped.load(.monotonic);
            if (d != last_drop_report) {
                log("{d} message(s) dropped so far: the link to the junction is slower than this side", .{d});
                last_drop_report = d;
            }
        }
        syncWants();
        reapFeeds(false);
        if (now - last_ping >= 10 * std.time.us_per_s) {
            last_ping = now;
            _ = sendLine(.ping);
        }
        if (now - link.last_rx_us.load(.monotonic) >= 30 * std.time.us_per_s) endLink("silent for 30 s");
        Q.sleepMs(100);
    }
    endLink("stopping");
    writer.join();
    reader.join();
    _ = std.c.close(fd);
    // Their local transmitters close before the node goes, whichever way this ends.
    reapFeeds(true);
    // On a stop the node takes everything down itself; removing relays from here while it
    // does would race its teardown.
    if (!Q.stopRequested()) teardown();
}

fn refreshRoutes() void {
    var in: std.ArrayList([]const u8) = .empty;
    defer in.deinit(gpa);
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(gpa);
    lock();
    // Copies: the names may be freed by the reader once the lock is let go.
    var ri = republished.keyIterator();
    while (ri.next()) |k| in.append(gpa, gpa.dupe(u8, k.*) catch continue) catch {};
    var pi = imported_procs.keyIterator();
    while (pi.next()) |k| in.append(gpa, gpa.dupe(u8, k.*) catch continue) catch {};
    var rli = relays.keyIterator();
    while (rli.next()) |k| in.append(gpa, gpa.dupe(u8, k.*) catch continue) catch {};
    var ei = exports.valueIterator();
    while (ei.next()) |e| if (!e.*.refused) out.append(gpa, gpa.dupe(u8, e.*.name) catch continue) catch {};
    unlock();
    noteRoutes("in", in.items);
    noteRoutes("out", out.items);
    for (in.items) |n| gpa.free(n);
    for (out.items) |n| gpa.free(n);
}

/// The link is gone: what was declared there is gone too, and is declared again next time.
fn teardown() void {
    lock();
    defer unlock();
    var subs: std.ArrayList(*Export) = .empty;
    defer subs.deinit(gpa);
    var it = exports.valueIterator();
    while (it.next()) |e| subs.append(gpa, e.*) catch {};
    for (subs.items) |e| dropExport(e);
    var chans: std.ArrayList(u32) = .empty;
    defer chans.deinit(gpa);
    var ii = imports.keyIterator();
    while (ii.next()) |ch| chans.append(gpa, ch.*) catch {};
    for (chans.items) |ch| dropImport(ch, true);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var pi = imported_procs.keyIterator();
    while (pi.next()) |k| names.append(gpa, k.*) catch {};
    for (names.items) |name| dropImportedProc(name);
    var di = deferred_procs.keyIterator();
    while (di.next()) |k| gpa.free(k.*);
    deferred_procs.clearRetainingCapacity();
    var rnames: std.ArrayList([]const u8) = .empty;
    defer rnames.deinit(gpa);
    var rli = relays.keyIterator();
    while (rli.next()) |k| rnames.append(gpa, k.*) catch {};
    var dri = deferred_rx.keyIterator();
    while (dri.next()) |k| rnames.append(gpa, k.*) catch {};
    // Each name is freed by dropRelay: copies, so the loop does not read a freed one.
    for (rnames.items) |n| {
        const copy = gpa.dupe(u8, n) catch continue;
        defer gpa.free(copy);
        dropRelay(copy);
    }
    call_awaiting.clearRetainingCapacity();
    var ki = kinds.keyIterator();
    while (ki.next()) |k| gpa.free(k.*);
    kinds.clearRetainingCapacity();
}

/// Free what a stopped node's uplink still holds; the relays themselves went with it.
fn release() void {
    var it = exports.valueIterator();
    while (it.next()) |e| {
        if (e.*.tapped) qnnt.setPublishTap(e.*.name, null);
        gpa.free(e.*.schema_buf);
        gpa.free(e.*.name);
        gpa.destroy(e.*);
    }
    exports.clearAndFree();
    export_by_ch.clearAndFree();
    var ii = imports.valueIterator();
    while (ii.next()) |imp| {
        gpa.free(imp.*.name);
        gpa.destroy(imp.*);
    }
    imports.clearAndFree();
    var ri = republished.keyIterator();
    while (ri.next()) |k| gpa.free(k.*);
    republished.clearAndFree();
    var pi = imported_procs.valueIterator();
    while (pi.next()) |ip| {
        ip.*.buf.deinit(gpa);
        gpa.free(ip.*.name);
        gpa.destroy(ip.*);
    }
    imported_procs.clearAndFree();
    var di = deferred_procs.keyIterator();
    while (di.next()) |k| gpa.free(k.*);
    deferred_procs.clearAndFree();
    var ki = kinds.keyIterator();
    while (ki.next()) |k| gpa.free(k.*);
    kinds.clearAndFree();
    var si = stale_names.keyIterator();
    while (si.next()) |k| gpa.free(k.*);
    stale_names.clearAndFree();
    var ei = relayed_elsewhere.keyIterator();
    while (ei.next()) |k| gpa.free(k.*);
    relayed_elsewhere.clearAndFree();
    call_awaiting.clearAndFree();
    forwarded.clearAndFree();
    // A stopped node took its relays down with it; what is left is this side's memory.
    var rli = relays.valueIterator();
    while (rli.next()) |r| freeRelay(r.*);
    relays.clearAndFree();
    var dri = deferred_rx.valueIterator();
    while (dri.next()) |r| freeRelay(r.*);
    deferred_rx.clearAndFree();
    tx_links.clearAndFree();
    feeds.clearAndFree();
    feeds_ended.clearAndFree(gpa);
    for (calls_queue.items) |job| {
        gpa.free(job.name);
        gpa.free(job.payload);
    }
    calls_queue.clearAndFree(gpa);
    link.queue.clearAndFree(gpa);
    link.carry.clearAndFree(gpa);
    link.carry_plain.clearAndFree(gpa);
}

fn runLoop() void {
    if (config == null) return;
    const cfg: *const Config = &config.?;
    var backoff_ms: u64 = 1000;
    while (!Q.stopRequested()) {
        if (connect(cfg)) |fd| {
            const started = Q.nowMicros();
            session(cfg, fd);
            // A session that lasted resets the backoff; one refused at once does not.
            if (Q.nowMicros() - started > 10 * std.time.us_per_s) backoff_ms = 1000;
        }
        if (Q.stopRequested()) break;
        log("trying again in {d} s", .{backoff_ms / 1000});
        var waited: u64 = 0;
        while (waited < backoff_ms and !Q.stopRequested()) : (waited += 100) Q.sleepMs(100);
        backoff_ms = @min(backoff_ms * 2, 30_000);
    }
    calls_stop.store(true, .monotonic);
    calls_cond.broadcast(io());
}

/// Started by the node's `run()` when configured; its threads are the node's workers, so
/// `deinit` waits for them.
pub fn start() bool {
    if (config == null) return true;
    calls_stop.store(false, .monotonic);
    link.next_ch.store(1, .monotonic);
    link.synced.store(false, .monotonic);
    if (!qnnt.spawnWorker(runLoop, .{})) return false;
    for (0..call_workers) |_| if (!qnnt.spawnWorker(callWorker, .{})) return false;
    return true;
}

/// After the node's workers are joined.
pub fn stopped() void {
    if (config == null) return;
    release();
}
