const std = @import("std");
/// Topic-name matching, exported so every consumer reaches the SAME matcher: what
/// `qnnt-ls` shows, what `qnnt-cat` subscribes to, and what `subscribePattern` joins must
/// agree, and they cannot if each carries its own copy.
pub const topics = @import("topics.zig");
/// The shared-memory ring a local topic of large messages moves to.
pub const ring = @import("ring.zig");
/// The junction (proposals/junction.md): its wire, its core and its key file, for
/// tools/qnnt_junction.zig and tools/qnnt_uplink.zig.
pub const junction = @import("junction/junction.zig");
const junction_uplink = junction.uplink;
const Io = std.Io;
const net = std.Io.net;
const Stream = net.Stream;

/// The TOLD binary framing (deps/told), re-exported so users get the encoder and decoder
/// without a second import. See `subscribeFrames` for how it meets the pub/sub data path.
pub const Told = @import("told");
/// The microcontroller node's core and the live update's host side (slot images, the
/// sender, the wire format), for tools built against the host library.
pub const mcu = @import("mcu.zig");
/// qnnt's release version, from build.zig.zon. Not the wire format's: that is
/// `Told.version`, and the two move independently.
pub const release_version: []const u8 = @import("build_options").version;
/// 64-bit counters that also work on 32-bit CPUs; see atomic64.zig.
pub const Atomic64 = @import("atomic64.zig");

// Federating the registry across hosts. Kept in its own file: separate protocol, separate
// listener, separate workers. What it reaches back into here is marked below under
// "internal surface"; what this file uses from it is only the four calls named there.
const federation = @import("federation.zig");
/// Host names to addresses, through libc: for tools that dial a peer by name.
pub const resolve = @import("resolve.zig");
// The wire vocabulary shared with the planned microcontroller core: fed-entry lines,
// endpoint URIs, node ids and the line conventions. Pure text, no I/O.
const proto = @import("proto/proto.zig");

const allocator = @import("alloc.zig").allocator;

// The 0.16 std.Io interface: a concrete implementation (`Threaded`) provides the
// `Io` fat pointer that every net/sleep call is threaded through. Both are process
// globals so the value stays stable while worker threads borrow `io`.
var io_impl: Io.Threaded = undefined;
pub var io: Io = undefined;

const QnntNode = struct {
    client: Stream,
    /// Peer, filled in by accept; for inspection only. Port 0 marks a subscriber on the
    /// Unix socket, which has no address -- no TCP peer ever has port 0.
    address: net.IpAddress,
    since_us: u64, // when it connected
    messages: u64, // messages successfully written to it
    /// Answered `hello`, so every write to it carries a transport header (proto/stream.zig).
    /// False for a subscriber that predates the handshake: it gets the bare bytes, as always.
    framed: bool = false,
    /// `keep_last` delivery: how many of the newest writes to hold while it is behind, or 0
    /// for strict delivery, which a full socket blocks the publisher on.
    keep: u16 = 0,
    /// Writes waiting for a `keep_last` subscriber, oldest first, at most `keep` of them.
    queue: std.ArrayList(Pending) = .empty,
    /// The write being sent to it. Once started a write is always finished, so the stream
    /// stays whole: only writes not yet begun are ever dropped.
    partial: ?Pending = null,
    partial_sent: usize = 0,
    /// Messages dropped for it because it was behind.
    skipped: u64 = 0,
    /// This node's name for it, unique while the node runs: a ring knows its readers by it.
    id: u64 = 0,
    /// Local, strict, and said `ring=1`: moved to the topic's ring when it has one.
    ring_capable: bool = false,
    /// Its slot in the topic's current ring, once it has been sent `to_ring`. Its messages
    /// are then written to the ring, not its socket.
    ring_slot: ?u16 = null,
};

/// A write held for a `keep_last` subscriber: its bytes, header included, and how many
/// messages they carry.
const Pending = struct {
    bytes: []u8,
    count: u64,
};

/// Close a subscriber's connection and free what is held for it. Every way a subscriber
/// leaves the list goes through here.
fn releaseNode(node: *QnntNode) void {
    node.client.close(io);
    for (node.queue.items) |item| allocator.free(item.bytes);
    node.queue.deinit(allocator);
    if (node.partial) |item| allocator.free(item.bytes);
    node.partial = null;
}

// One subscriber of one topic. Only the node publishing that topic holds the
// connections, so this is the shape it reports upward to the registry; see the
// `report` command in the wire conventions below.
pub const PeerRecord = struct {
    address: net.IpAddress,
    connected_us: u64, // how long it had been connected when the report was taken
    messages: u64,
};

// Two separate concerns, deliberately kept apart:
//
//  * `directory` — the shared discovery table (topic -> publisher URI). It lives on
//    whichever node currently holds the registry role, and is filled over the network
//    by `pub` registrations coming from publishers on ANY node. `sub` reads from it.
//    Keys are heap-owned because they arrive in transient network buffers.
//
//  * `subscribers` — this node's own delivery table (topic -> live subscriber
//    connections), for the topics THIS process publishes. Its accept loop fills it and
//    publishAll drains it. Keys are the static topic strings passed to runPublisher.
//
// Each has its own mutex; both are touched from multiple threads.
// What the directory knows about one topic. The timestamps exist for the human side
// of the interface: `pub` registrations are refreshed on a timer, so a registration
// that stopped being refreshed is how a dead publisher becomes visible.
/// How long after the last clashing announcement `list` keeps reporting CONFLICT. A
/// losing origin re-announces on every sync, so an unresolved clash keeps refreshing this
/// and stays visible; one that stops is over.
pub const conflict_window_us: u64 = 30 * std.time.us_per_s;

/// What a directory entry names. Topics and procedures share one namespace deliberately --
/// one directory means one federation path and one expiry rule for both -- so the entry has
/// to say which it is. Without that a subscriber could resolve a procedure and sit waiting
/// for a stream that will never come, while the responder waits for a request: two ends
/// blocked on each other, which is the worst way to report a name collision.
///
/// Values are on the wire (fed-entry's 7th field). Append, never renumber. Defined in
/// lib/proto/fed_entry.zig with the line that carries it.
pub const EntryKind = proto.EntryKind;

/// A receiver's contract text, held inline like `LocalPath` so an entry owns no allocation
/// for it.
pub const Contract = struct {
    buf: [max_len]u8 = undefined,
    len: u8 = 0,

    pub const max_len = 200;

    pub fn slice(c: *const Contract) []const u8 {
        return c.buf[0..c.len];
    }

    /// Appends one token, separated by a space; false when it would not fit.
    fn append(c: *Contract, token: []const u8) bool {
        const sep: usize = @intFromBool(c.len != 0);
        if (c.len + sep + token.len > max_len) return false;
        if (sep == 1) {
            c.buf[c.len] = ' ';
            c.len += 1;
        }
        @memcpy(c.buf[c.len..][0..token.len], token);
        c.len += @intCast(token.len);
        return true;
    }
};

/// What an entry of `kind` is called in a refusal.
fn kindNoun(kind: EntryKind) []const u8 {
    return switch (kind) {
        .topic => "topic",
        .responder => "procedure",
        .receiver => "receiver",
    };
}

pub const TopicEntry = struct {
    endpoint: net.IpAddress,
    /// The same publisher's Unix socket, for subscribers on this host. Only meaningful
    /// while `local` is set: federation takes an entry over by clearing that, and never
    /// carries a path, since one means nothing on another machine. See "local sockets".
    local_path: LocalPath = .{},
    /// Stream or procedure. See `EntryKind`.
    kind: EntryKind = .topic,
    /// The data-stream version the publisher speaks: 1, or 2 for one that answers `hello`
    /// (proto/stream.zig). Advertised in `sub` replies and federated, so subscribers know
    /// whether to say `hello`. A hint: the handshake itself decides.
    stream: u8 = 1,
    /// The publisher never blocks on a subscriber, so it refuses strict ones. Advertised in
    /// `sub` replies, for tools and for a subscriber to know before it dials; not federated,
    /// since the handshake says the same thing on every connection.
    never_blocks: bool = false,
    /// A receiver's accept contract as it registered it, `key=value` tokens separated by
    /// spaces, for `rx-find` and tools. Empty for every other kind. Not federated: the
    /// handshake states it on every connection, which is what a transmitter goes by.
    contract: Contract = .{},
    first_us: u64, // first time this topic was registered
    last_us: u64, // most recent refresh

    // The publishing node's subscriber list as of its last report. `peers_us` is when
    // that snapshot arrived — zero means the publisher has never reported, which is
    // different from reporting zero subscribers and is displayed differently.
    peers: std.ArrayList(PeerRecord),
    peers_us: u64,

    // The snapshot being assembled between `report begin` and `report end`, so a
    // half-delivered report never replaces a good one.
    pending: std.ArrayList(PeerRecord),

    // --- provenance, for federation ---

    /// Which node registered this topic. Compared as an opaque id, never parsed as an
    /// address: see the note on `NodeId`.
    origin: NodeId,

    /// Registered by a process on THIS host rather than learned from a peer. The registry
    /// listens on loopback only, so anything that arrives through `registerTopic` is local
    /// by construction -- which is what makes this a reliable answer to "is that port in
    /// use on this machine", the question the publisher port range has to ask.
    local: bool,

    /// The origin's own clock when it last published this state. Only ever compared
    /// against other versions from the SAME origin, which makes clock skew between hosts
    /// irrelevant -- no vector clocks and no NTP dependency -- and is also what stops an
    /// update from looping around a mesh forever.
    version: u64,

    /// When this node learned the entry. For a local registration that is the same as
    /// `last_us`; for one learned from a peer it is how remote entries age out.
    learned_us: u64,

    /// Set when another origin tried to claim a topic this one already holds. First
    /// registration wins, and the loser is reported rather than silently dropped: a
    /// duplicate topic name across hosts is a misconfiguration, and one that hides a
    /// publisher looks like "my data sometimes vanishes".
    /// When a second origin was last seen claiming this topic, or 0 if never. A timestamp
    /// rather than a flag because a clash is a condition, not a permanent property: the
    /// flag only ever went true, so one transient overlap -- a publisher restarting, a
    /// peer's stale copy arriving on connect -- marked the topic CONFLICT for as long as
    /// the entry lived, long after the rival was gone.
    conflict_us: u64,
};

pub var directory: std.StringHashMap(TopicEntry) = .init(allocator);

/// Route notes: which names a junction uplink on this host relays (`in`) or offers
/// (`out`), and through which junction. Kept beside the directory rather than in it --
/// they are not federated, and an entry's refresh must not wipe them -- and under its
/// mutex. An uplink refreshes its notes every second; one older than `route_note_ttl_us`
/// is gone, so a stopped uplink's routes vanish without anyone removing them.
const RouteNote = struct {
    in: bool,
    via: [96]u8 = undefined,
    via_len: u8 = 0,
    last_us: u64,
};
var route_notes: std.StringHashMap(RouteNote) = .init(allocator);
const route_note_ttl_us = 5 * std.time.us_per_s;

/// Bumped whenever the directory MATERIALLY changes -- a topic appears, its endpoint moves,
/// or it is removed. Deliberately not bumped by a refresh, which is why this can stand in
/// for a content digest: `version` is set to `now_us` on every refresh, so anything derived
/// from it changes every probe interval per publisher and a "has it changed?" check built
/// on it would always say yes.
///
/// The distinction already existed -- `registerTopic` computes `changed` precisely so
/// federation is not woken by heartbeats -- so this counter is that same signal, counted.
/// A standby quotes the epoch it last mirrored and the holder answers "unchanged" in a
/// dozen bytes instead of re-sending the directory.
///
/// Paired with the holder's NodeId on the wire, because the counter is per-process: a
/// standby that mirrored epoch 42 from one holder must not think it is current against a
/// different holder that happens to be at epoch 42.
pub var directory_epoch: Atomic64.Value = .init(0);
pub var directory_mutex: Io.Mutex = .init;

/// One place that says "the directory really changed": bump the epoch, then wake
/// federation. Both were previously the same call, and they still fire together -- the
/// epoch exists so a standby can ask cheaply whether it missed one.
fn markDirectoryChanged() void {
    bumpDirectoryEpoch();
    federation.notifyChange();
}

/// The directory changed, but not because anything here did it -- federation learned an
/// entry from a peer. Bumps the version WITHOUT waking the peer connectors.
///
/// Both halves matter. The bump matters because everything that watches for change watches
/// the epoch: a `subscribePattern` re-lists only when it moves, and a standby re-pulls the
/// mirror only when it moves, so a remote topic that arrived without one is a topic no
/// pattern subscription on this host will ever join. The absence of the notify matters
/// because whether a learned entry should be relayed onward is federation's decision, taken
/// at the call site that knows which peer it came from; waking every connector for every
/// entry received is how a mesh amplifies its own gossip.
pub fn bumpDirectoryEpoch() void {
    _ = directory_epoch.fetchAdd(1, .monotonic);
}

// When the current registry role was acquired, for `status`. Written by the registry
// thread and read by client handlers, hence atomic.
var registry_since_us: Atomic64.Value = .init(0);

// ---------------------------------------------------------------- shutdown
//
// Every worker here is a loop around a blocking socket call or a sleep, so stopping
// them needs three things: a flag they check, a way to break whatever they are blocked
// in, and their handles so they can be joined. Without the last two, `nodeDeinit` tears
// down `io` and the maps while threads are still using them.
//
// The bookkeeping below is guarded by `Io.Mutex` like everything else. That is safe
// because every use of it happens while `io` is still live: nodeDeinit does all of its
// signalling, breaking and joining *before* it tears `io` down, and touches none of
// these afterwards.

var shutting_down: std.atomic.Value(bool) = .init(false);

/// A global worker, and whether it has returned. Heap-allocated so the flag stays put while
/// the list grows: the thread holds a pointer to it.
const Worker = struct {
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
};

var workers: std.ArrayList(*Worker) = .empty;
var workers_mutex: Io.Mutex = .init;

// Sockets a worker may be blocked on, and how to wake it. The two kinds need different
// treatment, which is the trap here: `shutdown` wakes a blocking read, but a listening
// socket is not connected, so on BSD/macOS shutdown fails with ENOTCONN and leaves
// `accept` blocked forever. Waking an accept portably takes a real connection.
const TrackedSocket = struct {
    socket: net.Socket,
    kind: enum { listener, stream, local_listener },
    /// A `local_listener`'s path. Its `socket.address` is a placeholder -- std gives a Unix
    /// listener none -- so waking its accept means connecting to the path instead.
    wake: LocalPath = .{},
};

var live_sockets: std.ArrayList(TrackedSocket) = .empty;
var live_sockets_mutex: Io.Mutex = .init;

// Longest a worker sleeps before re-checking the shutdown flag. Sleeps shorter than
// this are taken in one go, so ordinary publish pacing is untouched.
const shutdown_poll_ms = 50;

pub fn isShuttingDown() bool {
    // A plain flag with no data published through it, so monotonic is enough — and it
    // is read once per published frame on the unpaced path.
    return shutting_down.load(.monotonic);
}

// ---------------------------------------------------------------- per-topic teardown
//
// `nodeDeinit` stops everything at once: one flag, one sweep of the sockets, one join of
// every worker. That is the right shape for shutdown and the wrong shape for dropping a
// single topic, which is what `removePublisher` and `removeSubscriber` need.
//
// A token is the missing per-topic handle. It carries its own cancel flag, the threads
// spawned under it, and the sockets those threads block on -- the same three things the
// global path owns, scoped to one topic. Workers test `token.stopping()`, which is the
// global flag OR this token's, so a topic can be stopped on its own and a node shutdown
// still stops all of them.

const TopicKind = enum { publisher, subscriber, responder, receiver, transmitter };

const TopicToken = struct {
    /// Owned, and the name the workers themselves use -- so a topic's name outlives the
    /// caller's slice for exactly as long as something is still running under it.
    topic: []const u8,
    kind: TopicKind,
    cancelled: std.atomic.Value(bool) = .init(false),
    threads: std.ArrayList(std.Thread) = .empty,
    sockets: std.ArrayList(TrackedSocket) = .empty,
    mutex: Io.Mutex = .init,
    /// A responder answers one request at a time, which is what lets a handler touch shared
    /// state without a lock of its own. It now accepts on two sockets, TCP and Unix, so the
    /// two loops take this around each request to keep that promise.
    serve_mutex: Io.Mutex = .init,

    fn stopping(t: *const TopicToken) bool {
        return isShuttingDown() or t.cancelled.load(.monotonic);
    }
};

var topic_tokens: std.ArrayList(*TopicToken) = .empty;
var topic_tokens_mutex: Io.Mutex = .init;

/// Which token the running thread belongs to, or null on a caller's own thread.
///
/// The guard against the one deadlock this feature invites: `removePublisher` joins the
/// topic's threads, so calling it from that topic's own source callback or message
/// handler would have the thread wait for itself. Set once as each worker starts.
threadlocal var current_topic_token: ?*TopicToken = null;

fn createTopicToken(topic: []const u8, kind: TopicKind) ?*TopicToken {
    topic_tokens_mutex.lockUncancelable(io);
    defer topic_tokens_mutex.unlock(io);

    if (isShuttingDown()) return null;
    topic_tokens.ensureUnusedCapacity(allocator, 1) catch return null;

    const token = allocator.create(TopicToken) catch return null;
    token.* = .{
        .topic = allocator.dupe(u8, topic) catch {
            allocator.destroy(token);
            return null;
        },
        .kind = kind,
    };
    topic_tokens.appendAssumeCapacity(token);
    return token;
}

/// One of this node's own publishers, responders or receivers, for the junction uplink's
/// exports.
pub const OwnedName = struct { name: []const u8, procedure: bool, receiver: bool = false };

/// This node's publishers, responders and receivers -- not the directory's, which on a
/// shared host holds every node's -- with the names copied into `buf`. Stops at whichever
/// fills first.
pub fn ownedNamesFn(out: []OwnedName, buf: []u8) usize {
    topic_tokens_mutex.lockUncancelable(io);
    defer topic_tokens_mutex.unlock(io);
    var n: usize = 0;
    var used: usize = 0;
    for (topic_tokens.items) |token| {
        if (token.kind != .publisher and token.kind != .responder and token.kind != .receiver) continue;
        if (token.cancelled.load(.monotonic)) continue;
        if (n == out.len or used + token.topic.len > buf.len) break;
        @memcpy(buf[used..][0..token.topic.len], token.topic);
        out[n] = .{ .name = buf[used..][0..token.topic.len], .procedure = token.kind == .responder, .receiver = token.kind == .receiver };
        used += token.topic.len;
        n += 1;
    }
    return n;
}

/// Free a token and everything it owns. The caller must already have detached it and
/// joined its threads -- this frees the name those threads were using.
fn destroyTopicToken(token: *TopicToken) void {
    token.threads.deinit(allocator);
    token.sockets.deinit(allocator);
    allocator.free(token.topic);
    allocator.destroy(token);
}

/// Take a token out of the registry so nothing else can find it. Returns null when the
/// topic has no live worker of that kind.
fn detachTopicToken(topic: []const u8, kind: TopicKind) ?*TopicToken {
    topic_tokens_mutex.lockUncancelable(io);
    defer topic_tokens_mutex.unlock(io);

    for (topic_tokens.items, 0..) |token, i| {
        if (token.kind == kind and std.mem.eql(u8, token.topic, topic)) {
            return topic_tokens.swapRemove(i);
        }
    }
    return null;
}

/// Take one specific token out, for the path where a topic failed to start and the token
/// must not be left behind for a later `remove` to find.
fn detachTopicTokenPtr(token: *TopicToken) void {
    topic_tokens_mutex.lockUncancelable(io);
    defer topic_tokens_mutex.unlock(io);

    for (topic_tokens.items, 0..) |candidate, i| {
        if (candidate == token) {
            _ = topic_tokens.swapRemove(i);
            return;
        }
    }
}

/// As `spawnWorker`, but the thread is owned by `token` rather than the global list, so
/// stopping that topic joins it and a node shutdown still does through `joinWorkers`.
fn spawnWorkerFor(token: *TopicToken, comptime function: anytype, args: anytype) bool {
    token.mutex.lockUncancelable(io);
    defer token.mutex.unlock(io);

    // Under the same lock the remover takes, so there is no window: a spawn serialised
    // before the cancel lands in the list the remover takes, and one serialised after it
    // is refused here instead of starting a thread nothing would ever join.
    if (token.stopping()) return false;
    token.threads.ensureUnusedCapacity(allocator, 1) catch return false;

    const Shim = struct {
        fn run(t: *TopicToken, a: @TypeOf(args)) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
            current_topic_token = t;
            applyRealtimePriority();
            return @call(.auto, function, a);
        }
    };

    const thread = std.Thread.spawn(.{}, Shim.run, .{ token, args }) catch return false;
    token.threads.appendAssumeCapacity(thread);
    return true;
}

/// `trackSocket` for a token's own workers: the token breaks these, not `breakLiveSockets`.
///
/// Deliberately NOT also registered globally. Registering in both wakes a listener twice at
/// shutdown -- once from `breakLiveSockets`, once from `breakTopicSockets` -- and each wake
/// is a real connection, since a listening socket cannot be shut down portably. The server
/// closes each one, leaving it in TIME_WAIT on the listener's port, and the next bind of
/// that port (publishers bind with reuse_address = false) fails. That surfaced as a
/// publisher in a configured range being handed a second port, which shifts every later
/// assignment in that range. `nodeDeinit` reaches these through `joinTopicTokens`.
fn trackSocketFor(
    token: *TopicToken,
    socket: net.Socket,
    kind: @FieldType(TrackedSocket, "kind"),
) bool {
    token.mutex.lockUncancelable(io);
    defer token.mutex.unlock(io);

    if (token.stopping()) return false;
    if (isShuttingDown()) return false; // the check `trackSocket` makes, for the same reason
    token.sockets.append(allocator, .{ .socket = socket, .kind = kind }) catch return false;
    return true;
}

/// `trackSocketFor` for a Unix listener, which needs its path to be woken.
fn trackLocalListenerFor(token: *TopicToken, socket: net.Socket, path: LocalPath) bool {
    token.mutex.lockUncancelable(io);
    defer token.mutex.unlock(io);

    if (token.stopping() or isShuttingDown()) return false;
    token.sockets.append(allocator, .{ .socket = socket, .kind = .local_listener, .wake = path }) catch return false;
    return true;
}

fn untrackSocketFor(token: *TopicToken, socket: net.Socket) void {
    token.mutex.lockUncancelable(io);
    defer token.mutex.unlock(io);
    for (token.sockets.items, 0..) |tracked, i| {
        if (tracked.socket.handle == socket.handle) {
            _ = token.sockets.swapRemove(i);
            return;
        }
    }
}

/// Break this node's subscriptions to `topic`, so each re-resolves and dials whatever the
/// directory now says: federation calls it when a remote publisher has moved. Costs a
/// reconnect at most -- a subscriber that was already dialling just carries on.
pub fn breakSubscriptionsTo(topic: []const u8) void {
    topic_tokens_mutex.lockUncancelable(io);
    defer topic_tokens_mutex.unlock(io);
    for (topic_tokens.items) |token| {
        if (token.kind == .subscriber and std.mem.eql(u8, token.topic, topic)) breakTopicSockets(token);
    }
}

/// Break the blocking calls this token's workers are in. Held under the token's lock for
/// the reason `breakLiveSockets` is: a worker untracks before it closes, so an entry seen
/// under the lock is still open and its handle cannot have been reused.
fn breakTopicSockets(token: *TopicToken) void {
    token.mutex.lockUncancelable(io);
    defer token.mutex.unlock(io);

    for (token.sockets.items) |tracked| switch (tracked.kind) {
        .stream => {
            const stream: Stream = .{ .socket = tracked.socket };
            stream.shutdown(io, .both) catch {};
        },
        .listener => {
            var waker = tracked.socket.address.connect(io, .{ .mode = .stream }) catch continue;
            waker.close(io);
        },
        .local_listener => wakeLocalListener(tracked.wake),
    };
}

/// Sleep, waking early when this topic is stopped or the node is. Returns false if the
/// caller should stop.
fn sleepUsInterruptibleFor(token: *TopicToken, us: u64) bool {
    var remaining = us;
    while (remaining > 0) {
        if (token.stopping()) return false;
        const slice = @min(remaining, shutdown_poll_ms * 1000);
        sleepUsFn(slice);
        remaining -= slice;
    }
    return !token.stopping();
}

fn sleepMsInterruptibleFor(token: *TopicToken, ms: u64) bool {
    return sleepUsInterruptibleFor(token, ms * 1000);
}

/// Cancel a token, break what its workers are blocked in, and join them. Returns with
/// every thread gone, so the caller may free what they were using.
fn stopTopicToken(token: *TopicToken) void {
    // Before the lock, so every later `spawnWorkerFor` and `trackSocketFor` refuses.
    token.cancelled.store(true, .monotonic);
    breakTopicSockets(token);

    // Move the threads out under the lock and join outside it: an exiting worker still
    // calls `untrackSocketFor`, which wants the same lock.
    token.mutex.lockUncancelable(io);
    var pending = token.threads;
    token.threads = .empty;
    token.mutex.unlock(io);

    for (pending.items) |thread| thread.join();
    pending.deinit(allocator);
}

/// Cancel a named worker of one kind, join it, and drop its registration.
///
/// The body of `removePublisher`, `removeSubscriber` and `removeResponder`: they differ in
/// which kind they look for and what they clean up afterwards, not in the teardown itself.
fn stopAndForget(name: []const u8, kind: TopicKind, label: []const u8) bool {
    // Guarded because these are documented as safe to call speculatively, and the obvious
    // place to call one is on the way out -- possibly after `deinit`, where the mutexes
    // below would be reaching for an `io` that is already gone.
    if (!node_running) return false;

    const token = detachTopicToken(name, kind) orelse return false;

    if (current_topic_token == token) {
        // Put it back: nothing was stopped, and leaving it detached would strand the
        // workers with no way to reach them again.
        topic_tokens_mutex.lockUncancelable(io);
        defer topic_tokens_mutex.unlock(io);
        topic_tokens.append(allocator, token) catch {};
        std.debug.print("{s} {s}: refused, called from its own thread\n", .{ label, name });
        return false;
    }

    stopTopicToken(token);

    // Only now that the accept loop is gone can the delivery connections be closed: a live
    // loop would be appending to the very list being torn down. Empty for a responder,
    // which finishes with each connection as it goes.
    {
        subscribers_mutex.lockUncancelable(io);
        defer subscribers_mutex.unlock(io);
        forgetTopicDelivery(token.topic);
    }

    // Best effort, and deliberately after the workers are gone: the refresh loop would
    // otherwise re-register the name between this and its next tick. A registry that is
    // down or mid-failover just means the entry expires on its own instead.
    var buf: [256]u8 = undefined;
    var cmd_buf: [256]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "unpub {s}", .{token.topic}) catch "";
    if (cmd.len != 0) _ = registryCommand(cmd, &buf) catch {};

    destroyTopicToken(token);
    return true;
}

/// Stop publishing one topic on this node: its accept loop, its registry refresh and its
/// scheduler, then drop the registration and close the delivery connections.
///
/// Returns false when no publisher of that name is running here, and when called from one
/// of that publisher's own threads -- a source callback asking to remove its own topic
/// would otherwise wait for itself.
pub fn removePublisher(topic: []const u8) bool {
    return stopAndForget(topic, .publisher, "removePublisher");
}

/// Stop every subscription this node holds on `topic`, whichever flavour started it.
///
/// A topic joined by a glob stays gone: `patternLoop` never forgets what it has joined, so
/// its next rescan passes over this name rather than resubscribing.
pub fn removeSubscriber(topic: []const u8) bool {
    if (!node_running) return false; // see stopAndForget

    // Not `stopAndForget`: a topic may hold SEVERAL subscriptions and one call takes them
    // all, and a subscriber has no registration to drop -- only the publisher's entry names
    // the topic in the directory.
    var removed = false;
    while (detachTopicToken(topic, .subscriber)) |token| {
        if (current_topic_token == token) {
            topic_tokens_mutex.lockUncancelable(io);
            defer topic_tokens_mutex.unlock(io);
            topic_tokens.append(allocator, token) catch {};
            std.debug.print("removeSubscriber {s}: refused, called from its own thread\n", .{topic});
            return false;
        }

        stopTopicToken(token);

        // The stale sweeper reads this table; with the loop gone the entry would sit there
        // for ever, still claiming a connection.
        {
            sub_states_mutex.lockUncancelable(io);
            defer sub_states_mutex.unlock(io);
            if (sub_states.fetchRemove(token.topic)) |entry| allocator.free(entry.key);
        }

        destroyTopicToken(token);
        removed = true;
    }
    return removed;
}

/// Stop and free every remaining token. Shutdown only: `joinWorkers` has to reach these
/// threads too, and it runs after the global flag is already set, so the joins here are
/// against workers that are already winding down.
fn joinTopicTokens() void {
    while (true) {
        topic_tokens_mutex.lockUncancelable(io);
        const token = topic_tokens.pop();
        topic_tokens_mutex.unlock(io);

        const t = token orelse break;
        stopTopicToken(t);
        destroyTopicToken(t);
    }

    topic_tokens_mutex.lockUncancelable(io);
    defer topic_tokens_mutex.unlock(io);
    topic_tokens.clearAndFree(allocator);
}

// ---------------------------------------------------------------- memory locking

// Whether to pin the process's pages into RAM with mlockall, so a latency-critical path
// cannot be interrupted by a page fault. Off by default.
//
// Linux only, like the priority setting above, and this time std says so too: it declares
// MCL only for Linux and the BSDs, and mlockall is reachable as a raw syscall on Linux
// without needing libc.
//
// Its scope is the process, not a thread, which is why it is applied once in `nodeRun`
// rather than per worker. MCL_CURRENT pins everything already mapped -- worker stacks
// included, whenever they were created -- and MCL_FUTURE pins whatever gets mapped later.
var lock_memory_requested = false;

/// Ask for the process's memory to be locked into RAM before workers start. Must be called
/// before `run()`.
///
/// This is the second half of a real-time configuration, the first being
/// `setRealtimePriority`: a thread that cannot be preempted can still be stopped for
/// milliseconds by a major page fault, and no scheduling policy prevents that.
///
/// Pages are locked as they are first touched (MCL_ONFAULT), not pre-populated, so the
/// cost is only the memory actually used -- see the note in `applyMemoryLocking` for the
/// measurement that decided this. The consequence is that warm-up still faults; run the
/// path once before trusting its tail.
///
/// Be deliberate about it anyway. MCL_FUTURE means every later mapping is locked too, so a
/// process that grows can hit ENOMEM in an allocation far from here if RLIMIT_MEMLOCK is
/// not high enough, and locked pages cannot be reclaimed under pressure -- on a small
/// board that is memory the rest of the system no longer has.
pub fn setLockMemoryFn(enabled: bool) bool {
    if (node_running) return false;

    if (enabled and @import("builtin").os.tag != .linux) {
        std.debug.print(
            "memory locking ignored: mlockall is used here on Linux, and this is {s}\n",
            .{@tagName(@import("builtin").os.tag)},
        );
        return false;
    }

    lock_memory_requested = enabled;
    return true;
}

pub fn lockMemoryFn() bool {
    return lock_memory_requested;
}

// Applied once, at the top of nodeRun, before anything is spawned or allocated.
fn applyMemoryLocking() void {
    if (!lock_memory_requested) return;
    if (@import("builtin").os.tag != .linux) return;

    const linux = std.os.linux;

    // ONFAULT matters more than it looks. Without it, mlockall populates every mapping,
    // and this process reserves far more address space than it uses -- the allocator holds
    // ~440 MB of mostly untouched arenas. Measured on the i.MX board: 8.8 MB resident
    // normally, 184 MB with CURRENT|FUTURE, all of it unevictable, for a hot path that
    // needs about 9 MB. That is 10% of a 1.8 GB board pinned to no purpose.
    //
    // With ONFAULT a page is locked the first time it is touched and never faults again,
    // so the steady state is fault-free -- which is what a deadline needs -- without
    // pinning memory the process never uses. The cost is one minor fault per page during
    // warm-up, so let a real-time path run once before trusting its tail.
    var rc = linux.mlockall(.{ .CURRENT = true, .FUTURE = true, .ONFAULT = true });
    var err = linux.errno(rc);
    var on_fault = true;

    // ONFAULT arrived in Linux 4.4; older kernels reject the flag rather than ignore it.
    if (err == .INVAL) {
        rc = linux.mlockall(.{ .CURRENT = true, .FUTURE = true });
        err = linux.errno(rc);
        on_fault = false;
    }

    if (err == .SUCCESS) {
        if (on_fault) {
            std.debug.print("memory locked into RAM (mlockall CURRENT|FUTURE|ONFAULT: " ++
                "pages lock as they are first touched)\n", .{});
        } else {
            std.debug.print("memory locked into RAM (mlockall CURRENT|FUTURE; this kernel " ++
                "has no ONFAULT, so every mapping is resident and pinned)\n", .{});
        }
        return;
    }

    // Reported the same way a refused priority is, and for the same reason: a node that
    // silently runs unlocked after being asked to lock has lost a guarantee nobody will
    // notice is missing until a page fault lands in the middle of a deadline.
    std.debug.print(
        "memory locking REFUSED by the kernel ({s}); pages are NOT pinned and a page fault " ++
            "can still stall a worker. mlockall needs CAP_IPC_LOCK (setcap cap_ipc_lock+ep), " ++
            "root, or an RLIMIT_MEMLOCK ceiling above this process's size (ulimit -l).\n",
        .{@tagName(err)},
    );
}

// ---------------------------------------------------------------- realtime scheduling

// SCHED_FIFO priority for worker threads; 0 leaves them wherever the kernel put them.
//
// Linux only, and deliberately so. macOS grants real-time behaviour through
// thread_policy_set with a time-constraint policy, not through POSIX priorities, so
// accepting a priority there and calling pthread_setschedparam would report success while
// changing nothing that matters to a deadline. Refusing says more than pretending.
//
// Why this exists: benchmarking on an i.MX board with a low-latency (SMP PREEMPT) kernel
// gave a round trip bounded under 1.1 ms across 18,000 trips while the CPU was free, and
// a p99 seven times worse the moment four spinners contended for the cores. Low preemption
// latency is not a scheduling guarantee, and SCHED_OTHER threads wait their turn. See
// BENCHMARK.txt section B.5.
var rt_priority: std.atomic.Value(u8) = .init(0);

// Set once a worker has failed to obtain the policy, so the complaint is made exactly
// once. It is made loudly: a node that quietly keeps running at default priority after
// being asked for real-time is the worst possible outcome here, because the latency bound
// it was configured for simply will not be there and nothing will have said so.
var rt_failure_reported = std.atomic.Value(bool).init(false);

/// Ask for worker threads to run on SCHED_FIFO at `priority`. 0 disables, which is the
/// default. Must be called before `run()`, since it applies to threads as they start.
///
/// Returns false, having explained itself, if the platform cannot honour it or the
/// priority is out of the kernel's range. It does NOT return false for lack of privilege:
/// that is only discoverable when a thread actually tries, and is reported then.
///
/// The calling thread is left alone. A library that silently changed its caller's
/// scheduling policy would be overstepping; if the application's own thread needs
/// real-time it should say so itself.
pub fn setRealtimePriorityFn(priority: u8) bool {
    if (node_running) return false;

    if (priority == 0) {
        rt_priority.store(0, .monotonic);
        return true;
    }

    if (@import("builtin").os.tag != .linux) {
        std.debug.print(
            "realtime priority ignored: SCHED_FIFO is honoured on Linux, and this is {s}. " ++
                "Worker threads stay at default priority.\n",
            .{@tagName(@import("builtin").os.tag)},
        );
        return false;
    }

    const linux = std.os.linux;
    const fifo: linux.SCHED = .{ .mode = .FIFO };

    // Ask the kernel for its range rather than assuming 1..99: it is stable on Linux, but
    // an out-of-range priority fails per-thread later, which is a much worse place to
    // discover a typo than the configuration call.
    const min_rc = linux.sched_get_priority_min(fifo);
    const max_rc = linux.sched_get_priority_max(fifo);
    if (linux.errno(min_rc) != .SUCCESS or linux.errno(max_rc) != .SUCCESS) {
        std.debug.print("realtime priority ignored: kernel would not report the SCHED_FIFO range\n", .{});
        return false;
    }

    const min: u8 = @intCast(min_rc);
    const max: u8 = @intCast(max_rc);
    if (priority < min or priority > max) {
        std.debug.print(
            "realtime priority {d} out of range: this kernel accepts {d}..{d} for SCHED_FIFO\n",
            .{ priority, min, max },
        );
        return false;
    }

    rt_priority.store(priority, .monotonic);
    return true;
}

pub fn realtimePriorityFn() u8 {
    return rt_priority.load(.monotonic);
}

// Promote the calling thread. Runs first in every worker, before it touches a socket or a
// callback, so a worker is at its final priority for the whole of its life.
fn applyRealtimePriority() void {
    const priority = rt_priority.load(.monotonic);
    if (priority == 0) return;
    if (@import("builtin").os.tag != .linux) return;

    const linux = std.os.linux;
    const param: linux.sched_param = .{ .priority = priority };

    // pid 0 means the calling thread, which is the point: each worker promotes itself, so
    // the caller's thread and any thread the application owns are untouched.
    const rc = linux.sched_setscheduler(0, .{ .mode = .FIFO }, &param);
    const err = linux.errno(rc);
    if (err == .SUCCESS) return;

    if (!rt_failure_reported.swap(true, .monotonic)) {
        std.debug.print(
            "realtime priority {d} REFUSED by the kernel ({s}); worker threads are running " ++
                "at default priority and the latency bound you configured is not in effect. " ++
                "SCHED_FIFO needs CAP_SYS_NICE (setcap cap_sys_nice+ep on the binary), root, " ++
                "or an RLIMIT_RTPRIO ceiling at least this high (ulimit -r).\n",
            .{ priority, @tagName(err) },
        );
    }
}

// Spawn a worker and record it so shutdown can join it, returning false if it must not
// be started. Capacity is reserved before the thread starts, because a thread that
// starts but fails to be recorded is a thread that can never be joined — the exact leak
// this machinery exists to prevent.
//
// Like `trackSocket`, the shutdown check belongs inside this critical section. Without
// it, a worker spawned between `joinWorkers` moving the list out and the caller noticing
// the flag lands in the fresh list, is never joined, and outlives `io` — which shows up
// as the process failing at exit long after every visible operation succeeded.
pub fn spawnWorker(comptime function: anytype, args: anytype) bool {
    return spawnWorkerWith(.{}, function, args);
}

/// `spawnWorker` for a thread that serves one connection or one request and exits: the
/// registry's and federation's client handlers and `requestBegin`'s worker. These are the
/// only threads started per event rather than once per node or topic, so a burst of them
/// is where a 16 MiB default stack reservation adds up -- on a 32-bit target with no
/// overcommit, it is what runs out. QNNT_HANDLER_STACK_BYTES sizes them; unset, they get
/// the default like every other worker.
pub fn spawnHandler(comptime function: anytype, args: anytype) bool {
    const bytes = handler_stack_bytes.load(.monotonic);
    return spawnWorkerWith(if (bytes == 0) .{} else .{ .stack_size = bytes }, function, args);
}

fn spawnWorkerWith(config: std.Thread.SpawnConfig, comptime function: anytype, args: anytype) bool {
    workers_mutex.lockUncancelable(io);
    defer workers_mutex.unlock(io);

    if (isShuttingDown()) return false;

    reapFinishedWorkers();
    workers.ensureUnusedCapacity(allocator, 1) catch return false;
    const worker = allocator.create(Worker) catch return false;
    worker.* = .{};

    // Every worker enters through this shim so it can promote itself before doing any
    // work. Setting the policy from inside the thread, rather than on it from outside,
    // means there is no window where a worker is already reading a socket at default
    // priority. The return type is preserved so error-returning workers behave exactly
    // as they did before.
    const Shim = struct {
        fn run(w: *Worker, a: @TypeOf(args)) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
            // Last thing the thread does with our state, so a reaper that sees it set
            // waits only for the thread's own exit.
            defer w.done.store(true, .release);
            applyRealtimePriority();
            return @call(.auto, function, a);
        }
    };

    worker.thread = std.Thread.spawn(config, Shim.run, .{ worker, args }) catch {
        allocator.destroy(worker);
        return false;
    };
    workers.appendAssumeCapacity(worker);
    return true;
}

// Join the workers that have already returned, under `workers_mutex`. Most workers live as
// long as the node, but the registry, the federation listener and `requestBegin` each spawn
// one per connection or request, and a thread that is never joined keeps its stack until it
// is -- which used to be shutdown. Reaping on the next spawn bounds the list by what is
// actually running. The join cannot stall: `done` is set as the thread's last act, so all
// that is left is its exit.
fn reapFinishedWorkers() void {
    var i: usize = 0;
    while (i < workers.items.len) {
        const worker = workers.items[i];
        if (!worker.done.load(.acquire)) {
            i += 1;
            continue;
        }
        worker.thread.join();
        allocator.destroy(worker);
        _ = workers.swapRemove(i);
    }
}

// Register a socket a worker is about to block on, returning false if the caller must
// not block after all. Callers must untrack *before* closing, so a listed handle is
// always still open: shutdown holds the lock while it breaks them, so an entry it sees
// cannot have been closed and its fd reused.
//
// The shutdown check has to happen *inside* this critical section, and that is the whole
// reason this returns a value. `breakLiveSockets` runs once, so a worker that starts
// blocking after it has passed would never be interrupted. Testing the flag under the
// same lock leaves no gap: register before the break and the break sees you, register
// after it and you are told to stop instead.
pub fn trackSocket(socket: net.Socket, kind: @FieldType(TrackedSocket, "kind")) bool {
    live_sockets_mutex.lockUncancelable(io);
    defer live_sockets_mutex.unlock(io);

    if (isShuttingDown()) return false;

    // A failed append would leave shutdown unable to interrupt this socket, so treat it
    // as a refusal rather than blocking un-interruptibly.
    live_sockets.append(allocator, .{ .socket = socket, .kind = kind }) catch return false;
    return true;
}

pub fn untrackSocket(socket: net.Socket) void {
    live_sockets_mutex.lockUncancelable(io);
    defer live_sockets_mutex.unlock(io);
    for (live_sockets.items, 0..) |tracked, i| {
        if (tracked.socket.handle == socket.handle) {
            _ = live_sockets.swapRemove(i);
            return;
        }
    }
}

// Break every blocking call in progress. Shutdown only, and it closes nothing: each
// socket's owner still closes it on the way out.
//
// The connects below happen with the lock held. That is deliberate and safe: they are
// loopback connects taking microseconds, and a worker woken by one only needs this lock
// to untrack itself, which it can do once we are done — nothing here waits on a worker.
fn breakLiveSockets() void {
    live_sockets_mutex.lockUncancelable(io);
    defer live_sockets_mutex.unlock(io);

    for (live_sockets.items) |tracked| switch (tracked.kind) {
        // Connected, so shutting it down makes the pending read return.
        .stream => {
            const stream: Stream = .{ .socket = tracked.socket };
            stream.shutdown(io, .both) catch {};
        },
        // Not connected, so shutdown is a no-op on BSD. Hand it the one thing `accept`
        // does return for — a connection — and the worker wakes, sees the flag and
        // closes what it just accepted.
        .listener => {
            var waker = tracked.socket.address.connect(io, .{ .mode = .stream }) catch continue;
            waker.close(io);
        },
        .local_listener => wakeLocalListener(tracked.wake),
    };
}

// Shut down the connections this node delivers on. They are owned by the `subscribers`
// table rather than tracked as blocking reads, but `publishAll` can be parked in a write
// to one of them if a subscriber has stopped draining — and that would stall the join.
fn breakSubscriberStreams() void {
    subscribers_mutex.lockUncancelable(io);
    defer subscribers_mutex.unlock(io);

    var it = subscribers.iterator();
    while (it.next()) |entry| {
        for (entry.value_ptr.items) |node| node.client.shutdown(io, .both) catch {};
    }
}

fn joinWorkers() void {
    // Move the list out under the lock and join outside it: an exiting worker may still
    // call untrackSocket or (for the registry) try to spawn, and joining while holding
    // its lock would deadlock.
    workers_mutex.lockUncancelable(io);
    var pending = workers;
    workers = .empty;
    workers_mutex.unlock(io);

    for (pending.items) |worker| {
        worker.thread.join();
        allocator.destroy(worker);
    }
    pending.deinit(allocator);
}

// Sleep, but wake early when a shutdown starts. Returns false if the caller should stop.
// Sleeps up to `shutdown_poll_ms` are one call, so the publish scheduler's pacing is
// unaffected at any period a caller is likely to use.
fn sleepUsInterruptible(us: u64) bool {
    var remaining = us;
    while (remaining > 0) {
        if (isShuttingDown()) return false;
        const slice = @min(remaining, shutdown_poll_ms * 1000);
        sleepUsFn(slice);
        remaining -= slice;
    }
    return !isShuttingDown();
}

pub fn sleepMsInterruptible(ms: u64) bool {
    return sleepUsInterruptible(ms * 1000);
}

var subscribers: std.StringHashMap(std.ArrayList(QnntNode)) = .init(allocator);
/// The sequence number the next message on each published topic gets, keyed and guarded
/// like `subscribers`. One counter per topic, not per subscriber: every framed subscriber
/// sees the same numbers, so a gap means the same messages for all of them.
var topic_seq: std.StringHashMap(u64) = .init(allocator);
/// Per published topic, what wakes its `keep_last` sender (`lossySender`). Keyed and guarded
/// like `subscribers`.
var lossy_hubs: std.StringHashMap(*LossyHub) = .init(allocator);
/// Per published topic that has used a ring: the ring, and retired ones not yet drained.
/// Keyed and guarded like `subscribers`.
var ring_topics: std.StringHashMap(*RingTopic) = .init(allocator);
var next_subscriber_id: u64 = 1;
var subscribers_mutex: Io.Mutex = .init;

const LossyHub = struct {
    /// A pipe: `deliver` writes a byte when it leaves a `keep_last` subscriber a backlog, so
    /// the sender polls that socket at once. -1 if the pipe could not be made; the sender
    /// then still finds the backlog within its 100 ms poll.
    wake: [2]std.c.fd_t = .{ -1, -1 },
    started: bool = false,

    fn create() ?*LossyHub {
        const hub = allocator.create(LossyHub) catch return null;
        hub.* = .{};
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&fds) == 0) {
            for (fds) |fd| {
                const flags = std.c.fcntl(fd, std.c.F.GETFL);
                _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
            }
            hub.wake = fds;
        }
        return hub;
    }

    fn destroy(hub: *LossyHub) void {
        for (hub.wake) |fd| if (fd >= 0) {
            _ = std.c.close(fd);
        };
        allocator.destroy(hub);
    }

    fn poke(hub: *LossyHub) void {
        if (hub.wake[1] < 0) return;
        const byte = [1]u8{1};
        _ = std.c.write(hub.wake[1], &byte, 1); // full pipe: a wake is already pending
    }

    fn drain(hub: *LossyHub) void {
        if (hub.wake[0] < 0) return;
        var buf: [64]u8 = undefined;
        while (std.c.read(hub.wake[0], &buf, buf.len) > 0) {}
    }
};

/// Free the per-topic delivery state once the topic's threads are gone. Under
/// `subscribers_mutex`.
fn forgetTopicDelivery(topic: []const u8) void {
    if (subscribers.fetchRemove(topic)) |entry| {
        var list = entry.value;
        for (list.items) |*node| releaseNode(node);
        list.deinit(allocator);
    }
    _ = topic_seq.remove(topic);
    if (lossy_hubs.fetchRemove(topic)) |entry| entry.value.destroy();
    if (ring_topics.fetchRemove(topic)) |entry| entry.value.destroy();
}

// ---------------------------------------------------------------- connection events
//
// A publisher that starts producing before anyone has connected is publishing into
// nothing: qnnt has no replay, so those messages are gone. The mesh examples worked around
// it with a fixed startup delay, which is a guess. These events, and `waitForSubscriber`
// below, replace the guess with the fact.
//
// Threading: handlers run on the library's own threads -- the publisher's accept thread,
// the subscriber's read thread, or whichever thread called `publish` when a write to a
// dead subscriber revealed it. Not on the caller's thread, and not serialised with each
// other. Keep them short, and marshal to your own thread if you need more (the Qt wrapper
// does exactly that with a queued connection).
//
// A handler is called with NO library lock held. That is deliberate: an earlier draft
// emitted from inside the subscribers critical section, where a handler calling
// `subscriberCount` would have deadlocked against the lock it was already under.

pub const Event = enum(c_int) {
    /// A subscriber connected to one of this node's publishers.
    subscriber_connected = 0,
    /// A subscriber left: a write to it failed, or its publisher found it had hung up,
    /// which it looks for when another subscriber arrives and every 2 s.
    subscriber_disconnected = 1,
    /// This node's subscription attached to a publisher.
    publisher_connected = 2,
    /// A publisher this node was subscribed to closed the stream.
    publisher_disconnected = 3,
    /// Nothing has arrived on a connected subscription for `stale_timeout_ms`. Only
    /// emitted when that timeout is set; a quiet topic is not otherwise an error.
    publisher_stale = 4,
    /// Data arrived on a subscription that had gone stale.
    publisher_resumed = 5,
    /// The publisher refused this node's subscription; `peer` is its reason, such as a
    /// strict subscriber on a topic whose publisher never blocks. Emitted once per run of
    /// refusals: the subscription keeps retrying, quietly, in case the publisher changes.
    subscription_refused = 6,
    /// A `keep_last` subscription was sent only the newest messages and skipped others;
    /// `subscribers` is how many, since the previous such event. At most one a second per
    /// subscription, and one more when the stream ends.
    messages_skipped = 7,
    /// A transmitter connected to one of this node's receivers; `subscribers` is how many
    /// that receiver now has.
    transmitter_attached = 8,
    /// A transmitter's connection to one of this node's receivers ended.
    transmitter_detached = 9,
    /// This node's transmitter connected to its receiver.
    receiver_attached = 10,
    /// This node's transmitter lost its receiver; it keeps trying to reach one.
    receiver_detached = 11,
    /// Credit arrived for a transmitter that `tryTransmit` had found without any.
    credit_available = 12,
    /// The receiver refused this node's transmitter; `peer` is its reason. Once per run of
    /// refusals, as for `subscription_refused`.
    transmit_refused = 13,
    /// The holder of one of this node's exclusive receivers was silent for longer than its
    /// lease and lost the input: the moment an actuator should go to a safe state. `peer`
    /// is the holder.
    lease_expired = 14,
    /// This node's transmitter lost an exclusive receiver; `peer` is why, `preempted` or
    /// `expired`. It keeps trying, and takes the input again when it is free.
    lease_lost = 15,
};

/// `peer` is the address the event concerns, as text, or empty when there is none to name.
/// `subscribers` is this node's current subscriber count for `topic` -- 0 for the
/// publisher_* events, which concern the other direction.
pub const EventHandler = *const fn (
    event: Event,
    topic: []const u8,
    peer: []const u8,
    subscribers: usize,
    context: ?*anyopaque,
) void;

var event_handler: ?EventHandler = null;
var event_context: ?*anyopaque = null;
var event_mutex: Io.Mutex = .init;

/// Register the handler for connection events, or clear it with null. May be called before
/// or after `run()`.
pub fn setEventHandlerFn(handler: ?EventHandler, context: ?*anyopaque) void {
    event_mutex.lockUncancelable(io);
    defer event_mutex.unlock(io);
    event_handler = handler;
    event_context = context;
}

fn emitEvent(event: Event, topic: []const u8, peer: []const u8, subscriber_count: usize) void {
    // Buffered first, so a slow handler cannot delay what a poller would have seen.
    eventQueuePush(event, topic, peer, subscriber_count);

    // Copy the handler out under the lock and call it outside, so a handler that
    // re-registers or clears itself cannot deadlock, and a long handler cannot block
    // another thread's emit.
    var handler: ?EventHandler = null;
    var context: ?*anyopaque = null;
    {
        event_mutex.lockUncancelable(io);
        defer event_mutex.unlock(io);
        handler = event_handler;
        context = event_context;
    }
    if (handler) |h| h(event, topic, peer, subscriber_count, context);
}

// -- event queue --------------------------------------------------------------------
//
// The same trade as the message queue, for the same reason. A callback is delivered on a
// library thread, which is wrong for a language that has to take a lock to run any code at
// all: a ctypes callback would acquire the GIL on this node's accept thread, and then a
// Python handler would be holding up the library while it ran. Buffering here and letting
// the consumer drain at its own pace removes both problems.
//
// Buffered unconditionally rather than on request, so no event is lost before a consumer
// gets around to its first poll -- which is exactly when the interesting ones happen. The
// cost is a mutex and a ~120 byte copy per *connection*, not per message.

const event_queue_capacity = 64;

const EventSlot = struct {
    event: Event = .subscriber_connected,
    topic: [64]u8 = undefined,
    topic_len: usize = 0,
    peer: [48]u8 = undefined,
    peer_len: usize = 0,
    subscribers: usize = 0,
    at_us: u64 = 0,
};

var event_ring: [event_queue_capacity]EventSlot = undefined;
var event_ring_head: usize = 0;
var event_ring_count: usize = 0;
var event_ring_mutex: Io.Mutex = .init;
var event_dropped = Atomic64.Value.init(0);

// Where a drain copies to, so the slices handed out stay valid until the next drain -- the
// same contract as `poll` for messages.
var event_staging: [event_queue_capacity]EventSlot = undefined;

/// One buffered event. `topic` and `peer` are valid until the next `pollEvents`.
pub const PolledEvent = struct {
    event: Event,
    topic: []const u8,
    peer: []const u8,
    subscribers: usize,
    at_us: u64,
};

fn eventQueuePush(event: Event, topic: []const u8, peer: []const u8, subscriber_count: usize) void {
    event_ring_mutex.lockUncancelable(io);
    defer event_ring_mutex.unlock(io);

    if (event_ring_count == event_queue_capacity) {
        // The newest is dropped, as in the message queue: a consumer that has stopped
        // draining should not be able to push out the history it has not read yet.
        _ = event_dropped.fetchAdd(1, .monotonic);
        return;
    }

    const slot = &event_ring[(event_ring_head + event_ring_count) % event_queue_capacity];
    slot.event = event;
    slot.topic_len = @min(topic.len, slot.topic.len);
    @memcpy(slot.topic[0..slot.topic_len], topic[0..slot.topic_len]);
    slot.peer_len = @min(peer.len, slot.peer.len);
    @memcpy(slot.peer[0..slot.peer_len], peer[0..slot.peer_len]);
    slot.subscribers = subscriber_count;
    slot.at_us = @intCast(nowMicrosFn());
    event_ring_count += 1;
}

/// Drain up to `out.len` buffered events. Returns the slice actually filled; the strings it
/// points at stay valid until the next call.
pub fn pollEventsFn(out: []PolledEvent) []PolledEvent {
    if (out.len == 0) return out[0..0];

    event_ring_mutex.lockUncancelable(io);
    defer event_ring_mutex.unlock(io);

    const take = @min(out.len, @min(event_ring_count, event_queue_capacity));
    for (0..take) |i| {
        event_staging[i] = event_ring[(event_ring_head + i) % event_queue_capacity];
        const slot = &event_staging[i];
        out[i] = .{
            .event = slot.event,
            .topic = slot.topic[0..slot.topic_len],
            .peer = slot.peer[0..slot.peer_len],
            .subscribers = slot.subscribers,
            .at_us = slot.at_us,
        };
    }
    event_ring_head = (event_ring_head + take) % event_queue_capacity;
    event_ring_count -= take;
    return out[0..take];
}

/// Events discarded because nothing drained the queue.
pub fn eventsDroppedFn() u64 {
    return event_dropped.load(.monotonic);
}

/// How many subscribers are connected to this node's publisher for `topic`. 0 if this node
/// does not publish it.
pub fn subscriberCountFn(topic: []const u8) usize {
    subscribers_mutex.lockUncancelable(io);
    defer subscribers_mutex.unlock(io);
    if (subscribers.getPtr(topic)) |list| return list.items.len;
    return 0;
}

/// How many of `topic`'s subscribers said `hello` and get a framed stream. For tests and
/// tools; not part of the bindings.
pub fn framedSubscriberCountFn(topic: []const u8) usize {
    subscribers_mutex.lockUncancelable(io);
    defer subscribers_mutex.unlock(io);
    const list = subscribers.getPtr(topic) orelse return 0;
    var n: usize = 0;
    for (list.items) |node| n += @intFromBool(node.framed);
    return n;
}

/// Block until `topic` has at least one connected subscriber, or the timeout expires.
/// Returns whether there is one. A timeout of 0 polls once and returns immediately.
///
/// This is the answer to "when may I start publishing": a subscriber cannot attach until
/// this publisher has registered AND the subscriber's next registry probe comes round, so
/// the delay is neither zero nor predictable. Waiting for the event beats sleeping for a
/// guess.
pub fn waitForSubscriberFn(topic: []const u8, timeout_ms: u64) bool {
    return waitForSubscribersFn(topic, 1, timeout_ms);
}

/// Block until `topic` has at least `count` connected subscribers, or the timeout expires.
///
/// The plural form matters when a node knows how many peers to expect: waiting for one
/// subscriber stops a publisher shouting into an empty room, but the second and third peers
/// still miss the opening messages. Waiting for all of them means every peer sees the
/// stream from its first message.
pub fn waitForSubscribersFn(topic: []const u8, count: usize, timeout_ms: u64) bool {
    if (subscriberCountFn(topic) >= count) return true;
    if (timeout_ms == 0) return false;

    const deadline = @as(u64, @intCast(nowMicrosFn())) + timeout_ms * 1000;
    while (@as(u64, @intCast(nowMicrosFn())) < deadline) {
        // Polled rather than signalled: the wait happens once at startup, so 5 ms of
        // latency costs nothing and a condition variable would be state to get wrong.
        if (!sleepMsInterruptible(5)) return false;
        if (subscriberCountFn(topic) >= count) return true;
    }
    return subscriberCountFn(topic) >= count;
}

// -- subscription liveness ----------------------------------------------------------
//
// Tracked here rather than in the subscribe loops because the loops block in `read`, and a
// thread blocked in a read cannot notice that nothing has arrived. One sweeper watches the
// timestamps instead.

const SubState = struct {
    connected: bool = false,
    stale: bool = false,
    last_us: u64 = 0,
};

var sub_states: std.StringHashMap(SubState) = .init(allocator);
var sub_states_mutex: Io.Mutex = .init;

/// Silence after which a connected subscription is reported stale. 0 disables it, which is
/// the default: a topic may legitimately be quiet, and calling that an error by default
/// would make the feature a nuisance.
var stale_timeout_ms: u64 = 0;

pub fn setStaleTimeoutFn(ms: u64) void {
    stale_timeout_ms = ms;
}

pub fn staleTimeoutFn() u64 {
    return stale_timeout_ms;
}

fn subMark(topic: []const u8, connected: bool) void {
    sub_states_mutex.lockUncancelable(io);
    defer sub_states_mutex.unlock(io);

    const gop = sub_states.getOrPut(topic) catch return;
    if (!gop.found_existing) {
        // The key must outlive the caller's slice: subscribe topics are already copied at
        // the ABI boundary, but a Zig caller may pass a temporary.
        gop.key_ptr.* = allocator.dupe(u8, topic) catch {
            _ = sub_states.remove(topic);
            return;
        };
        gop.value_ptr.* = .{};
    }
    gop.value_ptr.connected = connected;
    gop.value_ptr.stale = false;
    gop.value_ptr.last_us = @intCast(nowMicrosFn());
}

/// Called from the delivery path on every message, so staleness is measured from real
/// traffic rather than from the connection's age.
fn subTouch(topic: []const u8) void {
    if (stale_timeout_ms == 0) return;

    var resumed = false;
    {
        sub_states_mutex.lockUncancelable(io);
        defer sub_states_mutex.unlock(io);
        if (sub_states.getPtr(topic)) |state| {
            state.last_us = @intCast(nowMicrosFn());
            if (state.stale) {
                state.stale = false;
                resumed = true;
            }
        }
    }
    if (resumed) emitEvent(.publisher_resumed, topic, "", 0);
}

// One sweeper for every subscription, started with the node.
fn staleSweepRun() void {
    while (!isShuttingDown()) {
        if (!sleepMsInterruptible(200)) return;
        const timeout = stale_timeout_ms;
        if (timeout == 0) continue;

        const now: u64 = @intCast(nowMicrosFn());

        // Collected under the lock and emitted after it, for the reason given above.
        var stale_topics: [16][]const u8 = undefined;
        var count: usize = 0;
        {
            sub_states_mutex.lockUncancelable(io);
            defer sub_states_mutex.unlock(io);

            var it = sub_states.iterator();
            while (it.next()) |entry| {
                const state = entry.value_ptr;
                if (!state.connected or state.stale) continue;
                if (now -| state.last_us < timeout * 1000) continue;
                state.stale = true;
                if (count < stale_topics.len) {
                    stale_topics[count] = entry.key_ptr.*;
                    count += 1;
                }
            }
        }

        for (stale_topics[0..count]) |topic| {
            emitEvent(.publisher_stale, topic, "", 0);
        }
    }
}


pub const Qnnt = struct {
    /// qnnt's release version, e.g. "0.2.0". The wire format's is `Told.version`.
    pub const version = @import("qnnt.zig").release_version;

    // Every callback takes the `context` pointer given at registration and hands it
    // back untouched. Without it a callback can only reach module-level state, which
    // means one handler cannot serve two subscriptions, and no closure, C++ lambda or
    // Python callable can be bound to one — it is `void *user_data` under a Zig name.
    // The library never dereferences it.

    // Callback invoked once per message received on a subscribed topic. It runs on
    // the subscriber's own background thread (asynchronously w.r.t. the caller), so
    // it must be thread-safe. `msg` points into the read buffer and is only valid
    // for the duration of the call — copy it if you need to keep it.
    pub const MessageHandler = *const fn (topic: []const u8, msg: []const u8, context: ?*anyopaque) void;

    // Callback invoked once per scheduler tick on a topic this node publishes, to
    // produce the payload for that tick. Returning null skips the tick (nothing is
    // sent). It runs on the publisher's own scheduler thread, so it must be
    // thread-safe. The payload is written to the subscriber sockets AFTER the
    // callback returns, so it must outlive the call: return a literal, a global, or
    // heap memory the callback keeps alive — never a buffer on the callback's frame.
    pub const SourceHandler = *const fn (topic: []const u8, context: ?*anyopaque) ?[]const u8;

    /// Callback for a TOLD-framed subscription. `frame` borrows a buffer owned by the
    /// subscriber thread and is only valid for the duration of the call — copy
    /// anything you keep, including the slices its accessors return.
    pub const FrameHandler = *const fn (topic: []const u8, frame: Told.Frame, context: ?*anyopaque) void;

    pub const run = &nodeRun;
    pub const runPublisher = &publisherRun;
    pub const publish = &publishAll;
    pub const subscribe = &subscribeRun;
    /// Opt-in: subscribe to every topic matching a glob, now and as they appear. See
    /// `subscribePatternRun` for what it costs -- a poll, and one connection per match.
    pub const subscribePattern = &subscribePatternRun;
    pub const subscribeFrames = &subscribeFramesRun;
    /// `subscribePattern` for TOLD frames.
    pub const subscribePatternFrames = &subscribePatternFramesRun;

    /// Stop publishing one topic without stopping the node: joins that publisher's
    /// threads, drops its registration and closes its delivery connections. False when no
    /// such publisher is running here. See `removePublisher`.
    pub const removePublisher = &@import("qnnt.zig").removePublisher;
    /// Stop subscribing to one topic without stopping the node. A topic reached through a
    /// glob stays gone -- the pattern does not rejoin it. See `removeSubscriber`.
    pub const removeSubscriber = &@import("qnnt.zig").removeSubscriber;

    // --- request/reply -------------------------------------------------------------
    //
    // The other shape: one request, one reply, addressed to a name. See the notes above
    // `RpcStatus` for the wire and why discovery reuses the topic directory.

    /// Serves one request. See `ResponderHandlerFn` for the lifetime of what it returns.
    pub const ResponderHandler = ResponderHandlerFn;
    /// How a request ended. See `RpcStatus`.
    pub const RpcStatus = @import("qnnt.zig").RpcStatus;
    /// One completed request, as `pollReplies` hands it back. See `QueuedReply`.
    pub const QueuedReply = @import("qnnt.zig").QueuedReply;

    /// Serve `procedure` on this node. Requests are answered one at a time.
    pub const addResponder = &addResponderRun;
    /// Stop serving it, and drop its registration. Sibling of `removePublisher`.
    pub const removeResponder = &@import("qnnt.zig").removeResponder;
    /// Receive on a name: transmitters push to it, paced by the credit it grants.
    /// proposals/receive-transmit.md.
    pub const addReceiver = &addReceiverRun;
    pub const removeReceiver = &@import("qnnt.zig").removeReceiver;
    /// Transmit to a named receiver; see `Transmitter`.
    pub const openTransmitter = &openTransmitterRun;
    pub const ReceiverOptions = @import("qnnt.zig").ReceiverOptions;
    pub const ReceiverMode = @import("qnnt.zig").ReceiverMode;
    /// A receiver delivering into the queue `poll` drains: see `addReceiverQueueRun`.
    pub const addReceiverQueue = &@import("qnnt.zig").addReceiverQueueRun;
    pub const Delivery = @import("qnnt.zig").Delivery;
    pub const ReceiverHandler = @import("qnnt.zig").ReceiverHandler;
    pub const TransmitterInfo = @import("qnnt.zig").TransmitterInfo;
    pub const TransmitterOptions = @import("qnnt.zig").TransmitterOptions;
    pub const Transmitter = @import("qnnt.zig").Transmitter;
    pub const TransmitError = @import("qnnt.zig").TransmitError;
    pub const TryTransmit = @import("qnnt.zig").TryTransmit;

    /// One request, on the calling thread, returning when the reply arrives or the timeout
    /// expires. A control-plane call: it costs a connection. See `requestRun`.
    pub const request = &requestRun;

    /// Start a request and return a ticket immediately. The reply is collected with
    /// `pollReplies`, never through a callback on a library thread. See `requestBeginRun`.
    pub const requestBegin = &requestBeginRun;
    /// Drain completed requests, as `poll` drains messages.
    pub const pollReplies = &@import("qnnt.zig").pollReplies;
    /// How many requests started with `requestBegin` have not yet completed.
    pub const requestsInFlight = &@import("qnnt.zig").requestsInFlight;

    /// The topics the registry knows, for discovery: see `listTopics`.
    pub const listTopics = &@import("qnnt.zig").listTopics;

    /// One command to the registry, reply returned verbatim: see `registryCommand`.
    pub const registryCommand = &@import("qnnt.zig").registryCommand;

    /// Buffered subscription: messages land in a queue the caller drains with `poll`,
    /// rather than arriving on a library thread. See the notes above `QueuedMessage`.
    pub const subscribeQueue = &subscribeQueueRun;
    /// `subscribeQueue` over a glob.
    pub const subscribePatternQueue = &subscribePatternQueueRun;
    pub const poll = &queuePoll;
    pub const reserveQueue = &queueReserve;
    pub const queueDropped = &queueDroppedCount;
    pub const deinit = &nodeDeinit;
    pub const sleepMs = &sleepMsFn;

    /// The frame size cap, honoured when publishing and when subscribing. See
    /// `default_max_frame_bytes`.
    pub const maxFrameBytes = &@import("qnnt.zig").maxFrameBytes;
    pub const setMaxFrameBytes = &setMaxFrameBytesFn;
    pub const default_max_frame_bytes = @import("qnnt.zig").default_max_frame_bytes;
    /// Microsecond sleep, for anything pacing itself against the scheduler's own unit --
    /// a capture replayed at its recorded rate, for instance.
    pub const sleepUs = &sleepUsFn;
    pub const nowMicros = &nowMicrosFn;

    /// Take publisher ports from `low..high` instead of letting the OS choose, so a
    /// firewall can forward them. See the note on the publisher port range. `(0, 0)` puts
    /// it back to ephemeral. Set before starting publishers.
    pub const setPublisherPorts = &setPublisherPortsFn;

    /// "2300-2399" -> the pair, for a caller reading its own configuration.
    pub const parsePublisherPorts = &@import("qnnt.zig").parsePublisherPorts;

    /// Registry port control. Set before `run()`; see `setRegistryPort`.
    pub const setRegistryPort = &setRegistryPortFn;
    pub const registryPort = &currentRegistryPort;
    pub const Event = @import("qnnt.zig").Event;
    pub const EventHandler = @import("qnnt.zig").EventHandler;
    pub const setEventHandler = &setEventHandlerFn;
    pub const subscriberCount = &subscriberCountFn;
    pub const waitForSubscriber = &waitForSubscriberFn;
    pub const waitForSubscribers = &waitForSubscribersFn;
    pub const PolledEvent = @import("qnnt.zig").PolledEvent;
    pub const pollEvents = &pollEventsFn;
    pub const eventsDropped = &eventsDroppedFn;
    pub const setStaleTimeout = &setStaleTimeoutFn;
    pub const staleTimeout = &staleTimeoutFn;

    pub const setRealtimePriority = &setRealtimePriorityFn;
    pub const realtimePriority = &realtimePriorityFn;
    pub const setLockMemory = &setLockMemoryFn;
    pub const lockMemory = &lockMemoryFn;

    /// Same-host traffic over Unix sockets, everything else over TCP; on by default. The
    /// directory defaults to /tmp/qnnt-<uid>. Both before `run()`. See "local sockets".
    pub const setLocalSockets = &setLocalSocketsFn;
    pub const localSockets = &localSocketsFn;
    pub const setSocketDir = &setSocketDirFn;
    pub const socketDir = &socketDirFn;

    /// A scheduled publisher's small messages, written up to 32 at a time and flushed
    /// before it sleeps; on by default. Before `run()`. See `publisherSchedule`.
    pub const setCoalesce = &setCoalesceFn;
    /// Which subscriptions take only the newest messages, by topic glob: `"camera/**=1"`.
    pub const setKeepLast = &setKeepLastFn;
    /// Which publishers never block on a subscriber, by topic glob: `"sensors/**"`.
    pub const setNeverBlock = &setNeverBlockFn;
    /// Move a local topic to a shared-memory ring at its first message of this many bytes;
    /// 0, the default, never does.
    pub const setRingThreshold = &setRingThresholdFn;
    pub const ringThreshold = &ringThresholdFn;
    /// Whether this node's subscriptions accept a ring (default true).
    pub const setRing = &setRingFn;
    /// How long a ring stays with no large message before the topic hands back (60 s).
    pub const setRingQuietMs = &setRingQuietMsFn;
    /// The largest ring one topic may have (64 MiB).
    pub const setRingMaxBytes = &setRingMaxBytesFn;
    /// A topic's ring as its publisher on this node sees it: all zero when this node does
    /// not publish it, or it has never been on a ring.
    pub const ringInfo = &ringInfoFn;
    pub const coalesce = &coalesceFn;

    /// Stack for the threads that serve one connection or request and exit; see
    /// `spawnHandler`. 0 (the default) is std.Thread's 16 MiB. Before `run()`.
    pub const setHandlerStackBytes = &setHandlerStackBytesFn;
    pub const handlerStackBytes = &handlerStackBytesFn;
    pub const min_handler_stack_bytes = @import("qnnt.zig").min_handler_stack_bytes;

    /// Addressing. Both must be set before `run()`. Defaults keep everything on
    /// loopback, so a local deployment is unchanged and nothing is exposed unasked.
    pub const setAdvertiseAddress = &setAdvertiseAddressFn;
    pub const setBindAddress = &setBindAddressFn;
    pub const advertiseAddress = &advertiseAddressFn;

    /// This node's identity: 32 hex characters, random per process, independent of any
    /// address. See the note on `NodeId` for why it is not derived from one.
    pub const nodeIdText = &nodeIdTextFn;

    /// Apply configuration from the process environment: one call, one implementation,
    /// shared by every language binding. Explicit rather than automatic — see lib/env.zig.
    pub const configureFromEnvironment = &@import("env.zig").configureFromEnvironment;

    /// Use a junction (proposals/junction.md) for what this node's directory does not
    /// have: `QNNT_JUNCTION` and friends set it from the environment. Before `run()`;
    /// null turns it off, as `qnnt-ls` does unless asked.
    pub const JunctionConfig = junction.uplink.Config;
    pub const setJunction = &junction.uplink.configure;
    /// Wait for the uplink's first answer from the junction; false without one.
    pub const awaitJunction = &junction.uplink.awaitSync;

    /// Federation. All must be set before `run()`. Federation stays off unless a port
    /// AND a cluster key are given.
    pub const setFederationPort = &federation.setPort;
    pub const setClusterKey = &federation.setClusterKey;
    pub const addPeer = &federation.addPeer;
    pub const federationEnabled = &federation.enabled;

    /// Opt in to handling Ctrl-C and SIGTERM. Off by default: a library must not
    /// install process-wide handlers behind its host's back, nor replace one the host
    /// already set. Call it after `run()` — see `installSignalHandlers`.
    pub const installSignalHandlers = &installShutdownHandlers;

    /// True once a stop has been requested, by a handled signal or by `deinit`. An
    /// application whose main thread has nothing to do can loop on this and fall
    /// through to its own `deinit` when it flips.
    pub const stopRequested = &isShuttingDown;
};

// Parse "tcp://<host>:<port>" into an address. Rejects anything else (e.g. the
// registry's "error: ..." replies).
fn parseTcpUri(text: []const u8) !net.IpAddress {
    const hp = try proto.uri.parseTcp(text);
    return net.IpAddress.parse(hp.host, hp.port);
}

// The registry speaks one line-oriented protocol to two very different kinds of
// client — the nodes in this library, and whoever pointed `nc` at port 2222 — so it
// has to stay parseable while reading well in a terminal. The conventions:
//
//  * one command per line, one response per command; commands and their aliases are
//    case-insensitive, and surrounding whitespace (including telnet's CRLF) is ignored;
//  * lines beginning with '#' are informational — the session banner, table headers,
//    summaries — and are skipped by machine clients (see `takeReply`), so prose can be
//    added for humans without breaking any parser;
//  * failures answer with a single line starting "error: ";
//  * the commands nodes depend on (`pub`, `sub`) answer in exactly one data line, and
//    `sub`'s is the bare publisher URI. That shape is load-bearing — don't dress it up.
pub const comment_prefix = proto.comment_prefix;

// Written after every non-empty reply. Informational, so it is invisible to machine
// clients, and it is what lets an interactive client know a reply is complete.
pub const response_terminator = proto.response_terminator;

// A registration is considered stale once it has missed a few refresh cycles. Only
// ever reported, never acted on: a stale entry is still served, since a publisher that
// went quiet is not necessarily gone and the subscriber will retry anyway.
const stale_after_us: u64 = 3 * registry_probe_interval_ms * 1000;

pub const Reply = struct {
    text: []const u8, // heap-owned; caller frees
    close: bool = false, // hang up after sending, for `quit`
};

pub fn eqlAny(verb: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.ascii.eqlIgnoreCase(verb, name)) return true;
    return false;
}

pub fn ownedReply(buffer: *std.ArrayList(u8)) !Reply {
    return .{ .text = try buffer.toOwnedSlice(allocator) };
}

fn usageReply(buffer: *std.ArrayList(u8), usage: []const u8) !Reply {
    try buffer.print(allocator, "error: usage: {s}\n", .{usage});
    return ownedReply(buffer);
}

pub fn errorReply(buffer: *std.ArrayList(u8), reason: []const u8) !Reply {
    try buffer.print(allocator, "error: {s}\n", .{reason});
    return ownedReply(buffer);
}

const report_usage = "report <topic> begin | peer <uri> <connected_us> <msgs> | end";

fn clientCommand(command: []const u8) !Reply {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, command, " \t\r\n");
    const verb = it.next() orelse return ownedReply(&buffer); // bare Enter: stay quiet

    if (eqlAny(verb, &.{ "list", "ls" })) {
        try writeTopicList(&buffer);
    } else if (eqlAny(verb, &.{"pub"})) {
        // "pub <topic> tcp://<host>:<port>" — a publisher registering its endpoint.
        const topic = it.next() orelse return usageReply(&buffer, "pub <topic> <uri>");
        const uri = it.next() orelse return usageReply(&buffer, "pub <topic> <uri>");
        const endpoint = parseTcpUri(uri) catch {
            try buffer.print(allocator, "error: malformed uri '{s}', expected tcp://<host>:<port>\n", .{uri});
            return ownedReply(&buffer);
        };
        // Optional tokens after the TCP endpoint, in any order and each ignored by a registry
        // that predates it: `unix://` (the same publisher, for this host) and `v=2` (it
        // answers the stream handshake, proto/stream.zig).
        var local: LocalPath = .{};
        var stream: u8 = 1;
        var never_blocks = false;
        while (it.next()) |extra| {
            if (parseUnixUri(extra)) |path| {
                local = path;
            } else if (std.mem.eql(u8, extra, proto.stream.advert_token)) {
                stream = proto.stream.version;
            } else if (std.mem.eql(u8, extra, "block=never")) {
                never_blocks = true;
            }
        }
        try registerTopic(topic, endpoint, node_id, .topic, local, stream, never_blocks);
        try buffer.print(allocator, "ok\n", .{});
    } else if (eqlAny(verb, &.{"rpc"})) {
        // "rpc <procedure> tcp://<host>:<port>" — a responder registering its endpoint.
        // Same directory as `pub`, so federation and expiry come for free; the entry is
        // marked so a subscriber cannot resolve it by mistake.
        const name = it.next() orelse return usageReply(&buffer, "rpc <procedure> <uri>");
        const uri = it.next() orelse return usageReply(&buffer, "rpc <procedure> <uri>");
        const endpoint = parseTcpUri(uri) catch {
            try buffer.print(allocator, "error: malformed uri '{s}', expected tcp://<host>:<port>\n", .{uri});
            return ownedReply(&buffer);
        };
        const local = if (it.next()) |extra| parseUnixUri(extra) orelse LocalPath{} else LocalPath{};
        try registerTopic(name, endpoint, node_id, .responder, local, 1, false);
        try buffer.print(allocator, "ok\n", .{});
    } else if (eqlAny(verb, &.{"rx"})) {
        // "rx <name> tcp://<host>:<port> [unix://path] [v=2] key=value..." -- a receiver
        // registering its endpoint and its accept contract (proposals/receive-transmit.md).
        const name = it.next() orelse return usageReply(&buffer, "rx <name> <uri> [unix://path] [v=2] [key=value...]");
        const uri = it.next() orelse return usageReply(&buffer, "rx <name> <uri> [unix://path] [v=2] [key=value...]");
        const endpoint = parseTcpUri(uri) catch {
            try buffer.print(allocator, "error: malformed uri '{s}', expected tcp://<host>:<port>\n", .{uri});
            return ownedReply(&buffer);
        };
        var local: LocalPath = .{};
        var stream: u8 = 1;
        var contract: Contract = .{};
        while (it.next()) |extra| {
            if (parseUnixUri(extra)) |path| {
                local = path;
            } else if (std.mem.eql(u8, extra, proto.stream.advert_token)) {
                stream = proto.stream.version;
            } else if (std.mem.indexOfScalar(u8, extra, '=') != null) {
                // A contract longer than the entry holds is cut at a token boundary: it is a
                // hint for tools, and the handshake states it in full anyway.
                _ = contract.append(extra);
            }
        }
        try registerTopic(name, endpoint, node_id, .receiver, local, stream, false);
        setContract(name, contract);
        try buffer.print(allocator, "ok\n", .{});
    } else if (eqlAny(verb, &.{"rx-find"})) {
        // `sub` for receivers, refusing any other kind so a transmitter never dials a
        // publisher or a responder.
        const name = it.next() orelse return usageReply(&buffer, "rx-find <name>");
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        if (directory.get(name)) |entry| {
            if (entry.kind != .receiver) {
                try buffer.print(allocator, "error: {s} is a {s}, not a receiver\n", .{ name, kindNoun(entry.kind) });
            } else if (!federation.entryIsServable(&entry, @intCast(nowMicrosFn()))) {
                try buffer.print(allocator, "error: receiver {s} expired\n", .{name});
            } else {
                try buffer.print(allocator, "tcp://{f}\n", .{entry.endpoint});
                if (entry.local and entry.local_path.isSet()) {
                    try buffer.print(allocator, "unix://{s}\n", .{entry.local_path.slice()});
                }
                if (entry.stream >= proto.stream.version) {
                    try buffer.print(allocator, "{s}\n", .{proto.stream.advert_token});
                }
                var tokens = std.mem.tokenizeScalar(u8, entry.contract.slice(), ' ');
                while (tokens.next()) |token| try buffer.print(allocator, "{s}\n", .{token});
            }
        } else {
            try buffer.print(allocator, "error: receiver {s} not found\n", .{name});
        }
    } else if (eqlAny(verb, &.{"rpc-find"})) {
        // `sub` for procedures, and deliberately a separate verb: it refuses to answer for
        // a streaming topic. A requester that got a publisher's address here would send a
        // request nobody reads and then wait out its timeout on every call.
        const name = it.next() orelse return usageReply(&buffer, "rpc-find <procedure>");
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        if (directory.get(name)) |entry| {
            if (entry.kind != .responder) {
                try buffer.print(allocator, "error: {s} is a {s}, not a procedure\n", .{ name, kindNoun(entry.kind) });
            } else if (!federation.entryIsServable(&entry, @intCast(nowMicrosFn()))) {
                try buffer.print(allocator, "error: procedure {s} expired\n", .{name});
            } else {
                try buffer.print(allocator, "tcp://{f}\n", .{entry.endpoint});
                // An extra line, which an older client never reads: `takeReply` takes the
                // first and `drainReply` discards the rest.
                if (entry.local and entry.local_path.isSet()) {
                    try buffer.print(allocator, "unix://{s}\n", .{entry.local_path.slice()});
                }
            }
        } else {
            try buffer.print(allocator, "error: procedure {s} not found\n", .{name});
        }
    } else if (eqlAny(verb, &.{"sub"})) {
        // Hand the subscriber the complete URI of the topic's publisher so it
        // can connect there directly.
        const topic = it.next() orelse return usageReply(&buffer, "sub <topic>");
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        if (directory.get(topic)) |entry| {
            // The mirror of `rpc-find`'s check: a subscriber handed a responder's address
            // would connect and wait for a stream that only arrives in reply to a request.
            if (entry.kind != .topic) {
                try buffer.print(allocator, "error: {s} is a {s}, not a topic\n", .{ topic, kindNoun(entry.kind) });
            } else
            // A remote entry whose origin has gone quiet is withheld rather than handed
            // out: pointing a subscriber at an unreachable host only makes it retry.
            if (!federation.entryIsServable(&entry, @intCast(nowMicrosFn()))) {
                try buffer.print(allocator, "error: topic {s} expired\n", .{topic});
            } else {
                try buffer.print(allocator, "tcp://{f}\n", .{entry.endpoint});
                // An extra line, which an older client never reads: `takeReply` takes the
                // first and `drainReply` discards the rest.
                if (entry.local and entry.local_path.isSet()) {
                    try buffer.print(allocator, "unix://{s}\n", .{entry.local_path.slice()});
                }
                // Another, read the same way: the publisher answers `hello`.
                if (entry.stream >= proto.stream.version) {
                    try buffer.print(allocator, "{s}\n", .{proto.stream.advert_token});
                }
                if (entry.never_blocks) try buffer.print(allocator, "block=never\n", .{});
            }
        } else {
            try buffer.print(allocator, "error: topic {s} not found\n", .{topic});
        }
    } else if (eqlAny(verb, &.{"subs"})) {
        const topic = it.next() orelse return usageReply(&buffer, "subs <topic>");
        try writeSubscriberList(&buffer, topic);
    } else if (eqlAny(verb, &.{"report"})) {
        // Node protocol: a publishing node handing over its subscriber list, which is
        // knowledge the registry has no other way to obtain.
        const topic = it.next() orelse return usageReply(&buffer, report_usage);
        const phase = it.next() orelse return usageReply(&buffer, report_usage);

        if (eqlAny(phase, &.{"begin"})) {
            if (!beginPeerReport(topic)) return errorReply(&buffer, "topic not registered");
        } else if (eqlAny(phase, &.{"peer"})) {
            const uri = it.next() orelse return usageReply(&buffer, report_usage);
            const connected = it.next() orelse return usageReply(&buffer, report_usage);
            const messages = it.next() orelse return usageReply(&buffer, report_usage);

            const record: PeerRecord = .{
                .address = parseTcpUri(uri) catch return errorReply(&buffer, "malformed peer uri"),
                .connected_us = std.fmt.parseInt(u64, connected, 10) catch return errorReply(&buffer, "malformed connected_us"),
                .messages = std.fmt.parseInt(u64, messages, 10) catch return errorReply(&buffer, "malformed msgs"),
            };
            if (!try addPeerReport(topic, record)) return errorReply(&buffer, "topic not registered");
        } else if (eqlAny(phase, &.{"end"})) {
            if (!commitPeerReport(topic)) return errorReply(&buffer, "topic not registered");
        } else {
            return usageReply(&buffer, report_usage);
        }
        try buffer.print(allocator, "ok\n", .{});
    } else if (eqlAny(verb, &.{ "unpub", "rm" })) {
        // Drop a registration by hand. The publisher's own refresh will put it back
        // within a probe interval if it is still alive — which makes this a way to
        // ask "is this entry a leftover?" and get an answer.
        const topic = it.next() orelse return usageReply(&buffer, "unpub <topic>");
        if (unregisterTopic(topic)) {
            try buffer.print(allocator, "ok\n", .{});
        } else {
            try buffer.print(allocator, "error: topic {s} not found\n", .{topic});
        }
    } else if (eqlAny(verb, &.{"peers"})) {
        try federation.writePeerList(&buffer);
    } else if (eqlAny(verb, &.{"mirror"})) {
        // `mirror` alone: the whole directory. `mirror <holder-id> <epoch>`: the whole
        // directory, or a one-line "you are current" if nothing material has changed
        // since that epoch.
        //
        // The holder's id is checked as well as the epoch because the counter is
        // per-process. A standby holding epoch 42 from a previous holder is not current
        // against a new one that happens to have reached 42 by a different route, and
        // answering "unchanged" there would leave it mirroring a directory it never saw.
        var id_buf: [32]u8 = undefined;
        const mine = formatNodeId(&id_buf, node_id);
        const epoch = directory_epoch.load(.monotonic);

        const their_id = it.next();
        const their_epoch = it.next();
        const current = their_id != null and their_epoch != null and
            std.mem.eql(u8, their_id.?, mine) and
            (std.fmt.parseInt(u64, their_epoch.?, 10) catch (epoch +% 1)) == epoch;

        if (current) {
            try buffer.print(allocator, "mirror-unchanged {s} {d}\n", .{ mine, epoch });
        } else {
            try buffer.print(allocator, "mirror-state {s} {d}\n", .{ mine, epoch });
            // The publisher port range travels with the directory, and only here -- it is a
            // property of THIS HOST's firewall, so federating it would push one host's
            // forwarding rules onto another where they are meaningless.
            //
            // A standby inherits it so that the registry role can move without the range
            // being lost. That is not hypothetical: `qnnt-ls` and `qnnt-cat` start real
            // nodes and can win the election, and neither has any reason to be configured
            // with a port range. Without this, a tool becoming the registry would answer
            // every publisher "take what you like" and quietly un-forward the whole host.
            if (publisherPortsConfigured()) {
                try buffer.print(allocator, "mirror-ports {d} {d}\n",
                    .{ publisher_port_low, publisher_port_high });
            }
            try federation.writeFedEntries(&buffer);
        }
    } else if (eqlAny(verb, &.{"port"})) {
        // `port <topic>` -> the port that topic should listen on, or 0 for "take what you
        // like". `port <topic> skip <n>` when the asker has just failed to bind <n>.
        //
        // Answered by the registry rather than decided by each publisher because the range
        // is a HOST resource shared by every process on it, and only the registry sees them
        // all.
        const want = it.next() orelse return errorReply(&buffer, "port needs a topic");
        var avoid: u16 = 0;
        if (it.next()) |kw| {
            if (eqlAny(kw, &.{ "skip", "not" })) {
                avoid = std.fmt.parseInt(u16, it.next() orelse "", 10) catch
                    return errorReply(&buffer, "skip needs a port");
            }
        }
        const assigned = assignPublisherPort(want, avoid) catch
            return errorReply(&buffer, "publisher port range is full");
        try buffer.print(allocator, "{d}\n", .{assigned});
    } else if (eqlAny(verb, &.{"route"})) {
        // "route in|out <junction> <name>..." -- a junction uplink on this host saying
        // which names it relays or offers. Refreshed each second; see `route_notes`.
        const dir = it.next() orelse return usageReply(&buffer, "route in|out <junction> <name>...");
        const in = std.mem.eql(u8, dir, "in");
        if (!in and !std.mem.eql(u8, dir, "out")) return usageReply(&buffer, "route in|out <junction> <name>...");
        const via_text = it.next() orelse return usageReply(&buffer, "route in|out <junction> <name>...");
        const now_us: u64 = @intCast(nowMicrosFn());
        var note: RouteNote = .{ .in = in, .last_us = now_us };
        note.via_len = @intCast(@min(via_text.len, note.via.len));
        @memcpy(note.via[0..note.via_len], via_text[0..note.via_len]);
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        pruneRouteNotes(now_us);
        while (it.next()) |name| {
            if (name.len > 255) continue;
            if (route_notes.getPtr(name)) |existing| {
                existing.* = note;
            } else {
                const key = try allocator.dupe(u8, name);
                route_notes.put(key, note) catch {
                    allocator.free(key);
                    continue;
                };
            }
        }
        try buffer.print(allocator, "ok\n", .{});
    } else if (eqlAny(verb, &.{"routes"})) {
        // "<name> in|out <junction>" for every name a junction uplink on this host relays
        // or offers and the directory still has.
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        pruneRouteNotes(@intCast(nowMicrosFn()));
        var notes = route_notes.iterator();
        var count: usize = 0;
        while (notes.next()) |kv| {
            if (!directory.contains(kv.key_ptr.*)) continue;
            const n = kv.value_ptr;
            try buffer.print(allocator, "{s} {s} {s}\n", .{ kv.key_ptr.*, if (n.in) "in" else "out", n.via[0..n.via_len] });
            count += 1;
        }
        if (count == 0) try buffer.print(allocator, "# no routes through a junction\n", .{});
    } else if (eqlAny(verb, &.{"epoch"})) {
        // Deliberately tiny, because it is polled. A pattern subscriber asks this a few
        // times a second and only pays for `list` when the answer has moved.
        //
        // The holder's id travels with it for the same reason the mirror carries it: the
        // counter is per-process, so a new holder after a failover starts its own count
        // and a client holding an old number must not read that as "nothing changed".
        var id_buf: [32]u8 = undefined;
        try buffer.print(allocator, "{s} {d}\n", .{
            formatNodeId(&id_buf, node_id),
            directory_epoch.load(.monotonic),
        });
    } else if (eqlAny(verb, &.{ "status", "stat" })) {
        try writeStatus(&buffer);
    } else if (eqlAny(verb, &.{"ping"})) {
        try buffer.print(allocator, "pong\n", .{});
    } else if (eqlAny(verb, &.{ "help", "h", "?" })) {
        try writeHelp(&buffer);
    } else if (eqlAny(verb, &.{ "quit", "exit", "q" })) {
        try buffer.print(allocator, "# bye\n", .{});
        return .{ .text = try buffer.toOwnedSlice(allocator), .close = true };
    } else {
        try buffer.print(allocator, "error: unknown command '{s}', type 'help'\n", .{verb});
    }

    return ownedReply(&buffer);
}

fn writeHelp(buffer: *std.ArrayList(u8)) !void {
    try buffer.print(allocator,
        \\# commands (case-insensitive):
        \\#   list                 registered topics: publisher, subscribers, age, state
        \\#   subs <topic>         who is subscribed to a topic: address, connected, messages
        \\#   sub <topic>          resolve a topic to its publisher URI, plus its unix://
        \\#                        path when the publisher is on this host, and v=2 when
        \\#                        it answers the stream handshake, block=never when it
        \\#                        refuses strict subscribers
        \\#   pub <topic> <uri> [unix://path] [v=2] [block=never]
        \\#                        register or refresh a topic's publisher endpoint
        \\#   rx <name> <uri> [unix://path] [v=2] [key=value...]
        \\#                        register or refresh a receiver and its accept contract
        \\#   rx-find <name>       resolve a receiver: its URI, unix:// path, v=2, contract
        \\#   route in|out <junction> <name>...
        \\#                        a junction uplink noting what it relays or offers
        \\#   routes               names that go through a junction: name, in|out, junction
        \\#   epoch                who holds the directory, and its version
        \\#   port <topic> [skip n] the port that topic should listen on, 0 for 'any'
        \\#   mirror [id epoch]    the directory, or 'unchanged' if you are current
        \\#   unpub <topic>        drop a registration
        \\#   peers                other REGISTRIES federated with this one, not subscribers
        \\#   status               registry uptime, topic count, timings
        \\#   ping                 liveness check
        \\#   help                 this text
        \\#   quit                 close the connection
        \\# aliases: ls, rm, stat, h, ?, q, exit
        \\# subscriber figures come from the publishing nodes, which report them with
        \\# each refresh, so they lag by up to one probe interval; 'subs' says how stale.
        \\# node protocol: report <topic> begin | peer <uri> <connected_us> <msgs> | end
        \\# '#' lines are informational; failures reply "error: <reason>".
        \\# every non-empty reply ends with '# end'.
        \\
    , .{});
}

// Human-readable age. The exact figure matters less than being able to tell at a
// glance which registrations have gone quiet.
pub fn formatAge(buf: []u8, age_us: u64) []const u8 {
    const secs = age_us / 1_000_000;
    if (secs < 10) return std.fmt.bufPrint(buf, "{d}.{d}s", .{ secs, (age_us % 1_000_000) / 100_000 }) catch "?";
    if (secs < 60) return std.fmt.bufPrint(buf, "{d}s", .{secs}) catch "?";
    return std.fmt.bufPrint(buf, "{d}m{d:0>2}s", .{ secs / 60, secs % 60 }) catch "?";
}

pub fn writePadded(buffer: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    try buffer.appendSlice(allocator, text);
    if (width > text.len) try buffer.appendNTimes(allocator, ' ', width - text.len);
}

// Wide enough for the header word and any value formatAge produces ("12m34s").
const age_column_width = "refreshed".len;

const subs_column_width = "subs".len;

// "local", or the first 8 hex characters of a remote origin -- enough to tell origins
// apart in a log without turning the table into a wall of hex.
const origin_column_width = 8;

// One row of the topic table. Header and data rows are both rendered from this, with
// the same widths, so they cannot drift out of alignment.
const TopicRow = struct {
    lead: []const u8, // "# " for the header, "  " for data, so columns line up
    topic: []const u8,
    publisher: []const u8,
    subs: []const u8,
    refreshed: []const u8,
    age: []const u8,
    origin: []const u8,
    state: []const u8,
};

const TopicWidths = struct {
    topic: usize,
    publisher: usize,
};

fn writeTopicRow(buffer: *std.ArrayList(u8), widths: TopicWidths, row: TopicRow) !void {
    try buffer.appendSlice(allocator, row.lead);
    try writePadded(buffer, row.topic, widths.topic);
    try buffer.appendSlice(allocator, "  ");
    try writePadded(buffer, row.publisher, widths.publisher);
    try buffer.appendSlice(allocator, "  ");
    try writePadded(buffer, row.subs, subs_column_width);
    try buffer.appendSlice(allocator, "  ");
    try writePadded(buffer, row.refreshed, age_column_width);
    try buffer.appendSlice(allocator, "  ");
    try writePadded(buffer, row.age, age_column_width);
    try buffer.appendSlice(allocator, "  ");
    try writePadded(buffer, row.origin, origin_column_width);
    try buffer.appendSlice(allocator, "  ");
    try buffer.appendSlice(allocator, row.state);
    try buffer.appendSlice(allocator, "\n");
}

// "tcp://" + a formatted address; ample for IPv6 with a port.
fn formatPublisher(buf: []u8, endpoint: net.IpAddress) []const u8 {
    return std.fmt.bufPrint(buf, "tcp://{f}", .{endpoint}) catch "tcp://?";
}

fn writeTopicList(buffer: *std.ArrayList(u8)) !void {
    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    if (directory.count() == 0) {
        try buffer.print(allocator, "# no topics registered\n", .{});
        return;
    }

    // Size the topic and publisher columns to their content so the table lines up
    // without leaving a gutter wide enough for addresses nobody has.
    var topic_width: usize = "topic".len;
    var publisher_width: usize = "publisher".len;
    var sizing = directory.iterator();
    while (sizing.next()) |entry| {
        var uri_buf: [64]u8 = undefined;
        topic_width = @max(topic_width, entry.key_ptr.len);
        publisher_width = @max(publisher_width, formatPublisher(&uri_buf, entry.value_ptr.endpoint).len);
    }

    const widths: TopicWidths = .{ .topic = topic_width, .publisher = publisher_width };

    // Header carries the '#' prefix; data rows are indented by two to match it.
    try writeTopicRow(buffer, widths, .{
        .lead = "# ",
        .topic = "topic",
        .publisher = "publisher",
        .subs = "subs",
        .refreshed = "refreshed",
        .age = "age",
        .origin = "origin",
        .state = "state",
    });

    // Wall clock, so it can step backwards across an NTP adjustment; saturating
    // subtraction keeps that from wrapping into a bogus 584,000-year age.
    const now_us: u64 = @intCast(nowMicrosFn());
    var stale_count: usize = 0;

    var entries = directory.iterator();
    while (entries.next()) |entry| {
        const refreshed_us = now_us -| entry.value_ptr.last_us;
        const is_stale = refreshed_us > stale_after_us;
        if (is_stale) stale_count += 1;

        var uri_buf: [64]u8 = undefined;
        var refreshed_buf: [16]u8 = undefined;
        var age_buf: [16]u8 = undefined;
        var subs_buf: [16]u8 = undefined;
        var origin_buf: [32]u8 = undefined;

        // "-" rather than "0" when the publisher has never reported: not knowing the
        // count is a different fact from knowing it is zero.
        const subs = if (entry.value_ptr.peers_us == 0)
            "-"
        else
            std.fmt.bufPrint(&subs_buf, "{d}", .{entry.value_ptr.peers.items.len}) catch "?";

        try writeTopicRow(buffer, widths, .{
            .lead = "  ",
            .topic = entry.key_ptr.*,
            .publisher = formatPublisher(&uri_buf, entry.value_ptr.endpoint),
            .subs = subs,
            .refreshed = formatAge(&refreshed_buf, refreshed_us),
            .age = formatAge(&age_buf, now_us -| entry.value_ptr.first_us),
            .origin = if (std.mem.eql(u8, &entry.value_ptr.origin, &node_id))
                "local"
            else
                formatNodeId(&origin_buf, entry.value_ptr.origin)[0..origin_column_width],
            // A conflict outranks the liveness state: the entry is live, but a second
            // origin is claiming the same topic name and losing. Shown only while the
            // clash is current, so the column reports what is happening now rather than
            // what happened once.
            .state = if (entry.value_ptr.conflict_us != 0 and
                now_us -| entry.value_ptr.conflict_us <= conflict_window_us)
                "CONFLICT"
            else if (is_stale) "stale" else "live",
        });
    }

    if (stale_count == 0) {
        try buffer.print(allocator, "# {d} topic(s)\n", .{directory.count()});
    } else {
        try buffer.print(allocator, "# {d} topic(s), {d} not refreshed in {d}ms\n", .{
            directory.count(),
            stale_count,
            stale_after_us / 1000,
        });
    }
}

// Detail for every subscriber of one topic, from the publishing node's last report.
// Every column is left as-of that report rather than advanced to now: the age and the
// message count then belong to the same instant, so msgs/connected is the topic's
// actual delivery rate. The header says how old the snapshot is.
fn writeSubscriberList(buffer: *std.ArrayList(u8), topic: []const u8) !void {
    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    const entry = directory.getPtr(topic) orelse {
        try buffer.print(allocator, "error: topic {s} not found\n", .{topic});
        return;
    };

    if (entry.peers_us == 0) {
        try buffer.print(allocator, "# {s}: publisher has not reported subscribers yet\n", .{topic});
        return;
    }

    const now_us: u64 = @intCast(nowMicrosFn());
    const snapshot_us = now_us -| entry.peers_us;

    var snapshot_buf: [16]u8 = undefined;
    try buffer.print(allocator, "# subscribers of {s}, reported {s} ago\n", .{
        topic,
        formatAge(&snapshot_buf, snapshot_us),
    });

    if (entry.peers.items.len == 0) {
        try buffer.print(allocator, "# no subscribers\n", .{});
        return;
    }

    // Labelled "subscriber", not "peer". Within this one interface "peer" was being used
    // for both a topic's subscriber and a federated registry -- and `peers` means the
    // latter, which made `subs` output read as though it listed the wrong thing. The node
    // protocol's `report ... peer <uri>` token keeps its name: it is a wire format, and
    // both ends of it are in this repository, so the ambiguity there costs nobody.
    var peer_width: usize = "subscriber".len;
    for (entry.peers.items) |peer| {
        var buf: [64]u8 = undefined;
        const text = peerText(&buf, peer.address);
        peer_width = @max(peer_width, text.len);
    }

    try buffer.appendSlice(allocator, "# ");
    try writePadded(buffer, "subscriber", peer_width);
    try buffer.appendSlice(allocator, "  ");
    try writePadded(buffer, "connected", age_column_width);
    try buffer.appendSlice(allocator, "  msgs\n");

    for (entry.peers.items) |peer| {
        var peer_buf: [64]u8 = undefined;
        var connected_buf: [16]u8 = undefined;

        try buffer.appendSlice(allocator, "  ");
        try writePadded(buffer, peerText(&peer_buf, peer.address), peer_width);
        try buffer.appendSlice(allocator, "  ");
        try writePadded(buffer, formatAge(&connected_buf, peer.connected_us), age_column_width);
        try buffer.print(allocator, "  {d}\n", .{peer.messages});
    }

    try buffer.print(allocator, "# {d} subscriber(s)\n", .{entry.peers.items.len});
}

fn writeStatus(buffer: *std.ArrayList(u8)) !void {
    const now_us: u64 = @intCast(nowMicrosFn());

    const topic_count = blk: {
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        break :blk directory.count();
    };

    const since_us = registry_since_us.load(.monotonic);
    var uptime_buf: [16]u8 = undefined;
    const uptime = if (since_us == 0) "?" else formatAge(&uptime_buf, now_us -| since_us);

    try buffer.print(allocator, "uptime {s}\n", .{uptime});
    try buffer.print(allocator, "topic_count {d}\n", .{topic_count});
    var id_buf: [32]u8 = undefined;
    try buffer.print(allocator, "node {s}\n", .{formatNodeId(&id_buf, node_id)});
    try buffer.print(allocator, "advertise {s}\n", .{advertiseText()});
    try buffer.print(allocator, "port {d}\n", .{registry_port});
    // Shown because the commonest way to get this wrong is invisible otherwise: a node
    // holding the registry WITHOUT a range answers every publisher "take what you like",
    // and the host quietly stops being forwardable while every process looks healthy.
    if (publisherPortsConfigured()) {
        try buffer.print(allocator, "publisher-ports {d}-{d}\n",
            .{ publisher_port_low, publisher_port_high });
    } else {
        try buffer.print(allocator, "publisher-ports ephemeral\n", .{});
    }
    try buffer.print(allocator, "probe-interval {d}ms\n", .{registry_probe_interval_ms});
    try buffer.print(allocator, "bind-retry {d}ms\n", .{registry_bind_retry_ms});
    try buffer.print(allocator, "registry-role {s}\n", .{@tagName(registry_role)});
    try buffer.print(allocator, "registry-mirror {s}\n", .{if (registry_mirror) "on" else "off"});
    try buffer.print(allocator, "directory-epoch {d}\n", .{directory_epoch.load(.monotonic)});
    try buffer.print(allocator, "stale-after {d}ms\n", .{stale_after_us / 1000});
    if (federation.enabled()) {
        try buffer.print(allocator, "federation port {d}\n", .{federation.currentPort()});
    } else {
        try buffer.print(allocator, "federation off\n", .{});
    }
}

// Record (or refresh) a topic's publisher endpoint in the discovery directory.
// The topic key arrives in a transient network buffer, so it is heap-owned on
// first insert and left untouched on refresh.
/// Set a receiver entry's contract, after `registerTopic` has made or refreshed it.
/// Under `directory_mutex`.
fn pruneRouteNotes(now_us: u64) void {
    var stale: [64][]const u8 = undefined;
    while (true) {
        var n: usize = 0;
        var it = route_notes.iterator();
        while (it.next()) |kv| {
            if (now_us -| kv.value_ptr.last_us <= route_note_ttl_us) continue;
            stale[n] = kv.key_ptr.*;
            n += 1;
            if (n == stale.len) break;
        }
        for (stale[0..n]) |key| {
            _ = route_notes.remove(key);
            allocator.free(key);
        }
        if (n < stale.len) return;
    }
}

fn setContract(name: []const u8, contract: Contract) void {
    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);
    if (directory.getPtr(name)) |entry| {
        if (entry.kind == .receiver) entry.contract = contract;
    }
}

fn registerTopic(topic: []const u8, endpoint: net.IpAddress, origin: NodeId, kind: EntryKind, local_path: LocalPath, stream: u8, never_blocks: bool) !void {
    const now_us: u64 = @intCast(nowMicrosFn());

    // Notified after the lock is released: waking a connector while holding the directory
    // mutex would have it block on the very lock it needs to serialise what it was woken
    // for.
    var changed = false;
    defer if (changed) markDirectoryChanged();

    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    const gop = try directory.getOrPut(topic);
    if (!gop.found_existing) {
        gop.key_ptr.* = allocator.dupe(u8, topic) catch |err| {
            _ = directory.remove(topic);
            return err;
        };
        gop.value_ptr.* = .{
            .endpoint = endpoint,
            .local_path = local_path,
            .first_us = now_us,
            .last_us = now_us,
            .peers = .empty,
            .peers_us = 0,
            .pending = .empty,
            .origin = origin,
            .version = now_us,
            .learned_us = now_us,
            .conflict_us = 0,
            .local = true,
            .kind = kind,
            .stream = stream,
            .never_blocks = never_blocks,
        };
        changed = true;
        return;
    }

    // Same origin: an ordinary refresh. The endpoint is re-read rather than assumed,
    // since a restarted publisher comes back on a different ephemeral port. Two local
    // publishers of one topic still overwrite each other exactly as before, because they
    // share this node's origin.
    if (std.mem.eql(u8, &gop.value_ptr.origin, &origin)) {
        // A moved endpoint is structural (the publisher restarted on a new port); a
        // version bump on its own is just the refresh heartbeat.
        if (!std.meta.eql(gop.value_ptr.endpoint, endpoint)) changed = true;
        gop.value_ptr.endpoint = endpoint;
        gop.value_ptr.local_path = local_path;
        gop.value_ptr.last_us = now_us;
        gop.value_ptr.version = now_us;
        gop.value_ptr.local = true;
        gop.value_ptr.kind = kind;
        gop.value_ptr.stream = stream;
        gop.value_ptr.never_blocks = never_blocks;
        return;
    }

    // A different origin holds this topic. A LOCAL publisher takes it over regardless of
    // who got there first: this node is authoritative for topics its own publishers
    // serve, and deferring to a remote claim would route local subscribers across the
    // network while a perfectly good local publisher sits idle. First-wins settles
    // clashes *between remote origins*; local always beats remote.
    //
    // Federation made this visible: a peer's entries arrive on connect, which is well
    // before the local publisher's first refresh, so "first" was almost always the remote
    // one and every host ended up preferring someone else's publisher.
    gop.value_ptr.conflict_us = now_us;
    gop.value_ptr.local = true;
    gop.value_ptr.kind = kind;
    gop.value_ptr.stream = stream;
    gop.value_ptr.never_blocks = never_blocks;
    gop.value_ptr.origin = origin;
    gop.value_ptr.endpoint = endpoint;
    gop.value_ptr.local_path = local_path;
    gop.value_ptr.last_us = now_us;
    gop.value_ptr.version = now_us;
    gop.value_ptr.learned_us = now_us;
    changed = true;
}

fn unregisterTopic(topic: []const u8) bool {
    var removed = false;
    defer if (removed) markDirectoryChanged();

    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    if (directory.fetchRemove(topic)) |kv| {
        var entry = kv.value;
        entry.peers.deinit(allocator);
        entry.pending.deinit(allocator);
        allocator.free(kv.key); // owned on insert
        removed = true;
        return true;
    }
    return false;
}

// The three phases of a subscriber report from a publishing node. Each returns false
// if the topic is unknown here — which happens legitimately, when a publisher reports
// to a registry elected after the publisher started and its `pub` hasn't landed yet.
fn beginPeerReport(topic: []const u8) bool {
    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    const entry = directory.getPtr(topic) orelse return false;
    entry.pending.clearRetainingCapacity();
    return true;
}

fn addPeerReport(topic: []const u8, record: PeerRecord) !bool {
    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    const entry = directory.getPtr(topic) orelse return false;
    try entry.pending.append(allocator, record);
    return true;
}

fn commitPeerReport(topic: []const u8) bool {
    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    const entry = directory.getPtr(topic) orelse return false;

    // Swap instead of copying, so the retired snapshot's capacity is reused for the
    // next one rather than being reallocated every probe interval.
    std.mem.swap(std.ArrayList(PeerRecord), &entry.peers, &entry.pending);
    entry.pending.clearRetainingCapacity();
    entry.peers_us = @intCast(nowMicrosFn());
    return true;
}

fn handleRegistryClient(client: Stream) !void {
    defer client.close(io);

    // Untracked before the close above, so this handle is only listed while open.
    if (!trackSocket(client.socket, .stream)) return;
    defer untrackSocket(client.socket);

    var rbuf: [1024]u8 = undefined;
    var reader = client.reader(io, &rbuf);

    // empty writer buffer => writes go straight through
    var writer = client.writer(io, &.{});

    // Informational, so machine clients skip it; a human gets a hint instead of
    // connecting to silence and wondering whether anything is listening.
    // Terminated like any other reply, so a client can use one "read until '# end'" loop
    // from the moment it connects instead of special-casing the greeting.
    try writer.interface.writeAll("# qnnt registry, type 'help' for commands\n");
    try writer.interface.writeAll(response_terminator);

    while (!isShuttingDown()) {
        const chunk = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            // Gone, cleanly (FIN) or not (RST, e.g. a client killed mid-command). Both are
            // ordinary on an interactive port; propagating either printed a worker-thread
            // stack trace and made a normal disconnect look like a fault.
            error.EndOfStream, error.ReadFailed => return,
            error.StreamTooLong => {
                // A line too long for the read buffer. Say so and resynchronize on the
                // next newline rather than dropping an interactive session over it.
                try writer.interface.writeAll("error: line too long\n");
                _ = reader.interface.discardDelimiterInclusive('\n') catch return;
                continue;
            },
        };

        const reply = try clientCommand(chunk);
        defer allocator.free(reply.text);
        try writer.interface.writeAll(reply.text);

        // Terminate every non-empty reply. Without this a client cannot tell where a
        // multi-line reply ends and has to fall back on an idle timeout, which measured
        // 81.6 ms per command against 0.47 ms when the length is known. It is an
        // informational line, so machine clients skip it exactly as they skip the banner
        // (see `takeReply`) and nothing that already works has to change. A blank input
        // line still produces nothing at all, so no reply means no terminator either.
        if (reply.text.len > 0) try writer.interface.writeAll(response_terminator);

        if (reply.close) return;
    }
}

// Read the next line that isn't informational. Machine clients go through this so the
// registry stays free to print banners and headers at humans (see the conventions
// above) without those lines being mistaken for a response.
fn takeReply(reader: *Io.Reader) Io.Reader.DelimiterError![]u8 {
    while (true) {
        const line = try reader.takeDelimiterInclusive('\n');
        if (!std.mem.startsWith(u8, line, comment_prefix)) return line;
    }
}

// Consume the rest of a reply, terminator included.
//
// Not tidiness -- required. Closing a socket that still holds unread received data makes
// the kernel send RST rather than FIN, and the peer's next read then fails with
// ECONNRESET. Leaving the '# end' line unread was enough to make every registration close
// abortively, which showed up as a stack trace from the registry's client handler on a
// node that was doing nothing but running.
//
// The returned slice from `takeReply` points into the reader's buffer, so callers must
// finish with the line before draining.
fn drainReply(reader: *Io.Reader) void {
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch return;
        if (std.mem.startsWith(u8, line, "# end")) return;
    }
}

// Read a reply and discard it, leaving the connection on a reply boundary.
fn discardReply(reader: *Io.Reader) void {
    _ = takeReply(reader) catch return;
    drainReply(reader);
}

// The registry lives on a well-known port. Every node contends for it; whoever binds
// first plays the registry role, the rest stand by. The bind must therefore be mutually
// exclusive, which rules out `IpAddress.listen`'s `reuse_address`: its docstring says it
// sets SO_REUSEADDR *and* SO_REUSEPORT, and SO_REUSEPORT is precisely the option that
// lets two live listeners share a port — it would silently dissolve the election.
//
// But leaving both off has its own cost: a lingering TIME_WAIT socket on the port blocks
// the next bind, and this node's own shutdown creates one whenever it closes an accepted
// registry connection (the server closing first is what puts *its* end in TIME_WAIT).
// One such socket is enough to lock every node out for an MSL — around 15 s here — which
// stalls failover and makes a restarted node unable to take the role it just released.
//
// SO_REUSEADDR alone is exactly the fix: it permits binding over TIME_WAIT while two
// listeners on one address still collide. Since std bundles the two options together,
// the listener is opened by hand in `listenRegistry`.
// ---------------------------------------------------------------- node identity
//
// A node's identity is a random 128-bit id, NOT its address.
//
// That is forced by how nodes are actually deployed: a host may bind 0.0.0.0 and have no
// idea which of its addresses a peer will reach it on, and behind a gateway its public
// address is chosen by the gateway and never visible locally at all. An address-derived
// identity would be unknowable to its owner, and would change whenever the gateway's
// choice changed.
//
// So identity and reachability are separated. The id names the origin of a directory
// entry and is what version comparisons and loop suppression key on. Addresses are
// routing hints, and the rule for them is that the OBSERVER decides: whoever wants to
// dial a publisher uses the address it reached that publisher's host on, paired with the
// port from the entry. A node never has to know its own address for others to reach it.
pub const NodeId = proto.NodeId;

pub var node_id: NodeId = @splat(0);
var node_id_set = false;

fn ensureNodeId() void {
    if (node_id_set) return;
    io.random(&node_id);
    node_id_set = true;
}

pub fn formatNodeId(buf: *[32]u8, id: NodeId) []const u8 {
    return proto.node_id.format(buf, id);
}

/// This node's id, as 32 hex characters. Stable for the process lifetime.
pub fn nodeIdTextFn(buf: *[32]u8) []const u8 {
    return formatNodeId(buf, node_id);
}

// ---------------------------------------------------------------- addressing
//
// Three addresses, previously all hardcoded to loopback:
//
//  * the registry listener stays on loopback, always. It carries the human interface and
//    the destructive commands, and neither belongs on a network.
//  * publishers bind `bind_addr` (what the socket listens on).
//  * publishers advertise `advertise_addr` (what a subscriber is told to dial).
//
// The default is loopback for both, so a purely local deployment behaves exactly as
// before and no port is exposed by accident. Setting an advertise address is the explicit
// opt-in to being reachable, and `bind_addr` then defaults to 0.0.0.0 to match, because
// advertising an address you are not listening on is never useful.
//
// The advertised address is NOT auto-detected. Multi-homed hosts, containers and NAT all
// defeat "pick the first non-loopback interface", and a wrong guess here is a silent
// data-path failure: a remote subscriber dials an address that either refuses or, worse,
// reaches a different publisher holding that port on its own machine.

const loopback_text = "127.0.0.1";
const any_text = "0.0.0.0";

var advertise_buf: [resolve.max_host_text]u8 = undefined; // fits IPv6 text
pub var advertise_len: usize = 0; // 0 => loopback default
var bind_buf: [resolve.max_host_text]u8 = undefined;
var bind_len: usize = 0; // 0 => follow the advertise address

pub fn advertiseText() []const u8 {
    return if (advertise_len == 0) loopback_text else advertise_buf[0..advertise_len];
}

pub fn bindText() []const u8 {
    if (bind_len != 0) return bind_buf[0..bind_len];

    // An explicit advertise address means "be reachable there", so listen widely.
    if (advertise_len != 0) return any_text;

    // Federation on with no advertise address is the NORMAL case, not an omission: the
    // whole point of letting each peer fill in the address it reached us on is that we
    // need not know our own. But that only works if we are actually listening on the
    // interface they arrive over, so this must be 0.0.0.0 rather than loopback.
    //
    // Getting this wrong made federation bind 127.0.0.1 and look fine on one machine
    // while being unreachable from any other.
    if (federation.enabled()) return any_text;

    // Nothing asked to be reachable: stay private and expose no port by accident.
    return loopback_text;
}

// ---------------------------------------------------------------- publisher port range
//
// By default a publisher binds port 0 and takes whatever the OS gives it. That is right for
// a routed network and wrong for one with a firewall in it: nobody can forward a port they
// cannot predict, which is why federation crosses a NAT happily -- one well-known port per
// host -- while the data plane does not.
//
// A range makes the data plane forwardable. `QNNT_PUBLISHER_PORTS=2300-2399` and one rule
// covers every topic on the host.
//
// THE REGISTRY ARBITRATES, not each publisher independently. Several processes on one host
// share the range, and only the registry sees all of them; two publishers picking "the
// first free port" would race, and a publisher picking by hash would collide. So a
// publisher asks and the registry answers -- with a port, with 0 for "no range here, take
// what you like", or with a refusal when the range is full.
//
// The answer is STICKY, and that matters more than it looks. A federated entry is served
// for up to `fed_serve_until_us` after a peer learned it, and each hop restarts that clock,
// so a remote subscriber can hold a dead publisher's address for tens of seconds. The data
// connection carries no topic name -- a subscriber cannot tell it reached the wrong
// publisher -- so handing a recycled port to a DIFFERENT topic would deliver one topic's
// frames under another's name, silently. Stickiness comes from the directory itself: a
// topic's entry holds its port, so a restarting publisher gets its own port back, and a
// stale entry still points where it always meant to.
//
// Allocation is round-robin over the range rather than lowest-free, for the same reason: a
// freed port becomes the LAST to be handed out again instead of the first, so reuse takes a
// full lap of the range instead of happening immediately.
//
// The assignment is advisory. The registry does not hold the socket, so a port it names can
// be taken between the answer and the bind; the publisher says which one failed and asks
// again.

/// 0,0 means unset: publishers bind port 0 and the registry answers "take what you like".
pub var publisher_port_low: u16 = 0;
pub var publisher_port_high: u16 = 0;

/// Where the next round-robin scan starts. Not reset when a port is freed -- that is the
/// point of it.
var publisher_port_cursor: u16 = 0;

pub fn publisherPortsConfigured() bool {
    return publisher_port_low != 0 and publisher_port_high >= publisher_port_low;
}

pub fn setPublisherPortsFn(low: u16, high: u16) bool {
    if (low == 0 and high == 0) {
        publisher_port_low = 0;
        publisher_port_high = 0;
        return true;
    }
    if (low == 0 or high < low) return false;
    publisher_port_low = low;
    publisher_port_high = high;
    if (publisher_port_cursor < low or publisher_port_cursor > high) publisher_port_cursor = low;
    return true;
}

/// "2300-2399" -> the pair. A single port is a range of one.
pub fn parsePublisherPorts(text: []const u8, low: *u16, high: *u16) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    const dash = std.mem.indexOfScalar(u8, trimmed, '-');
    const lo_text = if (dash) |d| trimmed[0..d] else trimmed;
    const hi_text = if (dash) |d| trimmed[d + 1 ..] else trimmed;
    const lo = std.fmt.parseInt(u16, std.mem.trim(u8, lo_text, " \t"), 10) catch return false;
    const hi = std.fmt.parseInt(u16, std.mem.trim(u8, hi_text, " \t"), 10) catch return false;
    if (lo == 0 or hi < lo) return false;
    low.* = lo;
    high.* = hi;
    return true;
}

pub const PortAssignError = error{RangeFull};

/// How many times a publisher will re-ask after losing a race for the port it was given.
/// Each attempt costs one loopback round trip and names the port that failed, so the
/// registry converges quickly; the bound is only here so a host whose range is being eaten
/// by something else fails loudly instead of spinning.
const publisher_port_attempts = 8;

/// Bind the listener a publisher will accept on, taking its port from the registry when a
/// range is configured.
// ---------------------------------------------------------------- local sockets
//
// Same-host traffic goes over a Unix domain socket, everything else over TCP. Measured
// against loopback TCP, a Unix socket cut the round trip 3.6x on macOS (14.8 -> 4.1 us) and
// 1.35x on Linux, and raised bulk throughput 2.4x and 1.5x.
//
// Every publisher and responder listens on both. The TCP endpoint is what the directory
// federates and what remote nodes dial. The Unix path rides alongside it in a `pub` or `rpc`
// registration, is kept only on entries registered through this host's registry -- which
// listens on loopback, so its clients are on this host by construction -- and is handed out
// on an extra line of the `sub` or `rpc-find` reply. Federation never carries it.
//
// A subscriber tries the path first and falls back to TCP on any failure. That covers a node
// run by another user (the directory is 0700), a container that shares the network but not
// /tmp, a publisher that died since registering, and an older node on either end: an old
// subscriber reads the TCP line and drains the rest, and an old publisher registers no path.
// Socket names carry the node's random id, so a path from some other namespace cannot
// resolve to the wrong process -- it fails, and TCP takes over.

/// macOS's sockaddr_un holds 104 bytes with the terminator, Linux's 108. The smaller wins,
/// or a path that binds on Linux would overflow the struct on a Mac.
pub const max_local_path = 103;

/// Longest socket directory accepted, leaving room for "/<16 hex>-<n>.sock" under the limit.
pub const max_socket_dir = 64;

pub const LocalPath = struct {
    buf: [max_local_path]u8 = undefined,
    len: u8 = 0,

    pub fn slice(p: *const LocalPath) []const u8 {
        return p.buf[0..p.len];
    }

    pub fn isSet(p: LocalPath) bool {
        return p.len != 0;
    }

    pub fn from(text: []const u8) ?LocalPath {
        if (text.len == 0 or text.len > max_local_path) return null;
        var p: LocalPath = .{};
        @memcpy(p.buf[0..text.len], text);
        p.len = @intCast(text.len);
        return p;
    }

    /// NUL-terminated, for libc.
    fn z(p: *const LocalPath, out: *[max_local_path + 1]u8) [*:0]const u8 {
        @memcpy(out[0..p.len], p.slice());
        out[p.len] = 0;
        return out[0..p.len :0];
    }
};

/// `unix:///absolute/path` to a path, or null for anything else.
fn parseUnixUri(text: []const u8) ?LocalPath {
    return LocalPath.from(proto.uri.parseUnixPath(text) orelse return null);
}

var local_sockets_enabled = true;
var socket_dir_override: LocalPath = .{};
/// The directory in use, resolved and checked by `prepareSocketDir` when the node starts.
/// Unset means local sockets are off for this run, whatever was asked for.
var socket_dir: LocalPath = .{};
var local_seq = std.atomic.Value(u32).init(0);

/// On by default. Refused once the node runs, like the other pre-start knobs.
pub fn setLocalSocketsFn(enabled: bool) bool {
    if (node_running) return false;
    local_sockets_enabled = enabled;
    return true;
}

pub fn localSocketsFn() bool {
    return local_sockets_enabled;
}

/// Where the sockets go; empty restores the default, /tmp/qnnt-<uid>. Absolute, and short
/// enough to leave room for the socket names under the platform's path limit.
pub fn setSocketDirFn(path: []const u8) bool {
    if (node_running) return false;
    if (path.len == 0) {
        socket_dir_override = .{};
        return true;
    }
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0 or trimmed[0] != '/' or trimmed.len > max_socket_dir) return false;
    socket_dir_override = LocalPath.from(trimmed) orelse return false;
    return true;
}

/// The directory this run uses, or empty when local sockets are off. Set when the node
/// starts, so before that it is empty.
pub fn socketDirFn() []const u8 {
    return socket_dir.slice();
}

/// Owner and mode of `path` itself, not of whatever a symlink there points at. statx on
/// Linux, because it is the stat every architecture has -- riscv32 has no fstatat.
fn lstatOwner(path: [*:0]const u8) ?struct { mode: u32, uid: u32 } {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .mode = st.mode, .uid = st.uid };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    return .{ .mode = @intCast(st.mode), .uid = @intCast(st.uid) };
}

/// Resolve the socket directory and make sure it is ours: created 0700 when missing, and
/// otherwise a real directory -- not a symlink -- owned by this user and writable by nobody
/// else. Anything less and another user could put their own socket where a publisher's
/// should be, so local sockets are turned off for the run, said so, and TCP carries it all.
fn prepareSocketDir() void {
    socket_dir = .{};
    if (!local_sockets_enabled) return;

    var dir = socket_dir_override;
    if (!dir.isSet()) {
        var name: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&name, "/tmp/qnnt-{d}", .{std.c.geteuid()}) catch return;
        dir = LocalPath.from(text) orelse return;
    }

    var zbuf: [max_local_path + 1]u8 = undefined;
    const zpath = dir.z(&zbuf);
    const made = std.posix.errno(std.c.mkdir(zpath, 0o700));
    if (made != .SUCCESS and made != .EXIST) {
        std.debug.print("local sockets off: cannot create {s} ({t}); TCP on this host too\n", .{ dir.slice(), made });
        return;
    }

    const info = lstatOwner(zpath) orelse {
        std.debug.print("local sockets off: cannot inspect {s}; TCP on this host too\n", .{dir.slice()});
        return;
    };
    if (info.mode & 0o170000 != 0o040000 or info.uid != std.c.geteuid()) {
        std.debug.print(
            "local sockets off: {s} is not a directory owned by this user; TCP on this host too\n",
            .{dir.slice()},
        );
        return;
    }
    if (info.mode & 0o022 != 0 and std.c.chmod(zpath, 0o700) != 0) {
        std.debug.print(
            "local sockets off: {s} is writable by others and cannot be fixed; TCP on this host too\n",
            .{dir.slice()},
        );
        return;
    }

    socket_dir = dir;
    sweepStaleSockets();
}

/// Socket files left by nodes that died without unlinking them. Each is probed, and one
/// whose connection is refused has nothing listening and goes. Only names this library makes
/// are looked at, and the directory is this user's alone.
///
/// Refused twice, 100 ms apart, before anything is removed: a node starting at the same
/// moment has bound its path but not yet called listen, and in that gap its socket refuses
/// too. Several nodes coming up together -- at boot, or this repository's tests running in
/// parallel -- would otherwise delete each other's sockets.
fn sweepStaleSockets() void {
    var candidates: [32]LocalPath = undefined;
    var count: usize = 0;
    {
        var dir = Io.Dir.openDirAbsolute(io, socket_dir.slice(), .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (count == candidates.len) break; // the rest wait for the next start
            if (entry.kind != .unix_domain_socket or !std.mem.endsWith(u8, entry.name, ".sock")) continue;
            var buf: [max_local_path]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{s}/{s}", .{ socket_dir.slice(), entry.name }) catch continue;
            const path = LocalPath.from(text) orelse continue;
            if (probeRefused(path)) {
                candidates[count] = path;
                count += 1;
            }
        }
    }
    if (count == 0) return;

    sleepMsFn(100);
    for (candidates[0..count]) |*path| {
        if (!probeRefused(path.*)) continue;
        var zbuf: [max_local_path + 1]u8 = undefined;
        _ = std.c.unlink(path.z(&zbuf));
    }
}

fn probeRefused(path: LocalPath) bool {
    switch (openLocal(path)) {
        .fd => |fd| {
            _ = std.c.close(fd);
            return false;
        },
        .refused => return true,
        .failed => return false,
    }
}

/// Connect to a Unix socket through libc rather than std, for one reason: std reports a
/// refused connection as an unexpected errno, which in a debug build prints a stack trace --
/// and a refused path is ordinary here, the mark of a publisher that died since registering.
fn openLocal(path: LocalPath) union(enum) { fd: std.c.fd_t, refused, failed } {
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return .failed;
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));

    var addr = std.mem.zeroes(std.c.sockaddr.un);
    if (@hasField(std.c.sockaddr.un, "len")) addr.len = @sizeOf(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    @memcpy(addr.path[0..path.len], path.slice());

    while (true) {
        switch (std.posix.errno(std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)))) {
            .SUCCESS => return .{ .fd = fd },
            .INTR => continue,
            .CONNREFUSED => {
                _ = std.c.close(fd);
                return .refused;
            },
            else => {
                _ = std.c.close(fd);
                return .failed;
            },
        }
    }
}

/// macOS gives a Unix socket an 8 KiB buffer, which held bulk throughput to a tenth of what
/// TCP managed on the same host; at 1 MiB it ran at 2.4x TCP instead. Linux clamps the
/// request to its own ceiling, which is already generous.
fn widenBuffers(handle: net.Socket.Handle) void {
    const size: c_int = 1 << 20;
    _ = std.c.setsockopt(handle, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &size, @sizeOf(c_int));
    _ = std.c.setsockopt(handle, std.c.SOL.SOCKET, std.c.SO.RCVBUF, &size, @sizeOf(c_int));
}

fn connectLocal(path: LocalPath) ?net.Stream {
    switch (openLocal(path)) {
        .fd => |fd| {
            widenBuffers(fd);
            return .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } };
        },
        .refused, .failed => return null,
    }
}

fn wakeLocalListener(path: LocalPath) void {
    if (connectLocal(path)) |stream| stream.close(io);
}

/// Wait for a connection on a Unix listener, looking at `token` every 100 ms.
///
/// Connecting to the path, as `breakTopicSockets` does, is the quick way to wake this --
/// but the path can be gone: /tmp cleaned under a running node, or a file someone deleted.
/// Then that connection cannot be made, and without this timeout the accept never returns
/// and the shutdown that joins it never finishes. A test that unlinked the file found that.
fn acceptLocal(token: *TopicToken, server: *net.Server) ?net.Stream {
    while (!token.stopping()) {
        var fds = [_]std.c.pollfd{.{ .fd = server.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
        const ready = std.c.poll(&fds, fds.len, 100);
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            return null;
        }
        if (ready == 0) continue;
        return server.accept(io) catch null;
    }
    return null;
}

/// A Unix listener and the path it is bound to. Closing it unlinks the path, so a topic that
/// stops leaves nothing behind in the directory.
const LocalListener = struct {
    server: net.Server,
    path: LocalPath,

    fn close(l: *LocalListener) void {
        l.server.deinit(io);
        var zbuf: [max_local_path + 1]u8 = undefined;
        _ = std.c.unlink(l.path.z(&zbuf));
    }
};

/// A fresh Unix listener, or null when local sockets are off or this one cannot be had --
/// either way the endpoint is simply TCP only.
fn listenLocal() ?LocalListener {
    if (!socket_dir.isSet()) return null;
    const id = std.fmt.bytesToHex(node_id[0..8].*, .lower);
    var buf: [max_local_path]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s}/{s}-{d}.sock", .{
        socket_dir.slice(), &id, local_seq.fetchAdd(1, .monotonic),
    }) catch return null;
    const path = LocalPath.from(text) orelse return null;
    const address = net.UnixAddress.init(path.slice()) catch return null;
    const server = address.listen(io, .{}) catch |err| {
        std.debug.print("local socket {s} unavailable ({t}); this endpoint is TCP only\n", .{ path.slice(), err });
        return null;
    };
    return .{ .server = server, .path = path };
}

/// Where to reach a topic or a procedure: always over TCP, and over a Unix socket too when
/// it is on this host.
const Resolved = struct {
    endpoint: net.IpAddress,
    local: LocalPath = .{},
    /// The data-stream version the registry advertised: 2 means say `hello`.
    stream: u8 = 1,
};

const Dialed = struct { stream: net.Stream, local: bool };

/// The Unix socket when there is one and it answers, TCP otherwise.
fn dial(r: *const Resolved) !Dialed {
    if (r.local.isSet()) {
        if (connectLocal(r.local)) |stream| return .{ .stream = stream, .local = true };
    }
    return .{ .stream = try r.endpoint.connect(io, .{ .mode = .stream }), .local = false };
}

/// What a connection went to, for the "subscribed to" line.
fn describeDialed(buf: []u8, r: *const Resolved, local: bool) []const u8 {
    if (local) return std.fmt.bufPrint(buf, "unix://{s}", .{r.local.slice()}) catch "unix";
    return std.fmt.bufPrint(buf, "tcp://{f}", .{r.endpoint}) catch "tcp";
}

/// The peer as events name it: the publisher's address over TCP, as it always was, and
/// "unix" over a Unix socket, which has none.
fn dialedPeer(buf: []u8, r: *const Resolved, local: bool) []const u8 {
    if (local) return "unix";
    return std.fmt.bufPrint(buf, "{f}", .{r.endpoint}) catch "?";
}

/// A subscriber as `subs` shows it. Port 0 is how a publisher reports a Unix subscriber --
/// no TCP peer ever has it -- so it is shown as what it is.
fn peerText(buf: []u8, address: net.IpAddress) []const u8 {
    if (address.getPort() == 0) return "unix";
    return std.fmt.bufPrint(buf, "{f}", .{address}) catch "?";
}

fn listenForPublisher(topic: []const u8) !net.Server {
    if (!publisherPortsConfigured()) {
        const addr: net.IpAddress = try .parse(bindText(), 0);
        return addr.listen(io, .{ .reuse_address = false });
    }

    // Two different retries, deliberately not one counter. Waiting for a registry is
    // unbounded, exactly as `registerLoop` waits -- a node whose registry is mid-election
    // should come up when it finishes, not give up. Losing a race for a named port is
    // bounded, because something else on the host is eating the range and spinning on that
    // would hide it.
    var avoid: u16 = 0;
    var lost_races: usize = 0;
    var announced_wait = false;

    while (!isShuttingDown()) {
        const port = requestPublisherPort(topic, avoid) orelse {
            // No registry answered. Retrying rather than falling back to port 0: a range is
            // configured, so an ephemeral port would be a publisher that works perfectly on
            // this host and is unreachable from the network the range exists for.
            if (!announced_wait) {
                announced_wait = true;
                std.debug.print(
                    "publisher {s}: waiting for a registry to assign a port from {d}-{d}\n",
                    .{ topic, publisher_port_low, publisher_port_high },
                );
            }
            if (!sleepMsInterruptible(registry_probe_interval_ms)) return error.ShuttingDown;
            continue;
        };

        if (port == 0) {
            // The registry has no range, though we do. It is holding the role without the
            // configuration, which the mirror covers when the role MOVES to it -- but not
            // when such a node wins the election in the first place, having had nothing to
            // mirror from.
            std.debug.print(
                "publisher {s}: this node wants ports {d}-{d} but the registry assigns none. " ++
                    "Set QNNT_PUBLISHER_PORTS on every node on this host, including tools.\n",
                .{ topic, publisher_port_low, publisher_port_high },
            );
            return error.NoPortAssigned;
        }

        const addr: net.IpAddress = try .parse(bindText(), port);
        return addr.listen(io, .{ .reuse_address = false }) catch |err| {
            // The registry names a port; it does not hold the socket. Anything on the host
            // can take it in between, so say which one failed and ask for another.
            lost_races += 1;
            if (lost_races >= publisher_port_attempts) {
                std.debug.print(
                    "publisher {s}: could not bind any port in {d}-{d} after {d} attempts " ++
                        "({t}) -- something outside qnnt is using the range\n",
                    .{ topic, publisher_port_low, publisher_port_high, lost_races, err },
                );
                return err;
            }
            avoid = port;
            continue;
        };
    }
    return error.ShuttingDown;
}

/// Ask the registry for this topic's port. Null when no registry answered, which is
/// different from an answer of 0.
fn requestPublisherPort(topic: []const u8, avoid: u16) ?u16 {
    var cmd_buf: [256]u8 = undefined;
    const command = if (avoid == 0)
        std.fmt.bufPrint(&cmd_buf, "port {s}", .{topic}) catch return null
    else
        std.fmt.bufPrint(&cmd_buf, "port {s} skip {d}", .{ topic, avoid }) catch return null;

    var reply_buf: [512]u8 = undefined;
    const reply = registryCommand(command, &reply_buf) catch return null;

    var lines = std.mem.splitScalar(u8, reply, '\n');
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0 or std.mem.startsWith(u8, text, comment_prefix)) continue;
        // An error reply is not a port. Reported by the caller, which knows the topic.
        return std.fmt.parseInt(u16, text, 10) catch null;
    }
    return null;
}

/// The port `topic` should listen on: its own if the directory already holds one, otherwise
/// the next free port in the range. 0 when no range is configured, which means "port 0".
///
/// `avoid` is a port the asker has just failed to bind, so it is never handed back.
fn assignPublisherPort(topic: []const u8, avoid: u16) PortAssignError!u16 {
    if (!publisherPortsConfigured()) return 0;

    directory_mutex.lockUncancelable(io);
    defer directory_mutex.unlock(io);

    const low = publisher_port_low;
    const high = publisher_port_high;

    // Sticky: this topic's own port, if it still holds one in range. Checked before the
    // scan so a restarting publisher always reclaims what a stale entry still advertises.
    if (directory.get(topic)) |entry| {
        const held = entry.endpoint.getPort();
        if (entry.local and held >= low and held <= high and held != avoid) return held;
    }

    // Only entries registered HERE hold a port on this machine. A peer's entry may well
    // carry a port inside our range -- if that host has the same range configured -- and
    // treating it as taken would exhaust the range with ports that are not ours.
    const span: usize = @as(usize, high - low) + 1;
    var i: usize = 0;
    while (i < span) : (i += 1) {
        const offset = (@as(usize, publisher_port_cursor - low) + i) % span;
        const port: u16 = low + @as(u16, @intCast(offset));
        if (port == avoid) continue;

        var taken = false;
        var it = directory.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (!entry.local) continue;
            if (entry.endpoint.getPort() != port) continue;
            // Its own reservation is not a reason to refuse it.
            if (std.mem.eql(u8, kv.key_ptr.*, topic)) continue;
            taken = true;
            break;
        }
        if (taken) continue;

        publisher_port_cursor = if (port == high) low else port + 1;
        return port;
    }
    return PortAssignError.RangeFull;
}

/// The address remote subscribers are told to dial, with `port` filled in. Set it before
/// `run()` to make this node reachable off-host.
pub fn setAdvertiseAddressFn(text: []const u8) bool {
    if (node_running) return false;
    // Resolved now, and stored as the numeric result rather than as written. Two reasons:
    // a bad address fails at configuration time instead of at first publish, and what goes
    // out as a publisher endpoint must be something every subscriber can parse as a
    // literal -- a hostname only this host can resolve would be useless to them.
    const addr = resolve.resolve(text, 0) catch return false;
    var numeric_buf: [resolve.max_host_text]u8 = undefined;
    const numeric = resolve.hostText(addr, &numeric_buf);
    if (numeric.len == 0 or numeric.len > advertise_buf.len) return false;
    @memcpy(advertise_buf[0..numeric.len], numeric);
    advertise_len = numeric.len;
    return true;
}

/// The address publisher sockets bind. Defaults to following the advertise address.
pub fn setBindAddressFn(text: []const u8) bool {
    if (node_running) return false;
    // Resolved and stored numerically, as above. A bind address is also deliberately
    // resolved only once: it decides which local interface sockets attach to, and having
    // that drift underneath a running node because a name started answering differently
    // would be a surprise, not a feature.
    const addr = resolve.resolve(text, 0) catch return false;
    var numeric_buf: [resolve.max_host_text]u8 = undefined;
    const numeric = resolve.hostText(addr, &numeric_buf);
    if (numeric.len == 0 or numeric.len > bind_buf.len) return false;
    @memcpy(bind_buf[0..numeric.len], numeric);
    bind_len = numeric.len;
    return true;
}

pub fn advertiseAddressFn() []const u8 {
    return advertiseText();
}

pub const default_registry_port = 2222;

// Latched once per `nodeRun` and fixed for that node's lifetime: the registry thread, the
// publishers' registration loops and every subscriber's resolver all hold it, so moving it
// under them would be incoherent.
//
// No environment lookup here. Zig 0.16 gives a library no ambient access to the
// environment — `Environ` has to be handed down from `main` — and that is the right shape
// anyway: the library takes a port, and the caller decides whether it came from a flag, an
// env var or a constant.
var registry_port: u16 = default_registry_port;
pub var node_running = false;
/// How many times the node has been started, so a handle that outlives a run can tell.
var node_runs: u64 = 0;

/// Set the port the next `run()` will use. Returns false while a node is running, since
/// the value is already in use by its workers; stop the node first.
///
/// Distinct ports give fully independent registries in one machine, which is what makes it
/// possible to run tests and examples side by side instead of having them fight over one
/// well-known port.
/// Whether this node will ever hold the registry.
///
/// `client` is for a node that must not be elected -- a sensor board, a container with a
/// tight memory budget, anything where holding the directory for the whole host is not a
/// job it should be given. It still publishes and subscribes normally; it simply never
/// contends for the port, and never mirrors, because a warm copy exists only to make a
/// takeover fast and a client will never take over.
pub const RegistryRole = enum { candidate, client };

var registry_role: RegistryRole = .candidate;

/// Whether a candidate keeps a warm copy of the directory. Separable from the role because
/// the two costs are different: being a candidate is free until the holder dies, while
/// mirroring is a round trip every probe interval and a copy of the directory in memory.
/// Turning it off leaves a node able to take over, but cold -- which is what it was before
/// mirroring existed.
var registry_mirror: bool = true;

pub fn setRegistryRoleFn(role: RegistryRole) bool {
    if (node_running) return false;
    registry_role = role;
    return true;
}

pub fn setRegistryMirrorFn(on: bool) bool {
    if (node_running) return false;
    registry_mirror = on;
    return true;
}

pub fn registryRoleFn() RegistryRole {
    return registry_role;
}

pub fn setRegistryPortFn(port: u16) bool {
    if (node_running) return false;
    registry_port = port;
    return true;
}

/// The port in effect — the one a running node is using, or the one the next `run()` will.
pub fn currentRegistryPort() u16 {
    return registry_port;
}

// How often publishers refresh their registration and subscribers re-poll for a topic
// URI. Also the unit `stale_after_us` is expressed in, so changing it changes when an
// entry is considered stale.
pub const registry_probe_interval_ms = 2000;

// How often a standby re-contends for the registry port. Deliberately NOT
// `registry_probe_interval_ms`, though it was until measurement separated them.
//
// The two answer different questions and cost different amounts. A refresh is a round trip
// to the registry, so doing it eight times a second across every publisher on a host would
// be real traffic. Re-contending is a socket, a bind that fails with EADDRINUSE, and a
// close -- three syscalls against a port nobody is listening on, costing nothing on the
// wire.
//
// They were one constant, and that made the standby wait up to two seconds to notice a
// dead holder. Recovery from the holder's death has two phases: taking the role, then the
// directory refilling as publishers re-register. Measured over eight runs
// (examples/registry/failover.py), taking the role was 2.0-4.0s and the refill only
// 0-2.2s -- so the larger half of the outage was a standby sleeping, which is the half
// that costs nothing to fix.
pub const registry_bind_retry_ms = 250;

// Open the registry listener with SO_REUSEADDR but NOT SO_REUSEPORT; see the note on
// `registry_port` for why std's one-flag-for-both is unusable here. Everything after
// this is ordinary `net.Server`: accept, shutdown and deinit only use the handle.
fn listenRegistry(addr: net.IpAddress) !net.Server {
    return listenExclusiveOn(addr);
}

// SO_REUSEADDR but NOT SO_REUSEPORT: binding over a lingering TIME_WAIT must work, while
// two live listeners on one address must still collide, since that collision IS the
// election. std's `reuse_address` sets both, so the socket is opened by hand.
pub fn listenExclusiveOn(addr: net.IpAddress) !net.Server {
    const posix = std.posix;

    const family = Io.Threaded.posixAddressFamily(&addr);
    // Only Linux accepts SOCK_CLOEXEC inside socket(); the constant exists on macOS but
    // the call rejects it with EPROTONOSUPPORT, so `@hasDecl` is the wrong test. Where it
    // is unavailable the listener is inheritable across exec — worth knowing before this
    // library is used from a process that forks and execs.
    const cloexec: u32 = if (@import("builtin").os.tag == .linux) posix.SOCK.CLOEXEC else 0;
    const flags: u32 = posix.SOCK.STREAM | cloexec;

    const fd_rc = posix.system.socket(family, flags, 0);
    if (posix.errno(fd_rc) != .SUCCESS) return error.SocketOpenFailed;
    const fd: posix.socket_t = @intCast(fd_rc);
    errdefer _ = posix.system.close(fd);

    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));

    var storage: Io.Threaded.PosixAddress = undefined;
    const addr_len = Io.Threaded.addressToPosix(&addr, &storage);

    switch (posix.errno(posix.system.bind(fd, &storage.any, addr_len))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse, // another node holds the role
        else => return error.BindFailed,
    }
    switch (posix.errno(posix.system.listen(fd, registry_backlog))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => return error.ListenFailed,
    }

    return .{
        .socket = .{ .handle = fd, .address = addr },
        .options = if (net.Server.AcceptOptions != void) .{ .mode = .stream, .protocol = .tcp },
    };
}

const registry_backlog = 128;

// The standby's copy of the directory is pulled into this. File scope rather than a local
// because it is large and only the registry thread ever touches it -- a 64 KiB frame on a
// worker's stack is not worth the risk for a buffer with exactly one user.
//
// It bounds how big a directory a standby can mirror: `registryCommand` stops copying when
// the next line would not fit, so beyond roughly 600 entries a standby's copy is a prefix
// rather than the whole thing. That degrades the warm copy, it does not corrupt it -- the
// missing topics simply re-register within a probe interval, which is the behaviour a
// standby had for everything before it mirrored anything.
var mirror_buf: [64 * 1024]u8 = undefined;

/// What a standby remembers between pulls, so it can ask "anything new?" instead of
/// "send me everything".
const MirrorState = struct {
    holder: [32]u8 = @splat(0),
    holder_len: usize = 0,
    epoch: u64 = 0,
    /// When the whole directory was last taken. See `pullMirror` for why this matters even
    /// when nothing has changed.
    last_full_us: i64 = 0,

    fn holderText(m: *const MirrorState) []const u8 {
        return m.holder[0..m.holder_len];
    }
};

/// Pull the directory from whoever currently holds the registry and merge it.
///
/// This is what makes a takeover warm. Without it a new holder starts empty and every
/// topic is unresolvable until its publisher's next refresh -- measured at about two
/// seconds, and the dominant term in the outage once the bind retry was shortened.
///
/// Pulled rather than pushed, deliberately. A standby already wakes to re-contend for the
/// port, so it can fetch in the same cycle: no registration with the holder, no fan-out, no
/// tracking of which standbys are alive, and no failure mode where a slow standby stalls
/// the holder's publish path. A missed pull corrects itself on the next one. The cost is
/// that the copy is up to one pull interval stale, which is hidden by the fact that a
/// standby's copy only ever matters at the moment it takes the role.
fn pullMirror(state: *MirrorState) void {
    const now_us = nowMicrosFn();

    // A full pull every so often even when nothing has changed, because merging is what
    // refreshes a mirrored entry's lease. `entryIsServable` stops serving an entry this
    // node has not heard about for `fed_serve_until_us`, so a standby that only ever heard
    // "unchanged" would watch its warm copy quietly go cold and then, on takeover, refuse
    // to serve topics that were alive the whole time. Half the lease is the interval.
    const lease_refresh_us: i64 = @intCast(federation.serve_until_us / 2);
    const force_full = state.holder_len == 0 or
        (now_us -| state.last_full_us) >= lease_refresh_us;

    var cmd_buf: [96]u8 = undefined;
    const command = if (force_full)
        "mirror"
    else
        std.fmt.bufPrint(&cmd_buf, "mirror {s} {d}", .{ state.holderText(), state.epoch }) catch
            "mirror";

    const text = registryCommand(command, &mirror_buf) catch return;

    // "You are current": nothing to merge, and nothing to pay for it beyond the round trip.
    if (std.mem.indexOf(u8, text, "mirror-unchanged") != null) return;

    // Otherwise the reply opens with the holder's identity and epoch, and the rest is the
    // directory. Record them so the next poll can be the cheap one.
    if (std.mem.indexOf(u8, text, "mirror-state ")) |at| {
        var it = std.mem.tokenizeAny(u8, text[at..], " \t\r\n");
        _ = it.next(); // mirror-state
        if (it.next()) |id_text| {
            if (id_text.len <= state.holder.len) {
                @memcpy(state.holder[0..id_text.len], id_text);
                state.holder_len = id_text.len;
            }
        }
        if (it.next()) |epoch_text| {
            state.epoch = std.fmt.parseInt(u64, epoch_text, 10) catch state.epoch;
        }
    }
    state.last_full_us = now_us;

    // Loopback is the address a local publisher that named none is reachable at, which is
    // exactly what an empty host field in a `fed-entry` line asks the receiver to decide.
    _ = federation.applyMirrorEntries(text, "127.0.0.1");
}

fn registryRun() void {
    // Whether the "standing by" notice has been printed for the current contention.
    // Printing every probe would be noise; printing nothing at all is worse — a node
    // silently failing to bind is indistinguishable from one that simply is not the
    // registry, which hid an AddressInUse loop for a long time.
    // A node that will never be elected has nothing to do here. It still publishes and
    // subscribes; it simply never contends, and never mirrors, because a warm copy is only
    // ever read at a takeover this node has opted out of.
    if (registry_role == .client) {
        std.debug.print(
            "registry role declined: this node is a client, it will not be elected\n",
            .{},
        );
        return;
    }

    var announced_standby = false;
    // Last time this node pulled the holder's directory. Zero so the first standby cycle
    // mirrors immediately rather than waiting out an interval.
    var last_mirror_us: i64 = 0;
    var mirror_state: MirrorState = .{};

    while (!isShuttingDown()) {
        const addr: net.IpAddress = net.IpAddress.parse("127.0.0.1", registry_port) catch |err| {
            std.debug.print("registry address parse failed: {}\n", .{err});
            return;
        };

        var server = listenRegistry(addr) catch |err| {
            // Another node already holds the registry role; stand by and re-probe.
            if (!announced_standby) {
                std.debug.print("registry standing by (port {d}: {})\n", .{ registry_port, err });
                announced_standby = true;
            }

            // Keep a warm copy, but not on every bind retry: re-contending is three
            // syscalls against a port nobody answers, while this is a round trip to the
            // holder. Binding stays fast so a dead holder is noticed quickly; mirroring
            // runs at the slower refresh cadence, which is all the freshness a copy needs
            // when it is only read at the moment of takeover.
            const now_us = nowMicrosFn();
            if (registry_mirror and
                now_us -| last_mirror_us >= registry_probe_interval_ms * 1000)
            {
                last_mirror_us = now_us;
                pullMirror(&mirror_state);
            }

            if (!sleepMsInterruptible(registry_bind_retry_ms)) return;
            continue;
        };
        defer server.deinit(io); // released before we re-contend for the role

        // Tracked so a shutdown can break the accept below. Untracked before the
        // deinit above, so the handle is never stale while it is listed.
        if (!trackSocket(server.socket, .listener)) return;
        defer untrackSocket(server.socket);

        announced_standby = false;
        registry_since_us.store(@intCast(nowMicrosFn()), .monotonic);
        std.debug.print("registry role acquired, listening on port {}\n", .{addr.getPort()});

        // Serve until the listener fails, then fall through to release the port
        // and re-enter contention.
        while (true) {
            const client = server.accept(io) catch |err| {
                // A shutdown breaking our own listener is not a failure worth
                // reporting; anything else means the role is being lost.
                if (isShuttingDown()) return;
                std.debug.print("registry accept failed ({}); releasing role\n", .{err});
                break;
            };

            if (isShuttingDown()) {
                client.close(io);
                return;
            }

            if (!spawnHandler(handleRegistryClient, .{client})) {
                client.close(io);
                // spawnWorker also refuses once a shutdown is under way, and by then the
                // listener has already been woken, so going back to accept would block
                // for good.
                if (isShuttingDown()) return;
                std.debug.print("error spawning registry client handler\n", .{});
            }
        }
    }
}

pub fn publishAll(topic: []const u8, data: []const u8) !void {
    // Checked here, at the producer, because the alternative is discovering it at every
    // consumer: a subscriber that meets an oversized frame breaks its read loop and
    // reconnects into the same frame forever, while this end sees nothing wrong at all.
    // Failing the publish puts the error where the size was decided.
    if (data.len > maxFrameBytes()) {
        std.debug.print(
            "publish to {s}: {d} bytes exceeds the {d} byte frame limit -- subscribers " ++
                "would refuse it and reconnect in a loop. Publish less per message, or " ++
                "raise QNNT_MAX_FRAME_BYTES on every node on the topic.\n",
            .{ topic, data.len, maxFrameBytes() },
        );
        return error.FrameTooLarge;
    }
    return deliver(topic, data, 1);
}

/// A function handed every message this process publishes on one topic, before any
/// subscriber gets it: how a junction uplink offers this node's own topics without
/// subscribing to them over a socket, and so without having to know their framing.
/// Internal; one per topic.
pub const PublishTap = struct {
    call: *const fn (ctx: ?*anyopaque, data: []const u8) void,
    ctx: ?*anyopaque,
};
var publish_taps: std.StringHashMap(PublishTap) = .init(allocator);
var publish_taps_mutex: Io.Mutex = .init;
/// Checked on every publish, so a process with no tap pays one load for the feature.
var publish_taps_count = std.atomic.Value(u32).init(0);

/// Set or (null) clear the tap on `topic`. A clear returns once no call to it is running.
pub fn setPublishTap(topic: []const u8, tap: ?PublishTap) void {
    publish_taps_mutex.lockUncancelable(io);
    defer publish_taps_mutex.unlock(io);
    if (tap) |t| {
        if (publish_taps.getPtr(topic)) |existing| {
            existing.* = t;
            return;
        }
        const key = allocator.dupe(u8, topic) catch return;
        publish_taps.put(key, t) catch return allocator.free(key);
        _ = publish_taps_count.fetchAdd(1, .monotonic);
    } else if (publish_taps.fetchRemove(topic)) |kv| {
        allocator.free(kv.key);
        _ = publish_taps_count.fetchSub(1, .monotonic);
    }
}

fn callPublishTap(topic: []const u8, data: []const u8) void {
    publish_taps_mutex.lockUncancelable(io);
    defer publish_taps_mutex.unlock(io);
    if (publish_taps.get(topic)) |t| t.call(t.ctx, data);
}

/// Write `data` -- `count` whole messages, back to back -- to every subscriber of `topic`.
/// One write per subscriber however many messages it holds, which is what coalescing buys:
/// a stream is self-delimiting (lines, or TOLD frames carrying their own length), so the
/// subscriber splits it exactly as if each had arrived alone.
fn deliver(topic: []const u8, data: []const u8, count: u64) !void {
    if (publish_taps_count.load(.monotonic) != 0) callPublishTap(topic, data);
    // Peers whose write failed, reported after the lock is released.
    var lost: Lost = .{};
    var remaining: usize = 0;
    var wake_sender = false;

    {
        // Held across the socket writes: on localhost this is cheap, and it keeps
        // the subscriber list stable while the accept loop may be appending to it.
        // Scoped to this block rather than the function, so the events below are emitted
        // with no lock held -- a handler may call back into the library.
        subscribers_mutex.lockUncancelable(io);
        defer subscribers_mutex.unlock(io);

        if (subscribers.getPtr(topic)) |list_ptr| {
            // One header for every framed subscriber: the numbers are the topic's, and the
            // batch is one item -- `count` messages, `data.len` bytes -- so still one write.
            const seq_ptr = topic_seq.getPtr(topic);
            const header = proto.stream.Header.encode(.{
                .len = std.math.cast(u32, data.len) orelse return error.FrameTooLarge,
                .count = std.math.cast(u16, count) orelse return error.FrameTooLarge,
                .seq = if (seq_ptr) |p| p.* else 0,
            });
            const seq: u64 = if (seq_ptr) |p| p.* else 0;
            if (seq_ptr) |p| p.* += count;

            // Who reads this message from the ring is settled before anyone is written to:
            // a move to or from the ring goes in each reader's stream ahead of it.
            const rt = ringPrepare(topic, list_ptr, data.len, seq, &lost);

            // Iterate backward so a failed-write swapRemove only ever touches
            // indices we've already visited.
            var idx = list_ptr.items.len;
            while (idx > 0) {
                idx -= 1;
                const node = &list_ptr.items[idx];
                if (node.ring_slot != null) continue; // reads it from the ring, below
                const head: []const u8 = if (node.framed) &header else &.{};
                const written: anyerror!void = if (node.keep > 0) blk: {
                    // Never blocks: sent now if the socket takes it, else held (the newest
                    // `keep` writes) for the sender thread. Woken only for a new backlog: one
                    // it already has, it is already polling for, and a wake per message cost
                    // a pipe write and a lock contest each.
                    const had = hasBacklog(node);
                    const backlog = lossyPush(node, head, data, count) catch |err| break :blk err;
                    if (backlog and !had) wake_sender = true;
                    break :blk {};
                } else blk: {
                    var writer = node.client.writer(io, &.{});
                    // Header and data in one vectored write, never two: a write is a wake-up
                    // of the reader, and coalescing exists to have fewer of them.
                    var vec = [_][]const u8{ head, data };
                    writer.interface.writeVecAll(&vec) catch |err| break :blk err;
                    node.messages += count; // messages, not writes
                };
                written catch |err| {
                    dropSubscriber(topic, list_ptr, idx, @errorName(err), &lost);
                    continue;
                };
            }
            if (rt) |t| {
                ringPublish(t, topic, list_ptr, seq, count, data, &lost);
                t.retireDrained();
            }
            remaining = list_ptr.items.len;
            if (wake_sender) if (lossy_hubs.get(topic)) |hub| hub.poke();
        } else {
            std.debug.print("topic {s} not found\n", .{topic});
        }
    }

    lost.emit(topic, remaining);
}

/// Subscribers dropped while the lock was held, reported once it is released: an event
/// handler may call back into the library.
const Lost = struct {
    // Enough for a sweep that finds a backlog of departures at once, the first after an
    // upgrade from a build that never looked; beyond it, they are still dropped and printed.
    names: [64][64]u8 = undefined,
    lens: [64]usize = @splat(0),
    len: usize = 0,

    fn add(l: *Lost, address: net.IpAddress) void {
        if (l.len == l.names.len) return;
        const text = std.fmt.bufPrint(&l.names[l.len], "{f}", .{address}) catch "?";
        l.lens[l.len] = text.len;
        l.len += 1;
    }

    fn emit(l: *Lost, topic: []const u8, remaining: usize) void {
        for (l.names[0..l.len], l.lens[0..l.len]) |*buf, len| {
            emitEvent(.subscriber_disconnected, topic, buf[0..len], remaining);
        }
    }
};

/// Drop the subscriber at `idx`: say why, give back its ring slots, close it. Under
/// `subscribers_mutex`; the caller iterates backward, so the swap moves only one it has
/// already visited.
fn dropSubscriber(topic: []const u8, list: *std.ArrayList(QnntNode), idx: usize, why: []const u8, lost: *Lost) void {
    const node = &list.items[idx];
    // Named, and named as what it is. "error writing: error.WriteFailed" told the reader
    // nothing and looked like a fault; a subscriber going away is the ordinary case, and
    // the useful facts are which topic and which peer.
    std.debug.print("subscriber {f} left {s} ({s})\n", .{ node.address, topic, why });
    lost.add(node.address);
    if (ring_topics.get(topic)) |rt| rt.forget(node.id);
    // Close before dropping it: swapRemove alone leaked the descriptor.
    releaseNode(node);
    _ = list.swapRemove(idx);
}

/// Whether a subscriber whose socket polled `revents` has gone. A subscriber sends nothing
/// after its handshake but a ring reader's wake-ups, which mean nothing once read, so what
/// is readable is read and dropped, and a read of 0 is the peer gone. Its next look sees
/// what this one left: a peer that sent a wake-up and then closed is found on the next.
fn subscriberGone(fd: std.c.fd_t, revents: @FieldType(std.c.pollfd, "revents")) bool {
    if (revents & (std.c.POLL.ERR | std.c.POLL.NVAL) != 0) return true;
    if (revents & (std.c.POLL.IN | std.c.POLL.HUP) == 0) return false;
    var buf: [64]u8 = undefined;
    const rc = std.c.recv(fd, &buf, buf.len, std.c.MSG.DONTWAIT);
    if (rc == 0) return true;
    if (rc > 0) return false;
    const e = std.posix.errno(rc);
    return e != .INTR and e != .AGAIN;
}

/// Drop the subscribers of `topic` that have hung up. Under `subscribers_mutex`.
///
/// Without this a publisher learned of a departure only when a write to it failed, so a
/// topic published rarely kept every departed subscriber's socket, one per reconnect,
/// until accept ran out of descriptors. Called when a subscriber arrives, which is when
/// churn happens, and from the publisher's refresh loop for when nobody arrives.
fn reapDeparted(topic: []const u8, list: *std.ArrayList(QnntNode), lost: *Lost) void {
    const batch = 64;
    var hi = list.items.len;
    // From the back, a batch at a time: a drop swaps the last subscriber into its place,
    // and every one after it has already been looked at.
    while (hi > 0) {
        const lo = hi -| batch;
        var fds: [batch]std.c.pollfd = undefined;
        for (list.items[lo..hi], fds[0 .. hi - lo]) |node, *f| {
            f.* = .{ .fd = node.client.socket.handle, .events = std.c.POLL.IN, .revents = 0 };
        }
        const ready = std.c.poll(&fds, @intCast(hi - lo), 0);
        if (ready > 0) {
            var k = hi - lo;
            while (k > 0) {
                k -= 1;
                if (fds[k].revents != 0 and subscriberGone(fds[k].fd, fds[k].revents)) {
                    dropSubscriber(topic, list, lo + k, "closed", lost);
                }
            }
        }
        hi = lo;
    }
}

/// `reapDeparted` for a publisher's refresh loop: takes the lock, and reports after it.
fn sweepDeparted(topic: []const u8) void {
    var lost: Lost = .{};
    var remaining: usize = 0;
    {
        subscribers_mutex.lockUncancelable(io);
        defer subscribers_mutex.unlock(io);
        const list = subscribers.getPtr(topic) orelse return;
        reapDeparted(topic, list, &lost);
        remaining = list.items.len;
    }
    lost.emit(topic, remaining);
}

// -- the ring, publisher's side -------------------------------------------------------------
//
// One per topic, while its messages are large. The handover follows the proposal: sockets
// first; at the first message of at least the threshold, a ring sized 8x the largest
// message (4 MiB at least, `ring_max_bytes` at most), offered to every ring-capable
// subscriber with a `to_ring` item that carries its descriptor; then that message, into
// the ring. A message over half the ring hands back and moves to a bigger one. After
// `ring_quiet_ms` with nothing above a quarter of the threshold, a `to_socket` record hands
// back for good and the memory is returned once every reader has passed it. The publisher
// does not wait for that: what it writes to the sockets meanwhile waits in their buffers.
//
// Everything here runs under `subscribers_mutex`, inside `deliver` or `addSubscriber`.

const RingTopic = struct {
    current: ?ring.Writer = null,
    /// Rings handed back from, kept until every reader has read to their end.
    retired: std.ArrayList(ring.Writer) = .empty,
    largest: usize = 0,
    last_large_us: u64 = 0,
    /// A notice about rings on this topic has been printed; once is enough.
    noticed: bool = false,
    upgrades: u64 = 0,
    handbacks: u64 = 0,

    fn destroy(rt: *RingTopic) void {
        if (rt.current) |*w| w.destroy();
        for (rt.retired.items) |*w| w.destroy();
        rt.retired.deinit(allocator);
        allocator.destroy(rt);
    }

    /// A subscriber is gone: stop holding any ring for it.
    fn forget(rt: *RingTopic, id: u64) void {
        if (rt.current) |*w| _ = w.free(id);
        for (rt.retired.items) |*w| _ = w.free(id);
    }

    fn retireDrained(rt: *RingTopic) void {
        var i = rt.retired.items.len;
        while (i > 0) {
            i -= 1;
            if (!rt.retired.items[i].drained()) continue;
            rt.retired.items[i].destroy();
            _ = rt.retired.swapRemove(i);
        }
    }

    fn notice(rt: *RingTopic, topic: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (rt.noticed) return;
        rt.noticed = true;
        std.debug.print("publisher {s}: " ++ fmt ++ "\n", .{topic} ++ args);
    }
};

/// Settle the ring for a message of `len` about to be published: move to one, to a bigger
/// one, or back to sockets. Returns the topic's ring state if it has any.
fn ringPrepare(topic: []const u8, list: *std.ArrayList(QnntNode), len: usize, seq: u64, lost: *Lost) ?*RingTopic {
    if (ring_threshold == 0 or !ring.supported) return null;
    const now: u64 = @intCast(nowMicrosFn());
    var rt_opt = ring_topics.get(topic);
    if (rt_opt) |rt| {
        if (len > ring_threshold / 4) rt.last_large_us = now;
        if (rt.current) |*w| {
            if (ring.recordSpace(len) <= w.capacity / 2) {
                if (now -| rt.last_large_us <= ring_quiet_ms * 1000) return rt; // stays
                ringHandBack(rt, topic, list, seq, lost); // quiet: return the memory
                return rt;
            }
            ringHandBack(rt, topic, list, seq, lost); // too big for it: a bigger one
        }
    }
    if (len < ring_threshold) return rt_opt;

    var capable = false;
    for (list.items) |node| capable = capable or node.ring_capable;
    if (!capable) return rt_opt;

    const rt = rt_opt orelse blk: {
        const key = subscribers.getKey(topic) orelse return null; // lives as long as the topic
        const created = allocator.create(RingTopic) catch return null;
        created.* = .{};
        ring_topics.put(key, created) catch {
            allocator.destroy(created);
            return null;
        };
        rt_opt = created;
        break :blk created;
    };
    rt.largest = @max(rt.largest, len);
    rt.last_large_us = now;
    const capacity = ring.capacityFor(rt.largest, ring_max_bytes) orelse ring.capacityFor(len, ring_max_bytes) orelse {
        rt.notice(topic, "a {d}-byte message needs a ring over the {d}-byte limit (QNNT_RING_MAX_BYTES); it stays on the socket", .{ len, ring_max_bytes });
        return rt;
    };
    rt.current = ring.Writer.create(capacity) catch {
        rt.notice(topic, "no shared-memory segment of {d} bytes; staying on sockets", .{capacity});
        return rt;
    };
    rt.upgrades += 1;
    var idx = list.items.len;
    while (idx > 0) {
        idx -= 1;
        if (!list.items[idx].ring_capable) continue;
        ringOffer(&rt.current.?, &list.items[idx], seq) catch |err| {
            dropSubscriber(topic, list, idx, @errorName(err), lost);
        };
    }
    std.debug.print("publisher {s}: on a {d} KiB shared-memory ring, {d} local reader(s)\n", .{ topic, capacity / 1024, rt.current.?.readers() });
    return rt;
}

/// Move one subscriber to the ring `w`: a slot, and a `to_ring` item carrying the
/// descriptor. With no free slot it simply stays on its socket.
fn ringOffer(w: *ring.Writer, node: *QnntNode, seq: u64) !void {
    const slot = w.claim(node.id) orelse return;
    errdefer _ = w.free(node.id);
    const offer: proto.stream.RingOffer = .{ .capacity = w.capacity, .control_bytes = w.control_bytes, .slot = slot };
    var item: [proto.stream.header_len + proto.stream.RingOffer.len]u8 = undefined;
    item[0..proto.stream.header_len].* = proto.stream.Header.encode(.{
        .len = proto.stream.RingOffer.len,
        .kind = .to_ring,
        .count = 0,
        .seq = seq,
    });
    item[proto.stream.header_len..].* = offer.encode();
    try ring.sendWithFd(node.client.socket.handle, &item, w.fd);
    node.ring_slot = slot;
}

/// Hand the topic back to sockets: a `to_socket` record ends the ring for its readers, who
/// carry on over their sockets once they reach it. The ring is retired, not waited for.
fn ringHandBack(rt: *RingTopic, topic: []const u8, list: *std.ArrayList(QnntNode), seq: u64, lost: *Lost) void {
    var w = &rt.current.?;
    if (ringWaitRoom(w, topic, list, 0, lost)) {
        w.write(seq, 0, ring.flag_to_socket, &.{});
        ringWake(w, topic, list, lost);
    } else |_| {} // shutting down: the sockets are closing anyway
    for (list.items) |*node| node.ring_slot = null;
    rt.retired.append(allocator, w.*) catch w.destroy();
    rt.current = null;
    rt.handbacks += 1;
    std.debug.print("publisher {s}: handed the ring back; on sockets\n", .{topic});
}

/// A topic's ring, as its publisher sees it.
pub const RingInfo = struct {
    /// Subscribers reading the current ring.
    readers: usize = 0,
    /// Bytes of data in the current ring; 0 when the topic is on sockets.
    capacity: u32 = 0,
    /// Rings handed back from that some reader has not finished yet.
    retired: usize = 0,
    upgrades: u64 = 0,
    handbacks: u64 = 0,
};

pub fn ringInfoFn(topic: []const u8) RingInfo {
    subscribers_mutex.lockUncancelable(io);
    defer subscribers_mutex.unlock(io);
    var info: RingInfo = .{};
    if (subscribers.get(topic)) |list| {
        for (list.items) |node| info.readers += @intFromBool(node.ring_slot != null);
    }
    const rt = ring_topics.get(topic) orelse return info;
    if (rt.current) |w| info.capacity = w.capacity;
    info.retired = rt.retired.items.len;
    info.upgrades = rt.upgrades;
    info.handbacks = rt.handbacks;
    return info;
}

/// Write one publish to the ring, once for every reader on it.
fn ringPublish(rt: *RingTopic, topic: []const u8, list: *std.ArrayList(QnntNode), seq: u64, count: u64, data: []const u8, lost: *Lost) void {
    const w = &(rt.current orelse return);
    if (w.readers() == 0) return;
    ringWaitRoom(w, topic, list, data.len, lost) catch return;
    w.write(seq, @intCast(count), 0, &.{data});
    for (list.items) |*node| {
        if (node.ring_slot != null) node.messages += count;
    }
    ringWake(w, topic, list, lost);
}

const bell_item = proto.stream.Header.encode(.{ .len = 0, .kind = .bell, .count = 0, .seq = 0 });

/// Ring a bell down the socket of every reader asleep on the ring, and drop any that has
/// said it is gone: a socket subscriber is dropped at the first publish after it leaves,
/// and a ring reader must be too, or it would stay counted with its socket held open.
fn ringWake(w: *ring.Writer, topic: []const u8, list: *std.ArrayList(QnntNode), lost: *Lost) void {
    var idx = list.items.len;
    while (idx > 0) {
        idx -= 1;
        const slot = list.items[idx].ring_slot orelse continue;
        if (w.left(slot)) {
            dropSubscriber(topic, list, idx, "left the ring", lost);
            continue;
        }
        if (!w.sleeping(slot)) continue;
        sendAll(&list.items[idx].client, &bell_item) catch |err| {
            dropSubscriber(topic, list, idx, @errorName(err), lost);
        };
    }
}

/// Wait until every reader leaves room for a record of `len`: the ring's backpressure,
/// the same a full socket exerts. While waiting it reads the readers' sockets, which
/// carry their wake-ups for it and show which of them is gone; a gone one is dropped, so
/// it cannot hold the ring full. Fails only when the node is shutting down.
fn ringWaitRoom(w: *ring.Writer, topic: []const u8, list: *std.ArrayList(QnntNode), len: usize, lost: *Lost) !void {
    while (!w.hasRoom(len)) {
        if (shutting_down.load(.acquire)) return error.Stopped;
        var fds: [ring.max_slots]std.c.pollfd = undefined;
        var at: [ring.max_slots]usize = undefined;
        var n: usize = 0;
        for (list.items, 0..) |node, i| {
            if (node.ring_slot == null or n == fds.len) continue;
            fds[n] = .{ .fd = node.client.socket.handle, .events = std.c.POLL.IN, .revents = 0 };
            at[n] = i;
            n += 1;
        }
        if (n == 0) return; // nobody left to wait for

        w.setPublisherSleeping(true);
        if (!w.hasRoom(len)) _ = std.c.poll(&fds, @intCast(n), 100);
        w.setPublisherSleeping(false);

        var k = n;
        while (k > 0) {
            k -= 1;
            if (fds[k].revents == 0) continue;
            if (subscriberGone(fds[k].fd, fds[k].revents)) dropSubscriber(topic, list, at[k], "closed", lost);
        }
    }
}

// -- keep_last delivery -----------------------------------------------------------------
//
// A `keep_last` subscriber is written to without blocking. What its socket will not take
// now waits in its queue, which holds the newest `keep` writes: an older one not yet begun
// is dropped when a newer arrives, and counted. A write already begun is always finished,
// so the stream stays whole -- on a framed stream the dropped writes show as a gap in the
// numbers, which is how the subscriber counts them. One thread per topic (`lossySender`)
// finishes the backlog as the sockets drain, so the publisher never waits for one.

const SendResult = union(enum) { sent: usize, would_block, failed };

/// One non-blocking send of `a` then `b`, as one write. The descriptor is non-blocking
/// already (`addSubscriber`); the flag is for the platforms that honour it either way.
fn sendNow(fd: std.c.fd_t, a: []const u8, b: []const u8) SendResult {
    var iov: [2]std.posix.iovec_const = undefined;
    var n: usize = 0;
    for ([_][]const u8{ a, b }) |part| {
        if (part.len == 0) continue; // the OS checks the pointer before the length
        iov[n] = .{ .base = part.ptr, .len = part.len };
        n += 1;
    }
    if (n == 0) return .{ .sent = 0 };
    const msg: std.c.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = @intCast(n),
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    while (true) {
        const rc = std.c.sendmsg(fd, &msg, std.c.MSG.DONTWAIT | std.c.MSG.NOSIGNAL);
        if (rc >= 0) return .{ .sent = @intCast(rc) };
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return .would_block,
            else => return .failed,
        }
    }
}

fn holdCopy(a: []const u8, b: []const u8, count: u64) !Pending {
    const bytes = try allocator.alloc(u8, a.len + b.len);
    @memcpy(bytes[0..a.len], a);
    @memcpy(bytes[a.len..], b);
    return .{ .bytes = bytes, .count = count };
}

/// Hand one write to a `keep_last` subscriber without blocking. True when something is
/// left for the sender thread. Under `subscribers_mutex`.
fn lossyPush(node: *QnntNode, head: []const u8, data: []const u8, count: u64) !bool {
    // Finish what is waiting first, here: the lock is held and the socket cannot block,
    // and leaving it all to the sender thread starved the subscriber -- an unpaced
    // publisher holds this lock nearly all the time, and 256 KiB messages reached a reader
    // able to take 13 k/s at 1.4 k/s.
    if (node.partial != null or node.queue.items.len > 0) _ = try lossyFlush(node);
    if (node.partial == null and node.queue.items.len == 0) {
        switch (sendNow(node.client.socket.handle, head, data)) {
            .failed => return error.WriteFailed,
            .sent => |n| {
                if (n == head.len + data.len) {
                    node.messages += count;
                    return false;
                }
                // Begun, so it must be finished: the rest is held as the write in progress.
                const rest_head = head[@min(n, head.len)..];
                const rest_data = data[n -| head.len ..];
                node.partial = try holdCopy(rest_head, rest_data, count);
                node.partial_sent = 0;
                return true;
            },
            .would_block => {},
        }
    }
    const size = head.len + data.len;
    if (node.queue.items.len >= node.keep) {
        const oldest = node.queue.orderedRemove(0);
        node.skipped += oldest.count;
        if (oldest.bytes.len == size) {
            // Same size, as a stream's messages usually are: reuse it, not free and allocate.
            @memcpy(oldest.bytes[0..head.len], head);
            @memcpy(oldest.bytes[head.len..], data);
            node.queue.appendAssumeCapacity(.{ .bytes = oldest.bytes, .count = count });
            return true;
        }
        allocator.free(oldest.bytes);
    }
    try node.queue.append(allocator, try holdCopy(head, data, count));
    return true;
}

/// Send what a `keep_last` subscriber has waiting, as far as its socket takes it. True when
/// something is still left. Under `subscribers_mutex`.
fn lossyFlush(node: *QnntNode) !bool {
    while (true) {
        if (node.partial == null) {
            if (node.queue.items.len == 0) return false;
            node.partial = node.queue.orderedRemove(0);
            node.partial_sent = 0;
        }
        const item = node.partial.?;
        switch (sendNow(node.client.socket.handle, item.bytes[node.partial_sent..], &.{})) {
            .failed => return error.WriteFailed,
            .would_block => return true,
            .sent => |n| {
                node.partial_sent += n;
                if (node.partial_sent < item.bytes.len) continue;
                node.messages += item.count;
                allocator.free(item.bytes);
                node.partial = null;
            },
        }
    }
}

fn hasBacklog(node: *const QnntNode) bool {
    return node.keep > 0 and (node.partial != null or node.queue.items.len > 0);
}

/// The `keep_last` sender of one topic: waits for any of its lossy subscribers' sockets to
/// take more, and sends them what they have waiting. Started with the topic's first such
/// subscriber; ends with the topic.
fn lossySender(token: *TopicToken, hub: *LossyHub) void {
    const topic = token.topic;
    // Lossy subscribers beyond this many are still served, by `deliver`'s own attempts and
    // on later passes; it bounds the stack, not the subscribers.
    const max_polled = 64;
    var fds: [1 + max_polled]std.c.pollfd = undefined;

    while (!token.stopping()) {
        var n: usize = 0;
        if (hub.wake[0] >= 0) {
            fds[0] = .{ .fd = hub.wake[0], .events = std.c.POLL.IN, .revents = 0 };
            n = 1;
        }
        {
            subscribers_mutex.lockUncancelable(io);
            defer subscribers_mutex.unlock(io);
            if (subscribers.getPtr(topic)) |list| for (list.items) |*node| {
                if (n == fds.len) break;
                if (!hasBacklog(node)) continue;
                fds[n] = .{ .fd = node.client.socket.handle, .events = std.c.POLL.OUT, .revents = 0 };
                n += 1;
            };
        }
        // 100 ms, so a stopping topic is noticed without anything to wake it.
        _ = std.c.poll(&fds, @intCast(n), 100);
        hub.drain();

        var lost: [8][64]u8 = undefined;
        var lost_len: [8]usize = @splat(0);
        var lost_count: usize = 0;
        var remaining: usize = 0;
        {
            subscribers_mutex.lockUncancelable(io);
            defer subscribers_mutex.unlock(io);
            if (subscribers.getPtr(topic)) |list| {
                var idx = list.items.len;
                while (idx > 0) {
                    idx -= 1;
                    const node = &list.items[idx];
                    if (!hasBacklog(node)) continue;
                    _ = lossyFlush(node) catch {
                        std.debug.print("subscriber {f} left {s} (WriteFailed)\n", .{ node.address, topic });
                        if (lost_count < lost.len) {
                            const text = std.fmt.bufPrint(&lost[lost_count], "{f}", .{node.address}) catch "?";
                            lost_len[lost_count] = text.len;
                            lost_count += 1;
                        }
                        releaseNode(node);
                        _ = list.swapRemove(idx);
                    };
                }
                remaining = list.items.len;
            }
        }
        for (lost[0..lost_count], lost_len[0..lost_count]) |*buf, len| {
            emitEvent(.subscriber_disconnected, topic, buf[0..len], remaining);
        }
    }
}

// Drive `source` at a fixed rate, publishing whatever it returns. Paced against an
// absolute deadline rather than "sleep(period) after the work", so the callback's own
// cost and wake-up jitter don't accumulate into drift. A period of 0 is unpaced.
//
// Small messages are coalesced: up to `coalesce_max_messages` of them, or
// `coalesce_max_bytes`, go out in one write per subscriber, and the batch is always
// flushed before the loop sleeps -- so a paced publisher delivers every message within its
// own tick, exactly as before, and an unpaced one holds a message back only while its source
// keeps producing -- for at most 31 more, since a source returning null flushes too. Why: a Unix socket gives every write its own kernel buffer and usually a wake-up
// of the reader, where loopback TCP merges small writes (Nagle). On the i.MX8M Plus that
// made the Unix socket 24-30% slower than TCP for 64 B-1 KiB frames; written 32 at a time
// it ran 8.9x faster at 64 B. QNNT_COALESCE=0 turns it off.
fn publisherSchedule(token: *TopicToken, source: Qnnt.SourceHandler, period_us: u64, context: ?*anyopaque) void {
    const topic = token.topic;
    var next_us: u64 = @intCast(nowMicrosFn());

    var batch: std.ArrayList(u8) = .empty;
    defer batch.deinit(allocator);
    var batched: u64 = 0;
    const coalesce = coalesce_enabled.load(.monotonic);
    defer flushBatch(topic, &batch, &batched); // whatever is left when the topic stops

    while (!token.stopping()) {
        // Unpaced has no deadline to wait for, so it skips the clock read as well as
        // the sleep — the read is the only remaining per-tick overhead at that point.
        if (period_us != 0) {
            next_us += period_us;
            const now_us: u64 = @intCast(nowMicrosFn());

            if (next_us > now_us) {
                flushBatch(topic, &batch, &batched); // about to sleep: nothing waits past this tick
                if (!sleepUsInterruptibleFor(token, next_us - now_us)) return;
            } else if (now_us - next_us >= period_us) {
                // More than a full period behind (slow callback, scheduling hiccup):
                // give up on the missed ticks and resynchronize, rather than firing a
                // burst to catch up on a backlog that only grows.
                next_us = now_us;
            }
        }

        if (source(topic, context)) |payload| {
            // Large messages, and any the frame limit will refuse, go alone -- after the
            // batch, so order holds. publishAll reports the refusal.
            if (!coalesce or payload.len > coalesce_max_message or payload.len > maxFrameBytes()) {
                flushBatch(topic, &batch, &batched);
                publishAll(topic, payload) catch |err| {
                    std.debug.print("error publishing on {s}: {}\n", .{ topic, err });
                };
                continue;
            }
            if (batch.items.len + payload.len > coalesce_max_bytes) flushBatch(topic, &batch, &batched);
            // Copied: the source's slice is only promised until its next call.
            batch.appendSlice(allocator, payload) catch {
                flushBatch(topic, &batch, &batched);
                publishAll(topic, payload) catch {};
                continue;
            };
            batched += 1;
            if (batched >= coalesce_max_messages) flushBatch(topic, &batch, &batched);
        } else {
            // Nothing this time: the source is idle, so what is queued goes now. Unpaced, this
            // is the only flush point short of a full batch -- without it a source that stops,
            // or pauses, would strand its last few messages until the topic was removed.
            flushBatch(topic, &batch, &batched);
        }
    }
}

// -- delivery rules ---------------------------------------------------------------------
//
// Which of this node's subscriptions ask for only the newest messages, and which of its
// publishers must never be slowed by a subscriber. By topic glob, so one process can mix
// both, and settable from the environment, so a binding gets them with no API of its own:
//
//     QNNT_KEEP_LAST="camera/**=1 lidar/*=4"     subscriptions to these: keep_last(n)
//     QNNT_NEVER_BLOCK="sensors/** camera/**"    publishers of these: block = never
//
// The first matching rule wins. See proposals/adaptive-local-transport.md, "Delivery
// semantics": a `keep_last` subscriber never slows its publisher, and a publisher that
// never blocks refuses a strict one, which would otherwise lose data believing it had all.

const max_rules = 16;
const Rule = struct {
    pattern: [128]u8 = undefined,
    pattern_len: u8 = 0,
    keep: u16 = 1,

    fn glob(r: *const Rule) []const u8 {
        return r.pattern[0..r.pattern_len];
    }
};
const Rules = struct {
    items: [max_rules]Rule = undefined,
    len: usize = 0,

    /// Space- or comma-separated `glob` or `glob=n`. Null if any part is malformed, so a
    /// typo is refused whole rather than half applied.
    fn parse(text: []const u8, allow_keep: bool) ?Rules {
        var out: Rules = .{};
        var it = std.mem.tokenizeAny(u8, text, " ,\t");
        while (it.next()) |part| {
            if (out.len == max_rules) return null;
            var rule: Rule = .{};
            var pattern = part;
            if (std.mem.indexOfScalar(u8, part, '=')) |eq| {
                if (!allow_keep) return null;
                pattern = part[0..eq];
                rule.keep = std.fmt.parseInt(u16, part[eq + 1 ..], 10) catch return null;
                if (rule.keep == 0 or rule.keep > proto.stream.max_keep) return null;
            }
            if (pattern.len == 0 or pattern.len > rule.pattern.len) return null;
            @memcpy(rule.pattern[0..pattern.len], pattern);
            rule.pattern_len = @intCast(pattern.len);
            out.items[out.len] = rule;
            out.len += 1;
        }
        return out;
    }

    fn match(r: *const Rules, topic: []const u8) ?*const Rule {
        for (r.items[0..r.len]) |*rule| {
            if (topics.globMatch(rule.glob(), topic)) return rule;
        }
        return null;
    }
};

var keep_last_rules: Rules = .{};
var never_block_rules: Rules = .{};

/// Which subscriptions ask for `keep_last(n)`: `"glob=n glob ..."`, n defaulting to 1.
/// Empty clears it. Refused while the node runs, and when malformed.
pub fn setKeepLastFn(text: []const u8) bool {
    if (node_running) return false;
    keep_last_rules = Rules.parse(text, true) orelse return false;
    return true;
}

/// Which published topics never block on a subscriber: `"glob glob ..."`. Empty clears it.
pub fn setNeverBlockFn(text: []const u8) bool {
    if (node_running) return false;
    never_block_rules = Rules.parse(text, false) orelse return false;
    return true;
}

/// How many of the newest writes a subscription to `topic` asks to have held, or 0 for
/// strict delivery.
fn keepFor(topic: []const u8) u16 {
    const rule = keep_last_rules.match(topic) orelse return 0;
    return rule.keep;
}

fn neverBlocks(topic: []const u8) bool {
    return never_block_rules.match(topic) != null;
}

// -- shared-memory rings ------------------------------------------------------------------
//
// proposals/adaptive-local-transport.md, rollout step 3: a local topic whose messages
// reach `ring_threshold` moves to a shared-memory ring (lib/ring.zig), written once and
// read in place by every local subscriber that can map it. Off by default (threshold 0)
// for this release.

var ring_threshold: usize = 0;
var ring_accept: bool = true;
var ring_quiet_ms: u64 = 60_000;
var ring_max_bytes: usize = 64 << 20;

/// A topic moves to a ring at its first message of at least `bytes`; 0 keeps every topic on
/// sockets. The proposal's default is 16 KiB, from the i.MX8M Plus crossover.
pub fn setRingThresholdFn(bytes: usize) bool {
    if (node_running) return false;
    ring_threshold = bytes;
    return true;
}

pub fn ringThresholdFn() usize {
    return ring_threshold;
}

/// Whether this node's subscriptions accept a ring; on by default. Off, they stay on the
/// socket whatever the publisher does.
pub fn setRingFn(enabled: bool) bool {
    if (node_running) return false;
    ring_accept = enabled;
    return true;
}

/// How long a ring stays with no message above a quarter of the threshold before the
/// topic hands back to sockets and the memory is returned.
pub fn setRingQuietMsFn(ms: u64) bool {
    if (node_running or ms == 0) return false;
    ring_quiet_ms = ms;
    return true;
}

/// The largest ring a topic may have. A message that needs more stays on the socket.
pub fn setRingMaxBytesFn(bytes: usize) bool {
    if (node_running or bytes < ring.min_capacity) return false;
    ring_max_bytes = bytes;
    return true;
}

const coalesce_max_messages = 32;
const coalesce_max_bytes = 64 * 1024;
/// Larger messages gain nothing from sharing a write and would only be copied for it.
const coalesce_max_message = 16 * 1024;

var coalesce_enabled = std.atomic.Value(bool).init(true);

/// Coalescing of a scheduled publisher's small messages; on by default. Refused once the
/// node runs, like the other pre-start knobs. See `publisherSchedule`.
pub fn setCoalesceFn(enabled: bool) bool {
    if (node_running) return false;
    coalesce_enabled.store(enabled, .monotonic);
    return true;
}

pub fn coalesceFn() bool {
    return coalesce_enabled.load(.monotonic);
}

fn flushBatch(topic: []const u8, batch: *std.ArrayList(u8), batched: *u64) void {
    if (batched.* == 0) return;
    deliver(topic, batch.items, batched.*) catch |err| {
        std.debug.print("error publishing on {s}: {}\n", .{ topic, err });
    };
    batch.clearRetainingCapacity();
    batched.* = 0;
}

fn nodePublish(token: *TopicToken, source: ?Qnnt.SourceHandler, period_us: u64, context: ?*anyopaque) !void {
    // The token's copy, not the caller's slice: it outlives every worker started below,
    // which is what lets `removePublisher` free it only once they have all gone.
    const topic = token.topic;
    // Bind with an ephemeral port (0); the OS fills in the real port, which we read back
    // from the socket.
    // Port 0 unless this node was given a range, in which case the registry says which.
    // Asked only when a range is configured HERE, so a node without one behaves exactly as
    // it always has: no extra round trip, and no dependency on a registry existing before a
    // publisher can bind.
    var server = listenForPublisher(topic) catch |err| {
        // Already explained by listenForPublisher, which knows which of the several
        // reasons it was. A stack trace here would read as a fault in qnnt rather than as
        // the configuration problem it is.
        if (err != error.ShuttingDown) {
            std.debug.print("publisher {s}: not started\n", .{topic});
        }
        return;
    };
    defer server.deinit(io);

    // Tracked so shutdown -- or `removePublisher` on this topic alone -- can break the
    // accept loop below.
    if (!trackSocketFor(token, server.socket, .listener)) return;
    defer untrackSocketFor(token, server.socket);

    // What we listen on and what we advertise are separate: binding 0.0.0.0 is useful,
    // telling a subscriber to dial 0.0.0.0 is not. Take the port the OS chose and pair it
    // with the address remote subscribers can actually reach.
    var endpoint: net.IpAddress = try .parse(advertiseText(), 0);
    endpoint.setPort(server.socket.address.getPort());

    {
        subscribers_mutex.lockUncancelable(io);
        defer subscribers_mutex.unlock(io);
        try subscribers.put(topic, .empty);
        try topic_seq.put(topic, 1);
        if (LossyHub.create()) |hub| {
            lossy_hubs.put(topic, hub) catch hub.destroy();
        }
    }

    // The same topic on a Unix socket, for subscribers on this host. Its accept loop owns
    // the listener and unlinks the path when it ends, so failing here costs only the fast
    // path: the topic is still served over TCP.
    var local: LocalPath = .{};
    if (listenLocal()) |listener| {
        if (spawnWorkerFor(token, localPublisherLoop, .{ token, listener })) {
            local = listener.path;
        } else {
            var unused = listener;
            unused.close();
        }
    }

    if (local.isSet()) {
        std.debug.print("publisher {s} listening on tcp://{f} and unix://{s}\n", .{ topic, endpoint, local.slice() });
    } else {
        std.debug.print("publisher {s} listening on tcp://{f}\n", .{ topic, endpoint });
    }

    // Keep the registry's directory pointed at us. This runs regardless of which
    // node holds the registry (we register over the network, even to ourselves),
    // retries until a registry exists, and refreshes so a newly-elected registry
    // after a failover re-learns this publisher.
    if (!spawnWorkerFor(token, registerLoop, .{ token, endpoint, local })) {
        std.debug.print("failed to spawn register loop for {s}\n", .{topic});
    }

    // Self-paced publishing, if the caller supplied a source. Started only once the
    // listener is up and registered, so no tick can fire before subscribers have
    // somewhere to connect.
    if (source) |src| {
        if (!spawnWorkerFor(token, publisherSchedule, .{ token, src, period_us, context })) {
            std.debug.print("failed to spawn scheduler for {s}\n", .{topic});
        }
    }

    while (!token.stopping()) {
        const client = server.accept(io) catch |err| {
            if (token.stopping()) return; // our own shutdown, or this topic's, broke the accept
            return err;
        };

        // NOTE: the waker connection that `breakTopicSockets` used to interrupt this accept
        // is deliberately NOT closed here, even though we are stopping and it is not a real
        // subscriber. Closing it on this thread races with the waker's own close, and on
        // loopback the two FINs cross: a simultaneous close leaves the SERVER end in
        // TIME_WAIT on the publisher's port, which then cannot be bound for ~30s. That is
        // invisible with ephemeral ports and fatal with QNNT_PUBLISHER_PORTS, where the next
        // publisher is handed that exact port and its bind fails.
        //
        // So it goes onto the subscriber list like any other connection and is closed with
        // the rest of them -- by `removePublisher` after the join, or by `nodeDeinit` --
        // late enough that the waker's FIN has certainly arrived and the close is an
        // ordinary passive one.

        // A stopping loop was woken by its own waker, which will never say `hello`:
        // waiting for one would only add the legacy wait to every removal.
        const accepted: Accepted = if (token.stopping()) .{} else acceptHandshake(client, topic) orelse {
            client.close(io);
            continue;
        };
        addSubscriber(token, client, false, accepted) catch client.close(io);
    }
}

/// How a subscriber is to be served, as the handshake settled it.
const Accepted = struct {
    /// It said `hello`: its writes carry headers.
    framed: bool = false,
    /// `keep_last` depth, 0 for strict.
    keep: u16 = 0,
    /// Strict, and said it can map a ring: offered one if it is local and the topic has one.
    ring: bool = false,
};

/// The publisher's half of the stream handshake (proto/stream.zig): wait up to
/// `legacy_wait_ms` for a `hello` and answer it. Framed when the subscriber said `hello` and
/// was welcomed, with the delivery it asked for; bare for one that said nothing in time,
/// which predates the handshake; null when it is gone or refused.
///
/// A publisher that never blocks refuses a strict `hello`: that subscriber would lose data
/// believing it had all of it. One that predates the handshake can't be told, so it is
/// served `keep_last(1)`, with a notice here, rather than left able to stall a sensor.
///
/// Done in the accept loop, not on a thread of its own: a current subscriber sends `hello`
/// as it connects, so it costs no wait at all, and only an old one holds the loop, for at
/// most the wait. A thread per connection would leave a finished thread to join for every
/// reconnect, until the topic stops.
fn acceptHandshake(client: net.Stream, topic: []const u8) ?Accepted {
    const legacy: Accepted = if (neverBlocks(topic)) blk: {
        std.debug.print("publisher {s}: a subscriber that predates the handshake is served keep_last(1), since this topic never blocks\n", .{topic});
        break :blk .{ .keep = 1 };
    } else .{};
    var line: [proto.stream.max_line]u8 = undefined;
    var filled: usize = 0;
    const deadline = @as(u64, @intCast(nowMicrosFn())) + proto.stream.legacy_wait_ms * 1000;
    while (std.mem.indexOfScalar(u8, line[0..filled], '\n') == null) {
        if (filled == line.len) return legacy; // not a handshake: treat it as an old peer
        const now: u64 = @intCast(nowMicrosFn());
        if (now >= deadline) {
            // Nothing, or the start of something that never finished: version 1.
            return legacy;
        }
        const timeout: Io.Timeout = .{ .duration = .{
            .raw = Io.Duration.fromMilliseconds(@intCast((deadline - now + 999) / 1000)),
            .clock = .awake,
        } };
        const got = client.socket.receiveTimeout(io, line[filled..], timeout) catch |err| switch (err) {
            error.Timeout => return legacy,
            else => return null,
        };
        if (got.data.len == 0) return null; // closed before saying anything
        filled += got.data.len;
    }

    const hello = proto.stream.Hello.parse(line[0..filled]) orelse {
        // A handshake line that is not a `hello` it can read -- a transmitter sent here by a
        // directory gone wrong, or a subscriber asking for what it cannot have -- is
        // refused by name rather than served as a subscriber that predates the handshake.
        if (!proto.stream.isHandshakeLine(line[0..filled])) return legacy;
        var refuse_buf: [proto.stream.max_line]u8 = undefined;
        var reason_buf: [proto.stream.max_line - 32]u8 = undefined;
        const reason = if (proto.stream.Transmit.parse(line[0..filled]) != null)
            std.fmt.bufPrint(&reason_buf, "{s} {s} is a topic; subscribe to it", .{ proto.stream.refuse_not_a_receiver, topic }) catch proto.stream.refuse_not_a_receiver
        else
            "an unreadable hello";
        var w = client.writer(io, &.{});
        w.interface.writeAll((proto.stream.Answer{ .refuse = reason }).format(&refuse_buf)) catch {};
        return null;
    };
    var answer_buf: [proto.stream.max_line]u8 = undefined;
    var writer = client.writer(io, &.{});
    if (hello.delivery == .strict and neverBlocks(topic)) {
        const refusal = (proto.stream.Answer{ .refuse = "strict delivery on a topic whose publisher never blocks; subscribe with keep_last" }).format(&answer_buf);
        writer.interface.writeAll(refusal) catch {};
        return null;
    }
    const keep: u16 = if (hello.delivery == .keep_last) hello.keep else 0;
    const answer = (proto.stream.Answer{ .welcome = .{ .delivery = hello.delivery, .keep = keep } }).format(&answer_buf);
    writer.interface.writeAll(answer) catch return null;
    return .{ .framed = true, .keep = keep, .ring = hello.ring and keep == 0 };
}

/// Put an accepted connection on `topic`'s delivery list and announce it. Shared by the TCP
/// and Unix accept loops; `local` says which, since a Unix peer has no address to show.
fn addSubscriber(token: *TopicToken, client: net.Stream, local: bool, accepted: Accepted) !void {
    const topic = token.topic;
    var start_sender: ?*LossyHub = null;
    if (accepted.keep > 0) {
        // Its sends must never wait. MSG_DONTWAIT alone is not enough: macOS ignores it on
        // sendmsg and blocks on a full socket regardless (checked on Darwin 27), so the
        // descriptor itself is made non-blocking. Only this side writes it from here on.
        const fd = client.socket.handle;
        const flags = std.c.fcntl(fd, std.c.F.GETFL);
        if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) < 0) {
            return error.NonBlockingFailed;
        }
    }
    const address: net.IpAddress = if (local) .{ .ip4 = .loopback(0) } else client.socket.address;
    var now_count: usize = 0;
    // Departures found on the way in, reported after the lock, before the arrival.
    var lost: Lost = .{};
    var reaped_remaining: usize = 0;
    var lost_emitted = false;
    defer if (!lost_emitted) lost.emit(topic, reaped_remaining);
    {
        subscribers_mutex.lockUncancelable(io);
        defer subscribers_mutex.unlock(io);
        if (subscribers.getPtr(topic)) |list_ptr| {
            reapDeparted(topic, list_ptr, &lost);
            reaped_remaining = list_ptr.items.len;
            const id = next_subscriber_id;
            next_subscriber_id += 1;
            try list_ptr.append(allocator, .{
                .client = client,
                .address = address,
                .since_us = @intCast(nowMicrosFn()),
                .messages = 0,
                .framed = accepted.framed,
                .keep = accepted.keep,
                .id = id,
                .ring_capable = accepted.ring and local and ring.supported and ring_threshold > 0,
            });
            // A topic already on a ring moves its new reader there at once, under the same
            // lock as `deliver`: everything it is sent from here on is in the ring.
            const node = &list_ptr.items[list_ptr.items.len - 1];
            if (node.ring_capable) if (ring_topics.get(topic)) |rt| if (rt.current) |*w| {
                ringOffer(w, node, if (topic_seq.get(topic)) |s| s else 0) catch {
                    _ = list_ptr.pop();
                    return error.WriteFailed; // the caller closes it
                };
            };
            now_count = list_ptr.items.len;
            if (accepted.keep > 0) if (lossy_hubs.get(topic)) |hub| if (!hub.started) {
                hub.started = true;
                start_sender = hub;
            };
        }
    }
    // Outside the lock: spawning takes the token's, which the remover holds while joining.
    if (start_sender) |hub| {
        if (!spawnWorkerFor(token, lossySender, .{ token, hub })) hub.started = false;
    }

    lost.emit(topic, reaped_remaining);
    lost_emitted = true;

    // Emitted after the lock is released: a handler is free to call back into the
    // library, and `subscriberCount` would deadlock against this very mutex.
    var peer_buf: [64]u8 = undefined;
    const peer = if (local) "unix" else std.fmt.bufPrint(&peer_buf, "{f}", .{address}) catch "?";
    emitEvent(.subscriber_connected, topic, peer, now_count);
}

/// The Unix half of a publisher: accept on the path and deliver like any other subscriber.
/// Owns the listener, so the path is unlinked when the topic stops.
fn localPublisherLoop(token: *TopicToken, listener_in: LocalListener) void {
    var listener = listener_in;
    defer listener.close();
    if (!trackLocalListenerFor(token, listener.server.socket, listener.path)) return;
    defer untrackSocketFor(token, listener.server.socket);

    while (!token.stopping()) {
        const client = acceptLocal(token, &listener.server) orelse return;
        // A Unix socket has no TIME_WAIT, so unlike in the TCP loop the waker that
        // interrupted this accept can simply be closed.
        if (token.stopping()) {
            client.close(io);
            return;
        }
        widenBuffers(client.socket.handle);
        const accepted = acceptHandshake(client, token.topic) orelse {
            client.close(io);
            continue;
        };
        addSubscriber(token, client, true, accepted) catch client.close(io);
    }
}

// Copy out this topic's subscriber list for reporting. Taken under the lock and
// released before any network write, so a slow registry can't stall publishing.
// Caller frees.
fn snapshotPeers(topic: []const u8, now_us: u64) ![]PeerRecord {
    subscribers_mutex.lockUncancelable(io);
    defer subscribers_mutex.unlock(io);

    const list_ptr = subscribers.getPtr(topic);
    const count = if (list_ptr) |l| l.items.len else 0;

    const out = try allocator.alloc(PeerRecord, count);
    if (list_ptr) |l| {
        for (l.items, out) |node, *record| {
            record.* = .{
                .address = node.address,
                .connected_us = now_us -| node.since_us,
                .messages = node.messages,
            };
        }
    }
    return out;
}

// Register this publisher with whichever node holds the registry, then hand over the
// current subscriber list. The registry cannot see those connections — they terminate
// here — so piggybacking the snapshot on the refresh is how `list` and `subs` get
// their figures, at the cost of them lagging by up to one probe interval.
fn registerOnce(topic: []const u8, endpoint: net.IpAddress, local: LocalPath) !void {
    const reg: net.IpAddress = try net.IpAddress.parse("127.0.0.1", registry_port);
    var conn = try reg.connect(io, .{ .mode = .stream });
    defer conn.close(io);

    // Short-lived, but it blocks on a read: tracked so a shutdown mid-exchange does
    // not hold the worker until the peer answers.
    if (!trackSocket(conn.socket, .stream)) return error.ShuttingDown;
    defer untrackSocket(conn.socket);

    var writer = conn.writer(io, &.{});
    var rbuf: [256]u8 = undefined;
    var reader = conn.reader(io, &rbuf);

    var cmdbuf: [512]u8 = undefined;

    // `v=2` last: an older registry reads the token after the TCP endpoint as a possible
    // `unix://` and ignores what it is not, and reads no further.
    const block: []const u8 = if (neverBlocks(topic)) " block=never" else "";
    const cmd = if (local.isSet())
        try std.fmt.bufPrint(&cmdbuf, "pub {s} tcp://{f} unix://{s} {s}{s}\n", .{ topic, endpoint, local.slice(), proto.stream.advert_token, block })
    else
        try std.fmt.bufPrint(&cmdbuf, "pub {s} tcp://{f} {s}{s}\n", .{ topic, endpoint, proto.stream.advert_token, block });
    try writer.interface.writeAll(cmd);
    discardReply(&reader.interface); // ack; drained so the close stays orderly

    const now_us: u64 = @intCast(nowMicrosFn());
    const peers = try snapshotPeers(topic, now_us);
    defer allocator.free(peers);

    // Framed, so a report interrupted midway (registry failover, dropped connection)
    // leaves the previous snapshot in place instead of a truncated one.
    const begin = try std.fmt.bufPrint(&cmdbuf, "report {s} begin\n", .{topic});
    try writer.interface.writeAll(begin);
    discardReply(&reader.interface);

    // Each line is acknowledged before the next is sent: it keeps this in lockstep
    // with the registry rather than pushing an unbounded batch at it.
    for (peers) |peer| {
        const line = try std.fmt.bufPrint(&cmdbuf, "report {s} peer tcp://{f} {d} {d}\n", .{
            topic,
            peer.address,
            peer.connected_us,
            peer.messages,
        });
        try writer.interface.writeAll(line);
        discardReply(&reader.interface);
    }

    const end = try std.fmt.bufPrint(&cmdbuf, "report {s} end\n", .{topic});
    try writer.interface.writeAll(end);
    discardReply(&reader.interface);
}

fn registerLoop(token: *TopicToken, endpoint: net.IpAddress, local: LocalPath) void {
    while (!token.stopping()) {
        // First, so the subscriber list reported is the live one.
        sweepDeparted(token.topic);
        registerOnce(token.topic, endpoint, local) catch {}; // registry not up yet / mid-failover
        if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
    }
}

/// Send one command to the registry and return its reply, copied into `buf`.
///
/// The general primitive, so a tool that wants `subs` or `status` can pass the registry's
/// own answer straight through instead of parsing a table only to reformat it. Informational
/// '#' lines are kept for that reason -- they are most of what those replies say.
pub fn registryCommand(command: []const u8, buf: []u8) ![]const u8 {
    const reg: net.IpAddress = try net.IpAddress.parse("127.0.0.1", registry_port);
    var conn = try reg.connect(io, .{ .mode = .stream });
    defer conn.close(io);

    // Short-lived, but it blocks on a read: tracked so a shutdown mid-exchange does not
    // hold the worker until the peer answers.
    if (!trackSocket(conn.socket, .stream)) return error.ShuttingDown;
    defer untrackSocket(conn.socket);

    var writer = conn.writer(io, &.{});
    try writer.interface.writeAll(command);
    try writer.interface.writeAll("\n");

    var rbuf: [1024]u8 = undefined;
    var reader = conn.reader(io, &rbuf);

    // Two terminators to expect, not one. The registry greets every connection with a
    // banner of its own, itself terminated, so the first `# end` closes the greeting and
    // the second closes the reply. `takeReply` cannot be used here because it skips every
    // '#' line -- including the terminators -- which is right for a one-line reply and
    // wrong for anything longer.
    const end = response_terminator[0 .. response_terminator.len - 1];
    var greeted = false;
    var used: usize = 0;

    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch break;
        if (std.mem.startsWith(u8, line, end)) {
            if (greeted) break;
            greeted = true;
            continue;
        }
        if (!greeted) continue; // still inside the greeting
        if (used + line.len > buf.len) break;

        // Copied straight away: the slice points into the reader's buffer, which the next
        // read reuses.
        @memcpy(buf[used..][0..line.len], line);
        used += line.len;
    }

    return buf[0..used];
}

/// Ask the registry which topics it currently knows. Names are copied into `buf` and `out`
/// is filled with slices into it; returns how many were written.
///
/// Here rather than in a tool because the table being parsed is written by `writeTopicList`
/// a few hundred lines up: keeping both halves in one file means a column added or reordered
/// is a local change rather than a silent break in something downstream. Only the first
/// column is read, which is the topic.
pub fn listTopics(out: [][]const u8, buf: []u8) !usize {
    // Heap rather than a stack buffer: a busy registry's table is a few KB and this runs on
    // whatever thread the caller is on, including library workers.
    const reply = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(reply);
    const text = try registryCommand("list", reply);

    var count: usize = 0;
    var used: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, comment_prefix)) continue;

        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = it.next() orelse continue;
        if (count == out.len or used + name.len > buf.len) break;

        @memcpy(buf[used..][0..name.len], name);
        out[count] = buf[used..][0..name.len];
        used += name.len;
        count += 1;
    }

    return count;
}

// Ask the registry (well-known port) where `topic` is published and return the
// publisher's endpoint. Fails if the registry is unreachable or doesn't know the
// topic yet, so callers are expected to retry.
fn resolveTopic(topic: []const u8) !Resolved {
    const reg: net.IpAddress = try net.IpAddress.parse("127.0.0.1", registry_port);
    var conn = try reg.connect(io, .{ .mode = .stream });
    defer conn.close(io);

    // Short-lived, but it blocks on a read: tracked so a shutdown mid-exchange does
    // not hold the worker until the peer answers.
    if (!trackSocket(conn.socket, .stream)) return error.ShuttingDown;
    defer untrackSocket(conn.socket);

    var cmdbuf: [256]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cmdbuf, "sub {s}\n", .{topic});
    var writer = conn.writer(io, &.{});
    try writer.interface.writeAll(cmd);

    var rbuf: [256]u8 = undefined;
    var reader = conn.reader(io, &rbuf);
    const line = try takeReply(&reader.interface);
    const parsed = parseTcpUri(line); // errors (incl. "error: not found") -> caller retries

    // The rest of the reply: a `unix://` line when the publisher is on this host, then the
    // terminator. Read to the end either way, for the reason `drainReply` gives.
    var local: LocalPath = .{};
    var stream: u8 = 1;
    while (true) {
        const more = reader.interface.takeDelimiterInclusive('\n') catch break;
        if (std.mem.startsWith(u8, more, "# end")) break;
        if (parseUnixUri(more)) |path| local = path;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, more, " \r\n"), proto.stream.advert_token)) stream = proto.stream.version;
    }
    return .{ .endpoint = try parsed, .local = local, .stream = stream };
}

/// How a subscription's stream turned out after the handshake.
const Opened = enum {
    /// Bare bytes: a publisher that predates the handshake, or was not advertised as knowing it.
    legacy,
    /// Welcomed: read it through a `FramedReader`.
    framed,
    /// Refused, or not a stream at all: reconnect later.
    refused,
};

/// The subscriber's half of the stream handshake (proto/stream.zig). Says `hello` only to
/// a publisher advertised as knowing it, then tells the answer from data by its first byte,
/// so a stale advertisement -- a publisher downgraded on the same address -- still ends in
/// a working version-1 stream rather than a hang.
fn openStream(topic: []const u8, stream: *net.Stream, reader: *Io.Reader, advertised: u8, keep: u16, want_ring: bool, reason: *Reason) Opened {
    reason.len = 0;
    if (advertised < proto.stream.version) return .legacy;
    var hello_buf: [proto.stream.max_line]u8 = undefined;
    const hello = (proto.stream.Hello{
        .delivery = if (keep > 0) .keep_last else .strict,
        .keep = @max(keep, 1),
        .ring = want_ring,
    }).format(&hello_buf);
    sendAll(stream, hello) catch return .refused;

    var exact_buf: [proto.stream.max_line]u8 = undefined;
    const line = if (want_ring)
        // A `to_ring` item may follow the answer at once, its descriptor attached; a
        // buffered read would take its bytes and lose the descriptor. So: exactly the line.
        (takeAnswerExact(stream.socket.handle, &exact_buf) catch return .refused) orelse return .legacy
    else blk: {
        const first = reader.peekByte() catch return .refused;
        if (first != proto.stream.answer_marker) return .legacy;
        break :blk reader.takeDelimiterInclusive('\n') catch return .refused;
    };
    const answer = proto.stream.Answer.parse(line) orelse {
        std.debug.print("subscription {s}: the publisher's answer is not one this build reads\n", .{topic});
        return .refused;
    };
    switch (answer) {
        .welcome => return .framed,
        .refuse => |why| {
            reason.len = @min(why.len, reason.buf.len);
            @memcpy(reason.buf[0..reason.len], why[0..reason.len]);
            return .refused;
        },
    }
}

/// Read the publisher's answer line and nothing after it: peek until the newline is there,
/// then take exactly that much. Null when the first byte is not an answer's -- a publisher
/// that does not know `hello` -- with nothing taken.
fn takeAnswerExact(fd: std.c.fd_t, buf: []u8) !?[]const u8 {
    var waited: usize = 0;
    while (true) {
        const rc = std.c.recv(fd, buf.ptr, buf.len, std.c.MSG.PEEK);
        if (rc < 0) {
            if (std.posix.errno(rc) == .INTR) continue;
            return error.ReadFailed;
        }
        if (rc == 0) return error.EndOfStream;
        const got: usize = @intCast(rc);
        if (buf[0] != proto.stream.answer_marker) return null;
        if (std.mem.indexOfScalar(u8, buf[0..got], '\n')) |nl| {
            var taken: usize = 0;
            while (taken < nl + 1) {
                const n = std.c.recv(fd, buf[taken..].ptr, nl + 1 - taken, 0);
                if (n <= 0) return error.ReadFailed;
                taken += @intCast(n);
            }
            return buf[0 .. nl + 1];
        }
        if (got == buf.len) return error.ReadFailed; // longer than any answer
        // The line is still arriving. It is sent in one write, so this is rare and short.
        waited += 1;
        if (waited > 2000) return error.ReadFailed;
        sleepMsFn(1);
    }
}

/// Why a publisher refused a subscription, copied out of its answer.
const Reason = struct {
    buf: [160]u8 = undefined,
    len: usize = 0,

    fn text(r: *const Reason) []const u8 {
        return r.buf[0..r.len];
    }
};

/// Reports a subscription's refusals once per run of them: it keeps retrying, in case the
/// publisher's setting changes, and saying so every two seconds would bury everything else.
const RefusalReport = struct {
    refused: bool = false,

    fn note(r: *RefusalReport, topic: []const u8, reason: *const Reason) void {
        if (r.refused) return;
        r.refused = true;
        std.debug.print("subscription {s}: refused by the publisher: {s}\n", .{ topic, reason.text() });
        emitEvent(.subscription_refused, topic, reason.text(), 0);
    }
};

/// Turns a framed stream's running count of skipped messages into `messages_skipped`
/// events: at most one a second, and a last one when the stream ends.
const SkipReport = struct {
    reported: u64 = 0,
    last_us: u64 = 0,

    fn check(r: *SkipReport, topic: []const u8, peer: []const u8, total: u64, final: bool) void {
        if (total == r.reported) return;
        const now: u64 = @intCast(nowMicrosFn());
        if (!final and now -| r.last_us < 1_000_000) return;
        emitEvent(.messages_skipped, topic, peer, std.math.cast(usize, total - r.reported) orelse std.math.maxInt(usize));
        r.reported = total;
        r.last_us = now;
    }
};

/// A version-2 stream with its item headers taken out: what it yields is exactly the bytes
/// a version-1 stream would have carried, so the line and TOLD readers above it need no
/// change -- a message split across items, or several in one, reads as before. On the way
/// it checks the sequence numbers. A strict stream never has a gap; one that does is
/// reported, and later, under `keep_last`, counted.
///
/// The headers are taken out in place, in the buffer the socket is read into, so the data
/// is copied no more often than on a version-1 stream. The buffer holds raw stream bytes up
/// to `raw_end`; the reader's own `end` stops at the next header, so nothing above ever sees
/// one. Stepping over a header moves only the unread start of a message that straddles it,
/// usually nothing. A large body is read from the socket straight into the caller's memory,
/// as a version-1 stream's is. The first version of this copied everything through a second
/// buffer, and cost 7% of the 64 B frame rate on the Mac.
const FramedReader = struct {
    /// The socket, unbuffered: every read lands in this reader's buffer, or the caller's.
    /// A buffered one would block in `readVec` after handing over what it held.
    inner: *Io.Reader,
    topic: []const u8,
    /// Raw stream bytes in the buffer up to here.
    raw_end: usize = 0,
    /// Data bytes of the current item at or after `interface.end`.
    left: u64 = 0,
    /// Bytes of an item of unknown kind still to drop.
    drop: u64 = 0,
    next_seq: ?u64 = null,
    skipped: u64 = 0,
    /// Welcomed as strict: a gap is then a fault worth printing, not a skip.
    strict: bool = true,
    /// Set when this subscription offered to read a ring: the socket is then read with
    /// `recvmsg`, which keeps the descriptor a `to_ring` item brings. A plain read drops it.
    fd: ?std.c.fd_t = null,
    fds: ring.Fds = .{},
    /// The ring this stream has moved to, until a record there hands back.
    ring: ?ring.Reader = null,
    /// The ring record being read through the buffer, and how much of it already has.
    rec: ?ring.Record = null,
    rec_off: usize = 0,
    /// A ring was offered and could not be mapped: the caller reconnects without rings.
    ring_failed: bool = false,
    interface: Io.Reader,

    /// A direct read into the caller's memory is worth it from this size; below it, the
    /// bytes go through the buffer like any others.
    const min_read = 4096;

    fn init(inner: *Io.Reader, topic: []const u8, buffer: []u8) FramedReader {
        return .{
            .inner = inner,
            .topic = topic,
            .interface = .{
                .vtable = &.{ .stream = stream, .discard = discard, .readVec = readVec, .rebase = rebase },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn deinit(f: *FramedReader) void {
        if (f.ring) |*rr| rr.unmap();
        f.ring = null;
        f.fds.closeAll();
    }

    /// Read the socket from here into `buf`: with `recvmsg` when a ring may be offered.
    fn readSocket(f: *FramedReader, buf: []u8) Io.Reader.Error!usize {
        const fd = f.fd orelse {
            var bufs = [_][]u8{buf};
            return f.inner.readVec(&bufs);
        };
        const n = ring.recvWithFds(fd, buf, &f.fds) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        return n;
    }

    /// Bytes read from the socket before the handshake ended -- the start of the first
    /// items, already in the handshake's buffered reader -- taken over as raw bytes.
    fn seed(f: *FramedReader, bytes: []const u8) void {
        @memcpy(f.interface.buffer[0..bytes.len], bytes);
        f.raw_end = bytes.len;
    }

    /// Take `n` raw bytes out at `end`: the unread bytes before them move up over them.
    fn cut(f: *FramedReader, n: usize) void {
        const r = &f.interface;
        if (r.end > r.seek) std.mem.copyBackwards(u8, r.buffer[r.seek + n .. r.end + n], r.buffer[r.seek..r.end]);
        r.seek += n;
        r.end += n;
    }

    /// Move everything not yet consumed, exposed or raw, to the start of the buffer.
    fn compact(f: *FramedReader) void {
        const r = &f.interface;
        if (r.seek == 0) return;
        std.mem.copyForwards(u8, r.buffer[0 .. f.raw_end - r.seek], r.buffer[r.seek..f.raw_end]);
        r.end -= r.seek;
        f.raw_end -= r.seek;
        r.seek = 0;
    }

    fn readRaw(f: *FramedReader) Io.Reader.Error!void {
        const r = &f.interface;
        if (r.buffer.len - f.raw_end < r.buffer.len / 4) f.compact();
        if (f.raw_end == r.buffer.len) return error.ReadFailed; // a message larger than the buffer, asked for whole
        f.raw_end += try f.readSocket(r.buffer[f.raw_end..]);
    }

    fn checkSeq(f: *FramedReader, seq: u64, count: u64) void {
        if (f.next_seq) |want| {
            if (seq > want) {
                f.skipped += seq - want;
                if (f.strict) std.debug.print("subscription {s}: {d} message(s) missing before #{d}\n", .{ f.topic, seq - want, seq });
            } else if (seq < want) {
                std.debug.print("subscription {s}: numbering went back from #{d} to #{d}\n", .{ f.topic, want, seq });
            }
        }
        f.next_seq = seq + count;
    }

    // -- on a ring
    //
    // The records are the stream's data now. The socket carries only bells, which are
    // dropped, and -- once the publisher has handed back -- the items that follow, which
    // wait in the buffer, after the exposed bytes, until the ring's last record is read.

    /// Map the ring a `to_ring` item offers. Its body is at `end`, whole.
    fn enterRing(f: *FramedReader, offer: proto.stream.RingOffer) Io.Reader.Error!void {
        const fd = f.fds.take() orelse {
            std.debug.print("subscription {s}: a ring was offered without its descriptor; reconnecting without rings\n", .{f.topic});
            f.ring_failed = true;
            return error.ReadFailed;
        };
        defer _ = std.c.close(fd);
        f.ring = ring.Reader.map(fd, offer.capacity, offer.control_bytes, offer.slot) catch |err| {
            std.debug.print("subscription {s}: cannot map the ring offered ({s}); reconnecting without rings\n", .{ f.topic, @errorName(err) });
            f.ring_failed = true;
            return error.ReadFailed;
        };
    }

    fn leaveRing(f: *FramedReader) void {
        f.ring.?.unmap();
        f.ring = null;
        f.rec = null;
    }

    /// Let the publisher reuse the current record, and wake it if it is waiting for room.
    fn releaseRecord(f: *FramedReader) void {
        const rec = f.rec.?;
        f.rec = null;
        if (f.ring.?.release(rec.next)) {
            const byte = [1]u8{1};
            _ = std.c.send(f.fd.?, &byte, 1, ring_nosignal);
        }
    }

    /// The next data record, into `rec`; or, at the hand-back, back to the socket with `ring`
    /// null. Sleeps on the socket while the ring is empty.
    fn ringNext(f: *FramedReader) Io.Reader.Error!void {
        const rr = &f.ring.?;
        while (true) {
            const found = rr.peek() catch {
                std.debug.print("subscription {s}: the ring holds what was never published; reconnecting\n", .{f.topic});
                return error.ReadFailed;
            };
            if (found) |rec| {
                if (rec.flags & ring.flag_to_socket != 0) {
                    _ = rr.release(rec.next);
                    f.leaveRing();
                    return;
                }
                if (rec.flags != 0) return error.ReadFailed;
                f.checkSeq(rec.seq, rec.count);
                f.rec = rec;
                f.rec_off = 0;
                return;
            }
            if (!rr.sleep()) continue;
            const waited = f.waitBell();
            rr.wake();
            try waited;
        }
    }

    /// Asleep on an empty ring: wait for a bell on the socket. A bell already there is
    /// taken; any other item means the publisher has handed back, so the ring is not empty
    /// after all -- the caller looks again.
    fn waitBell(f: *FramedReader) Io.Reader.Error!void {
        const r = &f.interface;
        if (f.raw_end - r.end >= proto.stream.header_len) {
            const h = proto.stream.Header.decode(r.buffer[r.end..][0..proto.stream.header_len]);
            if (h.kind == .bell) {
                f.cut(proto.stream.header_len);
                return;
            }
            // Data before the hand-back record would be out of order: never sent that way.
            if (f.ring.?.head() == f.ring.?.pos) {
                std.debug.print("subscription {s}: the publisher wrote to the socket before handing the ring back; reconnecting\n", .{f.topic});
                return error.ReadFailed;
            }
            return;
        }
        try f.readRaw();
    }

    /// Put `bytes` after the exposed ones, ahead of any raw socket bytes. How many fit.
    fn insertAtEnd(f: *FramedReader, bytes: []const u8) usize {
        const r = &f.interface;
        if (r.buffer.len - f.raw_end < bytes.len) f.compact();
        const n = @min(bytes.len, r.buffer.len - f.raw_end);
        if (n == 0) return 0;
        if (f.raw_end > r.end) std.mem.copyBackwards(u8, r.buffer[r.end + n .. f.raw_end + n], r.buffer[r.end..f.raw_end]);
        @memcpy(r.buffer[r.end..][0..n], bytes[0..n]);
        r.end += n;
        f.raw_end += n;
        return n;
    }

    /// Expose bytes from the ring, copied: the path for a frame that straddles records.
    /// False when the ring handed back instead.
    fn ringExpose(f: *FramedReader) Io.Reader.Error!bool {
        if (f.rec == null) try f.ringNext();
        if (f.ring == null) return false;
        const rec = f.rec.?;
        const n = f.insertAtEnd(rec.payload[f.rec_off..]);
        if (n == 0 and rec.payload.len > f.rec_off) return error.ReadFailed; // buffer full
        f.rec_off += n;
        if (f.rec_off == rec.payload.len) f.releaseRecord();
        return true;
    }

    /// On a ring with nothing buffered: the next record, for the caller to read in place.
    /// Null when the stream is on the socket, or bytes are buffered (a frame straddling
    /// records), and the caller should read through the interface.
    fn takeRecord(f: *FramedReader) Io.Reader.Error!?[]const u8 {
        const r = &f.interface;
        if (f.ring == null or r.seek != r.end or f.rec != null) return null;
        try f.ringNext();
        if (f.ring == null) return null;
        return f.rec.?.payload;
    }

    /// The caller is done with the first `used` bytes of the record `takeRecord` gave it;
    /// the rest, the start of a frame the next record finishes, goes through the buffer.
    fn finishRecord(f: *FramedReader, used: usize) void {
        if (used == f.rec.?.payload.len) {
            f.releaseRecord();
        } else {
            f.rec_off = used;
        }
    }

    /// Make progress: expose more data, or take a header or dropped bytes out. Reads the
    /// socket only when there is nothing in the buffer to do either with.
    fn advance(f: *FramedReader) Io.Reader.Error!void {
        const r = &f.interface;
        while (true) {
            if (f.ring != null) {
                if (try f.ringExpose()) return;
                continue; // handed back: the socket's items again
            }
            const raw = f.raw_end - r.end;
            if (f.drop > 0) {
                const n: usize = @intCast(@min(raw, f.drop));
                if (n > 0) {
                    f.cut(n);
                    f.drop -= n;
                    continue;
                }
            } else if (f.left > 0) {
                const n: usize = @intCast(@min(raw, f.left));
                if (n > 0) {
                    r.end += n;
                    f.left -= n;
                    return;
                }
            } else if (raw >= proto.stream.header_len) {
                const h = proto.stream.Header.decode(r.buffer[r.end..][0..proto.stream.header_len]);
                if (h.kind == .to_ring and f.fd != null and h.len == proto.stream.RingOffer.len) {
                    if (raw < proto.stream.header_len + proto.stream.RingOffer.len) {
                        try f.readRaw();
                        continue;
                    }
                    const offer = proto.stream.RingOffer.decode(r.buffer[r.end + proto.stream.header_len ..][0..proto.stream.RingOffer.len]);
                    f.cut(proto.stream.header_len + proto.stream.RingOffer.len);
                    try f.enterRing(offer);
                    continue;
                }
                f.cut(proto.stream.header_len);
                if (h.kind != .data) {
                    f.drop = h.len;
                    continue;
                }
                f.checkSeq(h.seq, h.count);
                f.left = h.len;
                if (h.len > 0) return; // progress: the header is gone
                continue;
            }
            try f.readRaw();
        }
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const f: *FramedReader = @fieldParentPtr("interface", r);
        // On a ring, nothing exposed, and the caller has room: from the record straight into
        // its memory, one copy, as from the socket below.
        if (f.ring != null and r.seek == r.end and data[0].len >= min_read) {
            if (f.rec == null) {
                try f.ringNext();
                if (f.ring == null) return 0; // handed back
            }
            const rec = f.rec.?;
            const n = @min(data[0].len, rec.payload.len - f.rec_off);
            @memcpy(data[0][0..n], rec.payload[f.rec_off..][0..n]);
            f.rec_off += n;
            if (f.rec_off == rec.payload.len) f.releaseRecord();
            return n;
        }
        // Nothing buffered, inside an item, and the caller has room: straight from the socket
        // into its memory, at most to the item's end.
        if (f.ring == null and r.seek == r.end and f.raw_end == r.end and f.left > 0 and f.drop == 0 and data[0].len >= min_read) {
            r.seek = 0;
            r.end = 0;
            f.raw_end = 0;
            const n = try f.readSocket(data[0][0..@intCast(@min(data[0].len, f.left))]);
            f.left -= n;
            return n;
        }
        try f.advance();
        return 0;
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const f: *FramedReader = @fieldParentPtr("interface", r);
        while (r.seek == r.end) try f.advance();
        const n = limit.minInt(r.end - r.seek);
        try w.writeAll(r.buffer[r.seek..][0..n]);
        r.seek += n;
        return n;
    }

    fn discard(r: *Io.Reader, limit: Io.Limit) Io.Reader.Error!usize {
        const f: *FramedReader = @fieldParentPtr("interface", r);
        while (r.seek == r.end) try f.advance();
        const n = limit.minInt(r.end - r.seek);
        r.seek += n;
        return n;
    }

    fn rebase(r: *Io.Reader, capacity: usize) Io.Reader.RebaseError!void {
        const f: *FramedReader = @fieldParentPtr("interface", r);
        f.compact();
        if (r.buffer.len - r.seek < capacity) return error.EndOfStream;
    }
};

const ring_nosignal: c_int = if (@hasDecl(std.c.MSG, "NOSIGNAL")) std.c.MSG.NOSIGNAL else 0;

// Resolve `topic` through the registry, connect to its publisher, and deliver every
// message received to `handler`. Retries resolution/connection so it tolerates the
// registry or publisher not being ready yet (e.g. the publishing node started
// later), and reconnects if the publisher goes away.
fn subscribeLoop(token: *TopicToken, handler: Qnnt.MessageHandler, context: ?*anyopaque) void {
    const topic = token.topic;
    var refusals: RefusalReport = .{};
    while (!token.stopping()) {
        const resolved = resolveTopic(topic) catch {
            if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
            continue;
        };

        const dialed = dial(&resolved) catch {
            if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
            continue;
        };
        var stream = dialed.stream;
        defer stream.close(io);

        // Tracked so shutdown -- or `removeSubscriber` on this topic -- breaks the
        // blocking read below.
        if (!trackSocketFor(token, stream.socket, .stream)) return;
        defer untrackSocketFor(token, stream.socket);

        // A line is at most the buffer it is read from, 1 KiB, on either stream: the
        // socket's for a version-1 stream, the framed reader's for version 2.
        var rbuf: [1024]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var line_buf: [1024]u8 = undefined;
        var direct = stream.reader(io, &.{});
        var framed = FramedReader.init(&direct.interface, topic, &line_buf);
        const keep = keepFor(topic);
        var reason: Reason = .{};
        // Never a ring: a line is at most 1 KiB, and rings are for large messages.
        const in: *Io.Reader = switch (openStream(topic, &stream, &reader.interface, resolved.stream, keep, false, &reason)) {
            .framed => blk: {
                framed.seed(reader.interface.buffered());
                framed.strict = keep == 0;
                break :blk &framed.interface;
            },
            .legacy => &reader.interface,
            .refused => {
                if (reason.len > 0) refusals.note(topic, &reason);
                if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
                continue;
            },
        };
        refusals.refused = false;

        var where_buf: [128]u8 = undefined;
        std.debug.print("subscribed to {s} @ {s}\n", .{ topic, describeDialed(&where_buf, &resolved, dialed.local) });

        var peer_buf: [64]u8 = undefined;
        const peer = dialedPeer(&peer_buf, &resolved, dialed.local);
        subMark(topic, true);
        emitEvent(.publisher_connected, topic, peer, 0);

        var skips: SkipReport = .{};
        while (true) {
            const msg = in.takeDelimiterInclusive('\n') catch break;
            subTouch(topic);
            handler(topic, msg, context); // delivered on this thread; msg valid only for the call
            skips.check(topic, peer, framed.skipped, false);
        }
        skips.check(topic, peer, framed.skipped, true);

        subMark(topic, false);
        emitEvent(.publisher_disconnected, topic, peer, 0);

        // Publisher closed (or we are shutting down); re-resolve and reconnect.
        if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
    }
}

/// How many topics one pattern will join before it stops joining more. A bound rather than
/// unbounded growth: a pattern like `*` against a large federated directory would otherwise
/// open a connection per topic on the whole cluster, and discovering that as memory
/// pressure is worse than being told.
pub const max_pattern_topics = 256;

/// A reasonable gap between checks for topics that have appeared since, for a caller with
/// no opinion. Cheap to poll at, because the check is the `epoch` verb -- a couple of dozen
/// bytes -- and the directory is only listed when that has moved.
pub const default_pattern_rescan_ms = 500;

/// What a pattern subscription delivers. The two flavours differ only in the handler they
/// hand each joined topic to, so they share the discovery loop rather than duplicating it.
const PatternSink = union(enum) {
    messages: Qnnt.MessageHandler,
    frames: Qnnt.FrameHandler,
};

/// Ask the registry who holds the directory and what version it is at. False if it could
/// not be reached, which a caller should treat as "no news", not as "nothing there".
fn readDirectoryEpoch(holder: *[32]u8, holder_len: *usize, epoch: *u64) bool {
    var buf: [128]u8 = undefined;
    const text = registryCommand("epoch", &buf) catch return false;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const id = it.next() orelse return false;
    const version = it.next() orelse return false;
    if (id.len > holder.len) return false;
    @memcpy(holder[0..id.len], id);
    holder_len.* = id.len;
    epoch.* = std.fmt.parseInt(u64, version, 10) catch return false;
    return true;
}

/// Subscribe to every topic matching a glob, including ones that do not exist yet.
///
/// `subscribe` takes one name and waits for it. This takes a pattern -- `*` spans any run
/// of characters, `?` exactly one -- and joins each topic that matches, now and as they
/// appear. The handler is the ordinary one and already receives the topic name as its first
/// argument, so a pattern subscriber can tell the streams apart without any new API.
///
/// It is a SEPARATE call rather than `subscribe` noticing a `*`, and deliberately so. A
/// pattern costs a poll of the registry and one connection per matching publisher, and
/// neither should be something a caller gets by accident because a topic name happened to
/// contain a star. Everyone who does not ask for this pays nothing.
///
/// Three things worth knowing before reaching for it:
///
/// **Fan-out is per publisher, not per pattern.** Matching ten topics opens ten
/// connections. A symmetric arrangement where N nodes each subscribe to the others' topics
/// is N(N-1) connections -- 6 for three nodes, 2450 for fifty. This gives the ROUTING of a
/// bus, not its economics, and `max_pattern_topics` is the backstop.
///
/// **Discovery is polled, not pushed.** A topic that appears is joined within
/// `rescan_ms`; one that already exists is joined at once. Contrast `subscribe`, which
/// retries a named topic until it shows up. A `rescan_ms` of zero joins what exists now and
/// then stops looking, which is the right shape for a one-shot capture;
/// `default_pattern_rescan_ms` is a sensible value for a caller with no opinion.
///
/// **Matching means matching.** A node's own topics match its own pattern, and it will
/// subscribe to itself. That is left alone rather than special-cased: the handler is given
/// the topic name, so a caller that wants its own traffic excluded says so in one line,
/// while a caller that wants everything -- a logger, a recorder -- would have had to fight
/// a built-in exclusion.
///
/// `pattern` must outlive the subscription, exactly as `subscribe`'s topic must.
pub fn subscribePatternRun(
    pattern: []const u8,
    handler: Qnnt.MessageHandler,
    context: ?*anyopaque,
    rescan_ms: u64,
) bool {
    return startPattern(pattern, .{ .messages = handler }, context, rescan_ms);
}

/// `subscribePattern` for TOLD frames: the same discovery, delivering to a `FrameHandler`
/// rather than to raw bytes. Everything said about the plain one applies here too.
pub fn subscribePatternFramesRun(
    pattern: []const u8,
    handler: Qnnt.FrameHandler,
    context: ?*anyopaque,
    rescan_ms: u64,
) bool {
    return startPattern(pattern, .{ .frames = handler }, context, rescan_ms);
}

fn startPattern(pattern: []const u8, sink: PatternSink, context: ?*anyopaque, rescan_ms: u64) bool {
    if (pattern.len == 0) return false;
    if (!spawnWorker(patternLoop, .{ pattern, sink, context, rescan_ms })) {
        std.debug.print("error spawning pattern subscriber for {s}\n", .{pattern});
        return false;
    }
    return true;
}

fn patternLoop(
    pattern: []const u8,
    sink: PatternSink,
    context: ?*anyopaque,
    rescan_ms: u64,
) void {
    // Joined names are duped because the listing buffer is reused on every rescan, so a
    // slice into it would be overwritten under whoever held it.
    var joined: std.ArrayList([]const u8) = .empty;
    // Both the list and the names, now that each subscription owns its own copy of the
    // topic in its token. They did not used to: a subscription borrowed this slice for its
    // whole life, and since this loop can return long before those do -- immediately, with
    // a zero rescan -- freeing here left every subscriber reading freed memory. With the
    // token owning the name that hazard is gone, and keeping these was simply a leak: one
    // name per joined topic, for the life of the node.
    defer {
        for (joined.items) |name| allocator.free(name);
        joined.deinit(allocator);
    }
    // Reserved up front, all of it, so appending can never fail mid-scan. It matters more
    // than the 4KiB costs: the list is the ONLY record of what we already joined, so a
    // failed append would re-subscribe the same topic on every rescan, for ever.
    joined.ensureTotalCapacity(allocator, max_pattern_topics) catch {
        std.debug.print("pattern {s}: out of memory, not subscribing\n", .{pattern});
        return;
    };

    var names: [max_pattern_topics][]const u8 = undefined;
    var name_buf: [64 * 1024]u8 = undefined;

    var known_holder: [32]u8 = undefined;
    var known_holder_len: usize = 0;
    var known_epoch: u64 = 0;
    var have_listed = false;
    var announced_full = false;

    while (!isShuttingDown()) {
        var holder: [32]u8 = undefined;
        var holder_len: usize = 0;
        var epoch: u64 = 0;

        // Only list when something actually changed. A new holder counts as changed: the
        // epoch is per-process, so after a failover an unchanged number means nothing.
        const readable = readDirectoryEpoch(&holder, &holder_len, &epoch);
        const moved = !have_listed or !readable or epoch != known_epoch or
            !std.mem.eql(u8, holder[0..holder_len], known_holder[0..known_holder_len]);

        if (moved) {
            const count = listTopics(&names, &name_buf) catch 0;
            for (names[0..count]) |name| {
                if (!topics.globMatch(pattern, name)) continue;
                if (alreadyJoined(joined.items, name)) continue;

                if (joined.items.len >= max_pattern_topics) {
                    if (!announced_full) {
                        std.debug.print(
                            "pattern {s}: at the {d}-topic limit, not joining more. " ++
                                "Narrow the pattern, or raise max_pattern_topics.\n",
                            .{ pattern, max_pattern_topics },
                        );
                        announced_full = true;
                    }
                    break;
                }

                const owned = allocator.dupe(u8, name) catch continue;
                const ok = switch (sink) {
                    .messages => |h| subscribeRun(owned, h, context),
                    .frames => |h| subscribeFramesRun(owned, h, context),
                };
                if (!ok) {
                    allocator.free(owned);
                    continue;
                }
                joined.appendAssumeCapacity(owned);
            }

            if (readable) {
                @memcpy(known_holder[0..holder_len], holder[0..holder_len]);
                known_holder_len = holder_len;
                known_epoch = epoch;
                have_listed = true;
            }
        }

        // Zero means look once and stop, for a caller that wants what exists now and no
        // background polling at all -- not "poll as fast as you can".
        if (rescan_ms == 0) return;
        if (!sleepMsInterruptible(rescan_ms)) return;
    }
}

fn alreadyJoined(items: []const []const u8, name: []const u8) bool {
    for (items) |held| {
        if (std.mem.eql(u8, held, name)) return true;
    }
    return false;
}

pub fn subscribeRun(topic: []const u8, handler: Qnnt.MessageHandler, context: ?*anyopaque) bool {
    const token = createTopicToken(topic, .subscriber) orelse {
        std.debug.print("error tracking subscriber {s}\n", .{topic});
        return false;
    };

    if (!spawnWorkerFor(token, subscribeLoop, .{ token, handler, context })) {
        std.debug.print("error spawning subscriber thread for {s}\n", .{topic});
        detachTopicTokenPtr(token);
        destroyTopicToken(token);
        return false;
    }
    return true;
}

/// The largest frame this node will accept, and the largest it will publish.
///
/// A declared TOLD length is 8 attacker-controlled bytes, so a receiver has to cap what one
/// frame may ask it to buffer. The cap stays; what changed is that it applies to BOTH ends.
/// A 1 MiB limit on the subscriber with no limit at all on the publisher meant a producer
/// could emit frames that every subscriber refused -- and refusing is not graceful here: the
/// read loop breaks and reconnects, straight back into the same oversized frame. One
/// oversized publisher produced an endless reconnect storm and looked, from the producer's
/// side, like everything was fine.
///
/// 16 MiB rather than 1: a 1080p depth-plus-mono frame is 6.2 MB and a 2K one is 8.2 MB, so
/// a megabyte ruled out every sensor resolution above about 786x444 regardless of frame
/// rate. Deployments that want a tighter bound can set QNNT_MAX_FRAME_BYTES.
pub const default_max_frame_bytes = 16 << 20;

var max_frame_bytes_value = std.atomic.Value(usize).init(default_max_frame_bytes);

pub fn maxFrameBytes() usize {
    return max_frame_bytes_value.load(.monotonic);
}

/// Set the cap. Both ends of this node honour it; the two ends of a LINK are two nodes, so
/// a publisher raising its own does not raise its subscribers'.
pub fn setMaxFrameBytesFn(bytes: usize) bool {
    if (bytes < 1024) return false; // below any useful frame; almost certainly a typo
    max_frame_bytes_value.store(bytes, .monotonic);
    return true;
}

/// Stack for the per-connection and per-request threads; see `spawnHandler`. 0 means the
/// std.Thread default.
var handler_stack_bytes = std.atomic.Value(usize).init(0);

/// The smallest stack a handler is given. A handler that overflows hits the guard page and
/// takes the whole process with it, so a value below what the handlers are measured to need
/// is refused rather than honoured.
pub const min_handler_stack_bytes = 128 * 1024;

/// Rounded up to the page size: macOS refuses a pthread stack that is not a whole number of
/// pages, and std.Thread asserts that the call succeeds, so an unrounded value would crash
/// the first handler rather than fail here. Refused once the node runs, like the other
/// pre-start knobs. 0 restores the default.
pub fn setHandlerStackBytesFn(bytes: usize) bool {
    if (node_running) return false;
    if (bytes != 0 and bytes < min_handler_stack_bytes) return false;
    handler_stack_bytes.store(std.mem.alignForward(usize, bytes, std.heap.pageSize()), .monotonic);
    return true;
}

pub fn handlerStackBytesFn() usize {
    return handler_stack_bytes.load(.monotonic);
}

// As `subscribeLoop`, but the stream carries TOLD frames instead of newline-delimited
// text. TOLD frames are self-delimiting, so this needs no delimiter and imposes no
// restriction on payload bytes.
//
// A topic is one or the other, not both: the framing is a property of the stream, so a
// producer publishing TOLD must be read with `subscribeFrames`, and a producer
// publishing text lines with `subscribe`.
fn subscribeFramesLoop(token: *TopicToken, handler: Qnnt.FrameHandler, context: ?*anyopaque) void {
    const topic = token.topic;

    // One buffer per subscription, reused for every frame, holding at most a frame.
    var frame_buf: std.ArrayList(u8) = .empty;
    defer frame_buf.deinit(allocator);
    var refusals: RefusalReport = .{};
    // Set once a ring could not be mapped: this subscription then stays on the socket.
    var rings_off = false;

    while (!token.stopping()) {
        const resolved = resolveTopic(topic) catch {
            if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
            continue;
        };

        const dialed = dial(&resolved) catch {
            if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
            continue;
        };
        var stream = dialed.stream;
        defer stream.close(io);

        // Tracked so shutdown -- or `removeSubscriber` on this topic -- breaks the
        // blocking frame read below.
        if (!trackSocketFor(token, stream.socket, .stream)) return;
        defer untrackSocketFor(token, stream.socket);

        // 64 KiB, not 4: a smaller buffer means a read syscall per few KiB, and over a Unix
        // socket on macOS that was the bottleneck -- 1 KiB frames went from 1.88 to 2.41 GB/s
        // with this, and TCP did not move. Measured unchanged on Linux.
        var rbuf: [64 * 1024]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        // The framed reader reads the socket into this itself, so it is the size the socket
        // reader's is: a 64 B buffer here was refilled per frame and cost a fifth of the
        // 64 B frame rate.
        var framed_buf: [64 * 1024]u8 = undefined;
        var direct = stream.reader(io, &.{});
        var framed = FramedReader.init(&direct.interface, topic, &framed_buf);
        defer framed.deinit();
        const keep = keepFor(topic);
        // A ring only over the Unix socket, which is what carries its descriptor, and only
        // for strict delivery: `keep_last` readers on a ring are a later step.
        const want_ring = ring_accept and ring.supported and dialed.local and keep == 0 and !rings_off;
        var reason: Reason = .{};
        const in: *Io.Reader = switch (openStream(topic, &stream, &reader.interface, resolved.stream, keep, want_ring, &reason)) {
            .framed => blk: {
                framed.seed(reader.interface.buffered());
                framed.strict = keep == 0;
                if (want_ring) framed.fd = stream.socket.handle;
                break :blk &framed.interface;
            },
            .legacy => &reader.interface,
            .refused => {
                if (reason.len > 0) refusals.note(topic, &reason);
                if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
                continue;
            },
        };
        refusals.refused = false;

        var where_buf: [128]u8 = undefined;
        std.debug.print("subscribed to {s} @ {s} (told)\n", .{ topic, describeDialed(&where_buf, &resolved, dialed.local) });

        var peer_buf: [64]u8 = undefined;
        const peer = dialedPeer(&peer_buf, &resolved, dialed.local);
        subMark(topic, true);
        emitEvent(.publisher_connected, topic, peer, 0);

        var skips: SkipReport = .{};
        read: while (true) {
            // On a ring the loop may never touch the socket, which is what a stop closes.
            if (token.stopping()) break;
            // A ring record's whole frames go to the handler where they lie, in shared
            // memory: no copy. Valid for the call, as always; the record is released after.
            if (framed.takeRecord() catch break) |payload| {
                var at: usize = 0;
                while (at < payload.len) {
                    const size = (Told.frameSize(payload[at..]) catch |err| {
                        std.debug.print("told read error on {s}: {}\n", .{ topic, err });
                        break :read;
                    }) orelse break; // a frame the next record finishes
                    if (size > payload.len - at) break;
                    const frame = Told.decode(payload[at..][0..size]) catch |err| {
                        std.debug.print("told read error on {s}: {}\n", .{ topic, err });
                        break :read;
                    };
                    if (frame.data.len > maxFrameBytes()) {
                        std.debug.print("told read error on {s}: {}\n", .{ topic, error.FrameTooLarge });
                        break :read;
                    }
                    subTouch(topic);
                    handler(topic, frame, context);
                    at += size;
                }
                framed.finishRecord(at);
                skips.check(topic, peer, framed.skipped, false);
                continue;
            }
            const frame = Told.readFrame(in, allocator, &frame_buf, maxFrameBytes()) catch |err| {
                // EndOfStream is the publisher going away, which is routine. Anything
                // else means the stream is not what we think it is, and silence there
                // would leave a mismatched producer looking like a dead one.
                // A ring that could not be mapped has said so already, and why.
                if (err != error.EndOfStream and !framed.ring_failed) {
                    std.debug.print("told read error on {s}: {}\n", .{ topic, err });
                }
                break;
            };
            subTouch(topic);
            handler(topic, frame, context);
            skips.check(topic, peer, framed.skipped, false);
        }
        skips.check(topic, peer, framed.skipped, true);
        if (framed.ring_failed) rings_off = true;

        subMark(topic, false);
        emitEvent(.publisher_disconnected, topic, peer, 0);

        if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
    }
}

// ---------------------------------------------------------------- buffered subscription
//
// A second delivery mode: instead of invoking a callback on the subscriber's thread,
// copy each message into a queue the application drains on its own thread.
//
// This exists for callers on the other side of a language boundary. Crossing one per
// message costs far more than the copy — a ctypes callback is microseconds against a
// ~30 ns decode — so draining a thousand at a time amortises it away. It also sidesteps
// calling into a host runtime from a thread that runtime has never heard of, which under
// CPython means acquiring the GIL from a foreign thread and having nowhere to put an
// exception. With a queue, no library thread ever calls out.
//
// One queue serves every buffered subscription, so an application has a single drain
// point; each message carries the topic it arrived on. Drain from one thread only.
//
// Message buffers are recycled rather than reallocated: `poll` swaps a ring slot's buffer
// with a staging slot's, so steady-state delivery allocates nothing.

pub const QueuedMessage = struct {
    /// The topic string handed to `subscribeQueue` — the caller's, not a copy.
    topic: []const u8,
    /// Owned by the queue and valid until the next `poll` call, which recycles it.
    data: []const u8,
    received_us: u64,
};

const QueueSlot = struct {
    topic: []const u8 = &.{},
    buf: std.ArrayList(u8) = .empty,
    received_us: u64 = 0,
};

const queue_default_capacity = 1024;

var queue_ring: []QueueSlot = &.{};
var queue_head: usize = 0;
var queue_count: usize = 0;
var queue_dropped: u64 = 0;
var queue_mutex: Io.Mutex = .init;
var queue_staging: std.ArrayList(QueueSlot) = .empty;

// Bumped on every push and used as the futex word, so a waiting drainer wakes on arrival
// rather than polling a flag.
var queue_seq: std.atomic.Value(u32) = .init(0);
// Bumped whenever `poll` takes something, for a queued receiver waiting for room.
var queue_room_seq: std.atomic.Value(u32) = .init(0);

fn queueEnsureCapacity(capacity: usize) !void {
    if (queue_ring.len >= capacity) return;

    const grown = try allocator.alloc(QueueSlot, capacity);
    // Carry the existing entries over in order, so reserving more room mid-run does not
    // reorder or drop what is already queued.
    for (grown, 0..) |*slot, i| {
        slot.* = if (i < queue_count) queue_ring[(queue_head + i) % queue_ring.len] else .{};
    }
    if (queue_ring.len > 0) allocator.free(queue_ring);
    queue_ring = grown;
    queue_head = 0;
}

/// Reserve queue room before subscribing. Optional: the first `subscribeQueue` reserves
/// `queue_default_capacity` if nothing else has.
pub fn queueReserve(capacity: usize) bool {
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);

    queueEnsureCapacity(capacity) catch return false;
    return true;
}

/// How many messages have been dropped because the queue was full. A drainer that keeps
/// up never sees this move; one that does not needs to know rather than guess.
pub fn queueDroppedCount() u64 {
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);
    return queue_dropped;
}

// The handler behind every buffered subscription. `context` is the topic slice, boxed by
// subscribeQueue, so one handler serves them all.
fn queuePush(topic: []const u8, msg: []const u8, _: ?*anyopaque) void {
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);

    if (queue_ring.len == 0) return; // never reserved; nothing to push into

    if (queue_count == queue_ring.len) {
        // Full. Drop the newest rather than the oldest: that keeps what has already been
        // accepted contiguous, so a consumer tracking sequence numbers sees a clean gap
        // at the end instead of a hole in the middle.
        queue_dropped += 1;
        return;
    }

    const slot = &queue_ring[(queue_head + queue_count) % queue_ring.len];
    slot.buf.clearRetainingCapacity();
    slot.buf.appendSlice(allocator, msg) catch {
        queue_dropped += 1;
        return;
    };
    slot.topic = topic;
    slot.received_us = @intCast(nowMicrosFn());
    queue_count += 1;

    _ = queue_seq.fetchAdd(1, .monotonic);
    io.futexWake(u32, &queue_seq.raw, 1);
}

/// Which reader a queued subscription uses. Framing is a property of the stream, not of
/// the delivery mode, so the queue has to be told: a TOLD producer read as text would be
/// chopped at every 0x0A byte inside a payload, which is not a hypothetical — it is what
/// happens the first time a buffer holds a newline.
pub const QueueMode = enum { text, frames };

/// Subscribe to `topic`, delivering into the shared queue instead of a callback. For
/// `.frames` the queued bytes are the complete TOLD frame, ready to hand to `Told.decode`.
pub fn subscribeQueueRun(topic: []const u8, mode: QueueMode) bool {
    if (!queueReserveDefault()) return false;
    return switch (mode) {
        .text => subscribeRun(topic, queuePush, null),
        .frames => subscribeFramesRun(topic, queuePushFrame, null),
    };
}

/// `subscribeQueue` over a glob. The queued message already carries its topic, so a
/// consumer draining one queue can tell the streams apart with no extra bookkeeping --
/// which is what makes this the natural shape for the managed-runtime bindings.
pub fn subscribePatternQueueRun(pattern: []const u8, mode: QueueMode, rescan_ms: u64) bool {
    if (!queueReserveDefault()) return false;
    return switch (mode) {
        .text => subscribePatternRun(pattern, queuePush, null, rescan_ms),
        .frames => subscribePatternFramesRun(pattern, queuePushFrame, null, rescan_ms),
    };
}

/// Names queued receivers hand the queue. A queued message keeps its topic's slice until
/// the next poll, which can be after `removeReceiver` freed the receiver's own copy, so
/// each distinct name is kept here for the life of the program: bounded by how many names
/// a program receives on, as with the C binding's retained topics.
var queue_names: std.ArrayList([]const u8) = .empty;
var queue_names_mutex: Io.Mutex = .init;

fn internQueueName(name: []const u8) ?[]const u8 {
    queue_names_mutex.lockUncancelable(io);
    defer queue_names_mutex.unlock(io);
    for (queue_names.items) |n| if (std.mem.eql(u8, n, name)) return n;
    const copy = std.heap.page_allocator.dupe(u8, name) catch return null;
    queue_names.append(std.heap.page_allocator, copy) catch {
        std.heap.page_allocator.free(copy);
        return null;
    };
    return copy;
}

const QueuedRx = struct { name: []const u8, token: *TopicToken };

/// A queued receiver's handler. Unlike a subscription's, it never drops: with the queue
/// full it waits for the drainer, holding the receiver's thread, so credit stops going
/// back and the transmitters wait instead. Gives up only when the receiver is stopping.
fn rxQueuePush(_: []const u8, frame: Told.Frame, _: *const TransmitterInfo, context: ?*anyopaque) void {
    const q: *const QueuedRx = @ptrCast(@alignCast(context.?));
    while (true) {
        queue_mutex.lockUncancelable(io);
        if (queue_ring.len != 0 and queue_count < queue_ring.len) {
            queue_mutex.unlock(io);
            break;
        }
        const observed = queue_room_seq.load(.monotonic);
        queue_mutex.unlock(io);
        if (q.token.stopping()) return;
        io.futexWaitTimeout(u32, &queue_room_seq.raw, observed, .{ .duration = .{
            .raw = Io.Duration.fromMilliseconds(50),
            .clock = .awake,
        } }) catch {};
    }
    // Only the drainer takes from the queue and only receivers wait for room, so the slot
    // found is still there unless a subscription filled it meanwhile, which then counts
    // as that subscription's drop, not this message's: push again until it lands.
    while (!queuePushIfRoom(q.name, frame.raw)) {
        if (q.token.stopping()) return;
        sleepMsFn(1);
    }
}

fn queuePushIfRoom(topic: []const u8, msg: []const u8) bool {
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);
    if (queue_ring.len == 0 or queue_count == queue_ring.len) return false;
    const slot = &queue_ring[(queue_head + queue_count) % queue_ring.len];
    slot.buf.clearRetainingCapacity();
    slot.buf.appendSlice(allocator, msg) catch return false;
    slot.topic = topic;
    slot.received_us = @intCast(nowMicrosFn());
    queue_count += 1;
    _ = queue_seq.fetchAdd(1, .monotonic);
    io.futexWake(u32, &queue_seq.raw, 1);
    return true;
}

/// Receive on `name` into the shared queue that `poll` drains, rather than through a
/// handler: for a caller that must not be called on a library thread. Each queued message
/// is a whole TOLD frame, with the receiver's name as its topic; who sent it is not kept.
/// Nothing is dropped for want of room: a full queue holds up the transmitters instead.
pub fn addReceiverQueueRun(name: []const u8, options: ReceiverOptions) bool {
    if (!queueReserveDefault()) return false;
    const interned = internQueueName(name) orelse return false;
    return addReceiverInner(name, options, rxQueuePush, null, interned, null);
}

fn queuePushFrame(topic: []const u8, frame: Told.Frame, context: ?*anyopaque) void {
    // Queue the whole frame, prefix included, so a consumer can decode it as it stands.
    queuePush(topic, frame.raw, context);
}

// Apply the default capacity only if nothing has been reserved. Reserving
// unconditionally would quietly override a deliberate `reserveQueue(2)` with 1024, since
// the ring only ever grows — the caller asked for a small queue precisely to feel
// backpressure early.
fn queueReserveDefault() bool {
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);

    if (queue_ring.len > 0) return true;
    queueEnsureCapacity(queue_default_capacity) catch return false;
    return true;
}

/// Move up to `out.len` messages out of the queue. Returns the slice actually filled,
/// whose `data` stays valid until the next call. `timeout_ms` of 0 never blocks and -1
/// blocks until something arrives.
pub fn queuePoll(out: []QueuedMessage, timeout_ms: i32) []QueuedMessage {
    if (out.len == 0) return out[0..0];

    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);

    if (queue_count == 0 and timeout_ms != 0) {
        // Read the sequence before unlocking so a push landing in the gap is not missed:
        // futexWaitTimeout returns immediately when the word has already moved on.
        const observed = queue_seq.load(.monotonic);
        queue_mutex.unlock(io);
        const timeout: Io.Timeout = if (timeout_ms < 0)
            .none
        else
            .{ .duration = .{
                // .awake is the monotonic clock here, the same one sleepMs uses: a
                // timeout must not be dragged around by wall-clock adjustments.
                .raw = Io.Duration.fromMilliseconds(timeout_ms),
                .clock = .awake,
            } };
        io.futexWaitTimeout(u32, &queue_seq.raw, observed, timeout) catch {};
        queue_mutex.lockUncancelable(io);
    }

    const take = @min(out.len, queue_count);
    if (take == 0) return out[0..0];

    queue_staging.ensureTotalCapacity(allocator, take) catch return out[0..0];
    while (queue_staging.items.len < take) queue_staging.appendAssumeCapacity(.{});

    for (0..take) |i| {
        const src = &queue_ring[(queue_head + i) % queue_ring.len];
        const dst = &queue_staging.items[i];

        // Swap buffers rather than copying: the ring slot inherits the staging slot's
        // buffer and its capacity, so nothing is allocated once things are warm.
        std.mem.swap(std.ArrayList(u8), &src.buf, &dst.buf);
        dst.topic = src.topic;
        dst.received_us = src.received_us;

        out[i] = .{ .topic = dst.topic, .data = dst.buf.items, .received_us = dst.received_us };
    }

    queue_head = (queue_head + take) % queue_ring.len;
    queue_count -= take;
    _ = queue_room_seq.fetchAdd(1, .monotonic);
    io.futexWake(u32, &queue_room_seq.raw, std.math.maxInt(u32));
    return out[0..take];
}

fn queueDeinit() void {
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);

    for (queue_ring) |*slot| slot.buf.deinit(allocator);
    if (queue_ring.len > 0) allocator.free(queue_ring);
    queue_ring = &.{};

    for (queue_staging.items) |*slot| slot.buf.deinit(allocator);
    queue_staging.clearAndFree(allocator);

    queue_head = 0;
    queue_count = 0;
    queue_dropped = 0;
}

pub fn subscribeFramesRun(topic: []const u8, handler: Qnnt.FrameHandler, context: ?*anyopaque) bool {
    const token = createTopicToken(topic, .subscriber) orelse {
        std.debug.print("error tracking told subscriber {s}\n", .{topic});
        return false;
    };

    if (!spawnWorkerFor(token, subscribeFramesLoop, .{ token, handler, context })) {
        std.debug.print("error spawning told subscriber thread for {s}\n", .{topic});
        detachTopicTokenPtr(token);
        destroyTopicToken(token);
        return false;
    }
    return true;
}

fn sleepMsFn(ms: u64) void {
    io.sleep(Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn sleepUsFn(us: u64) void {
    io.sleep(Io.Duration.fromMicroseconds(@intCast(us)), .awake) catch {};
}

// Wall-clock time now, in microseconds since the Unix epoch.
pub fn nowMicrosFn() i64 {
    return Io.Timestamp.now(io, .real).toMicroseconds();
}

// Ask the node to stop, from Ctrl-C or SIGTERM. An atomic store is async-signal-safe,
// which is all this does — no prints, since std.debug.print takes a lock and is not.
//
// This used to call `std.c._exit(0)`, because Io.Threaded's signal machinery swallows
// SIGINT and a node would otherwise keep holding the registry port with no standby able
// to take over. Now that stopping is a real operation, the flag is enough: workers wind
// themselves up, and the application's own `deinit` releases the port properly. It also
// stops the library from killing its host, which `_exit` inside a shared library would.
fn onShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    shutting_down.store(true, .monotonic);
}

/// Install handlers for SIGINT and SIGTERM so they request a stop. Opt-in, and never
/// called by `run()`: taking over a process's signal disposition is the host
/// application's decision, not a library's, and doing it silently would clobber a
/// handler the host had already installed — under a Python binding it would break
/// KeyboardInterrupt outright.
///
/// Call it AFTER `run()`. Io.Threaded installs its own signal setup during init, so
/// handlers registered before that get overwritten by it.
pub fn installShutdownHandlers() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}


// ---------------------------------------------------------------- internal surface
//
// The declarations below are `pub` for one reason: `federation.zig` needs them, and Zig
// has no narrower way to share state between two files of one module. They are internals,
// not API — a library user should reach for `Qnnt` and `Told` and nothing else here.
//
// Keeping them listed in one comment rather than scattering `pub` silently through the
// file makes the coupling countable, which is the point: federation touches the directory
// and its mutex, the node id, the worker and shutdown machinery, the addressing helpers,
// the reply/formatting helpers used by its `peers` output, and the SO_REUSEADDR listener.
// If that list starts growing, the split is in the wrong place.

pub fn nodeRun() bool {
    // Cleared here rather than only in nodeDeinit, so a node can be started again after
    // being stopped — which is the whole point of having a shutdown path.
    shutting_down.store(false, .monotonic);
    registry_since_us.store(0, .monotonic);
    node_running = true;
    node_runs += 1;

    // Before the allocator and the workers, so there is as little already-faulted memory
    // as possible and MCL_FUTURE covers everything that follows.
    applyMemoryLocking();

    io_impl = .init(allocator, .{});
    io = io_impl.io();

    ensureNodeId(); // needs `io` for randomness, so it cannot happen any earlier
    prepareSocketDir(); // after the id, which names the sockets; needs `io` for the sweep

    // Signal handlers are deliberately NOT installed here; see installShutdownHandlers.

    // One sweeper for subscription liveness. Cheap when the timeout is 0 (the default):
    // it wakes every 200 ms, sees no timeout set, and goes back to sleep.
    if (!spawnWorker(staleSweepRun, .{})) {
        std.debug.print("error spawning stale sweeper\n", .{});
    }

    if (!spawnWorker(registryRun, .{})) {
        std.debug.print("error spawning registry thread\n", .{});
        return false;
    }

    if (rt_priority.load(.monotonic) != 0) {
        std.debug.print("worker threads requesting SCHED_FIFO priority {d}\n", .{
            rt_priority.load(.monotonic),
        });
    }

    federation.start();

    // After the registry, whose directory it reads and writes.
    if (!junction_uplink.start()) std.debug.print("error spawning the junction uplink\n", .{});

    sleepMsFn(5);
    return true;
}

// Start publishing `topic`. `source` and `period_us` are optional and go together:
// pass both to have the library drive the topic from its own scheduler thread, or both
// null to publish manually via `publish()`. Supplying only one of the two is a caller
// mistake and is reported rather than silently ignored.
//
// The interval is given as a period in microseconds rather than a frequency, so it is
// the same unit the scheduler paces to: every rate the clock can express is reachable,
// and there is no rounding step between what the caller asks for and what it gets.
//
// A period of 0 means unpaced — publish as fast as the machine manages, with no sleep
// between ticks. That is a real mode rather than a degenerate one: the smallest
// non-zero period still sleeps every tick, and a 1 us sleep costs several microseconds
// of syscall, so 0 is measurably faster than 1. It also busies a core, hence the
// notice at startup.
pub fn publisherRun(topic: []const u8, source: ?Qnnt.SourceHandler, period_us: ?u64, context: ?*anyopaque) bool {
    if ((source == null) != (period_us == null)) {
        std.debug.print("publisher {s}: source and period must be given together\n", .{topic});
        return false;
    }

    const period = period_us orelse 0;
    if (source != null and period == 0) {
        std.debug.print("publisher {s}: unpaced (period 0), will busy one core\n", .{topic});
        // At real-time priority that stops being merely wasteful: a SCHED_FIFO thread in a
        // tight loop outranks every SCHED_OTHER thread on its core, including the ones the
        // system needs. Linux's RT throttle (sched_rt_runtime_us, 950 ms of each second by
        // default) is what keeps the machine reachable, and leaning on it is not a design.
        if (rt_priority.load(.monotonic) != 0) {
            std.debug.print(
                "publisher {s}: WARNING -- unpaced AND SCHED_FIFO priority {d}. This will " ++
                    "monopolise a core and is held back only by the kernel's RT throttle. " ++
                    "Give the publisher a period, or leave it at default priority.\n",
                .{ topic, rt_priority.load(.monotonic) },
            );
        }
    }

    const token = createTopicToken(topic, .publisher) orelse {
        std.debug.print("error tracking publisher {s}\n", .{topic});
        return false;
    };

    if (!spawnWorkerFor(token, nodePublish, .{ token, source, period, context })) {
        std.debug.print("error spawning publisher thread for {s}\n", .{topic});
        detachTopicTokenPtr(token);
        destroyTopicToken(token);
        return false;
    }
    sleepMsFn(5);
    return true;
}

// ---------------------------------------------------------------- request / reply
//
// Everything above this line is one-way: a publisher writes and whoever is listening
// reads. A procedure is the other shape -- one request, one reply, addressed to a name --
// and it needs three things pub/sub does not have.
//
// DISCOVERY is the directory, unchanged. A responder registers its endpoint exactly as a
// publisher does, which is what buys federation, expiry and the publisher port range for
// free rather than building a second naming scheme beside the first. The entry carries an
// `EntryKind` so the two cannot be confused; see the note there for why a collision that
// merely deadlocked would be the worst outcome.
//
// FRAMING is a 4-byte big-endian length and then the bytes. Deliberately not TOLD: a
// payload here is opaque to qnnt, and very often IS a TOLD frame, so imposing TOLD would
// mean either double-encoding or forbidding raw bytes. A reply prefixes its payload with
// one status byte, so "the handler refused" is distinguishable from "the handler returned
// nothing", which a bare length cannot express.
//
// LIFETIME is one connection per call. No correlation ids, no multiplexing, no
// head-of-line blocking between concurrent callers, and a dead peer is a failed connect
// rather than a request that waits for a reply that is never coming. The cost is a TCP
// handshake per call, which is why `request` is documented as a control-plane operation:
// for anything at streaming rates, publish.

/// How a request ended. Values cross the C ABI: append, never renumber.
pub const RpcStatus = enum(u8) {
    ok = 0,
    /// No such procedure in the directory, or the name is a topic rather than a procedure.
    no_procedure = 1,
    /// The procedure resolved but its host could not be reached.
    unreachable_host = 2,
    /// No reply within the timeout.
    timed_out = 3,
    /// The responder ran and declined to answer -- the handler returned null.
    refused = 4,
    /// The request or the reply was larger than `maxFrameBytes`.
    too_large = 5,
    /// Anything else: a malformed reply, a connection broken mid-exchange.
    failed = 6,
};

/// Serves one request. Returns the reply, or null to refuse -- which reaches the caller as
/// `refused`, distinct from an empty reply.
///
/// Runs on the responder's own thread, so it must be thread-safe. `request` is valid only
/// for the call. The RETURN value is written to the socket after the handler returns, so it
/// must outlive the call: a literal, a global, or heap the handler keeps alive -- never a
/// buffer on the handler's frame. Same contract as `SourceHandler`.
pub const ResponderHandlerFn = *const fn (
    procedure: []const u8,
    request: []const u8,
    context: ?*anyopaque,
) ?[]const u8;

/// Default deadline for a request that does not name one.
pub const default_request_timeout_ms: u64 = 5000;

/// How long a responder waits for a client that has connected to finish sending. A client
/// that opens a connection and then stops -- crashed, or hostile -- must not hold the
/// responder's only thread for ever.
const responder_read_timeout_ms: u64 = 5000;

/// In-flight `requestBegin` calls. Each holds a thread, so this is a real bound rather
/// than a formality: the failure it prevents is a caller looping on requestBegin against a
/// dead procedure and spawning a thread per iteration.
pub const max_pending_requests: usize = 256;

fn deadlineFrom(timeout_ms: u64) u64 {
    const now: u64 = @intCast(nowMicrosFn());
    const ms = if (timeout_ms == 0) default_request_timeout_ms else timeout_ms;
    return now +| ms *| 1000;
}

/// Fill `dest` completely, or fail. The deadline covers the whole fill, not each read, so
/// a peer dribbling one byte at a time cannot extend it indefinitely.
fn receiveExact(sock: *const net.Socket, dest: []u8, deadline_us: u64) !void {
    var filled: usize = 0;
    while (filled < dest.len) {
        const now: u64 = @intCast(nowMicrosFn());
        if (now >= deadline_us) return error.TimedOut;

        const remain_ms = (deadline_us - now + 999) / 1000;
        const timeout: Io.Timeout = .{ .duration = .{
            .raw = Io.Duration.fromMilliseconds(@intCast(@min(remain_ms, 1 << 30))),
            .clock = .awake,
        } };

        const message = sock.receiveTimeout(io, dest[filled..], timeout) catch |err| switch (err) {
            error.Timeout => return error.TimedOut,
            else => return error.Broken,
        };
        // Zero bytes with no error is the peer closing: more will never arrive, so waiting
        // out the rest of the deadline would only delay the same answer.
        if (message.data.len == 0) return error.Broken;
        filled += message.data.len;
    }
}

fn sendAll(stream: *net.Stream, bytes: []const u8) !void {
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(bytes);
}

/// `[u32 be length][body]`. The length counts the body only.
fn sendFrame(stream: *net.Stream, first: []const u8, rest: []const u8) !void {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(first.len + rest.len), .big);
    try sendAll(stream, &header);
    if (first.len != 0) try sendAll(stream, first);
    if (rest.len != 0) try sendAll(stream, rest);
}

/// Read one length-prefixed frame into `buf`, returning what it holds.
fn receiveFrame(sock: *const net.Socket, buf: *std.ArrayList(u8), deadline_us: u64) ![]u8 {
    var header: [4]u8 = undefined;
    try receiveExact(sock, &header, deadline_us);

    const len = std.mem.readInt(u32, &header, .big);
    // The length is 4 attacker-controlled bytes, so it is checked before it is trusted as
    // an allocation size -- the same rule `readFrame` follows for TOLD.
    if (len > maxFrameBytes()) return error.TooLarge;

    buf.clearRetainingCapacity();
    try buf.ensureTotalCapacity(allocator, len);
    buf.items.len = len;
    if (len != 0) try receiveExact(sock, buf.items, deadline_us);
    return buf.items;
}

// ---------------------------------------------------------------- responder side

/// Keep the registry's directory pointing at this responder. `registerLoop` for procedures:
/// the same refresh cadence and the same reason -- a registry elected after a failover has
/// to re-learn what is served here.
fn rpcRegisterLoop(token: *TopicToken, endpoint: net.IpAddress, local: LocalPath) void {
    while (!token.stopping()) {
        rpcRegisterOnce(token.topic, endpoint, local) catch {}; // registry not up yet / mid-failover
        if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
    }
}

fn rpcRegisterOnce(procedure: []const u8, endpoint: net.IpAddress, local: LocalPath) !void {
    var cmd_buf: [448]u8 = undefined;
    const command = if (local.isSet())
        try std.fmt.bufPrint(&cmd_buf, "rpc {s} tcp://{f} unix://{s}", .{ procedure, endpoint, local.slice() })
    else
        try std.fmt.bufPrint(&cmd_buf, "rpc {s} tcp://{f}", .{ procedure, endpoint });
    var reply_buf: [256]u8 = undefined;
    _ = try registryCommand(command, &reply_buf);
}

fn responderLoop(token: *TopicToken, handler: ResponderHandlerFn, context: ?*anyopaque) !void {
    const procedure = token.topic;

    var server = listenForPublisher(procedure) catch |err| {
        if (err != error.ShuttingDown) {
            std.debug.print("responder {s}: not started\n", .{procedure});
        }
        return;
    };
    defer server.deinit(io);

    if (!trackSocketFor(token, server.socket, .listener)) return;
    defer untrackSocketFor(token, server.socket);

    var endpoint: net.IpAddress = try .parse(advertiseText(), 0);
    endpoint.setPort(server.socket.address.getPort());

    // The Unix half, as for a publisher. Both loops serve through `serve_mutex`, so the
    // handler still sees one request at a time.
    var local: LocalPath = .{};
    if (listenLocal()) |listener| {
        if (spawnWorkerFor(token, localResponderLoop, .{ token, listener, handler, context })) {
            local = listener.path;
        } else {
            var unused = listener;
            unused.close();
        }
    }

    if (local.isSet()) {
        std.debug.print("responder {s} listening on tcp://{f} and unix://{s}\n", .{ procedure, endpoint, local.slice() });
    } else {
        std.debug.print("responder {s} listening on tcp://{f}\n", .{ procedure, endpoint });
    }

    if (!spawnWorkerFor(token, rpcRegisterLoop, .{ token, endpoint, local })) {
        std.debug.print("failed to spawn register loop for responder {s}\n", .{procedure});
    }

    // One buffer for the whole responder, reused per request rather than per connection.
    var request_buf: std.ArrayList(u8) = .empty;
    defer request_buf.deinit(allocator);

    while (!token.stopping()) {
        var client = server.accept(io) catch |err| {
            if (token.stopping()) return; // our own shutdown, or this procedure's
            return err;
        };
        // Unlike a publisher's subscriber list, a request connection is finished with at
        // the end of this iteration -- so it is closed here, and the waker connection that
        // `breakTopicSockets` uses to interrupt the accept is closed here too. That is safe
        // where it is not for a publisher: nothing has bound this port from a fixed range
        // and gone on to need it back within the TIME_WAIT window, because the responder
        // holding it is the thing being torn down.
        defer client.close(io);

        if (token.stopping()) return;

        token.serve_mutex.lockUncancelable(io);
        defer token.serve_mutex.unlock(io);
        serveRequest(procedure, &client, handler, context, &request_buf) catch |err| {
            // One bad client is not a reason to stop answering everyone else.
            if (err != error.Broken and err != error.TimedOut) {
                std.debug.print("responder {s}: {t}\n", .{ procedure, err });
            }
        };
    }
}

/// The Unix half of a responder. Owns the listener, so the path is unlinked when the
/// procedure stops.
fn localResponderLoop(
    token: *TopicToken,
    listener_in: LocalListener,
    handler: ResponderHandlerFn,
    context: ?*anyopaque,
) void {
    var listener = listener_in;
    defer listener.close();
    if (!trackLocalListenerFor(token, listener.server.socket, listener.path)) return;
    defer untrackSocketFor(token, listener.server.socket);

    var request_buf: std.ArrayList(u8) = .empty;
    defer request_buf.deinit(allocator);

    while (!token.stopping()) {
        var client = acceptLocal(token, &listener.server) orelse return;
        defer client.close(io);
        if (token.stopping()) return;
        widenBuffers(client.socket.handle);

        token.serve_mutex.lockUncancelable(io);
        defer token.serve_mutex.unlock(io);
        serveRequest(token.topic, &client, handler, context, &request_buf) catch |err| {
            if (err != error.Broken and err != error.TimedOut) {
                std.debug.print("responder {s}: {t}\n", .{ token.topic, err });
            }
        };
    }
}

fn serveRequest(
    procedure: []const u8,
    client: *net.Stream,
    handler: ResponderHandlerFn,
    context: ?*anyopaque,
    buf: *std.ArrayList(u8),
) !void {
    const deadline = deadlineFrom(responder_read_timeout_ms);

    const request = receiveFrame(&client.socket, buf, deadline) catch |err| {
        // A request too large to read still gets an answer, so the caller learns why
        // rather than timing out. Nothing else can be said on a broken connection.
        if (err == error.TooLarge) {
            sendFrame(client, &.{@intFromEnum(RpcStatus.too_large)}, &.{}) catch {};
        }
        return err;
    };

    if (handler(procedure, request, context)) |reply| {
        if (reply.len > maxFrameBytes()) {
            std.debug.print(
                "responder {s}: reply of {d} bytes exceeds the {d} byte cap\n",
                .{ procedure, reply.len, maxFrameBytes() },
            );
            try sendFrame(client, &.{@intFromEnum(RpcStatus.too_large)}, &.{});
            return;
        }
        try sendFrame(client, &.{@intFromEnum(RpcStatus.ok)}, reply);
    } else {
        try sendFrame(client, &.{@intFromEnum(RpcStatus.refused)}, &.{});
    }
}

/// Serve `procedure` on this node. The handler answers one request at a time; a slow
/// handler delays the next caller rather than being run concurrently, which is what makes
/// a handler that touches shared state safe to write without a lock of its own.
pub fn addResponderRun(
    procedure: []const u8,
    handler: ResponderHandlerFn,
    context: ?*anyopaque,
) bool {
    const token = createTopicToken(procedure, .responder) orelse {
        std.debug.print("error tracking responder {s}\n", .{procedure});
        return false;
    };

    if (!spawnWorkerFor(token, responderLoop, .{ token, handler, context })) {
        std.debug.print("error spawning responder thread for {s}\n", .{procedure});
        detachTopicTokenPtr(token);
        destroyTopicToken(token);
        return false;
    }
    sleepMsFn(5);
    return true;
}

/// Stop serving `procedure`: joins its threads and drops its registration. The sibling of
/// `removePublisher`, with the same guarantee and the same refusal when called from the
/// procedure's own handler.
pub fn removeResponder(procedure: []const u8) bool {
    return stopAndForget(procedure, .responder, "removeResponder");
}

// ---------------------------------------------------------------- requester side

fn resolveProcedure(procedure: []const u8) ?Resolved {
    var cmd_buf: [320]u8 = undefined;
    const command = std.fmt.bufPrint(&cmd_buf, "rpc-find {s}", .{procedure}) catch return null;
    var reply_buf: [512]u8 = undefined;
    const reply = registryCommand(command, &reply_buf) catch return null;

    // The TCP endpoint first, then a `unix://` line when the responder is on this host.
    var endpoint: ?net.IpAddress = null;
    var local: LocalPath = .{};
    var lines = std.mem.splitScalar(u8, reply, '\n');
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0 or text[0] == '#') continue;
        if (parseUnixUri(text)) |path| {
            local = path;
        } else if (endpoint == null) {
            endpoint = parseTcpUri(text) catch return null;
        }
    }
    return .{ .endpoint = endpoint orelse return null, .local = local };
}

/// One request, start to finish, on the calling thread.
///
/// The reply is written into `out` and its length returned through `out_len`. A reply
/// larger than `out` is `too_large`: the size is the caller's to choose, because the
/// library has nowhere to put a reply the caller did not make room for.
pub fn requestRun(
    procedure: []const u8,
    payload: []const u8,
    timeout_ms: u64,
    out: []u8,
    out_len: *usize,
) RpcStatus {
    out_len.* = 0;
    if (payload.len > maxFrameBytes()) return .too_large;

    const deadline = deadlineFrom(timeout_ms);
    const resolved = resolveProcedure(procedure) orelse resolved: {
        // A node whose junction uplink is still being told what the junction serves would
        // report no_procedure for a name about to be relayed here. Wait for that answer,
        // then for the relay to reach the directory.
        if (!junction_uplink.awaitProcedure(procedure, @min(timeout_ms, 3000))) return .no_procedure;
        var tries: usize = 0;
        while (tries < 50) : (tries += 1) {
            if (resolveProcedure(procedure)) |r| break :resolved r;
            sleepMsFn(20);
        }
        return .no_procedure;
    };

    const dialed = dial(&resolved) catch return .unreachable_host;
    var stream = dialed.stream;
    defer stream.close(io);

    // Tracked so a shutdown mid-request does not hold the caller until the peer answers.
    if (!trackSocket(stream.socket, .stream)) return .failed;
    defer untrackSocket(stream.socket);

    sendFrame(&stream, payload, &.{}) catch return .failed;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const frame = receiveFrame(&stream.socket, &buf, deadline) catch |err| return switch (err) {
        error.TimedOut => .timed_out,
        error.TooLarge => .too_large,
        else => .failed,
    };

    // Status byte, then the payload. A frame with neither is a responder speaking a
    // protocol this build does not know.
    if (frame.len < 1) return .failed;
    const status = statusFromWire(frame[0]);
    const body = frame[1..];
    if (status != .ok) return status;

    if (body.len > out.len) return .too_large;
    @memcpy(out[0..body.len], body);
    out_len.* = body.len;
    return .ok;
}

// ---------------------------------------------------------------- non-blocking requests
//
// `request` blocks, which is fine for a script and wrong for anything with a UI or a
// control loop: a 5 second timeout against an unreachable host freezes the caller for 5
// seconds. The non-blocking form hands the work to a thread and gives the caller a ticket.
//
// Completions are DRAINED, not delivered. A callback would have to fire on the worker's
// thread, and that is exactly the crossing `subscribeQueue` exists to avoid -- a managed
// runtime would be entered from a thread it has never seen, holding no GIL and with
// nowhere to put an exception. So `pollReplies` mirrors `poll`, down to the lifetime of
// the bytes it hands back, and the two can be drained from the same loop.

/// One completed request. `data` is owned by the library and valid until the next
/// `pollReplies` call, which recycles it -- the same contract as `QueuedMessage.data`.
pub const QueuedReply = struct {
    /// The ticket `requestBegin` returned.
    id: u64,
    status: RpcStatus,
    /// The procedure that was called, so one drain loop can serve many call sites.
    procedure: []const u8,
    data: []const u8,
};

const ReplySlot = struct {
    id: u64 = 0,
    status: RpcStatus = .failed,
    procedure: std.ArrayList(u8) = .empty,
    buf: std.ArrayList(u8) = .empty,
};

var replies_done: std.ArrayList(ReplySlot) = .empty;
var replies_staging: std.ArrayList(ReplySlot) = .empty;
var replies_mutex: Io.Mutex = .init;
var replies_seq: std.atomic.Value(u32) = .init(0);
var request_seq: Atomic64.Value = .init(0);
var requests_in_flight: std.atomic.Value(usize) = .init(0);

/// What a request worker owns for the duration of its call. Copied because the caller's
/// slices are theirs again the moment `requestBegin` returns.
const RequestJob = struct {
    id: u64,
    procedure: []u8,
    payload: []u8,
    timeout_ms: u64,
};

/// Start a request and return immediately with a ticket to match the reply against.
///
/// Returns 0 when the request could not be started at all -- out of memory, too many
/// already in flight, or the node is stopping. A 0 is never reported through
/// `pollReplies`, so a caller that checks for it has nothing else to time out.
pub fn requestBeginRun(procedure: []const u8, payload: []const u8, timeout_ms: u64) u64 {
    if (!node_running) return 0;
    if (payload.len > maxFrameBytes()) return 0;

    // Checked before the copies, so the failure path allocates nothing.
    if (requests_in_flight.load(.monotonic) >= max_pending_requests) {
        std.debug.print(
            "requestBegin {s}: {d} requests already in flight\n",
            .{ procedure, max_pending_requests },
        );
        return 0;
    }

    const job = allocator.create(RequestJob) catch return 0;
    const name = allocator.dupe(u8, procedure) catch {
        allocator.destroy(job);
        return 0;
    };
    const body = allocator.dupe(u8, payload) catch {
        allocator.free(name);
        allocator.destroy(job);
        return 0;
    };

    const id = request_seq.fetchAdd(1, .monotonic) + 1; // 0 is reserved for "not started"
    job.* = .{ .id = id, .procedure = name, .payload = body, .timeout_ms = timeout_ms };

    _ = requests_in_flight.fetchAdd(1, .monotonic);
    if (!spawnHandler(requestWorker, .{job})) {
        _ = requests_in_flight.fetchSub(1, .monotonic);
        allocator.free(body);
        allocator.free(name);
        allocator.destroy(job);
        return 0;
    }
    return id;
}

fn requestWorker(job: *RequestJob) void {
    defer {
        allocator.free(job.payload);
        allocator.free(job.procedure);
        allocator.destroy(job);
        _ = requests_in_flight.fetchSub(1, .monotonic);
    }

    // Sized to the cap rather than guessed: the worker has no caller buffer to grow into,
    // and a reply that does not fit would be reported as too_large when it is not.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var status: RpcStatus = .failed;
    var length: usize = 0;
    if (out.resize(allocator, @min(maxFrameBytes(), 1 << 20))) {
        status = requestRun(job.procedure, job.payload, job.timeout_ms, out.items, &length);
    } else |_| {
        status = .failed;
    }

    pushReply(job.id, job.procedure, status, out.items[0..length]);
}

fn pushReply(id: u64, procedure: []const u8, status: RpcStatus, data: []const u8) void {
    replies_mutex.lockUncancelable(io);
    defer replies_mutex.unlock(io);

    replies_done.ensureUnusedCapacity(allocator, 1) catch return;
    var slot: ReplySlot = .{ .id = id, .status = status };
    slot.procedure.appendSlice(allocator, procedure) catch {
        slot.procedure.deinit(allocator);
        return;
    };
    slot.buf.appendSlice(allocator, data) catch {
        slot.procedure.deinit(allocator);
        slot.buf.deinit(allocator);
        return;
    };
    replies_done.appendAssumeCapacity(slot);

    // Wake a caller parked in pollReplies, the way queuePush wakes one parked in poll.
    _ = replies_seq.fetchAdd(1, .monotonic);
    io.futexWake(u32, &replies_seq.raw, 1);

    // And wake anyone parked in `poll`, which is a deliberate widening of what that
    // sequence means: "something arrived worth looking at", not "a message arrived".
    //
    // A binding that drains both from one loop -- the Qt poller does, and any C program
    // written the same way -- blocks in `poll` waiting for messages, and only looks at
    // replies when that returns. On a node doing control-plane RPC and streaming nothing,
    // `poll` sleeps out its whole timeout every turn, so a reply that completed in a
    // millisecond waited up to 100 ms to be seen. That is two orders of magnitude added to
    // the call it was reporting.
    //
    // The waiter wakes, finds no messages, returns an empty batch and goes on to drain the
    // replies. The spurious wakeup costs a loop iteration and can only happen while
    // requests are actually completing -- a program that makes none is never woken by one.
    _ = queue_seq.fetchAdd(1, .monotonic);
    io.futexWake(u32, &queue_seq.raw, 1);
}

/// Drain completed requests. Returns the prefix of `out` that was filled.
///
/// `timeout_ms` of 0 polls and returns whatever is ready; a negative value waits until
/// something is. The slices in the results are recycled by the NEXT call, so copy anything
/// kept beyond the current batch.
pub fn pollReplies(out: []QueuedReply, timeout_ms: i32) []QueuedReply {
    if (out.len == 0) return out[0..0];

    replies_mutex.lockUncancelable(io);
    defer replies_mutex.unlock(io);

    if (replies_done.items.len == 0 and timeout_ms != 0) {
        // Read the sequence before unlocking so a completion landing in the gap is not
        // missed -- futexWaitTimeout returns at once when the word has already moved.
        const observed = replies_seq.load(.monotonic);
        replies_mutex.unlock(io);
        const timeout: Io.Timeout = if (timeout_ms < 0)
            .none
        else
            .{ .duration = .{
                .raw = Io.Duration.fromMilliseconds(timeout_ms),
                .clock = .awake,
            } };
        io.futexWaitTimeout(u32, &replies_seq.raw, observed, timeout) catch {};
        replies_mutex.lockUncancelable(io);
    }

    const take = @min(out.len, replies_done.items.len);
    if (take == 0) return out[0..0];

    // Last batch's buffers go back now rather than at the end of the previous call: that
    // is what lets the slices handed out then stay valid until this call.
    for (replies_staging.items) |*slot| {
        slot.procedure.deinit(allocator);
        slot.buf.deinit(allocator);
    }
    replies_staging.clearRetainingCapacity();
    replies_staging.ensureTotalCapacity(allocator, take) catch return out[0..0];

    for (0..take) |i| {
        replies_staging.appendAssumeCapacity(replies_done.orderedRemove(0));
        const slot = &replies_staging.items[i];
        out[i] = .{
            .id = slot.id,
            .status = slot.status,
            .procedure = slot.procedure.items,
            .data = slot.buf.items,
        };
    }
    return out[0..take];
}

/// How many `requestBegin` calls have not yet completed.
pub fn requestsInFlight() usize {
    return requests_in_flight.load(.monotonic);
}

fn repliesDeinit() void {
    replies_mutex.lockUncancelable(io);
    defer replies_mutex.unlock(io);
    for (replies_done.items) |*slot| {
        slot.procedure.deinit(allocator);
        slot.buf.deinit(allocator);
    }
    replies_done.clearAndFree(allocator);
    for (replies_staging.items) |*slot| {
        slot.procedure.deinit(allocator);
        slot.buf.deinit(allocator);
    }
    replies_staging.clearAndFree(allocator);
}

fn statusFromWire(value: u8) RpcStatus {
    return switch (value) {
        0 => .ok,
        1 => .no_procedure,
        2 => .unreachable_host,
        3 => .timed_out,
        4 => .refused,
        5 => .too_large,
        else => .failed,
    };
}

// ---------------------------------------------------------------- receive / transmit
//
// proposals/receive-transmit.md, phase 1: shared receivers, strict delivery, credit.
//
// A receiver is one thread polling its listeners and every transmitter's socket, so the
// handler sees one message at a time, as a responder's does, and the transmitters are
// served round-robin by construction: each pass hands over at most one message from each.
// Credit, not the thread, is what keeps a fast transmitter from crowding out the others:
// it can never have more than its window in flight, so its share of the passes is its
// share of the windows.
//
// A transmitter is a handle and one thread. The thread finds the receiver, holds the
// connection and reads credit; the caller's own thread writes, so a message is on the
// wire when `transmit` returns, and nothing is queued behind the caller's back.

pub const ReceiverOptions = struct {
    /// The largest message accepted; 0 means the node's `maxFrameBytes()`, and more than
    /// that is refused.
    max_bytes: u32 = 0,
    /// A schema name and version such as `arm.targets/2`, compared as an opaque string.
    /// Empty accepts any transmitter; otherwise one stating another schema, or none, is
    /// refused at connect.
    schema: []const u8 = "",
    /// Messages each transmitter may have in flight, 1 to 65535.
    credit: u16 = 32,
    /// `exclusive`: one transmitter at a time, which a higher priority takes over.
    mode: ReceiverMode = .shared,
    /// Exclusive mode: how long the holder may be silent, sending neither messages nor
    /// heartbeats, before it loses the input and `lease_expired` is emitted. 10 ms to
    /// 10 minutes.
    lease_ms: u32 = 500,
    /// `keep_last`: transmitters never wait for credit. Each holds its newest `keep`
    /// messages while it has none, dropping older ones, and sends those once credit comes;
    /// the receiver sees the gaps and reports them with `messages_skipped`. For an input
    /// that wants the latest value, such as a setpoint.
    delivery: Delivery = .strict,
    /// `keep_last`: how many of the newest messages a transmitter holds, 1 to 1024.
    keep: u16 = 1,
};

pub const ReceiverMode = enum { shared, exclusive };

/// `strict` or `keep_last`, for receivers and transmitters as for subscriptions.
pub const Delivery = proto.stream.Delivery;

/// Who sent a message, as a receiver's handler is told. Borrowed for the call.
pub const TransmitterInfo = struct {
    /// This connection, unique on this node while it runs. A transmitter that reconnects
    /// gets a new one.
    id: u64,
    /// The transmitter's address over TCP, "unix" over a Unix socket.
    peer: []const u8,
    priority: u8,
    /// The message's number on its connection, from 1, with no gaps.
    seq: u64,
};

/// Runs on the receiver's thread, one message at a time across all its transmitters. The
/// frame borrows from the receiver's buffer and is valid for the call only. Returning is
/// what consumes the message: credit goes back to its transmitter as handlers return.
pub const ReceiverHandler = *const fn (name: []const u8, frame: Told.Frame, from: *const TransmitterInfo, context: ?*anyopaque) void;

/// How long an accepted connection may take to send its first line. Nothing waits on it:
/// the receiver polls, so a peer that says nothing costs only its socket until then.
const rx_handshake_ms: u64 = 2000;

/// Passes over the transmitters per poll round, at one message each. Bounded so new
/// connections and the stop flag are seen while a backlog drains.
const rx_passes_per_round = 64;

const schema_max = 64;

var rx_conn_ids: std.atomic.Value(u64) = .init(0);

/// No SIGPIPE from a write to a peer that has gone: MSG_NOSIGNAL on each send where the
/// system has it (`ring_nosignal`), and the socket option on Darwin, which does not.
fn noSigpipe(fd: std.c.fd_t) void {
    if (@hasDecl(std.c.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
}

/// Small writes both ways -- credit one way, small messages the other -- are the pattern
/// Nagle's algorithm and delayed acknowledgements stall on.
fn noDelay(fd: std.c.fd_t) void {
    const one: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &one, @sizeOf(c_int));
}

fn setNonBlocking(fd: std.c.fd_t) bool {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    if (flags < 0) return false;
    return std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) >= 0;
}

fn validSchema(schema: []const u8) bool {
    if (schema.len > schema_max) return false;
    for (schema) |ch| if (ch <= ' ' or ch == '=' or ch == 0x7f) return false;
    return true;
}

// -- receiver ----------------------------------------------------------------------------

const ReceiverConfig = struct {
    mode: ReceiverMode,
    lease_ms: u32,
    delivery: Delivery,
    keep: u16,
    max_bytes: u32,
    /// Owned by the receiver's thread, which frees it.
    schema: []u8,
    credit: u16,
    handler: ReceiverHandler,
    context: ?*anyopaque,
    /// A queued receiver's `QueuedRx`, which the receiver's thread frees as it ends.
    owns_context: bool = false,
    /// A junction uplink's relay of a remote receiver: told of its transmitters. Internal.
    relay: ?*const ReceiverRelay = null,

    /// Credit goes back once half the window has been consumed, so grants stay a small
    /// fraction of the traffic.
    fn grantAt(cfg: *const ReceiverConfig) u32 {
        return @max(1, cfg.credit / 2);
    }

    /// The most bytes a transmitter keeping to its window can have buffered here: every
    /// message it holds credit for, each in an item of its own, plus slack for heartbeats.
    fn bufferLimit(cfg: *const ReceiverConfig) usize {
        return @as(usize, cfg.credit) * (cfg.max_bytes + proto.stream.header_len) + 64 * 1024;
    }
};

/// How a junction uplink relays a receiver that lives behind the junction
/// (lib/junction/uplink.zig): the local receiver standing in for it reports each local
/// transmitter, so the uplink can give it a transmitter of its own at the junction, and
/// lets the junction's decisions -- busy, preempted, expired -- reach it as the remote
/// receiver's own would. Every call runs on the receiver's thread. Internal.
pub const ReceiverRelay = struct {
    ctx: ?*anyopaque,
    /// At a transmitter's handshake: a refusal (`busy ...`), or null to admit it.
    admit: *const fn (ctx: ?*anyopaque, priority: u8) ?[]const u8,
    attached: *const fn (ctx: ?*anyopaque, id: u64, priority: u8) void,
    heartbeat: *const fn (ctx: ?*anyopaque, id: u64) void,
    detached: *const fn (ctx: ?*anyopaque, id: u64) void,
    /// Asked each round of every attached transmitter: a lease-lost reason (`preempted`,
    /// `expired`) to end it with, or null.
    kick: *const fn (ctx: ?*anyopaque, id: u64) ?[]const u8,
};

const RxConn = struct {
    stream: net.Stream,
    id: u64,
    peer_buf: [64]u8 = undefined,
    peer_len: u8 = 0,
    attached: bool = false,
    dead: bool = false,
    /// The transmitter closed its end. What it sent before is still delivered: a strict
    /// transmitter may close straight after its last `transmit`, and those messages were
    /// accepted. Dropped once its buffer holds no whole message.
    ended: bool = false,
    /// Until attached: when it must have sent its line.
    deadline_us: u64,
    priority: u8 = 0,
    /// Received and not yet consumed: `buf.items[start..]`.
    buf: std.ArrayList(u8) = .empty,
    start: usize = 0,
    /// Messages left in the `data` item being consumed, which ends at `item_end`.
    item_left: u32 = 0,
    item_end: usize = 0,
    /// The number of the next message in that item.
    msg_seq: u64 = 0,
    /// Messages it may still send: its credit, as this side counts it.
    outstanding: u32 = 0,
    /// Consumed since the last grant.
    consumed: u32 = 0,
    /// The `seq` its next `data` item must carry.
    next_seq: u64 = 1,
    /// When anything last arrived from it: the holder of an exclusive receiver keeps its
    /// lease by this.
    heard_us: u64 = 0,
    /// `keep_last`: messages it skipped, seen as gaps, not yet reported, and when they last
    /// were.
    skipped: u64 = 0,
    skipped_reported_us: u64 = 0,

    fn fd(c: *const RxConn) std.c.fd_t {
        return c.stream.socket.handle;
    }

    fn peer(c: *const RxConn) []const u8 {
        return c.peer_buf[0..c.peer_len];
    }

    fn destroy(c: *RxConn) void {
        c.buf.deinit(allocator);
        c.stream.close(io);
        allocator.destroy(c);
    }

    /// All of it or nothing: a transmitter whose socket will not take a few bytes is not
    /// reading, and the receiver never waits on one.
    fn send(c: *RxConn, bytes: []const u8) bool {
        var at: usize = 0;
        while (at < bytes.len) {
            const n = std.c.send(c.fd(), bytes[at..].ptr, bytes.len - at, ring_nosignal);
            if (n > 0) {
                at += @intCast(n);
                continue;
            }
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            return false;
        }
        return true;
    }
};

fn newRxConn(stream: net.Stream, local: bool) ?*RxConn {
    const fd = stream.socket.handle;
    if (!setNonBlocking(fd)) {
        stream.close(io);
        return null;
    }
    noSigpipe(fd);
    if (local) widenBuffers(fd) else noDelay(fd);
    const c = allocator.create(RxConn) catch {
        stream.close(io);
        return null;
    };
    c.* = .{
        .stream = stream,
        .id = rx_conn_ids.fetchAdd(1, .monotonic) + 1,
        .deadline_us = @as(u64, @intCast(nowMicrosFn())) + rx_handshake_ms * 1000,
    };
    const text = if (local) "unix" else std.fmt.bufPrint(&c.peer_buf, "{f}", .{stream.socket.address}) catch "?";
    if (text.ptr != &c.peer_buf) @memcpy(c.peer_buf[0..text.len], text);
    c.peer_len = @intCast(text.len);
    return c;
}

/// Read what has arrived, without waiting. Marks the connection dead when it closed, broke,
/// or sent more than its window allows.
fn rxRead(cfg: *const ReceiverConfig, name: []const u8, c: *RxConn) void {
    if (c.ended) return;
    // Move the unconsumed bytes down once they are at most half the buffer.
    if (c.start > 0 and c.start * 2 >= c.buf.items.len) {
        const rest = c.buf.items.len - c.start;
        std.mem.copyForwards(u8, c.buf.items[0..rest], c.buf.items[c.start..]);
        c.buf.items.len = rest;
        if (c.item_left > 0) c.item_end -= c.start;
        c.start = 0;
    }
    const limit = if (c.attached) cfg.bufferLimit() else proto.stream.max_line;
    var taken: usize = 0;
    while (taken < 1 << 20) {
        c.buf.ensureUnusedCapacity(allocator, 64 * 1024) catch {
            c.dead = true;
            return;
        };
        const spare = c.buf.unusedCapacitySlice();
        const n = std.c.read(c.fd(), spare.ptr, spare.len);
        if (n > 0) {
            c.buf.items.len += @intCast(n);
            taken += @intCast(n);
            c.heard_us = @intCast(nowMicrosFn());
            if (c.buf.items.len - c.start > limit) {
                if (c.attached) std.debug.print("receiver {s}: dropped {s}: it sent past its window\n", .{ name, c.peer() });
                c.dead = true;
                return;
            }
            continue;
        }
        if (n == 0) {
            if (c.attached) c.ended = true else c.dead = true;
            return;
        }
        switch (std.posix.errno(n)) {
            .AGAIN => return,
            .INTR => continue,
            // A reset ends it as a close does: what was read before it is delivered.
            else => {
                if (c.attached) c.ended = true else c.dead = true;
                return;
            },
        }
    }
}

/// End the holder's lease: tell it why, then drop it. Its messages not yet delivered go
/// with it, since it no longer holds the input they were meant for.
fn rxLeaseLost(c: *RxConn, reason: []const u8) void {
    var item: [proto.stream.header_len + 16]u8 = undefined;
    const header = (proto.stream.Header{ .len = @intCast(reason.len), .kind = .lease_lost, .count = 0, .seq = 0 }).encode();
    @memcpy(item[0..header.len], &header);
    @memcpy(item[header.len..][0..reason.len], reason);
    _ = c.send(item[0 .. header.len + reason.len]);
    c.dead = true;
}

/// Answer an accepted connection's first line, once it has arrived.
fn rxHandshake(cfg: *const ReceiverConfig, name: []const u8, c: *RxConn, attached: *usize, holder: *?*RxConn) void {
    const pending = c.buf.items[c.start..];
    const nl = std.mem.indexOfScalar(u8, pending, '\n') orelse {
        // Nothing yet. A subscriber that predates the handshake never sends anything,
        // and is closed here once the wait is over.
        if (@as(u64, @intCast(nowMicrosFn())) >= c.deadline_us or pending.len >= proto.stream.max_line) c.dead = true;
        return;
    };
    const line = pending[0 .. nl + 1];
    c.start += nl + 1;

    var answer_buf: [proto.stream.max_line]u8 = undefined;
    var reason_buf: [proto.stream.max_line - 32]u8 = undefined;
    const t = proto.stream.Transmit.parse(line) orelse {
        // A subscriber, sent here by a directory that took this receiver for a topic: tell
        // it, so it reports a refusal instead of retrying blind. Anything else is closed.
        if (proto.stream.Hello.parse(line) != null) {
            const reason = std.fmt.bufPrint(&reason_buf, "{s} {s} is a receiver; transmit to it", .{ proto.stream.refuse_not_a_topic, name }) catch proto.stream.refuse_not_a_topic;
            _ = c.send((proto.stream.Answer{ .refuse = reason }).format(&answer_buf));
        }
        c.dead = true;
        return;
    };

    const refusal: ?[]const u8 = if (!std.mem.eql(u8, t.name, name))
        std.fmt.bufPrint(&reason_buf, "{s} this is {s}, not {s}", .{ proto.stream.refuse_not_a_receiver, name, t.name }) catch proto.stream.refuse_not_a_receiver
    else if (!std.mem.eql(u8, t.framing, "told"))
        std.fmt.bufPrint(&reason_buf, "{s} {s} takes told frames, not {s}", .{ proto.stream.refuse_framing, name, t.framing }) catch proto.stream.refuse_framing
    else if (cfg.schema.len != 0 and !std.mem.eql(u8, t.schema, cfg.schema))
        std.fmt.bufPrint(&reason_buf, "{s} {s} takes {s}, not {s}", .{ proto.stream.refuse_schema, name, cfg.schema, if (t.schema.len == 0) "a transmitter stating none" else t.schema }) catch proto.stream.refuse_schema
    else if (t.delivery != null and t.delivery.? != cfg.delivery)
        std.fmt.bufPrint(&reason_buf, "{s} {s} takes {t} delivery, not {t}", .{ proto.stream.refuse_delivery, name, cfg.delivery, t.delivery.? }) catch proto.stream.refuse_delivery
    else
        null;
    if (refusal) |reason| {
        _ = c.send((proto.stream.Answer{ .refuse = reason }).format(&answer_buf));
        c.dead = true;
        return;
    }
    if (cfg.relay) |r| if (r.admit(r.ctx, t.priority)) |reason| {
        _ = c.send((proto.stream.Answer{ .refuse = reason }).format(&answer_buf));
        c.dead = true;
        return;
    };

    // Exclusive: a higher priority takes the input over; the same or lower is refused, so
    // a holder is never preempted by a peer.
    if (cfg.mode == .exclusive) if (holder.*) |h| if (!h.dead) {
        if (t.priority <= h.priority) {
            const reason = std.fmt.bufPrint(&reason_buf, "{s} {s} is held by a transmitter of priority {d}", .{ proto.stream.refuse_busy, name, h.priority }) catch proto.stream.refuse_busy;
            _ = c.send((proto.stream.Answer{ .refuse = reason }).format(&answer_buf));
            c.dead = true;
            return;
        }
        std.debug.print("receiver {s}: {s} (priority {d}) takes over from {s} (priority {d})\n", .{ name, c.peer(), t.priority, h.peer(), h.priority });
        rxLeaseLost(h, proto.stream.lease_preempted);
    };

    const lease_ms: u32 = if (cfg.mode == .exclusive) cfg.lease_ms else 0;
    const welcome = (proto.stream.Answer{ .welcome = .{ .delivery = cfg.delivery, .keep = cfg.keep, .credit = cfg.credit, .max = cfg.max_bytes, .lease_ms = lease_ms } }).format(&answer_buf);
    if (!c.send(welcome)) {
        c.dead = true;
        return;
    }
    c.attached = true;
    c.outstanding = cfg.credit;
    // A `keep_last` transmitter numbers messages as they are made, dropped ones included,
    // and keeps counting across reconnects: its first number here is whatever it is.
    c.next_seq = if (cfg.delivery == .keep_last) 0 else 1;
    c.priority = t.priority;
    c.heard_us = @intCast(nowMicrosFn());
    if (cfg.mode == .exclusive) holder.* = c;
    attached.* += 1;
    if (cfg.relay) |r| r.attached(r.ctx, c.id, c.priority);
    emitEvent(.transmitter_attached, name, c.peer(), attached.*);
}

const RxStep = union(enum) {
    none,
    message: struct { bytes: []const u8, seq: u64 },
    violation: []const u8,
};

/// The next whole message buffered from `c`, if any. Everything a transmitter could get
/// wrong is checked here, before a byte reaches the handler.
fn rxNext(cfg: *const ReceiverConfig, c: *RxConn) RxStep {
    const header_len = proto.stream.header_len;
    while (true) {
        if (c.item_left > 0) {
            const rest = c.buf.items[c.start..c.item_end];
            const size = (Told.frameSize(rest) catch return .{ .violation = "a malformed frame" }) orelse
                return .{ .violation = "a frame cut short by its item" };
            if (size > rest.len) return .{ .violation = "a frame longer than its item" };
            if (size > cfg.max_bytes) return .{ .violation = "a message over the receiver's limit" };
            if (c.item_left == 1 and size != rest.len) return .{ .violation = "bytes after an item's last frame" };
            const seq = c.msg_seq;
            c.start += size;
            c.item_left -= 1;
            c.msg_seq += 1;
            return .{ .message = .{ .bytes = rest[0..size], .seq = seq } };
        }
        const avail = c.buf.items[c.start..];
        if (avail.len < header_len) return .none;
        const h = proto.stream.Header.decode(avail[0..header_len]);
        switch (h.kind) {
            .data => {
                if (h.count == 0) return .{ .violation = "an empty data item" };
                if (h.count > c.outstanding) return .{ .violation = "more messages than its credit" };
                switch (cfg.delivery) {
                    .strict => if (h.seq != c.next_seq) return .{ .violation = "a gap in its sequence numbers" },
                    .keep_last => if (h.seq == 0 or h.seq < c.next_seq) return .{ .violation = "sequence numbers going backwards" },
                }
                if (@as(u64, h.len) > @as(u64, h.count) * cfg.max_bytes) return .{ .violation = "an item larger than its messages can be" };
                if (avail.len < header_len + h.len) return .none;
                // Counted once the item is whole: before, this runs again on every look.
                if (c.next_seq != 0) c.skipped += h.seq -| c.next_seq;
                c.next_seq = h.seq;
                c.start += header_len;
                c.item_end = c.start + h.len;
                c.item_left = h.count;
                c.msg_seq = h.seq;
                c.outstanding -= h.count;
                c.next_seq += h.count;
            },
            .heartbeat => {
                if (h.len != 0) return .{ .violation = "a heartbeat with a body" };
                c.start += header_len;
                if (cfg.relay) |r| r.heartbeat(r.ctx, c.id);
            },
            // Kinds a transmitter has no business sending, and kinds this build does not
            // know: skipped whole, as every stream reader skips them.
            else => {
                if (h.len > cfg.max_bytes) return .{ .violation = "an oversized item of a kind a receiver does not use" };
                if (avail.len < header_len + h.len) return .none;
                c.start += header_len + h.len;
            },
        }
    }
}

/// Return what `c` has consumed as credit.
fn rxGrant(c: *RxConn) bool {
    const item = (proto.stream.Header{ .len = 0, .kind = .credit, .count = @intCast(c.consumed), .seq = 0 }).encode();
    if (!c.send(&item)) return false;
    c.outstanding += c.consumed;
    c.consumed = 0;
    return true;
}

/// Hand buffered messages to the handler, one per transmitter per pass. True if some are
/// still waiting when the round's passes run out.
fn rxDeliver(cfg: *const ReceiverConfig, name: []const u8, conns: []*RxConn, rr: *usize) bool {
    if (conns.len == 0) return false;
    var passes: usize = 0;
    while (passes < rx_passes_per_round) : (passes += 1) {
        var delivered = false;
        for (0..conns.len) |k| {
            const c = conns[(rr.* + k) % conns.len];
            if (!c.attached or c.dead) continue;
            var step = rxNext(cfg, c);
            // Nothing buffered: look at the socket again before passing it over. What it
            // sent since the round began is its turn too, and without this a transmitter
            // whose buffer ran dry mid-round would watch the others be served alone.
            if (step == .none) {
                rxRead(cfg, name, c);
                if (c.dead) continue;
                step = rxNext(cfg, c);
                // Closed and drained: what is left, if anything, is a partial item.
                if (step == .none and c.ended) {
                    c.dead = true;
                    continue;
                }
            }
            switch (step) {
                .none => {},
                .violation => |why| {
                    std.debug.print("receiver {s}: dropped {s}: {s}\n", .{ name, c.peer(), why });
                    c.dead = true;
                },
                .message => |m| {
                    const frame = Told.decode(m.bytes) catch {
                        std.debug.print("receiver {s}: dropped {s}: a frame that does not decode\n", .{ name, c.peer() });
                        c.dead = true;
                        continue;
                    };
                    delivered = true;
                    const info: TransmitterInfo = .{ .id = c.id, .peer = c.peer(), .priority = c.priority, .seq = m.seq };
                    cfg.handler(name, frame, &info, cfg.context);
                    // A slow handler is this side's slowness, not the transmitter's silence:
                    // its lease runs from when its message was taken, not from when the
                    // bytes arrived. (A junction relay's handler waits for the junction's
                    // credit, and reads nothing meanwhile, heartbeats included.)
                    c.heard_us = @max(c.heard_us, @as(u64, @intCast(nowMicrosFn())));
                    c.consumed += 1;
                    // No credit to a transmitter that has gone: the write would fail, and
                    // failing drops what it sent that is still to be delivered.
                    if (!c.ended and c.consumed >= cfg.grantAt() and !rxGrant(c)) c.dead = true;
                },
            }
        }
        // The next pass starts one further on, so no transmitter is always served first.
        rr.* +%= 1;
        if (!delivered) return false;
    }
    return true;
}

fn rxRegisterLoop(token: *TopicToken, endpoint: net.IpAddress, local: LocalPath, contract: Contract) void {
    while (!token.stopping()) {
        rxRegisterOnce(token.topic, endpoint, local, &contract) catch {}; // registry not up yet / mid-failover
        if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
    }
}

fn rxRegisterOnce(name: []const u8, endpoint: net.IpAddress, local: LocalPath, contract: *const Contract) !void {
    var cmd_buf: [768]u8 = undefined;
    const command = if (local.isSet())
        try std.fmt.bufPrint(&cmd_buf, "rx {s} tcp://{f} unix://{s} {s} {s}", .{ name, endpoint, local.slice(), proto.stream.advert_token, contract.slice() })
    else
        try std.fmt.bufPrint(&cmd_buf, "rx {s} tcp://{f} {s} {s}", .{ name, endpoint, proto.stream.advert_token, contract.slice() });
    var reply_buf: [256]u8 = undefined;
    _ = try registryCommand(command, &reply_buf);
}

fn receiverLoop(token: *TopicToken, cfg_in: ReceiverConfig) void {
    var cfg = cfg_in;
    defer allocator.free(cfg.schema);
    defer if (cfg.owns_context) allocator.destroy(@as(*QueuedRx, @ptrCast(@alignCast(cfg.context.?))));
    const name = token.topic;

    var server = listenForPublisher(name) catch |err| {
        if (err != error.ShuttingDown) std.debug.print("receiver {s}: not started\n", .{name});
        return;
    };
    defer server.deinit(io);
    if (!trackSocketFor(token, server.socket, .listener)) return;
    defer untrackSocketFor(token, server.socket);

    var endpoint: net.IpAddress = net.IpAddress.parse(advertiseText(), 0) catch return;
    endpoint.setPort(server.socket.address.getPort());

    var local_listener: ?LocalListener = listenLocal();
    defer if (local_listener) |*l| l.close();
    if (local_listener) |*l| {
        if (!trackLocalListenerFor(token, l.server.socket, l.path)) {
            l.close();
            local_listener = null;
        }
    }
    defer if (local_listener) |*l| untrackSocketFor(token, l.server.socket);

    var contract: Contract = .{};
    var token_buf: [96]u8 = undefined;
    _ = contract.append("framing=told");
    _ = contract.append(std.fmt.bufPrint(&token_buf, "max={d}", .{cfg.max_bytes}) catch "");
    _ = contract.append(std.fmt.bufPrint(&token_buf, "credit={d}", .{cfg.credit}) catch "");
    _ = contract.append(std.fmt.bufPrint(&token_buf, "mode={t}", .{cfg.mode}) catch "");
    if (cfg.mode == .exclusive) _ = contract.append(std.fmt.bufPrint(&token_buf, "lease_ms={d}", .{cfg.lease_ms}) catch "");
    _ = contract.append(std.fmt.bufPrint(&token_buf, "delivery={t}", .{cfg.delivery}) catch "");
    if (cfg.delivery == .keep_last) _ = contract.append(std.fmt.bufPrint(&token_buf, "keep={d}", .{cfg.keep}) catch "");
    if (cfg.schema.len != 0) _ = contract.append(std.fmt.bufPrint(&token_buf, "schema={s}", .{cfg.schema}) catch "");

    if (local_listener) |*l| {
        std.debug.print("receiver {s} listening on tcp://{f} and unix://{s}\n", .{ name, endpoint, l.path.slice() });
    } else {
        std.debug.print("receiver {s} listening on tcp://{f}\n", .{ name, endpoint });
    }
    const local_path: LocalPath = if (local_listener) |l| l.path else .{};
    if (!spawnWorkerFor(token, rxRegisterLoop, .{ token, endpoint, local_path, contract })) {
        std.debug.print("failed to spawn register loop for receiver {s}\n", .{name});
    }

    var conns: std.ArrayList(*RxConn) = .empty;
    var attached: usize = 0;
    defer {
        // Stopping ends every transmitter's connection, and each hears of it the same way.
        for (conns.items) |c| {
            if (c.attached) {
                attached -= 1;
                if (cfg.relay) |r| r.detached(r.ctx, c.id);
                emitEvent(.transmitter_detached, name, c.peer(), attached);
            }
            c.destroy();
        }
        conns.deinit(allocator);
    }
    var fds: std.ArrayList(std.c.pollfd) = .empty;
    defer fds.deinit(allocator);
    var rr: usize = 0;
    var backlog = false;
    // Exclusive mode: the one transmitter holding the input, while it does.
    var holder: ?*RxConn = null;
    const lease_us: u64 = @as(u64, cfg.lease_ms) * 1000;

    while (!token.stopping()) {
        fds.clearRetainingCapacity();
        fds.append(allocator, .{ .fd = server.socket.handle, .events = std.c.POLL.IN, .revents = 0 }) catch break;
        if (local_listener) |*l| fds.append(allocator, .{ .fd = l.server.socket.handle, .events = std.c.POLL.IN, .revents = 0 }) catch break;
        const first_conn = fds.items.len;
        var handshaking = false;
        var draining = false;
        for (conns.items) |c| {
            // An ended connection is only drained, from its buffer; polled, its hang-up
            // would wake every round. A negative descriptor is skipped by poll.
            fds.append(allocator, .{ .fd = if (c.ended) -1 else c.fd(), .events = std.c.POLL.IN, .revents = 0 }) catch break;
            if (!c.attached) handshaking = true;
            if (c.ended) draining = true;
        }
        if (fds.items.len != first_conn + conns.items.len) break;

        // A backlog left by the last round: look, but do not wait. A holder's lease ending
        // sooner than the usual wait is a reason to wake for it.
        var timeout: c_int = if (backlog or draining) 0 else if (handshaking) 20 else 100;
        if (holder) |h| {
            const silent = @as(u64, @intCast(nowMicrosFn())) -| h.heard_us;
            const left_ms: u64 = if (silent >= lease_us) 0 else (lease_us - silent + 999) / 1000;
            timeout = @min(timeout, @as(c_int, @intCast(@min(left_ms, 100))));
        }
        const ready = std.c.poll(fds.items.ptr, @intCast(fds.items.len), timeout);
        if (ready < 0 and std.posix.errno(ready) != .INTR) break;
        if (token.stopping()) break;

        for (conns.items, 0..) |c, i| {
            if (fds.items[first_conn + i].revents != 0) rxRead(&cfg, name, c);
        }
        if (fds.items[0].revents & std.c.POLL.IN != 0) {
            if (server.accept(io)) |stream| {
                if (newRxConn(stream, false)) |c| conns.append(allocator, c) catch c.destroy();
            } else |_| {}
        }
        if (local_listener) |*l| if (fds.items[1].revents & std.c.POLL.IN != 0) {
            if (l.server.accept(io)) |stream| {
                if (newRxConn(stream, true)) |c| conns.append(allocator, c) catch c.destroy();
            } else |_| {}
        };
        for (conns.items) |c| if (!c.attached and !c.dead) rxHandshake(&cfg, name, c, &attached, &holder);

        backlog = rxDeliver(&cfg, name, conns.items, &rr);

        // After delivery, so what the holder sent before it fell silent is not lost with it.
        if (holder) |h| if (!h.dead and @as(u64, @intCast(nowMicrosFn())) -| h.heard_us > lease_us) {
            std.debug.print("receiver {s}: {s} was silent for over {d} ms and lost the input\n", .{ name, h.peer(), cfg.lease_ms });
            rxLeaseLost(h, proto.stream.lease_expired);
            emitEvent(.lease_expired, name, h.peer(), attached -| 1);
        };
        // A relay: what the junction decided for this transmitter's stand-in there.
        if (cfg.relay) |r| for (conns.items) |c| if (c.attached and !c.dead) if (r.kick(r.ctx, c.id)) |why| rxLeaseLost(c, why);

        var i: usize = conns.items.len;
        while (i > 0) {
            i -= 1;
            const c = conns.items[i];
            if (!c.dead) {
                // At most once a second per transmitter, as for a `keep_last` subscription.
                if (c.skipped != 0) {
                    const now: u64 = @intCast(nowMicrosFn());
                    if (now -| c.skipped_reported_us >= 1_000_000) {
                        emitEvent(.messages_skipped, name, c.peer(), @intCast(@min(c.skipped, std.math.maxInt(usize))));
                        c.skipped = 0;
                        c.skipped_reported_us = now;
                    }
                }
                continue;
            }
            // And once more as it goes, for what the last report did not cover.
            if (c.skipped != 0) emitEvent(.messages_skipped, name, c.peer(), @intCast(@min(c.skipped, std.math.maxInt(usize))));
            if (holder == c) holder = null;
            _ = conns.orderedRemove(i);
            if (c.attached) {
                attached -= 1;
                if (cfg.relay) |r| r.detached(r.ctx, c.id);
                emitEvent(.transmitter_detached, name, c.peer(), attached);
            }
            c.destroy();
        }
    }
}

/// Receive on `name`: transmitters on this host and others dial it and push, never more
/// than `options.credit` messages ahead of what `handler` has consumed. False if the
/// options are out of range or the receiver could not be started; why is printed.
pub fn addReceiverRun(name: []const u8, options: ReceiverOptions, handler: ReceiverHandler, context: ?*anyopaque) bool {
    return addReceiverInner(name, options, handler, context, null, null);
}

/// A junction uplink's stand-in for a remote receiver. Internal.
pub fn addReceiverRelay(name: []const u8, options: ReceiverOptions, handler: ReceiverHandler, context: ?*anyopaque, relay: *const ReceiverRelay) bool {
    return addReceiverInner(name, options, handler, context, null, relay);
}

/// `queue_name` set: a queued receiver, whose context is made here once the token exists.
fn addReceiverInner(name: []const u8, options: ReceiverOptions, handler: ReceiverHandler, context: ?*anyopaque, queue_name: ?[]const u8, relay: ?*const ReceiverRelay) bool {
    const limit: u32 = @intCast(@min(maxFrameBytes(), std.math.maxInt(u32)));
    const max_bytes = if (options.max_bytes == 0) limit else options.max_bytes;
    if (max_bytes > limit) {
        std.debug.print("addReceiver {s}: max_bytes {d} is over this node's frame limit of {d} (QNNT_MAX_FRAME_BYTES)\n", .{ name, max_bytes, limit });
        return false;
    }
    if (options.credit == 0) {
        std.debug.print("addReceiver {s}: credit must be at least 1\n", .{name});
        return false;
    }
    if (options.delivery == .keep_last and (options.keep == 0 or options.keep > proto.stream.max_keep)) {
        std.debug.print("addReceiver {s}: keep must be 1 to {d}\n", .{ name, proto.stream.max_keep });
        return false;
    }
    if (options.mode == .exclusive and (options.lease_ms < 10 or options.lease_ms > 600_000)) {
        std.debug.print("addReceiver {s}: lease_ms must be 10 to 600000\n", .{name});
        return false;
    }
    if (!validSchema(options.schema)) {
        std.debug.print("addReceiver {s}: a schema is at most {d} printable bytes, without spaces or '='\n", .{ name, schema_max });
        return false;
    }
    const schema = allocator.dupe(u8, options.schema) catch return false;
    var cfg: ReceiverConfig = .{ .mode = options.mode, .lease_ms = options.lease_ms, .delivery = options.delivery, .keep = if (options.delivery == .keep_last) options.keep else 1, .max_bytes = max_bytes, .schema = schema, .credit = options.credit, .handler = handler, .context = context, .relay = relay };

    const token = createTopicToken(name, .receiver) orelse {
        allocator.free(schema);
        std.debug.print("error tracking receiver {s}\n", .{name});
        return false;
    };
    if (queue_name) |qn| {
        const q = allocator.create(QueuedRx) catch {
            allocator.free(schema);
            detachTopicTokenPtr(token);
            destroyTopicToken(token);
            return false;
        };
        q.* = .{ .name = qn, .token = token };
        cfg.context = q;
        cfg.owns_context = true;
    }
    if (!spawnWorkerFor(token, receiverLoop, .{ token, cfg })) {
        if (cfg.owns_context) allocator.destroy(@as(*QueuedRx, @ptrCast(@alignCast(cfg.context.?))));
        allocator.free(schema);
        std.debug.print("error spawning receiver thread for {s}\n", .{name});
        detachTopicTokenPtr(token);
        destroyTopicToken(token);
        return false;
    }
    sleepMsFn(5);
    return true;
}

/// Stop receiving on `name`: joins its thread, which closes every transmitter's
/// connection, and drops its registration. Refused from the receiver's own handler.
pub fn removeReceiver(name: []const u8) bool {
    return stopAndForget(name, .receiver, "removeReceiver");
}

// -- transmitter -------------------------------------------------------------------------

pub const TransmitterOptions = struct {
    /// The schema this transmitter's messages follow; a receiver that names one refuses a
    /// transmitter stating another, or none. Same rules as `ReceiverOptions.schema`.
    schema: []const u8 = "",
    /// For exclusive receivers: a higher priority takes the input over from the holder; the
    /// same or lower is refused while it holds it.
    priority: u8 = 0,
    /// Null, the default, follows the receiver's delivery. `strict` insists that nothing be
    /// dropped, and `keep_last` that `transmit` never wait: a receiver declaring the other
    /// refuses it.
    delivery: ?Delivery = null,
};

pub const TransmitError = error{
    /// `keep_last`: no memory to hold the message until credit comes.
    OutOfMemory,
    /// Not one TOLD frame.
    NotAFrame,
    /// Larger than the receiver accepts, or than this node's frame limit.
    TooLarge,
    /// No credit within the timeout: the receiver is behind, or there is none.
    TimedOut,
    /// The connection broke during the write; whether the receiver got it is unknown.
    Disconnected,
    /// `close` was called.
    Closed,
};

pub const TryTransmit = enum { ok, would_block, not_a_frame, too_large, disconnected, closed };

pub const Transmitter = struct {
    token: *TopicToken,
    /// Which run of the node it belongs to: a `close` after `deinit` finds its token gone.
    run: u64,
    schema: []u8,
    priority: u8,
    /// Held by a caller for the whole of `transmit`, waits included, so messages go out
    /// one at a time and in the order the calls were made.
    send_mutex: Io.Mutex = .init,
    /// Guards everything below. Never held across a wait or a write.
    mutex: Io.Mutex = .init,
    fd: ?std.c.fd_t = null,
    credit: u32 = 0,
    max_bytes: u32 = 0,
    /// The next message's number on this connection.
    seq: u64 = 1,
    /// A caller is writing on `fd`; the reader thread waits for it before closing.
    writing: bool = false,
    /// `tryTransmit` found no credit since the last grant: the next one is announced.
    starved: bool = false,
    /// The receiver's lease, if it is exclusive: silence longer than this loses the input.
    lease_ms: u32 = 0,
    /// When this side last wrote anything, message or heartbeat.
    wrote_us: u64 = 0,
    /// What the caller insists on, from the options; null follows the receiver.
    want: ?Delivery = null,
    /// The delivery in force: the receiver's, from its welcome, and before the first one
    /// what the caller asked for, else strict.
    delivery: Delivery = .strict,
    /// `keep_last`: how many of the newest messages to hold, from the welcome.
    keep: u16 = 1,
    /// `keep_last`: messages waiting for credit, oldest first, each with its number.
    held: std.ArrayList(Held) = .empty,
    /// `keep_last`: the next message's number. Given as each message is made, so the ones
    /// dropped leave gaps the receiver can count, and never reset, so the receiver can
    /// tell the order across a reconnect too.
    lossy_seq: u64 = 1,
    /// `keep_last`: messages dropped here, oldest first, because newer ones came while
    /// there was no credit.
    dropped_count: u64 = 0,
    /// The lease expired: the caller fell silent. The thread does not reconnect until the
    /// caller transmits or heartbeats again, or a silent transmitter would take the input
    /// back, lose it a lease later, and so on, with the receiver's actuator flapping.
    dormant: bool = false,
    closed: bool = false,
    /// The reader thread writes a byte here whenever credit or the connection changes; a
    /// caller waiting for credit polls the other end. A byte cannot be lost between the
    /// caller's check and its wait, which is why this is a pipe and not a condition.
    wake: [2]std.c.fd_t,

    const Held = struct { bytes: []u8, seq: u64 };

    /// Hold a message for when credit comes, dropping the oldest beyond `keep`. Under `mutex`.
    fn holdLocked(tx: *Transmitter, bytes: []const u8, seq: u64) error{OutOfMemory}!void {
        const copy = try allocator.dupe(u8, bytes);
        errdefer allocator.free(copy);
        try tx.held.ensureUnusedCapacity(allocator, 1);
        tx.trimLocked(tx.keep -| 1);
        tx.held.appendAssumeCapacity(.{ .bytes = copy, .seq = seq });
    }

    /// Drop the oldest held messages until at most `n` remain. Under `mutex`.
    fn trimLocked(tx: *Transmitter, n: usize) void {
        while (tx.held.items.len > n) {
            allocator.free(tx.held.orderedRemove(0).bytes);
            tx.dropped_count += 1;
        }
    }

    /// Send held messages while credit lasts. Called with `send_mutex` held and `mutex`
    /// not: each write releases `mutex`, as every write does.
    fn flushHeld(tx: *Transmitter) void {
        while (true) {
            tx.mutex.lockUncancelable(io);
            const fd = tx.fd orelse break;
            if (tx.credit == 0 or tx.held.items.len == 0 or tx.closed) break;
            const m = tx.held.orderedRemove(0);
            defer allocator.free(m.bytes);
            // Held before a receiver with a smaller limit took it: it cannot be sent.
            if (m.bytes.len > tx.max_bytes) {
                tx.dropped_count += 1;
                tx.mutex.unlock(io);
                continue;
            }
            tx.credit -= 1;
            const header = (proto.stream.Header{ .len = @intCast(m.bytes.len), .seq = m.seq }).encode();
            if (!tx.writeLocked(fd, &header, m.bytes)) return;
        }
        tx.mutex.unlock(io);
    }

    /// `keep_last`: send now if credit allows and nothing is waiting, else hold. Never
    /// waits. Called with both locks held; returns with `mutex` released.
    fn lossyLocked(tx: *Transmitter, bytes: []const u8) TransmitError!void {
        if (tx.fd != null and bytes.len > tx.max_bytes) {
            tx.mutex.unlock(io);
            return error.TooLarge;
        }
        const seq = tx.lossy_seq;
        tx.lossy_seq += 1;
        if (tx.fd) |fd| if (tx.credit > 0 and tx.held.items.len == 0) {
            tx.credit -= 1;
            const header = (proto.stream.Header{ .len = @intCast(bytes.len), .seq = seq }).encode();
            return if (tx.writeLocked(fd, &header, bytes)) {} else error.Disconnected;
        };
        tx.holdLocked(bytes, seq) catch |err| {
            tx.mutex.unlock(io);
            return err;
        };
        tx.mutex.unlock(io);
        tx.flushHeld();
    }

    /// The caller is active again: let a transmitter whose lease expired reconnect.
    fn wakeDormant(tx: *Transmitter) void {
        tx.mutex.lockUncancelable(io);
        tx.dormant = false;
        tx.mutex.unlock(io);
    }

    fn notify(tx: *Transmitter) void {
        const b = [1]u8{1};
        _ = std.c.write(tx.wake[1], &b, 1);
    }

    fn waitNotified(tx: *Transmitter, ms: u64) void {
        var pfd = [_]std.c.pollfd{.{ .fd = tx.wake[0], .events = std.c.POLL.IN, .revents = 0 }};
        _ = std.c.poll(&pfd, 1, @intCast(@min(ms, 1 << 30)));
        var drain: [64]u8 = undefined;
        while (std.c.read(tx.wake[0], &drain, drain.len) > 0) {}
    }

    fn checkFrame(bytes: []const u8) ?TryTransmit {
        if (bytes.len > maxFrameBytes()) return .too_large;
        const size = (Told.frameSize(bytes) catch return .not_a_frame) orelse return .not_a_frame;
        if (size != bytes.len) return .not_a_frame;
        return null;
    }

    /// Called with `mutex` held and credit available; returns with it released.
    fn sendLocked(tx: *Transmitter, fd: std.c.fd_t, bytes: []const u8) bool {
        tx.credit -= 1;
        const seq = tx.seq;
        tx.seq += 1;
        const header = (proto.stream.Header{ .len = @intCast(bytes.len), .seq = seq }).encode();
        return tx.writeLocked(fd, &header, bytes);
    }

    /// A heartbeat: keeps an exclusive receiver's lease, and uses no credit. Called with
    /// `mutex` held; returns with it released.
    fn heartbeatLocked(tx: *Transmitter, fd: std.c.fd_t) bool {
        const header = (proto.stream.Header{ .len = 0, .kind = .heartbeat, .count = 0, .seq = 0 }).encode();
        return tx.writeLocked(fd, &header, &.{});
    }

    /// Write one item, header and body in one `sendmsg`. Called with `mutex` held; releases
    /// it for the write, so the reader thread is never held up by a slow socket, and marks
    /// the write so that thread does not close the descriptor under it.
    fn writeLocked(tx: *Transmitter, fd: std.c.fd_t, header: []const u8, body: []const u8) bool {
        tx.writing = true;
        tx.mutex.unlock(io);

        var iov = [_]std.posix.iovec_const{
            .{ .base = header.ptr, .len = header.len },
            .{ .base = body.ptr, .len = body.len },
        };
        var ok = true;
        var vec: []std.posix.iovec_const = if (body.len == 0) iov[0..1] else &iov;
        while (vec.len > 0) {
            const msg: std.c.msghdr_const = .{ .name = null, .namelen = 0, .iov = vec.ptr, .iovlen = @intCast(vec.len), .control = null, .controllen = 0, .flags = 0 };
            const n = std.c.sendmsg(fd, &msg, ring_nosignal);
            if (n < 0) {
                if (std.posix.errno(n) == .INTR) continue;
                ok = false;
                break;
            }
            var sent: usize = @intCast(n);
            while (vec.len > 0 and sent >= vec[0].len) {
                sent -= vec[0].len;
                vec = vec[1..];
            }
            if (vec.len > 0) {
                vec[0].base += sent;
                vec[0].len -= sent;
            }
        }

        tx.mutex.lockUncancelable(io);
        tx.writing = false;
        if (ok) tx.wrote_us = @intCast(nowMicrosFn());
        // The reader notices a broken connection by its read failing; make sure it does.
        if (!ok) _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
        tx.mutex.unlock(io);
        return ok;
    }

    /// Send one TOLD frame.
    ///
    /// Strict: waits up to `timeout_ms` for credit, which includes waiting for a receiver
    /// to connect to. Nothing is dropped: on `TimedOut` the message was not sent, and the
    /// caller decides what to do with it.
    ///
    /// `keep_last`: never waits, and `timeout_ms` is not used. Sent now if credit allows,
    /// else held with the newest few, and sent when credit comes; the oldest beyond that
    /// are dropped (`dropped()`), and the receiver sees the gaps.
    pub fn transmit(tx: *Transmitter, bytes: []const u8, timeout_ms: u64) TransmitError!void {
        if (checkFrame(bytes)) |bad| return if (bad == .too_large) error.TooLarge else error.NotAFrame;
        tx.send_mutex.lockUncancelable(io);
        defer tx.send_mutex.unlock(io);
        tx.wakeDormant();
        const deadline = @as(u64, @intCast(nowMicrosFn())) +| timeout_ms *| 1000;
        while (true) {
            tx.mutex.lockUncancelable(io);
            if (tx.closed) {
                tx.mutex.unlock(io);
                return error.Closed;
            }
            // Checked on every pass: a wait that began strict may end on a receiver that
            // turned out to be `keep_last`.
            if (tx.delivery == .keep_last) return tx.lossyLocked(bytes);
            if (tx.fd) |fd| if (tx.credit > 0) {
                if (bytes.len > tx.max_bytes) {
                    tx.mutex.unlock(io);
                    return error.TooLarge;
                }
                return if (tx.sendLocked(fd, bytes)) {} else error.Disconnected;
            };
            const now: u64 = @intCast(nowMicrosFn());
            if (now >= deadline) {
                tx.mutex.unlock(io);
                return error.TimedOut;
            }
            // Waiting for credit is still trying to send: on an exclusive receiver it keeps
            // the lease, with a heartbeat a third of the way into it, so a slow receiver
            // does not cost the transmitter the input.
            var wait_ms = (deadline - now + 999) / 1000;
            if (tx.fd != null and tx.lease_ms != 0) {
                const every_us = @as(u64, tx.lease_ms) * 1000 / 3;
                if (now -| tx.wrote_us >= every_us) {
                    _ = tx.heartbeatLocked(tx.fd.?);
                    continue;
                }
                wait_ms = @min(wait_ms, ((tx.wrote_us + every_us) -| now + 999) / 1000);
            }
            tx.mutex.unlock(io);
            tx.waitNotified(wait_ms);
        }
    }

    /// Send one TOLD frame if credit allows it now, never waiting. `would_block` also when
    /// another thread is inside `transmit`, or no receiver is connected.
    pub fn tryTransmit(tx: *Transmitter, bytes: []const u8) TryTransmit {
        if (checkFrame(bytes)) |bad| return bad;
        tx.wakeDormant();
        if (!tx.send_mutex.tryLock()) return .would_block;
        defer tx.send_mutex.unlock(io);
        tx.mutex.lockUncancelable(io);
        if (tx.closed) {
            tx.mutex.unlock(io);
            return .closed;
        }
        if (tx.delivery == .keep_last) {
            tx.lossyLocked(bytes) catch |err| return switch (err) {
                error.TooLarge => .too_large,
                error.OutOfMemory => .would_block,
                else => .disconnected,
            };
            return .ok;
        }
        if (tx.fd) |fd| if (tx.credit > 0) {
            if (bytes.len > tx.max_bytes) {
                tx.mutex.unlock(io);
                return .too_large;
            }
            return if (tx.sendLocked(fd, bytes)) .ok else .disconnected;
        };
        tx.starved = true;
        tx.mutex.unlock(io);
        return .would_block;
    }

    /// Keep an exclusive receiver's lease while there is nothing to send. Call it more often
    /// than the lease (`lease()`), from the loop whose liveness the lease stands for: the
    /// library never sends heartbeats on its own, so a caller that hangs loses the input,
    /// which is what a lease is for. `transmit` sends them itself while it waits for
    /// credit. `would_block` when no receiver is connected or another thread is inside
    /// `transmit`, which keeps the lease itself.
    pub fn heartbeat(tx: *Transmitter) TryTransmit {
        tx.wakeDormant();
        if (!tx.send_mutex.tryLock()) return .would_block;
        defer tx.send_mutex.unlock(io);
        tx.mutex.lockUncancelable(io);
        if (tx.closed) {
            tx.mutex.unlock(io);
            return .closed;
        }
        const fd = tx.fd orelse {
            tx.mutex.unlock(io);
            return .would_block;
        };
        return if (tx.heartbeatLocked(fd)) .ok else .disconnected;
    }

    /// `keep_last`: messages dropped here because newer ones came while there was no
    /// credit. The receiver counts the same messages as gaps, except those dropped while
    /// it was not connected.
    pub fn dropped(tx: *Transmitter) u64 {
        tx.mutex.lockUncancelable(io);
        defer tx.mutex.unlock(io);
        return tx.dropped_count;
    }

    /// The connected receiver's lease in ms: 0 when it is shared, or none is connected.
    pub fn lease(tx: *Transmitter) u32 {
        tx.mutex.lockUncancelable(io);
        defer tx.mutex.unlock(io);
        return if (tx.fd != null) tx.lease_ms else 0;
    }

    /// Messages that may be sent now without waiting: 0 while no receiver is connected.
    pub fn availableCredit(tx: *Transmitter) u32 {
        tx.mutex.lockUncancelable(io);
        defer tx.mutex.unlock(io);
        return if (tx.fd != null) tx.credit else 0;
    }

    /// Whether a receiver is connected.
    pub fn connected(tx: *Transmitter) bool {
        tx.mutex.lockUncancelable(io);
        defer tx.mutex.unlock(io);
        return tx.fd != null;
    }

    /// Disconnect, stop the transmitter's thread and free it. A call blocked in `transmit`
    /// on another thread returns `Closed`. After the node's `deinit`, only frees.
    pub fn close(tx: *Transmitter) void {
        tx.mutex.lockUncancelable(io);
        tx.closed = true;
        tx.mutex.unlock(io);
        tx.notify();
        // Wait out a caller still inside `transmit`, now on its way out.
        tx.send_mutex.lockUncancelable(io);
        tx.send_mutex.unlock(io);
        if (node_running and tx.run == node_runs) {
            // Let the receiver take what was sent before the connection goes. Closing a
            // socket with credit still unread on it resets the connection, and a reset
            // can cost the receiver messages it had not yet read. So: finish sending,
            // keep reading, and wait for the receiver to close once it has them all.
            tx.mutex.lockUncancelable(io);
            if (tx.fd) |fd| _ = std.c.shutdown(fd, std.c.SHUT.WR);
            tx.mutex.unlock(io);
            const deadline = @as(u64, @intCast(nowMicrosFn())) + tx_close_linger_ms * 1000;
            while (true) {
                tx.mutex.lockUncancelable(io);
                const open = tx.fd != null;
                tx.mutex.unlock(io);
                const now: u64 = @intCast(nowMicrosFn());
                if (!open or now >= deadline) break;
                tx.waitNotified(@min(50, (deadline - now + 999) / 1000));
            }
            detachTopicTokenPtr(tx.token);
            stopTopicToken(tx.token);
            destroyTopicToken(tx.token);
        }
        _ = std.c.close(tx.wake[0]);
        _ = std.c.close(tx.wake[1]);
        for (tx.held.items) |m| allocator.free(m.bytes);
        tx.held.deinit(allocator);
        allocator.free(tx.schema);
        allocator.destroy(tx);
    }
};

fn resolveReceiver(name: []const u8) ?Resolved {
    var cmd_buf: [320]u8 = undefined;
    const command = std.fmt.bufPrint(&cmd_buf, "rx-find {s}", .{name}) catch return null;
    var reply_buf: [1024]u8 = undefined;
    const reply = registryCommand(command, &reply_buf) catch return null;
    // The TCP endpoint first, then `unix://` when the receiver is on this host; the
    // contract lines after them are for tools, since the handshake states it anyway.
    var endpoint: ?net.IpAddress = null;
    var local: LocalPath = .{};
    var lines = std.mem.splitScalar(u8, reply, '\n');
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0 or text[0] == '#') continue;
        if (std.mem.startsWith(u8, text, "error:")) return null;
        if (parseUnixUri(text)) |path| {
            local = path;
        } else if (endpoint == null and std.mem.startsWith(u8, text, "tcp://")) {
            endpoint = parseTcpUri(text) catch return null;
        }
    }
    return .{ .endpoint = endpoint orelse return null, .local = local, .stream = proto.stream.version };
}

const TxConn = struct {
    stream: net.Stream,
    credit: u32,
    max: u32,
    lease_ms: u32,
    delivery: Delivery,
    keep: u16,
    peer_buf: [64]u8 = undefined,
    peer_len: u8 = 0,

    fn peer(c: *const TxConn) []const u8 {
        return c.peer_buf[0..c.peer_len];
    }
};

/// How long a transmitter waits for the receiver's answer.
const tx_answer_ms: u64 = 3000;

/// Read the answer line, one byte at a time so nothing after it is taken: nothing follows
/// a welcome until credit, but a refusal's reason ends the connection.
fn txReadAnswer(fd: std.c.fd_t, buf: []u8) ?[]const u8 {
    const deadline = @as(u64, @intCast(nowMicrosFn())) + tx_answer_ms * 1000;
    var got: usize = 0;
    while (got < buf.len) {
        const now: u64 = @intCast(nowMicrosFn());
        if (now >= deadline) return null;
        var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
        const ready = std.c.poll(&pfd, 1, @intCast((deadline - now + 999) / 1000));
        if (ready < 0 and std.posix.errno(ready) == .INTR) continue;
        if (ready <= 0) return null;
        const n = std.c.read(fd, buf[got..].ptr, 1);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return null;
        got += 1;
        // Not an answer at all: a publisher's data, from a directory gone wrong.
        if (got == 1 and buf[0] != proto.stream.answer_marker) return buf[0..1];
        if (buf[got - 1] == '\n') return buf[0..got];
    }
    return null;
}

const TxDial = union(enum) {
    connected: TxConn,
    /// No receiver, or it could not be reached: try again later, quietly.
    absent,
    /// It answered and said no; the reason is in the buffer.
    refused: []const u8,
};

fn txConnect(tx: *Transmitter, name: []const u8, reason_buf: []u8) TxDial {
    const resolved = resolveReceiver(name) orelse return .absent;
    const dialed = dial(&resolved) catch return .absent;
    var stream = dialed.stream;
    const fd = stream.socket.handle;
    noSigpipe(fd);
    if (!dialed.local) noDelay(fd);

    var line_buf: [proto.stream.max_line]u8 = undefined;
    const line = (proto.stream.Transmit{ .name = name, .schema = tx.schema, .priority = tx.priority, .delivery = tx.want }).format(&line_buf) orelse {
        stream.close(io);
        return .{ .refused = std.fmt.bufPrint(reason_buf, "the name is too long for a handshake line", .{}) catch "" };
    };
    var at: usize = 0;
    while (at < line.len) {
        const n = std.c.send(fd, line[at..].ptr, line.len - at, ring_nosignal);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) {
            stream.close(io);
            return .absent;
        }
        at += @intCast(n);
    }

    var answer_buf: [proto.stream.max_line]u8 = undefined;
    const answer_line = txReadAnswer(fd, &answer_buf) orelse {
        stream.close(io);
        return .absent;
    };
    const answer = proto.stream.Answer.parse(answer_line) orelse {
        stream.close(io);
        return .{ .refused = std.fmt.bufPrint(reason_buf, "{s} {s} did not answer as a receiver", .{ proto.stream.refuse_not_a_receiver, name }) catch "" };
    };
    switch (answer) {
        .refuse => |reason| {
            const copy = std.fmt.bufPrint(reason_buf, "{s}", .{reason}) catch "";
            stream.close(io);
            return .{ .refused = copy };
        },
        .welcome => |w| {
            if (w.credit == 0 or w.credit > proto.stream.max_credit or w.max == 0) {
                stream.close(io);
                return .{ .refused = std.fmt.bufPrint(reason_buf, "{s} welcomed without credit", .{name}) catch "" };
            }
            var c: TxConn = .{ .stream = stream, .credit = w.credit, .max = w.max, .lease_ms = w.lease_ms, .delivery = w.delivery, .keep = @max(1, @min(w.keep, proto.stream.max_keep)) };
            var peer_buf: [64]u8 = undefined;
            const text = dialedPeer(&peer_buf, &resolved, dialed.local);
            @memcpy(c.peer_buf[0..text.len], text);
            c.peer_len = @intCast(text.len);
            return .{ .connected = c };
        },
    }
}

/// Read from the receiver until the connection ends: credit, and kinds skipped whole.
fn txReadCredit(tx: *Transmitter, name: []const u8, fd: std.c.fd_t) void {
    var header: [proto.stream.header_len]u8 = undefined;
    while (true) {
        if (!readFull(fd, &header)) return;
        const h = proto.stream.Header.decode(&header);
        if (h.kind == .credit) {
            tx.mutex.lockUncancelable(io);
            tx.credit += h.count;
            const was_starved = tx.starved;
            tx.starved = false;
            const flush = tx.delivery == .keep_last and tx.held.items.len != 0;
            tx.mutex.unlock(io);
            tx.notify();
            if (was_starved) emitEvent(.credit_available, name, "", 0);
            // Held messages go now, without waiting for the caller's next transmit: the
            // newest value is the one a setpoint receiver is waiting for. A `keep_last`
            // caller never waits holding `send_mutex`, so this takes it only briefly.
            if (flush) flushHeldFromReader(tx);
            continue;
        }
        if (h.kind == .lease_lost) {
            // The receiver closes after it; reconnecting is the ordinary loop's business.
            var reason_buf: [64]u8 = undefined;
            if (h.len > reason_buf.len or !readFull(fd, reason_buf[0..h.len])) return;
            const reason = reason_buf[0..h.len];
            std.debug.print("transmitter {s}: lost the receiver's lease ({s})\n", .{ name, reason });
            if (std.mem.eql(u8, reason, proto.stream.lease_expired)) {
                tx.mutex.lockUncancelable(io);
                tx.dormant = true;
                tx.mutex.unlock(io);
            }
            emitEvent(.lease_lost, name, reason, 0);
            continue;
        }
        // Nothing else is sent to a transmitter yet; a later receiver may, and it is
        // skipped. A body too large to be anything of the kind means a broken peer.
        if (h.len > 64 * 1024) return;
        var skip: [4096]u8 = undefined;
        var left: usize = h.len;
        while (left > 0) {
            const take = @min(left, skip.len);
            if (!readFull(fd, skip[0..take])) return;
            left -= take;
        }
    }
}

fn readFull(fd: std.c.fd_t, dest: []u8) bool {
    var got: usize = 0;
    while (got < dest.len) {
        const n = std.c.read(fd, dest[got..].ptr, dest.len - got);
        if (n > 0) {
            got += @intCast(n);
            continue;
        }
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        return false;
    }
    return true;
}

fn transmitterLoop(token: *TopicToken, tx: *Transmitter) void {
    const name = token.topic;
    var reported_refusal = false;
    while (!token.stopping()) {
        // Until the caller does something: see `dormant`. A closed transmitter never dials
        // again: `close` ends the connection by letting the receiver hang up, and redialling
        // then would attach for an instant, and at a high priority take an exclusive input
        // from its holder on the way out.
        while (true) {
            tx.mutex.lockUncancelable(io);
            const dormant = tx.dormant;
            const closed = tx.closed;
            tx.mutex.unlock(io);
            if (closed) return;
            if (!dormant) break;
            if (!sleepMsInterruptibleFor(token, 20)) return;
        }
        var reason_buf: [proto.stream.max_line]u8 = undefined;
        var conn = switch (txConnect(tx, name, &reason_buf)) {
            .connected => |c| c,
            .absent => {
                if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
                continue;
            },
            .refused => |reason| {
                // Once per run of refusals, as for a refused subscription: it keeps trying,
                // quietly, in case the receiver changes.
                if (!reported_refusal) {
                    std.debug.print("transmitter {s}: refused: {s}\n", .{ name, reason });
                    emitEvent(.transmit_refused, name, reason, 0);
                    reported_refusal = true;
                }
                if (!sleepMsInterruptibleFor(token, registry_probe_interval_ms)) return;
                continue;
            },
        };
        reported_refusal = false;
        const fd = conn.stream.socket.handle;
        if (!trackSocketFor(token, conn.stream.socket, .stream)) {
            conn.stream.close(io);
            return;
        }
        tx.mutex.lockUncancelable(io);
        tx.fd = fd;
        tx.credit = conn.credit;
        tx.max_bytes = conn.max;
        tx.lease_ms = conn.lease_ms;
        tx.wrote_us = @intCast(nowMicrosFn());
        tx.seq = 1;
        tx.delivery = conn.delivery;
        tx.keep = conn.keep;
        // What was held for a `keep_last` receiver: the newest `keep` go to this one if it
        // is `keep_last` too; a strict one numbers from 1 and cannot take them.
        tx.trimLocked(if (conn.delivery == .keep_last) conn.keep else 0);
        const flush = tx.held.items.len != 0;
        tx.mutex.unlock(io);
        tx.notify();
        if (flush) flushHeldFromReader(tx);
        std.debug.print("transmitting to {s} @ {s}\n", .{ name, conn.peer() });
        emitEvent(.receiver_attached, name, conn.peer(), 0);

        txReadCredit(tx, name, fd);

        tx.mutex.lockUncancelable(io);
        tx.credit = 0;
        // A caller mid-write finishes, or fails, first: the descriptor must not be closed,
        // and its number reused, under it.
        while (tx.writing) {
            tx.mutex.unlock(io);
            sleepMsFn(1);
            tx.mutex.lockUncancelable(io);
        }
        tx.fd = null;
        tx.mutex.unlock(io);
        untrackSocketFor(token, conn.stream.socket);
        conn.stream.close(io);
        tx.notify();
        emitEvent(.receiver_detached, name, conn.peer(), 0);
    }
}

/// How long `close` waits for the receiver to take what was sent.
const tx_close_linger_ms: u64 = 2000;

/// Send held `keep_last` messages from the reader thread. Never blocks on a `close` that
/// holds `send_mutex` while it waits for this thread: a closing transmitter sends nothing
/// more anyway.
fn flushHeldFromReader(tx: *Transmitter) void {
    while (!tx.send_mutex.tryLock()) {
        tx.mutex.lockUncancelable(io);
        const closed = tx.closed;
        tx.mutex.unlock(io);
        if (closed) return;
        sleepMsFn(1);
    }
    tx.flushHeld();
    tx.send_mutex.unlock(io);
}

/// Transmit to `name`. Returns at once with a handle: its thread finds the receiver and
/// keeps the connection, and `transmit` waits for it. Null when the options are out of
/// range or the node is not running; why is printed.
pub fn openTransmitterRun(name: []const u8, options: TransmitterOptions) ?*Transmitter {
    if (!node_running) return null;
    if (!validSchema(options.schema)) {
        std.debug.print("openTransmitter {s}: a schema is at most {d} printable bytes, without spaces or '='\n", .{ name, schema_max });
        return null;
    }
    var line_buf: [proto.stream.max_line]u8 = undefined;
    if ((proto.stream.Transmit{ .name = name, .schema = options.schema, .priority = options.priority }).format(&line_buf) == null or
        std.mem.indexOfAny(u8, name, " \t\r\n") != null or name.len == 0)
    {
        std.debug.print("openTransmitter: '{s}' is not a name a handshake line can carry\n", .{name});
        return null;
    }
    var wake: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&wake) != 0) return null;
    for (wake) |fd| {
        _ = setNonBlocking(fd);
        _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }
    const tx = allocator.create(Transmitter) catch {
        for (wake) |fd| _ = std.c.close(fd);
        return null;
    };
    const schema = allocator.dupe(u8, options.schema) catch {
        allocator.destroy(tx);
        for (wake) |fd| _ = std.c.close(fd);
        return null;
    };
    const token = createTopicToken(name, .transmitter) orelse {
        allocator.free(schema);
        allocator.destroy(tx);
        for (wake) |fd| _ = std.c.close(fd);
        return null;
    };
    tx.* = .{ .token = token, .run = node_runs, .schema = schema, .priority = options.priority, .wake = wake, .want = options.delivery, .delivery = options.delivery orelse .strict };
    if (!spawnWorkerFor(token, transmitterLoop, .{ token, tx })) {
        detachTopicTokenPtr(token);
        destroyTopicToken(token);
        allocator.free(schema);
        allocator.destroy(tx);
        for (wake) |fd| _ = std.c.close(fd);
        return null;
    }
    return tx;
}

// Stop the node and release everything it holds. Safe to call once per `nodeRun`, and a
// node may be started again afterwards.
//
// The ordering is the whole point: the workers must be *gone* before anything they touch
// is freed. Signal them, break the calls they are blocked in, join them, and only then
// tear down the maps and `io`. Doing this in the other order — which is what this
// function used to do — frees `io` out from under threads still parked in `accept`.
pub fn nodeDeinit() void {
    shutting_down.store(true, .monotonic);
    // Wakes any federation connector parked on its change futex, so shutdown does not
    // wait out an anti-entropy interval.
    federation.wakeForShutdown();
    breakLiveSockets();
    breakSubscriberStreams();
    joinWorkers();
    // The per-topic workers are not in the global list, so they are joined separately.
    // After `joinWorkers`, because a publisher's accept loop can still be spawning its
    // register loop while the global workers are winding down.
    joinTopicTokens();
    junction_uplink.stopped();

    // Past this point no worker exists, so the locks below are uncontended and only
    // taken to keep the access pattern honest.

    {
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        var it = directory.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*); // owned keys
            entry.value_ptr.peers.deinit(allocator);
            entry.value_ptr.pending.deinit(allocator);
        }
        directory.clearAndFree();
        var taps = publish_taps.keyIterator();
        while (taps.next()) |key| allocator.free(key.*);
        publish_taps.clearAndFree();
        publish_taps_count.store(0, .monotonic);
        var notes = route_notes.keyIterator();
        while (notes.next()) |key| allocator.free(key.*);
        route_notes.clearAndFree();
    }
    {
        subscribers_mutex.lockUncancelable(io);
        defer subscribers_mutex.unlock(io);
        var it = subscribers.iterator();
        while (it.next()) |entry| {
            // Close the delivery connections too. Leaving these open leaked a socket per
            // subscriber per node lifetime, which only stayed invisible because a node
            // never used to outlive its process.
            for (entry.value_ptr.items) |*node| releaseNode(node);
            entry.value_ptr.deinit(allocator);
        }
        subscribers.clearAndFree();
        topic_seq.clearAndFree();
        var hubs = lossy_hubs.valueIterator();
        while (hubs.next()) |hub| hub.*.destroy();
        lossy_hubs.clearAndFree();
        var rings = ring_topics.valueIterator();
        while (rings.next()) |rt| rt.*.destroy();
        ring_topics.clearAndFree();
    }

    {
        live_sockets_mutex.lockUncancelable(io);
        defer live_sockets_mutex.unlock(io);
        live_sockets.clearAndFree(allocator);
    }
    {
        // Keys are duped on first mark and were freed nowhere, so a node that started and
        // stopped repeatedly leaked one per subscribed topic per lifetime.
        sub_states_mutex.lockUncancelable(io);
        defer sub_states_mutex.unlock(io);
        var it = sub_states.iterator();
        while (it.next()) |entry| allocator.free(entry.key_ptr.*);
        sub_states.clearAndFree();
    }

    queueDeinit();
    repliesDeinit();

    // The event queue too. It used to outlive the node: a stop left its connection events
    // behind for the next run to drain, and once 64 had piled up a restarted node's own
    // events were dropped -- found as a test that failed only when earlier tests happened to
    // leave enough behind.
    {
        event_ring_mutex.lockUncancelable(io);
        defer event_ring_mutex.unlock(io);
        event_ring_head = 0;
        event_ring_count = 0;
        event_dropped.store(0, .monotonic);
    }

    io_impl.deinit();
    node_running = false;
}


test {
    _ = @import("./qnnt.test.zig");
    _ = @import("./topics.zig");
    _ = @import("./ring.zig");
    // Pulled in here rather than given its own build entry: federation.zig imports this
    // file, so testing it as a root would recompile and re-run the whole suite in a second
    // binary -- and both copies would race for the same test registry port.
    _ = @import("./federation.zig");
    // The microcontroller core, and its interop test against this library. Here for the
    // same reason: as roots of their own they would re-run everything above.
    _ = @import("./mcu.zig");
    _ = @import("./mcu.test.zig");
    _ = @import("./mcu_update.test.zig");
    _ = @import("./junction/junction.zig");
}

test "the directory epoch counts material changes and ignores refresh heartbeats" {
    // This is the premise the whole conditional mirror rests on. If a refresh bumped the
    // epoch, a standby's "am I current?" would be answered "no" every probe interval per
    // publisher, every full directory would be re-sent, and the cheap path would never
    // fire once. It is also why the epoch is not a digest over the entries: `version` is
    // set to `now_us` on every refresh, so anything derived from entry contents changes
    // constantly while nothing has actually happened.
    const testing = std.testing;

    try testing.expect(setRegistryPortFn(22308));
    try testing.expect(nodeRun());
    defer nodeDeinit();

    const first = try net.IpAddress.parse("127.0.0.1", 9401);
    const moved = try net.IpAddress.parse("127.0.0.1", 9402);

    const before = directory_epoch.load(.monotonic);

    // A topic appearing is a change.
    try registerTopic("epoch/one", first, node_id, .topic, .{}, 1, false);
    const after_insert = directory_epoch.load(.monotonic);
    try testing.expect(after_insert > before);

    // Refreshing it is not. This is the heartbeat every publisher sends every couple of
    // seconds, and it must be free.
    try registerTopic("epoch/one", first, node_id, .topic, .{}, 1, false);
    try registerTopic("epoch/one", first, node_id, .topic, .{}, 1, false);
    try testing.expectEqual(after_insert, directory_epoch.load(.monotonic));

    // The endpoint moving is a change: a standby holding the old address would hand
    // subscribers somewhere nothing is listening.
    try registerTopic("epoch/one", moved, node_id, .topic, .{}, 1, false);
    const after_move = directory_epoch.load(.monotonic);
    try testing.expect(after_move > after_insert);

    // And so is going away.
    try testing.expect(unregisterTopic("epoch/one"));
    try testing.expect(directory_epoch.load(.monotonic) > after_move);
}

test "route notes: listed while fresh and while the directory has the name, then gone" {
    const testing = std.testing;
    const ep = try net.IpAddress.parse("127.0.0.1", 40123);
    try registerTopic("route/a", ep, node_id, .topic, .{}, 1, false);
    try registerTopic("route/b", ep, node_id, .responder, .{}, 1, false);
    defer _ = unregisterTopic("route/a");
    defer _ = unregisterTopic("route/b");

    const ok = try clientCommand("route in jct.example:2224 route/a route/missing");
    defer allocator.free(ok.text);
    try testing.expectEqualStrings("ok\n", ok.text);
    const out = try clientCommand("route out jct.example:2224 route/b");
    allocator.free(out.text);

    const listed = try clientCommand("routes");
    defer allocator.free(listed.text);
    try testing.expect(std.mem.indexOf(u8, listed.text, "route/a in jct.example:2224\n") != null);
    try testing.expect(std.mem.indexOf(u8, listed.text, "route/b out jct.example:2224\n") != null);
    // Noted, but not in the directory: not a route to anything.
    try testing.expect(std.mem.indexOf(u8, listed.text, "route/missing") == null);

    // A note its uplink stopped refreshing is gone, without anyone removing it.
    {
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        route_notes.getPtr("route/a").?.last_us -= route_note_ttl_us + 1;
    }
    const later = try clientCommand("routes");
    defer allocator.free(later.text);
    try testing.expect(std.mem.indexOf(u8, later.text, "route/a") == null);
    try testing.expect(std.mem.indexOf(u8, later.text, "route/b out") != null);

    const bad = try clientCommand("route sideways j route/a");
    defer allocator.free(bad.text);
    try testing.expect(std.mem.startsWith(u8, bad.text, "error: usage"));

    {
        directory_mutex.lockUncancelable(io);
        defer directory_mutex.unlock(io);
        var keys = route_notes.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        route_notes.clearAndFree();
    }
}

test "a publish tap gets each message this process publishes on its topic, and only while set" {
    const testing = std.testing;
    const Seen = struct {
        var bytes: usize = 0;
        var calls: usize = 0;
        fn tap(_: ?*anyopaque, data: []const u8) void {
            bytes += data.len;
            calls += 1;
        }
    };
    setPublishTap("tap/a", .{ .call = Seen.tap, .ctx = null });
    try publishAll("tap/a", "hello");
    try publishAll("tap/other", "not this");
    try testing.expectEqual(@as(usize, 1), Seen.calls);
    try testing.expectEqual(@as(usize, 5), Seen.bytes);
    setPublishTap("tap/a", null);
    try testing.expectEqual(@as(u32, 0), publish_taps_count.load(.monotonic));
    try publishAll("tap/a", "after");
    try testing.expectEqual(@as(usize, 1), Seen.calls);
}

test "a finished worker is joined when the next one spawns, not kept until shutdown" {
    // Every publisher re-registers every couple of seconds on a fresh connection, and the
    // registry serves each connection on a worker of its own. Joined only at shutdown, those
    // finished threads kept their stacks and their slots for the life of the node: a registry
    // with ten publishers carried another ten dead threads every two seconds.
    const testing = std.testing;

    try testing.expect(setRegistryPortFn(22318));
    try testing.expect(nodeRun());
    defer nodeDeinit();

    var waited: usize = 0;
    while (registry_since_us.load(.monotonic) == 0 and waited < 3000) : (waited += 10) {
        sleepUsFn(10_000);
    }
    try testing.expect(registry_since_us.load(.monotonic) != 0);

    const before = workerCount();
    var buf: [4096]u8 = undefined;
    for (0..200) |_| _ = try registryCommand("list", &buf);

    // A handler can still be finishing the last few replies; what must not happen is one
    // retained per connection served.
    try testing.expect(workerCount() < before + 20);
}

test "a handler stack is refused below the floor, rounded to a page, and fixed once running" {
    const testing = std.testing;
    defer _ = setHandlerStackBytesFn(0);

    try testing.expect(!setHandlerStackBytesFn(4096)); // would overflow; refused, not honoured
    try testing.expectEqual(@as(usize, 0), handlerStackBytesFn());

    // Not a page multiple: macOS refuses that outright, and std.Thread asserts on the refusal.
    try testing.expect(setHandlerStackBytesFn(200_000));
    try testing.expect(handlerStackBytesFn() >= 200_000);
    try testing.expectEqual(@as(usize, 0), handlerStackBytesFn() % std.heap.pageSize());

    try testing.expect(setHandlerStackBytesFn(0));
    try testing.expectEqual(@as(usize, 0), handlerStackBytesFn());

    try testing.expect(setRegistryPortFn(22319));
    try testing.expect(nodeRun());
    defer nodeDeinit();
    try testing.expect(!setHandlerStackBytesFn(min_handler_stack_bytes));
}

fn workerCount() usize {
    workers_mutex.lockUncancelable(io);
    defer workers_mutex.unlock(io);
    return workers.items.len;
}

test "a client node declines the registry role" {
    // The opt-out for a resource-constrained host: it publishes and subscribes normally
    // but is never elected, so it never holds the whole host's directory.
    const testing = std.testing;

    try testing.expect(setRegistryRoleFn(.client));
    defer _ = setRegistryRoleFn(.candidate);
    try testing.expectEqual(RegistryRole.client, registryRoleFn());

    // Refused once a node is running, like every other pre-start knob: changing it under a
    // live node would leave the registry thread's decision and the reported role disagreeing.
    try testing.expect(setRegistryPortFn(22309));
    try testing.expect(nodeRun());
    defer nodeDeinit();
    try testing.expect(!setRegistryRoleFn(.candidate));
    try testing.expect(!setRegistryMirrorFn(false));
}

test "the framed reader yields the bare stream, however the items split it" {
    const H = proto.stream.Header;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    // A line split over two items, an item of a kind this build does not know, a message
    // that straddles items, and a body larger than the reader's buffer after a gap.
    try raw.appendSlice(a, &(H{ .len = 2, .seq = 1 }).encode());
    try raw.appendSlice(a, "ab");
    var unknown = (H{ .len = 5, .seq = 0 }).encode();
    unknown[4] = 9;
    try raw.appendSlice(a, &unknown);
    try raw.appendSlice(a, "xxxxx");
    try raw.appendSlice(a, &(H{ .len = 3, .seq = 2 }).encode());
    try raw.appendSlice(a, "c\nd");
    try raw.appendSlice(a, &(H{ .len = 2, .seq = 3 }).encode());
    try raw.appendSlice(a, "\nZ");
    try raw.appendSlice(a, &(H{ .len = 5000, .seq = 7 }).encode());
    try raw.appendNTimes(a, 'q', 5000);

    var inner: Io.Reader = .fixed(raw.items);
    var buf: [64]u8 = undefined;
    var f = FramedReader.init(&inner, "test", &buf);
    const r = &f.interface;
    try std.testing.expectEqualStrings("abc\n", try r.takeDelimiterInclusive('\n'));
    try std.testing.expectEqualStrings("d\n", try r.takeDelimiterInclusive('\n'));
    try std.testing.expectEqual(@as(u8, 'Z'), try r.takeByte());
    var body: [5000]u8 = undefined;
    try r.readSliceAll(&body);
    for (body) |b| try std.testing.expectEqual(@as(u8, 'q'), b);
    try std.testing.expectError(error.EndOfStream, r.takeByte());
    try std.testing.expectEqual(@as(u64, 3), f.skipped); // #4, #5 and #6 never came
}

test "delivery rules: globs, depths, first match wins, malformed refused whole" {
    const t = std.testing;
    const r = Rules.parse("camera/**=1, lidar/*=4 sensors/imu", true).?;
    try t.expectEqual(@as(u16, 1), r.match("camera/zed2i/depth").?.keep);
    try t.expectEqual(@as(u16, 4), r.match("lidar/rs16").?.keep);
    try t.expectEqual(@as(u16, 1), r.match("sensors/imu").?.keep);
    try t.expect(r.match("radar/front") == null);
    try t.expectEqual(@as(u16, 4), r.match("lidar/rs16/calibration").?.keep); // `*` spans `/`
    try t.expectEqual(@as(u16, 1), Rules.parse("a/** a/b=9", true).?.match("a/b").?.keep);
    try t.expectEqual(@as(usize, 0), Rules.parse("", true).?.len);
    for ([_][]const u8{ "a=0", "a=x", "=3", "a=99999" }) |bad| try t.expect(Rules.parse(bad, true) == null);
    try t.expect(Rules.parse("a=1", false) == null); // never-block rules take no depth
}
