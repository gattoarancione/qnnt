//! The junction (proposals/junction.md): a public meeting point that parties behind NAT
//! dial out to, carrying pub/sub and request/reply between them over one connection each.
//!
//! `proto` is the wire and `noise` its handshake, shared with every party; `core` is the
//! junction itself, without sockets; `rules` its key file; `identity` a party's key pair
//! on disk. tools/qnnt_junction.zig puts the core on a port, and
//! tools/qnnt_uplink.zig joins a site's federation to it.

pub const proto = @import("../proto/junction.zig");
pub const noise = @import("../proto/noise.zig");
pub const identity = @import("identity.zig");
pub const core = @import("core.zig");
pub const rules = @import("rules.zig");

pub const Core = core.Core;

test {
    _ = rules;
    _ = identity;
    _ = @import("core.test.zig");
}
