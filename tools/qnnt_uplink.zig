//! qnnt-uplink: joins a site's qnnt federation to a junction (proposals/junction.md).
//!
//!     qnnt-uplink --junction junction.example.org:2224 --key-id site-a --key-file a.key \
//!                 --import 'site-b/*' --export 'site-a/*'
//!
//! An ordinary qnnt node on the site, built on the public API alone:
//!
//!   * **Exports.** Every topic and procedure in the site's directory that matches
//!     `--export` (default: all of it) is declared to the junction: `pub` and `serve`. A
//!     topic is subscribed to locally only while the junction says `want`, so nothing goes
//!     up that nobody wants. A call from the junction is an ordinary local request.
//!   * **Imports.** Each `--import` glob is a lazy `sub` and a `procs` at the junction. A
//!     remote topic that matches becomes a local publisher of the same name, and the
//!     junction is told `want` only while that publisher has local subscribers. A remote
//!     procedure becomes a local responder that forwards each request.
//!   * **No loops.** What it republished it never exports, and the junction never sends a
//!     party its own topics or calls.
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
const proto = qnnt.junction.proto;
const topics = qnnt.topics;
const Io = std.Io;

const usage =
    \\usage: qnnt-uplink --junction <host:port> --key-id <id> (--key <hex> | --key-file <path>) [options]
    \\
    \\  --junction <host:port>  the junction (default QNNT_JUNCTION)
    \\  --key-id <id>           this site's key id (default QNNT_JUNCTION_KEY_ID)
    \\  --key <hex>             its key (default QNNT_JUNCTION_KEY)
    \\  --key-file <path>       or a file holding it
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

    fn match(g: *const Globs, name: []const u8) bool {
        for (g.items[0..g.len]) |p| if (topics.globMatch(p, name)) return true;
        return false;
    }
};

var cfg: struct {
    host: []const u8 = "",
    port: u16 = proto.default_port,
    key_id: []const u8 = "",
    key_buf: [256]u8 = undefined,
    key: []const u8 = "",
    imports: Globs = .{},
    exports: Globs = .{},
    lines: Globs = .{},
    strict: Globs = .{},
    share: Globs = .{},
    timeout_ms: u32 = 5000,
} = .{};

const gpa = std.heap.c_allocator;

fn io() Io {
    return qnnt.io;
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
    max_frame: u32 = proto.preauth_max_frame,
    next_ch: std.atomic.Value(u32) = .init(1),
    last_rx_us: std.atomic.Value(i64) = .init(0),
    dropped: std.atomic.Value(u64) = .init(0),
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
    while (true) {
        link.mutex.lockUncancelable(io());
        while (link.queue.items.len == 0 and link.alive.load(.monotonic)) link.cond.waitUncancelable(io(), &link.mutex);
        std.mem.swap(std.ArrayList(u8), &out, &link.queue);
        link.mutex.unlock(io());
        if (!link.alive.load(.monotonic)) return;
        var off: usize = 0;
        while (off < out.items.len) {
            const n = std.c.write(link.fd, out.items[off..].ptr, out.items.len - off);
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
    std.debug.print("uplink: link to the junction lost: {s}\n", .{why});
    _ = std.c.shutdown(link.fd, std.c.SHUT.RDWR);
    link.cond.broadcast(io());
}

// ---------------------------------------------------------------- session state
//
// One mutex over all of it. The reader thread, the main loop, the library's subscription
// threads and its responder threads all touch it, briefly.

var state_mutex: Io.Mutex = .init;

const Export = struct {
    name: []u8,
    ch: u32,
    kind: enum { topic, procedure },
    framing: proto.Framing = .told,
    policy: proto.Policy = .latest,
    subscribed: bool = false,
    refused: bool = false,
    seen: bool = true,
};

const Import = struct { name: []u8, wanted: bool = false };

var exports: std.StringHashMap(*Export) = .init(gpa);
var export_by_ch: std.AutoHashMap(u32, *Export) = .init(gpa);
/// Remote topics by the channel their data arrives on.
var imports: std.AutoHashMap(u32, *Import) = .init(gpa);
/// Names this uplink republished here, which it must never export back.
var republished: std.StringHashMap(void) = .init(gpa);
/// Remote procedures served here, by name.
var imported_procs: std.StringHashMap(*ImportProc) = .init(gpa);
/// Calls from the junction: the call channel, by the local request's ticket.
var calls_by_ticket: std.AutoHashMap(u64, u32) = .init(gpa);
/// A call whose payload is the next data frame on its channel.
var call_awaiting: std.AutoHashMap(u32, *Export) = .init(gpa);
/// Requests forwarded for a local requester, by the channel of their `req`.
var forwarded: std.AutoHashMap(u32, *Forward) = .init(gpa);
/// Kinds learned from the registry, so each name is asked about once.
var kinds: std.StringHashMap(Kind) = .init(gpa);

const Kind = enum { topic, procedure, other };

fn lock() void {
    state_mutex.lockUncancelable(io());
}
fn unlock() void {
    state_mutex.unlock(io());
}

// ---------------------------------------------------------------- exports

fn onTopicText(_: []const u8, msg: []const u8, ctx: ?*anyopaque) void {
    forwardExport(@ptrCast(@alignCast(ctx.?)), msg);
}

fn onTopicFrame(_: []const u8, frame: qnnt.Told.Frame, ctx: ?*anyopaque) void {
    forwardExport(@ptrCast(@alignCast(ctx.?)), frame.raw);
}

fn forwardExport(e: *Export, msg: []const u8) void {
    if (msg.len > link.max_frame) {
        std.debug.print("uplink: a {d}-byte message on {s} is over the link's {d}-byte limit; not sent\n", .{ msg.len, e.name, link.max_frame });
        return;
    }
    _ = enqueue(.data, e.ch, msg, if (e.policy == .strict) .wait else .drop);
}

fn classify(name: []const u8) Kind {
    if (kinds.get(name)) |k| return k;
    var buf: [1024]u8 = undefined;
    var k: Kind = .other;
    var cmd: [320]u8 = undefined;
    if (Q.registryCommand(std.fmt.bufPrint(&cmd, "rpc-find {s}", .{name}) catch return .other, &buf)) |reply| {
        if (firstLineIsUri(reply)) k = .procedure;
    } else |_| {}
    if (k == .other) if (Q.registryCommand(std.fmt.bufPrint(&cmd, "sub {s}", .{name}) catch return .other, &buf)) |reply| {
        if (firstLineIsUri(reply)) k = .topic;
    } else |_| {};
    if (gpa.dupe(u8, name)) |key| kinds.put(key, k) catch gpa.free(key) else |_| {}
    return k;
}

fn firstLineIsUri(reply: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, reply, "\r\n");
    while (lines.next()) |l| {
        if (l[0] == '#') continue;
        return std.mem.startsWith(u8, l, "tcp://");
    }
    return false;
}

/// Declare what the site has and the junction has not been told of; take back what is gone.
fn syncExports() void {
    var names: [1024][]const u8 = undefined;
    var name_buf: [64 * 1024]u8 = undefined;
    const n = Q.listTopics(&names, &name_buf) catch return;

    lock();
    defer unlock();
    var it = exports.valueIterator();
    while (it.next()) |e| e.*.seen = false;
    for (names[0..n]) |name| {
        if (republished.contains(name) or imported_procs.contains(name)) continue;
        if (cfg.exports.len != 0 and !cfg.exports.match(name)) continue;
        if (exports.get(name)) |e| {
            e.seen = true;
            continue;
        }
        const kind = classify(name);
        if (kind == .other) continue;
        const e = gpa.create(Export) catch continue;
        e.* = .{ .name = gpa.dupe(u8, name) catch {
            gpa.destroy(e);
            continue;
        }, .ch = newChannel(), .kind = if (kind == .topic) .topic else .procedure };
        if (kind == .topic) {
            e.framing = if (cfg.lines.match(name)) .lines else .told;
            e.policy = if (cfg.strict.match(name)) .strict else .latest;
            _ = sendLine(.{ .@"pub" = .{ .ch = e.ch, .topic = e.name, .framing = e.framing, .policy = e.policy } });
        } else {
            _ = sendLine(.{ .serve = .{ .ch = e.ch, .procedure = e.name, .share = cfg.share.match(name) } });
        }
        exports.put(e.name, e) catch {};
        export_by_ch.put(e.ch, e) catch {};
    }
    // Gone from the directory: gone from the junction.
    var gone: std.ArrayList(*Export) = .empty;
    defer gone.deinit(gpa);
    it = exports.valueIterator();
    while (it.next()) |e| if (!e.*.seen) gone.append(gpa, e.*) catch {};
    for (gone.items) |e| {
        if (!e.refused) _ = sendLine(.{ .close = .{ .ch = e.ch } });
        dropExport(e);
        if (kinds.fetchRemove(e.name)) |kv| gpa.free(kv.key);
    }
}

fn dropExport(e: *Export) void {
    if (e.subscribed) _ = Q.removeSubscriber(e.name);
    _ = exports.remove(e.name);
    _ = export_by_ch.remove(e.ch);
    gpa.free(e.name);
    gpa.destroy(e);
}

fn setWanted(e: *Export, wanted: bool) void {
    if (e.kind != .topic or e.subscribed == wanted) return;
    if (wanted) {
        const ok = if (e.framing == .lines) Q.subscribe(e.name, onTopicText, e) else Q.subscribeFrames(e.name, onTopicFrame, e);
        e.subscribed = ok;
    } else {
        _ = Q.removeSubscriber(e.name);
        e.subscribed = false;
    }
}

/// Answers to the junction's calls, as the local requests complete.
fn repliesLoop() void {
    var out: [32]Q.QueuedReply = undefined;
    while (!Q.stopRequested()) {
        const done = Q.pollReplies(&out, 100);
        for (done) |r| {
            lock();
            const kv = calls_by_ticket.fetchRemove(r.id);
            unlock();
            const ch = (kv orelse continue).value;
            switch (r.status) {
                .ok => _ = enqueue(.data, ch, r.data, .wait),
                .refused => _ = sendLine(.{ .close = .{ .ch = ch, .reason = "refused" } }),
                else => _ = sendLine(.{ .close = .{ .ch = ch, .reason = @tagName(r.status) } }),
            }
        }
    }
}

// ---------------------------------------------------------------- imports

fn importTopic(ch: u32, name: []const u8) void {
    if (!republished.contains(name)) {
        if (exports.contains(name)) {
            // Published here already; the junction offered it from elsewhere. First wins.
            std.debug.print("uplink: {s} is published on this site too; the remote one is not brought here\n", .{name});
            _ = sendLine(.{ .close = .{ .ch = ch, .reason = "conflict" } });
            return;
        }
        if (!Q.runPublisher(name, null, null, null)) {
            _ = sendLine(.{ .close = .{ .ch = ch, .reason = "failed" } });
            return;
        }
        const key = gpa.dupe(u8, name) catch return;
        republished.put(key, {}) catch gpa.free(key);
        std.debug.print("uplink: {s} now published here, from the junction\n", .{name});
    }
    const imp = gpa.create(Import) catch return;
    imp.* = .{ .name = gpa.dupe(u8, name) catch {
        gpa.destroy(imp);
        return;
    } };
    imports.put(ch, imp) catch {};
}

fn dropImport(ch: u32, unpublish: bool) void {
    const kv = imports.fetchRemove(ch) orelse return;
    const imp = kv.value;
    if (unpublish) {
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

/// Want while the republished topic has local subscribers; quiet when it has none.
fn syncWants() void {
    lock();
    defer unlock();
    var it = imports.iterator();
    while (it.next()) |kv| {
        const imp = kv.value_ptr.*;
        const wanted = Q.subscriberCount(imp.name) > 0;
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
    if (!sendLine(.{ .req = .{ .ch = ch, .target = procedure, .mode = .first, .timeout_ms = cfg.timeout_ms } })) return null;
    if (!enqueue(.data, ch, request, .wait)) return null;
    const deadline = Q.nowMicros() + @as(i64, cfg.timeout_ms) * 1000 + 500_000;
    while (Q.nowMicros() < deadline and link.alive.load(.monotonic)) {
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
    if (imported_procs.contains(name)) return;
    if (exports.contains(name)) return; // served here already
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
    std.debug.print("uplink: {s} now served here, through the junction\n", .{name});
}

fn dropImportedProc(name: []const u8) void {
    const kv = imported_procs.fetchRemove(name) orelse return;
    // Outside the lock: removing a responder joins its thread, which may be waiting for it.
    unlock();
    _ = Q.removeResponder(kv.value.name);
    lock();
    kv.value.buf.deinit(gpa);
    gpa.free(kv.value.name);
    gpa.destroy(kv.value);
}

// ---------------------------------------------------------------- the reader

fn readerLoop() void {
    var in: std.ArrayList(u8) = .empty;
    defer in.deinit(gpa);
    var buf: [64 * 1024]u8 = undefined;
    while (link.alive.load(.monotonic)) {
        const n = std.c.read(link.fd, &buf, buf.len);
        if (n <= 0) {
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            endLink(if (n == 0) "the junction closed the connection" else "read failed");
            return;
        }
        link.last_rx_us.store(Q.nowMicros(), .monotonic);
        in.appendSlice(gpa, buf[0..@intCast(n)]) catch return endLink("out of memory");
        var off: usize = 0;
        while (true) {
            const f = (proto.decode(in.items[off..], link.max_frame) catch return endLink("a malformed frame")) orelse break;
            off += f.size;
            switch (f.type) {
                .line => if (proto.Line.parse(f.payload)) |l| handleLine(l),
                .data => handleData(f.channel, f.payload),
                _ => {},
            }
        }
        const rest = in.items.len - off;
        std.mem.copyForwards(u8, in.items[0..rest], in.items[off..]);
        in.shrinkRetainingCapacity(rest);
    }
}

fn handleLine(line: proto.Line) void {
    lock();
    defer unlock();
    switch (line) {
        .want, .quiet => |ch| if (export_by_ch.get(ch)) |e| setWanted(e, line == .want),
        .match => |m| importTopic(m.ch, m.topic),
        .skipped => |s| if (imports.get(s.ch)) |imp| std.debug.print("uplink: {s}: the junction skipped {d} message(s) for a slow link\n", .{ imp.name, s.n }),
        .close => |c| {
            if (export_by_ch.get(c.ch)) |e| {
                std.debug.print("uplink: the junction closed {s}: {s}\n", .{ e.name, if (c.reason.len == 0) "closed" else c.reason });
                // Refused (denied, conflict): stays declared here so it is not offered again.
                e.refused = true;
                setWanted(e, false);
            } else if (imports.contains(c.ch)) {
                // `slow` comes with a new match; anything else means the topic is gone there.
                dropImport(c.ch, !std.mem.eql(u8, c.reason, "slow"));
            } else if (call_awaiting.fetchRemove(c.ch)) |_| {} else {
                // A call that timed out at the junction: its reply, if it comes, is dropped.
                var it = calls_by_ticket.iterator();
                while (it.next()) |kv| if (kv.value_ptr.* == c.ch) {
                    _ = calls_by_ticket.remove(kv.key_ptr.*);
                    break;
                };
                if (forwarded.get(c.ch)) |f| f.ended = true;
            }
        },
        .offer => |o| importProc(o.procedure),
        .withdraw => |o| dropImportedProc(o.procedure),
        .call => |c| if (export_by_ch.get(c.serve_ch)) |e| call_awaiting.put(c.call_ch, e) catch {},
        .from => |fr| if (forwarded.get(fr.ch)) |f| {
            f.expect_data = true;
        },
        .end => |e| if (forwarded.get(e.ch)) |f| {
            f.ended = true;
        },
        .ping => _ = sendLine(.pong),
        else => {},
    }
}

fn handleData(ch: u32, payload: []const u8) void {
    lock();
    if (imports.get(ch)) |imp| {
        const name = imp.name;
        unlock();
        Q.publish(name, payload) catch {};
        return;
    }
    defer unlock();
    if (call_awaiting.fetchRemove(ch)) |kv| {
        const ticket = Q.requestBegin(kv.value.name, payload, cfg.timeout_ms);
        if (ticket == 0) {
            _ = sendLine(.{ .close = .{ .ch = ch, .reason = "failed" } });
        } else calls_by_ticket.put(ticket, ch) catch {};
        return;
    }
    if (forwarded.get(ch)) |f| if (f.expect_data and !f.have_reply) {
        f.reply.appendSlice(gpa, payload) catch return;
        f.have_reply = true;
    };
}

// ---------------------------------------------------------------- a session

fn handshake() bool {
    var in: std.ArrayList(u8) = .empty;
    defer in.deinit(gpa);
    var buf: [2048]u8 = undefined;
    const readLine = struct {
        fn f(acc: *std.ArrayList(u8), b: []u8) ?proto.Line {
            while (true) {
                if (proto.decode(acc.items, proto.preauth_max_frame) catch return null) |fr| {
                    if (fr.type != .line) return null;
                    const l = proto.Line.parse(fr.payload);
                    // The line borrows from `acc`; the caller is done with it before reading again.
                    return l;
                }
                const n = std.c.read(link.fd, b.ptr, b.len);
                if (n <= 0) return null;
                acc.appendSlice(gpa, b[0..@intCast(n)]) catch return null;
            }
        }
    }.f;
    const hello = (readLine(&in, &buf) orelse return false);
    if (hello != .hello) return false;
    var node_buf: [32]u8 = undefined;
    const node = Q.nodeIdText(&node_buf);
    var nonce: proto.Nonce = undefined;
    io().random(&nonce);
    const max_frame: u32 = @intCast(@min(Q.maxFrameBytes(), std.math.maxInt(u32)));
    var out: [600]u8 = undefined;
    const auth = proto.encodeLine(&out, .{ .auth = .{ .node = node, .key_id = cfg.key_id, .mac = proto.authMac(cfg.key, hello.hello.nonce, node), .nonce = nonce, .max_frame = max_frame } }).?;
    if (std.c.write(link.fd, auth.ptr, auth.len) != auth.len) return false;
    in.clearRetainingCapacity();
    const ok = (readLine(&in, &buf) orelse {
        std.debug.print("uplink: the junction refused the key '{s}'\n", .{cfg.key_id});
        return false;
    });
    if (ok != .ok or !proto.macEql(ok.ok.mac, proto.okMac(cfg.key, hello.hello.nonce, nonce, node))) {
        std.debug.print("uplink: the junction did not prove it holds the key; not trusting it\n", .{});
        return false;
    }
    link.max_frame = ok.ok.max_frame;
    return true;
}

fn connect() ?std.c.fd_t {
    const addr = qnnt.resolve.resolve(cfg.host, cfg.port) catch |err| {
        std.debug.print("uplink: cannot resolve {s}: {t}\n", .{ cfg.host, err });
        return null;
    };
    const stream = addr.connect(io(), .{ .mode = .stream }) catch |err| {
        std.debug.print("uplink: cannot reach {s}:{d}: {t}\n", .{ cfg.host, cfg.port, err });
        return null;
    };
    const fd = stream.socket.handle;
    const one: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &one, @sizeOf(c_int));
    if (@hasDecl(std.c.SO, "NOSIGPIPE")) _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    return fd;
}

/// One connected session, until the link drops or the node stops.
fn session(fd: std.c.fd_t) void {
    link.fd = fd;
    link.queue.clearRetainingCapacity();
    link.max_frame = proto.preauth_max_frame;
    if (!handshake()) {
        _ = std.c.close(fd);
        return;
    }
    link.alive.store(true, .monotonic);
    link.last_rx_us.store(Q.nowMicros(), .monotonic);
    std.debug.print("uplink: joined the junction at {s}:{d} as {s}\n", .{ cfg.host, cfg.port, cfg.key_id });
    const writer = std.Thread.spawn(.{}, writerLoop, .{}) catch return;
    const reader = std.Thread.spawn(.{}, readerLoop, .{}) catch return;

    for (cfg.imports.items[0..cfg.imports.len]) |g| {
        _ = sendLine(.{ .sub = .{ .ch = newChannel(), .glob = g, .lazy = true } });
        _ = sendLine(.{ .procs = .{ .ch = newChannel(), .glob = g } });
    }
    var last_sync: i64 = 0;
    var last_ping: i64 = Q.nowMicros();
    var last_drop_report: u64 = 0;
    while (link.alive.load(.monotonic) and !Q.stopRequested()) {
        const now = Q.nowMicros();
        if (now - last_sync >= std.time.us_per_s) {
            last_sync = now;
            syncExports();
            const d = link.dropped.load(.monotonic);
            if (d != last_drop_report) {
                std.debug.print("uplink: {d} message(s) dropped so far: the link to the junction is slower than the site\n", .{d});
                last_drop_report = d;
            }
        }
        syncWants();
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
    teardown();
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
    calls_by_ticket.clearRetainingCapacity();
    call_awaiting.clearRetainingCapacity();
    var ki = kinds.keyIterator();
    while (ki.next()) |k| gpa.free(k.*);
    kinds.clearRetainingCapacity();
}

// ---------------------------------------------------------------- main

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    if (env.get("QNNT_JUNCTION")) |v| setJunction(v);
    if (env.get("QNNT_JUNCTION_KEY_ID")) |v| cfg.key_id = v;
    if (env.get("QNNT_JUNCTION_KEY")) |v| setKey(v);

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        const Opt = enum { @"--junction", @"--key-id", @"--key", @"--key-file", @"--import", @"--export", @"--lines", @"--strict", @"--share", @"--timeout" };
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
            .@"--key-id" => cfg.key_id = v,
            .@"--key" => setKey(v),
            .@"--key-file" => {
                const text = std.Io.Dir.cwd().readFileAlloc(init.io, v, gpa, .limited(4096)) catch |err| {
                    std.debug.print("uplink: cannot read {s}: {t}\n", .{ v, err });
                    std.process.exit(1);
                };
                setKey(std.mem.trim(u8, text, " \t\r\n"));
            },
            .@"--import" => cfg.imports.add(v),
            .@"--export" => cfg.exports.add(v),
            .@"--lines" => cfg.lines.add(v),
            .@"--strict" => cfg.strict.add(v),
            .@"--share" => cfg.share.add(v),
            .@"--timeout" => cfg.timeout_ms = std.fmt.parseInt(u32, v, 10) catch 5000,
        }
    }
    if (cfg.host.len == 0 or cfg.key_id.len == 0 or cfg.key.len == 0) {
        std.debug.print("uplink: --junction, --key-id and a key are required\n\n{s}", .{usage});
        std.process.exit(2);
    }

    Q.configureFromEnvironment();
    if (!Q.run()) std.process.exit(1);
    defer Q.deinit();
    Q.installSignalHandlers();

    const replies = try std.Thread.spawn(.{}, repliesLoop, .{});
    defer replies.join();

    var backoff_ms: u64 = 1000;
    while (!Q.stopRequested()) {
        if (connect()) |fd| {
            const started = Q.nowMicros();
            session(fd);
            // A session that lasted resets the backoff; one refused at once does not.
            if (Q.nowMicros() - started > 10 * std.time.us_per_s) backoff_ms = 1000;
        }
        if (Q.stopRequested()) break;
        std.debug.print("uplink: trying again in {d} s\n", .{backoff_ms / 1000});
        var waited: u64 = 0;
        while (waited < backoff_ms and !Q.stopRequested()) : (waited += 100) Q.sleepMs(100);
        backoff_ms = @min(backoff_ms * 2, 30_000);
    }
}

fn setJunction(v: []const u8) void {
    if (std.mem.lastIndexOfScalar(u8, v, ':')) |colon| {
        cfg.host = v[0..colon];
        cfg.port = std.fmt.parseInt(u16, v[colon + 1 ..], 10) catch {
            std.debug.print("uplink: '{s}' is not host:port\n", .{v});
            std.process.exit(2);
        };
    } else cfg.host = v;
}

fn setKey(v: []const u8) void {
    cfg.key = proto.parseKey(v, &cfg.key_buf) orelse {
        std.debug.print("uplink: the key must be hex, at least 16 bytes\n", .{});
        std.process.exit(2);
    };
}
