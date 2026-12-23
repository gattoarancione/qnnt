//! The junction (proposals/junction.md): a public meeting point that parties behind NAT
//! dial out to, carrying pub/sub, request/reply and receive/transmit between them over one
//! connection each. Junctions can form a tree, each child linked to its parent (`bridge`).
//!
//! `proto` is the wire and `noise` its handshake, shared with every party; `core` is the
//! junction itself, without sockets; `rules` its key file; `identity` a party's key pair
//! on disk. tools/qnnt_junction.zig puts the core on a port, and
//! tools/qnnt_uplink.zig joins a site's federation to it.

pub const proto = @import("../proto/junction.zig");
pub const noise = @import("../proto/noise.zig");
pub const identity = @import("identity.zig");
/// A node's link to a junction, and `qnnt-uplink`'s engine. Not in the test block below:
/// it is the library's (it imports qnnt.zig), and qnnt.zig's tests reach it.
pub const uplink = @import("uplink.zig");
pub const core = @import("core.zig");
/// A junction's link to its parent: junctions in a tree.
pub const bridge = @import("bridge.zig");
pub const rules = @import("rules.zig");

pub const Core = core.Core;

test {
    _ = rules;
    _ = identity;
    _ = @import("core.test.zig");
}
