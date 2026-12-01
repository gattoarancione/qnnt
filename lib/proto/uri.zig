//! Endpoint URIs as the registry hands them out: `tcp://<host>:<port>` for every
//! publisher and responder, plus `unix:///absolute/path` for same-host subscribers.
//!
//! Only the text is handled here. Turning a host into an address is the caller's job,
//! because a host has `std.Io.net` and a microcontroller has its own stack.

const std = @import("std");

pub const tcp_scheme = "tcp://";
pub const unix_scheme = "unix://";

pub const HostPort = struct {
    /// As written: an IPv4 literal, a bracketed IPv6 literal, or a name.
    host: []const u8,
    port: u16,
};

/// Split `tcp://<host>:<port>`. Anything else, such as the registry's `error: ...`
/// replies, is `error.MalformedUri`. The port is what follows the LAST colon, so an IPv6
/// host keeps its own colons.
pub fn parseTcp(text: []const u8) error{MalformedUri}!HostPort {
    const trimmed = std.mem.trim(u8, text, " \r\n");
    if (!std.mem.startsWith(u8, trimmed, tcp_scheme)) return error.MalformedUri;
    const hostport = trimmed[tcp_scheme.len..];
    const colon = std.mem.lastIndexOfScalar(u8, hostport, ':') orelse return error.MalformedUri;
    const port = std.fmt.parseInt(u16, hostport[colon + 1 ..], 10) catch return error.MalformedUri;
    return .{ .host = hostport[0..colon], .port = port };
}

/// The absolute path of a `unix:///path` URI, or null for anything else. Relative paths
/// are refused: a socket path is only meaningful anchored at the root.
pub fn parseUnixPath(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, unix_scheme)) return null;
    const path = trimmed[unix_scheme.len..];
    if (path.len == 0 or path[0] != '/') return null;
    return path;
}

test "tcp URIs split into host and port" {
    const v4 = try parseTcp("tcp://10.0.0.4:5101\r\n");
    try std.testing.expectEqualStrings("10.0.0.4", v4.host);
    try std.testing.expectEqual(@as(u16, 5101), v4.port);

    const v6 = try parseTcp(" tcp://[::1]:7 ");
    try std.testing.expectEqualStrings("[::1]", v6.host);
    try std.testing.expectEqual(@as(u16, 7), v6.port);
}

test "malformed tcp URIs are refused" {
    for ([_][]const u8{
        "",
        "error: no such topic",
        "unix:///tmp/x.sock",
        "tcp://10.0.0.4",
        "tcp://10.0.0.4:",
        "tcp://10.0.0.4:70000",
        "tcp://10.0.0.4:12ab",
        "TCP://10.0.0.4:1",
    }) |text| try std.testing.expectError(error.MalformedUri, parseTcp(text));
}

test "unix URIs give their absolute path" {
    try std.testing.expectEqualStrings("/tmp/qnnt-501/a.sock", parseUnixPath("\tunix:///tmp/qnnt-501/a.sock\n").?);
    try std.testing.expect(parseUnixPath("unix://") == null);
    try std.testing.expect(parseUnixPath("unix://relative.sock") == null);
    try std.testing.expect(parseUnixPath("tcp://1.2.3.4:5") == null);
}
