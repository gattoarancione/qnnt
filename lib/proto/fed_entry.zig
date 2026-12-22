//! One directory entry as it travels between federated hosts:
//!
//!     fed-entry <origin> <version> <topic> <host|-> <port> <subs> [<kind> [<stream>]]
//!
//! `origin` is the owning node's id, `version` its clock in microseconds at the last
//! material change, `host` the publisher's address or `-` for "use the address you
//! reached me on", `subs` its subscriber count, and `kind` 0 for a topic or 1 for a
//! responder. The kind was appended rather than inserted, so a reader that predates it
//! takes six fields and ignores the seventh, and this parser reads a missing one as a
//! topic. `stream` came after it the same way: the data-stream version the publisher
//! speaks (proto/stream.zig), so a subscriber on another host knows to say `hello`; a
//! missing one is 1, a stream with no handshake.
//!
//! Hosts send and parse these over federation and the host-local mirror; a
//! microcontroller leaf will send and parse the same lines, which is why the format lives
//! here and not in `federation.zig`.

const std = @import("std");
const node_id = @import("node_id.zig");

pub const NodeId = node_id.NodeId;

pub const verb = "fed-entry";

pub const EntryKind = enum(u8) {
    topic = 0,
    responder = 1,
    /// A receive/transmit input (proposals/receive-transmit.md): transmitters dial it.
    receiver = 2,

    /// A kind off the wire. An unrecognised one comes from a peer newer than this build,
    /// and degrades to `.topic` rather than being dropped: the entry is still a real
    /// endpoint worth federating onward, and the worst that follows is that a local
    /// requester is told the name is a topic rather than a procedure.
    pub fn fromWire(value: u8) EntryKind {
        return switch (value) {
            0 => .topic,
            1 => .responder,
            2 => .receiver,
            else => .topic,
        };
    }
};

pub const FedEntry = struct {
    origin: NodeId,
    version: u64,
    topic: []const u8,
    /// Empty means "you decide": the receiver fills in the address it reached the sender
    /// on, which is the whole NAT story. Written as `-`.
    host: []const u8,
    port: u16,
    subs: u32,
    kind: EntryKind = .topic,
    /// The publisher's data-stream version: 1, or 2 for one that answers `hello`.
    stream: u8 = 1,

    /// The fields after the verb, from a tokenizer that has already consumed it. Null
    /// when a required field is missing or malformed. Slices point into the tokenizer's
    /// buffer.
    pub fn parseFields(it: *std.mem.TokenIterator(u8, .any)) ?FedEntry {
        const origin_text = it.next() orelse return null;
        const version_text = it.next() orelse return null;
        const topic = it.next() orelse return null;
        const host = it.next() orelse return null;
        const port_text = it.next() orelse return null;
        const subs_text = it.next() orelse return null;
        // Optional: absent from a peer that predates procedures, which means `.topic`.
        const kind_text = it.next() orelse "0";
        // Optional too: absent from a peer that predates the stream handshake.
        const stream_text = it.next() orelse "1";

        var origin: NodeId = undefined;
        if (!node_id.parse(origin_text, &origin)) return null;

        return .{
            .origin = origin,
            .version = std.fmt.parseInt(u64, version_text, 10) catch return null,
            .topic = topic,
            .host = if (std.mem.eql(u8, host, "-")) "" else host,
            .port = std.fmt.parseInt(u16, port_text, 10) catch return null,
            .subs = std.fmt.parseInt(u32, subs_text, 10) catch return null,
            .kind = EntryKind.fromWire(std.fmt.parseInt(u8, kind_text, 10) catch return null),
            // Malformed means a peer this build does not understand: no handshake, which
            // works with any publisher.
            .stream = std.fmt.parseInt(u8, stream_text, 10) catch 1,
        };
    }

    /// A whole line, verb included. Null for any other line.
    pub fn parseLine(line: []const u8) ?FedEntry {
        var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
        const first = it.next() orelse return null;
        if (!std.ascii.eqlIgnoreCase(first, verb)) return null;
        return parseFields(&it);
    }

    /// The line, without its newline: `"{f}\n"` writes a complete one.
    pub fn format(e: FedEntry, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var id_buf: [node_id.text_len]u8 = undefined;
        try w.print("{s} {s} {d} {s} {s} {d} {d} {d} {d}", .{
            verb,
            node_id.format(&id_buf, e.origin),
            e.version,
            e.topic,
            if (e.host.len == 0) "-" else e.host,
            e.port,
            e.subs,
            @intFromEnum(e.kind),
            e.stream,
        });
    }
};

// -- tests ------------------------------------------------------------------------------

const testing = std.testing;

const sample_id: NodeId = .{ 0xde, 0xad, 0xbe, 0xef, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

fn formatted(buf: []u8, e: FedEntry) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{f}", .{e}) catch return "";
    return w.buffered();
}

test "a fed-entry line round-trips" {
    const e: FedEntry = .{
        .origin = sample_id,
        .version = 1764604800123456,
        .topic = "robot/imu",
        .host = "10.0.0.4",
        .port = 5101,
        .subs = 3,
        .kind = .responder,
        .stream = 2,
    };
    var buf: [160]u8 = undefined;
    const line = formatted(&buf, e);
    try testing.expectEqualStrings(
        "fed-entry deadbeef000102030405060708090a0b 1764604800123456 robot/imu 10.0.0.4 5101 3 1 2",
        line,
    );

    const back = FedEntry.parseLine(line).?;
    try testing.expectEqualSlices(u8, &e.origin, &back.origin);
    try testing.expectEqual(e.version, back.version);
    try testing.expectEqualStrings(e.topic, back.topic);
    try testing.expectEqualStrings(e.host, back.host);
    try testing.expectEqual(e.port, back.port);
    try testing.expectEqual(e.subs, back.subs);
    try testing.expectEqual(e.kind, back.kind);
    try testing.expectEqual(e.stream, back.stream);
}

test "an empty host is written as - and read back as empty" {
    var e: FedEntry = .{ .origin = sample_id, .version = 1, .topic = "t", .host = "", .port = 2, .subs = 0 };
    var buf: [160]u8 = undefined;
    const line = formatted(&buf, e);
    try testing.expect(std.mem.indexOf(u8, line, " t - 2 0 0") != null);
    e = FedEntry.parseLine(line).?;
    try testing.expectEqualStrings("", e.host);
}

test "a six-field line from an older peer is a topic" {
    const e = FedEntry.parseLine("fed-entry deadbeef000102030405060708090a0b 9 cam/front - 5100 0\n").?;
    try testing.expectEqual(EntryKind.topic, e.kind);
    try testing.expectEqualStrings("cam/front", e.topic);
}

test "a line without the stream field is a version-1 publisher" {
    const e = FedEntry.parseLine("fed-entry deadbeef000102030405060708090a0b 9 cam/front - 5100 0 0\n").?;
    try testing.expectEqual(@as(u8, 1), e.stream);
    const garbled = FedEntry.parseLine("fed-entry deadbeef000102030405060708090a0b 9 cam/front - 5100 0 0 x").?;
    try testing.expectEqual(@as(u8, 1), garbled.stream);
}

test "an unknown kind from a newer peer degrades to a topic" {
    const e = FedEntry.parseLine("fed-entry deadbeef000102030405060708090a0b 9 x - 1 0 7").?;
    try testing.expectEqual(EntryKind.topic, e.kind);
}

test "malformed fed-entry lines are refused" {
    for ([_][]const u8{
        "",
        "fed-sync",
        "fed-entry",
        "fed-entry deadbeef000102030405060708090a0b 9 x - 1", // five fields
        "fed-entry deadbeef 9 x - 1 0", // short id
        "fed-entry deadbeef000102030405060708090a0b -9 x - 1 0", // negative version
        "fed-entry deadbeef000102030405060708090a0b 9 x - 70000 0", // port overflow
        "fed-entry deadbeef000102030405060708090a0b 9 x - 1 0 300", // kind overflow
        "fed-entri deadbeef000102030405060708090a0b 9 x - 1 0",
    }) |line| try testing.expect(FedEntry.parseLine(line) == null);
}

test "the verb is matched without regard to case, as every qnnt verb is" {
    try testing.expect(FedEntry.parseLine("FED-ENTRY deadbeef000102030405060708090a0b 9 x - 1 0") != null);
}
