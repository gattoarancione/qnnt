//! qnnt's wire vocabulary, apart from any transport: the text that crosses between nodes,
//! with no allocator, no I/O and no OS underneath.
//!
//! The host library (`lib/qnnt.zig`, `lib/federation.zig`) uses it today; the
//! microcontroller core planned in proposals/mcu-main-loop.md will use the same code, so
//! the two cannot drift apart on the wire. Everything here must keep compiling for a
//! bare-metal target: `zig build test` checks that by building `freestanding_check.zig`
//! for a Cortex-M4.

pub const node_id = @import("node_id.zig");
pub const uri = @import("uri.zig");
pub const fed_entry = @import("fed_entry.zig");
pub const fed_time = @import("fed_time.zig");
pub const stream = @import("stream.zig");
pub const junction = @import("junction.zig");
pub const noise = @import("noise.zig");

pub const NodeId = node_id.NodeId;
pub const EntryKind = fed_entry.EntryKind;
pub const FedEntry = fed_entry.FedEntry;

// The line conventions both the registry and federation speak. A machine client skips any
// line starting with the comment prefix, so prose can be added for humans without breaking
// a parser, and every non-empty reply ends with the terminator, which is what lets a client
// know a multi-line reply -- `list`, `fed-sync` -- is complete.
pub const comment_prefix = "#";
pub const response_terminator = "# end\n";

test {
    _ = node_id;
    _ = uri;
    _ = fed_entry;
    _ = fed_time;
    _ = stream;
    _ = junction;
    _ = noise;
}
