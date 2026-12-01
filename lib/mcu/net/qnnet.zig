//! qnnet: the Zig TCP/IP stack under qnnt's microcontroller core. Sans-I/O, static
//! memory, IPv4 on one Ethernet interface. See proposals/mcu-main-loop.md, "qnnet".
//!
//! Built so far: Ethernet II, ARP, IPv4, ICMP echo (stack.zig), TCP (tcp.zig) and the
//! Internet checksum, and a DHCP client (dhcp.zig).

pub const checksum = @import("checksum.zig");
pub const stack = @import("stack.zig");
pub const tcp = @import("tcp.zig");
pub const Tcp = tcp.Tcp;
pub const TcpConfig = tcp.Config;
pub const dhcp = @import("dhcp.zig");
pub const Dhcp = dhcp.Dhcp;

pub const Stack = stack.Stack;
pub const Config = stack.Config;
pub const Nic = stack.Nic;
pub const Mac = stack.Mac;
pub const Ip4 = stack.Ip4;
pub const Datagram = stack.Datagram;

test {
    _ = checksum;
    _ = stack;
    _ = @import("stack.test.zig");
    _ = tcp;
    _ = @import("tcp.test.zig");
    _ = dhcp;
    _ = @import("dhcp.test.zig");
}
