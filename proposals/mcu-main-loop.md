# qnnt on microcontrollers: a main-loop node — plan

Dec 1, 2026, updated Dec 21, 2026 · Claudio Russo · status: phases 1-6 done; phase 5 leftovers and phase 7 open

## Summary

An MCU joins a qnnt bus as a **leaf node**: it publishes and subscribes to topics over TCP, speaking exactly today's wire format, and announces itself through the existing federation protocol to one gateway host. It never holds a registry, never mirrors one, and never relays other hosts' entries.

It is **not a port of `lib/qnnt.zig`**. That library is built on threads, `std.Io.Threaded`, a heap and a loopback registry, and none of those exist on a bare-metal MCU. Instead, a new **sans-I/O core** (`lib/mcu/`) holds all protocol state in caller-provided static memory and advances only when the application calls `poll(now)` from its main loop.

**Zig all the way down where possible.** Under the core sit:
- a Zig TCP/IP stack, **qnnet**, also sans-I/O and using static memory;
- a Zig board layer per target: startup code, linker script, clocks, Ethernet driver, timer, random-number generator and log UART.

C enters only where it can't be avoided, as with Espressif's Wi-Fi firmware, and lwIP remains as a fallback stack behind the same interface.

**Targets, in order:**
1. **A Cortex-M that QEMU emulates** (`mps2-an386`, Cortex-M4, with LAN9118 Ethernet), so every scenario runs in CI without hardware.
2. **Teensy 4.1**, an i.MX RT1062 Cortex-M7 with on-chip Ethernet and hardware timestamps.
3. **Live update on the Teensy** (done, Dec 2, 2026): new firmware delivered over qnnt while the node runs, written to a spare slot in flash, verified, signed, switched to with one reboot, and rolled back by itself if it does not come up healthy.

Espressif's boards -- the ESP32-S3 first, then the ESP32-C6 -- are among the later items.

Hosts need no change to work with an MCU node. Three small, backward-compatible host changes make it better:
- a filtered federation sync, so the MCU doesn't download the whole directory every 5 s;
- a signed time reference in the federation handshake, which gives a clockless MCU the bus's time and proves the gateway holds the cluster key;
- a fix that lets a rebooted origin retake its own topics.

## Why not run the existing library

| `lib/qnnt.zig` relies on | On an MCU |
|---|---|
| A thread per topic loop, plus one per connection and per request (`spawnWorker`, `spawnHandler`) | No threads, or a few on an RTOS; 16 MiB default stacks are out of the question |
| `std.Io.Threaded` for every socket and sleep, with blocking reads and writes | No OS; a blocking call stalls the whole loop |
| A process heap (`smp_allocator`), hash maps keyed by heap-owned strings, `ArrayList` reply buffers | Static RAM of 64 KiB–1 MiB, no fragmentation tolerated in a long-running device |
| A registry on 127.0.0.1, which every node of a host elects | One program per chip; the MCU is its own host, and the registry never listens off loopback by design |
| Unix sockets, `memfd`, `mlock`, realtime priority, signals, environment variables | Absent |
| 64 KiB read buffer per subscription, 16 MiB frame cap | Buffers sized to the largest frame the application declares |

Running it unchanged on an RTOS with POSIX threads is possible on large parts, but each topic costs several threads and their stacks, and it still needs a registry on the chip. MPU-class parts already run Linux and the full library, as the i.MX8M does.

## Requirements

**Functional**
- Publish text and TOLD-frame topics, which host subscribers receive unchanged.
- Subscribe to host topics (text or TOLD frames), each with a callback.
- Be discoverable from every federated host, and discover their topics, through one configured gateway.
- Survive link loss, gateway restarts and MCU reboots without manual intervention.

**Platform**
- No heap after init: the application hands over one static arena, sized by a compile-time configuration (counts of topics, subscribers and buffer sizes).
- No threads and no blocking calls. All work happens in `poll(now)`, and callbacks run only from inside `poll`, so they need no locks.
- Runs from interrupt-driven network input: `poll` returns the next deadline, so the loop can sleep (WFI) until a deadline or a packet.
- **Zig-native by default** on every target: application, core, TCP/IP, drivers, startup and build. A C ABI (`include/qnnt_mcu.h`) is still provided, for C applications and for the Arduino package.

**Budgets** (estimates; phases 3–5 measure them)
- Flash: **≤ 24 KiB for qnnt itself**, made up of TOLD ≈ 2.5 KiB (measured), HMAC-SHA256 ≈ 5.5 KiB (measured), and the core at an estimated 10–14 KiB. **qnnet adds an estimated 12–20 KiB.**
- RAM: **≤ 16 KiB for qnnt itself** in the reference configuration below. qnnet adds about 8 KiB plus its packet buffers, because TCP send data lives in qnnt's own rings (see [qnnet](#qnnet-the-zig-tcpip-stack)).
- A wired 100 Mbit link on a Cortex-M7 at about 200 MHz or more: 1 kHz × 64 B to 2 subscribers at under 5% CPU, and a publish→host-callback p99 under 2 ms.

### What was measured today

TOLD's core already compiles for bare metal unchanged (`-OReleaseSmall`). Encoding a 2-field object with a `FixedBufferAllocator` and validating frames needs:

| Target | Code + constants | RAM (the test's buffers) |
|---|---|---|
| Cortex-M4 (thumb, eabihf) | 2.9 KiB | 768 B |
| Cortex-M0+ | 3.0 KiB | 768 B |
| RV32 generic | 5.1 KiB | 768 B |

HMAC-SHA256 from `std.crypto` takes 5.4 KiB on a Cortex-M4 and 6.8 KiB on an M0+. TOLD and HMAC together come to:
- **Cortex-M7:** 8.3 KiB.
- **RV32IMC (ESP32-C3/C6):** 13.2 KiB.

Zig 0.16 can't generate code for **Xtensa** (classic ESP32, ESP32-S3): it reports "compiler backend unavailable". Its C backend (`-ofmt=c`) does produce the same code as C, about 9,700 lines, which Espressif's Xtensa gcc can compile. That matters for the ESP32 plan below.

## Architecture

```
 application main loop (Zig, or C through qnnt_mcu.h)
   │  publish(h, bytes)        callbacks (from inside poll only)
   ▼                                   ▲
 ┌──────────────────────── lib/mcu/core.zig (sans-I/O) ───────────────────────┐
 │ publishers: listener + per-topic TX ring + per-subscriber cursors          │
 │ subscriptions: dial state machine + incremental frame/line parser          │
 │ federation link: fed-nonce/fed-auth (+time) → push fed-entry → fed-sync    │
 │ timers: one deadline list; poll(now) returns the earliest                  │
 └──────────────────────────────┬─────────────────────────────────────────────┘
          transport interface:  │ listen · connect · send(span) · ack · close
                                │ events: accepted · connected · data · acked · closed
        ┌───────────────────────┼─────────────────────────────┬─────────────────┐
  lib/mcu/net/ (qnnet, Zig)      ports/sockets.zig        ports/lwip_raw.zig   ports/arduino/
  TCP/IPv4/ARP/ICMP/DHCP        POSIX non-blocking,      fallback stack       optional package
        │ NIC interface         host tests only          (C, built by zig)    (C++ glue)
        │ tx(frame) · rx(frame) · link · mac · hw timestamps
 ┌──────┴──────────────────────────────────────────────────────────────────────┐
 │ boards/: startup.zig · link.ld · clocks · NIC driver · timer · TRNG · UART  │
 │   mps2_an386 (LAN9118) · teensy41 (ENET + DP83825I) · later: esp32s3, esp32c6       │
 └─────────────────────────────────────────────────────────────────────────────┘
```

**Sans-I/O** at both layers means the core never calls the network and qnnet never touches hardware. Each is driven by events and returns commands, which makes both testable on the host, fuzzable, and portable.

**The transport interface** sits between the core and whatever moves its bytes:
- **qnnet** is the default on every MCU.
- **The POSIX socket port** runs the same core on the host, for interop tests against real qnnt nodes.
- **lwIP** is the fallback, and the yardstick qnnet is measured against.
- **The Arduino package** is optional, for Teensyduino and PlatformIO users.

**Shared protocol code.** The core reuses, rather than reimplements, the pure parts of the host library: `topics.zig` (glob matching), the URI parsers, and the `fed-entry` formatting and parsing (moved out of `federation.zig` into `lib/proto/`). Host and MCU then cannot drift apart on the wire. Phase 1 makes that split, with no change in behaviour.

## qnnet, the Zig TCP/IP stack

Writing a TCP/IP stack is the largest item in this plan. It is still the preferred route rather than a C dependency, for four reasons:
- **The scope is narrow:** a few connections on a LAN, IPv4, no routing.
- **qnnt's needs make it smaller than a general stack.**
- **The sans-I/O design makes it testable** to a standard a vendored C stack never gets in this repository.
- **It joins the core in a way lwIP can't:** TCP's send buffer *is* qnnt's topic ring.

lwIP stays behind the same transport interface, so the plan never depends on qnnet being finished.

### Scope

| Layer | In | Out (for now) |
|---|---|---|
| Ethernet II | unicast, broadcast; one MAC | VLAN, multicast filtering beyond ARP |
| ARP | resolve, reply, 8-entry cache, gratuitous ARP on link-up | proxy ARP |
| IPv4 | one address, netmask and gateway; checksum (offload where the MAC has it); DF set on output | fragment reassembly (fragments dropped and counted), options |
| ICMP | echo reply; port-unreachable handled as a connection error | everything else |
| UDP | enough for DHCP | general sockets |
| DHCP | client with lease renewal; static configuration as an alternative | DHCP options beyond address, mask, router |
| TCP | active and passive open; MSS option; RFC 6298 retransmission timer; fast retransmit and NewReno congestion control (RFC 5681/6582); flow control with zero-window probes; keepalive; RST handling; ISNs per RFC 6528 from the TRNG; Nagle off | SACK, window scaling, timestamps option, urgent data, simultaneous open |
| IPv6 | — | later, if a deployment needs it |

### Designed around qnnt

- **No separate TCP send buffer.** A subscriber connection's unacknowledged bytes are exactly the span between its *acknowledged* cursor and its *sent* cursor in the topic ring.
  - Retransmission re-reads that span from the ring.
  - The ring reclaims bytes only once every subscriber's acknowledged cursor has passed them.
  - Memory for N subscribers is therefore one ring, not N send buffers. The `latest` policy skips by moving a lagging cursor forward to a message boundary *after* its last acknowledged byte, never inside data already on the wire.
- **No separate receive buffer** for subscriptions. In-order payload goes straight into the subscription's frame parser buffer, and qnnet advertises a window equal to that buffer's free space.
  - Out-of-order segments are dropped and recovered by the sender's fast retransmit.
  - On a LAN that costs little and saves a reassembly queue. A one-segment reassembly slot is the first refinement if measurements on Wi-Fi ask for it.
- **One segment per `poll` per connection where possible.** The core's write coalescing hands qnnet a contiguous span, and qnnet cuts it into MSS-sized segments.
- **Static pools only:** connections, ARP entries and packet buffers are sized by the board profile at compile time.

### Testing qnnet

- **Scripted segment tests:** each test feeds a qnnet instance a sequence of segments and checks what it sends back, run on the host in the style of packetdrill. They cover the handshake, retransmission timing, fast retransmit, zero window, RST, keepalive, and a FIN from either side.
- **qnnet against itself and against real stacks:**
  - two qnnet instances on a simulated wire with loss, duplication, reordering and delay;
  - in QEMU, qnnet against a real Linux TCP stack, over a TAP device in the colima/Alpine container (see [Running QEMU in colima](#running-qemu-in-colima)), with `netem` injecting loss, reordering, duplication and delay.
- **Fuzzing** of every input parser: Ethernet, ARP, IPv4, TCP header and options, DHCP.
- **Conformance against lwIP:** the same qnnt scenarios through both stacks, comparing delivery, throughput and recovery time after injected loss.

## Joining the bus: the federation leaf

The MCU has no registry, and a host's registry listens only on loopback, so the MCU joins through federation, which already crosses hosts.

1. The MCU **dials** one gateway's federation port (2223) and only dials: it never listens for federation. A host's listener already accepts any peer that authenticates, so the gateway needs only the shared cluster key, not the MCU in its peer list.
2. **It authenticates:** the gateway sends `fed-nonce <hex>`, and the MCU replies `fed-auth <HMAC-SHA256(key, nonce)>`. The time extension below adds the gateway's proof and its clock to this exchange.
3. The MCU **pushes** one `fed-entry` line per topic it publishes, with the host field `-`, so the gateway substitutes the address it reached the MCU on. The MCU never needs to know its own address, even behind NAT or DHCP.
4. It sends `fed-sync`, or `fed-sync-for` (below), and **reads the reply as a stream**, line by line through a 256 B line buffer. It keeps only entries for topics it subscribes to. It never holds the directory.
5. It repeats every 5 s, as hosts do. Gossip relays its entries to every other federated host, since a peer that learns something new notifies its own peers, and remote subscribers then find the MCU through their own host's registry.

### Problems found, and the fixes

- **Rebooting loses the MCU its own topics.** An entry's version is the origin's wall-clock microseconds, and a held entry accepts only a newer version from the same origin.
  - *Stable ID, no clock:* an MCU with a stable NodeId but no real-time clock restarts its versions near zero, and is refused until the held entry is forgotten after **300 s**.
  - *New ID every boot:* the old entry blocks it as a rival until it stops being served after **30 s**.
  - **Fix, MCU side:** a stable NodeId derived from the chip's unique ID, with versions taken from the gateway's clock. The handshake delivers that time before the MCU pushes its first entry (see [Time reference from the gateway](#time-reference-from-the-gateway)). Against an older gateway, which sends no time, versions fall back to a boot counter in the upper 32 bits and uptime in the lower.
  - **Fix, host side:** accept a lower version from the same origin once the held entry is no longer served. This is one condition in `applyRemoteEntryLocked`, and it fixes a host process whose clock steps backwards, too. With gateway time the MCU no longer needs it, so it is now a safety net.
- **The full directory every 5 s.** On a bus with hundreds of topics that is tens of KiB per round over a link that may be Wi-Fi or SPI Ethernet. **Fix:** a new verb, `fed-sync-for <glob> [<glob>…]`, which returns only matching entries. An old gateway answers `error: unknown federation command`, and the MCU falls back to plain `fed-sync` and filters as it reads, so nothing breaks in either direction. The same verb makes pattern subscriptions on the MCU cheap.
- **Authentication is one-way.** Today only the connecting side proves it holds the key. Anything that can impersonate the gateway's address can feed the MCU false entries and redirect its subscriptions. The time extension below closes it: the gateway signs its time reply over a nonce chosen by the MCU, which proves the gateway holds the key too. An MCU talking to a time-capable gateway can therefore require that proof before it believes any entry.

## Time reference from the gateway

An MCU usually has no real-time clock, and as a leaf it has no other peer to ask. It needs the bus's time for three things:
- **entry versions** that keep increasing across reboots;
- **message timestamps** in the same timebase as the hosts' (the `t` field node-3 and node-6 write), so latency measured on a host means something;
- **knowing whether it is synchronised**, and how well.

SNTP would answer the first two, but it is a second protocol, a second server to configure, and unauthenticated in practice. The gateway already has the time and an authenticated link to the MCU, so the federation handshake carries it.

### Handshake, extended

The handshake gains three optional fields, and old builds ignore each one:

```
gateway → MCU   fed-nonce <sn>
MCU → gateway   fed-auth <HMAC(K, sn)> cn=<cn>                         MCU notes t1 (its clock) as it sends
gateway → MCU   ok t2=<µs> t3=<µs> sig=<HMAC(K, "qnnt-time-v1" ‖ sn ‖ cn ‖ t2 ‖ t3)>   MCU notes t4 when it arrives
```

- **The nonces.** `sn` is the gateway's 16-byte nonce, as today. `cn` is a 16-byte nonce from the MCU.
- **The timestamps.** `t2` is the gateway's real clock (`Io.Timestamp.now(.real)`, the clock behind versions and `nowMicros`) when `fed-auth` arrived. `t3` is the same clock just before `ok` is written.
- **The signature.** It covers both nonces and both times, so it can't be replayed (a fresh `cn` each time) or moved to another session (a fresh `sn`). It also proves to the MCU that the gateway holds `K`.
- **Encoding.** The HMAC input is binary: the domain tag, then 16 + 16 bytes of nonce, then `t2` and `t3` as big-endian u64. On the wire, times are decimal.
- **Compatibility, checked in today's code:** an old connector reads only the first token after `fed-nonce`; an old gateway reads only the first token after `fed-auth`; and an old connector accepts any reply that starts with `ok`.

From the four times, as in NTP:

```
offset  θ = ((t2 − t1) + (t3 − t4)) / 2        gateway clock − MCU clock
delay   δ = (t4 − t1) − (t3 − t2)               round trip, minus the gateway's own processing
error   |true offset − θ| ≤ δ / 2
```

The MCU now has a time, with a stated error bound, before it pushes its first `fed-entry`. So its very first versions are already correct.

### Keeping it

One sample per connection isn't enough: an MCU crystal drifts by 20–50 ppm, up to 3 ms per minute. A new federation verb refreshes the time on the existing connection, once per sync round (5 s):

```
MCU → gateway   fed-time <cn'>
gateway → MCU   fed-time t2=<µs> t3=<µs> sig=<HMAC(K, "qnnt-time-v1" ‖ sn ‖ cn' ‖ t2 ‖ t3)>
```

An old gateway answers `error: unknown federation command`, and the MCU stops asking. It also got no time in the handshake, so it falls back to the boot-counter versions.

The MCU disciplines its clock with the usual NTP method, scaled down:

- **Filter:** keep the last 8 samples and trust the one with the smallest `δ`, since queuing delay only ever adds to it.
- **Frequency:** once the samples span a minute, estimate the crystal's drift from them and correct for it between samples. This lets the clock coast with small error when the gateway is away.
- **No time going backwards:**
  - The first sample sets the clock outright.
  - After that, corrections are slewed (at most 500 ppm), never stepped backwards.
  - A forward step is allowed only past 128 ms of error.
  - Versions additionally take `max(previous + 1, now)`, so a gateway switch or a stepped gateway clock can't make them go backwards.
- **Plausibility:** once synchronised, a sample more than 1 s from the estimate is ignored unless three in a row agree. An authenticated gateway whose clock was stepped is followed; a single odd sample is not.
- **Where the times are taken:**
  - In software, `t1` and `t4` are taken by qnnet when the segment is handed to or taken from the NIC driver, not when `poll` gets round to it.
  - Where the MAC timestamps frames in hardware (Teensy 4.1), the driver's timestamps are used instead.

### What the application gets

```zig
node.busNowUs()       // gateway-referenced µs: monotonic, for timestamps and versions
node.timeStatus()     // .{ .synced, .error_bound_us, .last_sample_age_ms, .drift_ppb, .hw_timestamps }
```

Events report `time_synced` and `time_lost`. Time counts as lost once the error bound, which grows with the age of the last sample times the drift estimate, passes a configured limit.

### Expected accuracy

These are estimates, to be measured on the boards:
- **Wired LAN, software timestamps:** `δ` of 0.2–0.5 ms, giving an error under ±0.25 ms per sample, typically ±50–150 µs after filtering.
- **Hardware timestamps on the MCU side:** the MCU's interrupt and stack latency drop out, leaving the gateway's software timestamps and the network.
- **Wi-Fi:** milliseconds.

That is ample for versions and for latency figures. It is not clock synchronisation for control loops: sub-microsecond time needs full IEEE 1588 (PTP) on both ends, which is out of scope, though the API could report it.

### Hosts benefit too

A host connecting to a peer can ask for the same samples without adjusting its own clock, and `peers` can show the measured offset and its bound for each peer. Cross-host clock skew is today invisible until it corrupts a measurement; node-4's notes record two machines 86 ms apart.

### Compatibility

| MCU or connecting host | Gateway | Result |
|---|---|---|
| new | new | time in the handshake, refreshed by `fed-time`; the gateway proves its key |
| new | old | `cn=` ignored, plain `ok`, unknown `fed-time`: boot-counter versions, one-way authentication as today |
| old | new | no `cn=`, so the gateway replies plain `ok`: unchanged |

Cost on the gateway: two HMACs per refresh per MCU, every 5 s. Cost on the MCU: one HMAC verification per refresh, using code it already carries for `fed-auth`; RAM is 8 samples × 24 B.

The MCU's nonce must never repeat under one key. Every target below has a hardware random-number generator to provide it, except QEMU's `mps2`, which uses `HMAC(K, chip ID ‖ boot counter ‖ sequence)`, with the boot counter in emulated flash.

## Data plane

### Publishing

- **One TCP listener per published topic**, like hosts, on a port from a configured range. Up to `max_subscribers` connections per topic; further connections are accepted and closed at once, with a counter.
- **One TX ring per topic, not per subscriber.** A publish copies the message into the topic's ring once. Each subscriber connection holds two cursors into it, *sent* and *acknowledged*, and with qnnet the ring doubles as TCP's send buffer. This is the record ring of the adaptive-transport proposal, scaled down: RAM grows with topics, not with subscribers × topics.
- **Never block.** A message that doesn't fit because the slowest cursor is too far behind is handled by the topic's policy:
  - `latest` (the default for sensors): the lagging subscriber's cursor jumps to the newest complete message, skipping whole messages and never half of one, and its skip count is kept.
  - `strict`: `publish` returns `error.WouldBlock` and the application decides. This is today's backpressure, made explicit, because a main loop can't wait.
- **Writes are coalesced by construction.** `publish` only appends to the ring. Each `poll` hands every subscriber one contiguous span from its cursor, so a burst of small messages leaves as full segments with Nagle off. This is the effect that took 64 B frames from 205k to 848k per second on the i.MX8M, here obtained for free.
- **Inbound bytes on a publisher connection are read and discarded**, as hosts ignore them today. When the adaptive-transport handshake lands, a `hello` is answered by declining everything optional, so MCU publishers stay legacy streams.

### Subscribing

- **Dial** the endpoint learned from federation, and **redial** with backoff (2 s, the host's probe interval, up to 30 s) after a close, a refused connection, or an entry that changed endpoint.
- **An incremental parser** turns the byte stream into messages without a reader abstraction:
  - text topics split on `\n`;
  - TOLD topics read the header to learn the frame length, then accumulate.
  The parser needs one RX buffer of `max_frame_bytes` per subscription, and a frame over that is skipped by its declared length and counted, never fatal, since TOLD frames are self-delimiting.
- **The callback gets a borrowed slice**, valid during the call, as on hosts. `told.unpackFrom(T, bytes, null)` decodes into a struct without allocating.

### Reference configuration and RAM

2 published topics × 2 subscribers each, 2 subscriptions, 1 federation link, `max_frame_bytes` = 1 KiB:

| Item | Bytes |
|---|---|
| 2 TX rings × 4 KiB (also TCP send data, with qnnet) | 8192 |
| 2 subscription RX buffers × 1 KiB (also TCP receive windows) | 2048 |
| Federation line buffer + push buffer | 512 |
| Connection, cursor and timer state (≈ 9 connections × ~64 B) | ~600 |
| Topic names, NodeId, key, config | ~300 |
| **qnnt total** | **≈ 11.6 KiB** |
| qnnet: 9 TCP control blocks, ARP cache, DHCP, IP state | ~2 KiB |
| qnnet: NIC packet buffers (board-dependent, e.g. 4 RX + 2 TX × 1536 B) | ~9 KiB |

## Boards, in order

Each board provides the same pieces in Zig under `boards/<name>/`:
- `startup.zig`: vector table, reset handler, data/bss init, FPU and cache enable;
- `link.ld`;
- clock setup;
- a NIC driver implementing qnnet's NIC interface;
- a microsecond timer;
- a random-number source;
- a log UART;
- a board profile (buffer counts, `Config` defaults).

`zig build firmware -Dboard=<name> -Dapp=<example>` builds a flashable image; `zig build qemu -Dboard=mps2_an386` runs one.

| Piece | mps2-an386 (QEMU) | Teensy 4.1 |
|---|---|---|
| CPU target in Zig | `thumb` cortex_m4, native | `thumb` cortex_m7, native |
| Startup and linker script | Zig — small | Zig — moderate (FlexSPI boot header, FlexRAM split, MPU and caches) |
| Network hardware | LAN9118, Zig driver — small | ENET + DP83825I PHY, Zig driver with DMA descriptors — moderate |
| Hardware timestamps | — | ENET IEEE 1588 timer — moderate |
| Random numbers | none in the model: HMAC counter scheme | TRNG — small |
| Log output | UART0 to QEMU's stdio | USB serial (a CDC stack in Zig) |
| Flashing | — | `teensy_loader_cli` with a HEX that Zig emits; later, live update over qnnt |
| In CI | yes, every commit | images built; runs manual, until a board is on a runner |

Espressif's boards, with their own column of answers, are under [Later: Espressif boards](#later-espressif-boards).

### 1. QEMU: `mps2-an386`

QEMU emulates Arm's MPS2 FPGA boards. The AN386 image is a Cortex-M4 with an SMSC LAN9118 Ethernet controller, a UART and a timer.

- **Why it comes first:** every scenario in this plan can run in CI on real Thumb code, with nothing on a desk.
- **Same core as Teensy:** the AN500 image (Cortex-M7, also with LAN9118) is the second CI target, so the Teensy's core architecture is exercised before a Teensy is on the desk.
- **LAN9118:** a programmed-I/O controller with TX and RX FIFOs and no DMA, the simplest Ethernet device there is to write a driver for. It is the right place to bring qnnet up.
- **Networking:** QEMU runs in an Alpine container in colima, with the firmware's LAN9118 on a TAP device bridged to real Linux networking. See [Running QEMU in colima](#running-qemu-in-colima).
- **Limits:** QEMU isn't cycle-accurate, so it gives no performance figures, and its models have no TRNG. Both are left to the boards.

#### Running QEMU in colima

macOS has no simple TAP device, and QEMU's user networking (slirp) terminates TCP inside QEMU itself, which is too forgiving for testing a TCP stack. So QEMU runs inside a Linux container in colima. There the emulated board sits on a bridge with a real Linux TCP stack, and the same image runs unchanged on Linux CI.

**Checked on this Mac on Dec 1, 2026:**
- **colima VM:** macOS Virtualization framework, aarch64, kernel 6.8, 4 CPUs, 6 GB. It has `/dev/net/tun`, TUN built in (`CONFIG_TUN=y`), the bridge module loaded, and `netem` available (`CONFIG_NET_SCH_NETEM=m`).
- **QEMU:** `alpine:3.22` (13.4 MB base) with `apk add qemu-system-arm` gives QEMU 10.0.0, with `mps2-an386` (Cortex-M4) and `mps2-an500` (Cortex-M7).
- **Networking:** a container run with `--cap-add NET_ADMIN --device /dev/net/tun` created `tap0`, bridged it to `br0`, and QEMU attached the board's built-in LAN9118 to it. `info qtree` shows `lan9118 → netdev n0`, and `info network` shows `n0: type=tap, ifname=tap0`.
- **Fault injection:** `tc qdisc … netem loss 1% delay 2ms 1ms reorder 5% duplicate 0.5%` applies inside the container.
- **Debian too:** `debian:trixie-slim` (QEMU 10.0.13) gave the same result. Alpine is chosen for size.

**It joins the existing harnesses in `docker/`.**
- **colima setup:** `docker/colima.sh` already prepares the VM, its CAN modules and the Docker context for the CAN and federation harnesses. It gains one line: `modprobe bridge sch_netem`.
  - Like `vcan`, these modules don't survive a VM restart, and the run above may have relied on them being loaded on demand.
  - TUN is built into the kernel and needs nothing.
- **Docs and scripts:** `docker/README.md` gets a QEMU section, and the scenarios sit beside `can.sh` and `federation.sh`.

**The image**, `docker/qemu/Dockerfile`:

```dockerfile
FROM alpine:3.22
RUN apk add --no-cache qemu-system-arm iproute2 iproute2-tc dnsmasq tcpdump
COPY run.sh /usr/local/bin/qnnt-qemu
ENTRYPOINT ["qnnt-qemu"]
```

**The network inside the container:**

```
 container (Alpine, NET_ADMIN, /dev/net/tun)
 ┌──────────────────────────────────────────────────────────────────────┐
 │  host qnnt nodes (linux-musl builds)       dnsmasq (DHCP for qnnet)  │
 │  gateway: federation :2223, cluster key    tcpdump -w capture.pcap   │
 │        │ 192.168.77.1                            │                   │
 │  ══════╧═════════════════ br0 ═══════════════════╧═════════════      │
 │        │ tap0  (netem: loss/delay/reorder)   │ tap1                  │
 │  qemu-system-arm -M mps2-an386          qemu-system-arm -M mps2-an500│
 │  firmware A (LAN9118, DHCP .10–.50)     firmware B                   │
 │  UART → container stdout, prefixed [A]  UART → stdout, prefixed [B]  │
 └──────────────────────────────────────────────────────────────────────┘
```

**What `run.sh` does, in order:**
1. **Bridge:** creates `br0` at 192.168.77.1/24, then one TAP device per firmware image, attached to it.
2. **Faults (optional):** applies any `netem` settings to the TAP devices (`--netem "loss 1% reorder 5%"`).
3. **DHCP:** starts `dnsmasq` on `br0`, so qnnet's DHCP client is exercised. A `--static` flag skips it.
4. **Host side:** starts the qnnt nodes the scenario needs: a gateway with federation on 2223 and a test key, and the publishers and subscribers it talks to. They are the normal qnnt programs built for Linux musl by `zig build` on the Mac and mounted from `zig-out/`.
5. **Firmware:** boots each image with `qemu-system-arm -M <board> -nographic -kernel <elf> -netdev tap,ifname=tapN,script=no,downscript=no -net nic,netdev=n0`. UART output goes to the container's stdout, prefixed with the image's name.
6. **Capture:** with `--pcap`, records `br0` to `zig-out/qemu/capture.pcap`, which opens in Wireshark on the Mac.
7. **Result:** waits for the scenario's pass or fail line from the firmware or the host side, and exits with that status.

**How it's run:**

```sh
zig build qemu -Dboard=mps2_an386 -Dapp=interop            # one firmware against a host gateway
zig build qemu -Dscenario=mcu-to-mcu                        # an386 publishes, an500 subscribes, via the gateway
zig build qemu -Dscenario=conformance -Dnetem="loss 1%"     # qnnet's TCP under injected faults
```

- **What the build step does:** it builds the firmware and the Linux musl host programs for the container's architecture (aarch64 on this Mac, x86_64 on most CI runners), then runs:
  ```sh
  docker run --rm --cap-add NET_ADMIN --device /dev/net/tun -v ./zig-out:/work qnnt-qemu …
  ```
- **Which Docker:** under colima on macOS, prepared by `docker/colima.sh`, as for the CAN and federation harnesses. A `-Dqemu-net=user` option runs a Homebrew QEMU natively over slirp instead, for a quick boot check with no container.
- **On CI:** the same image and command. GitHub's hosted Linux runners allow `NET_ADMIN` and `/dev/net/tun` in containers. The image is built for both architectures from the same Dockerfile.

**Why this setup:**
- **Two firmware images on one bridge** test MCU-to-MCU delivery through a host gateway, the path a real robot with two boards would use.
- **The real Linux TCP stack** is what qnnet must interoperate with.
- **`netem`** makes loss, reordering, duplication and delay reproducible, which the qnnet conformance tests need.
- **The capture** makes any failure inspectable after the fact.

**Still to do:** boot a minimal Zig image on `mps2-an386` in this container and get one frame through the LAN9118 into `br0`. The networking is proven; the firmware side isn't yet.

### 2. Teensy 4.1

PJRC's Teensy 4.1:
- **CPU:** an NXP i.MX RT1062 Cortex-M7 at 600 MHz, with a double-precision FPU.
- **Memory:** 1 MiB of RAM, split as 512 KiB of tightly coupled memory (TCM) and 512 KiB of OCRAM. 8 MiB of flash, and optional PSRAM.
- **Network:** an on-chip 10/100 Ethernet MAC with hardware timestamps, and a DP83825I PHY on the board.
- **Identity and randomness:** a TRNG, and a MAC address PJRC burns into its fuses.

**Native Zig, piece by piece:**

- **Boot.**
  - The RT1062's boot ROM reads a FlexSPI configuration block and an image vector table (IVT) from the start of flash, so the linker script and a Zig `boot_header.zig` emit both.
  - Teensy's own core does the same in a few hundred lines of C, which is a reference for the values, not code to link.
  - Flashing goes through the Teensy's bootloader chip with `teensy_loader_cli`, from a HEX file that `zig build` emits.
- **Clocks and memory.**
  - The ARM PLL is set to 600 MHz, and the FlexRAM banks are split between instruction TCM, data TCM and OCRAM by writing `IOMUXC_GPR17`.
  - The MPU marks peripheral and DMA regions, and the caches are enabled.
  - All of this follows the RT1062 reference manual; NXP's BSD-licensed SDK is a cross-check.
- **Ethernet.**
  - The ENET driver uses enhanced buffer descriptors in uncached OCRAM, a 50 MHz RMII reference clock from the ENET PLL, and MDIO for the PHY, with link and speed from the PHY's status register.
  - QNEthernet, the usual Teensy Ethernet library, is a reference for the PHY's reset and strap sequence; its code isn't copied (licence to check if any is ever reused).
- **Hardware timestamps.** The ENET's IEEE 1588 timer stamps every frame in its descriptor. qnnet passes those stamps up with the segment, so `t1` and `t4` of the time exchange are taken at the wire.
- **Logs.** LPUART6 on pins 0/1, through any USB-serial adapter. The Teensy's USB device port, used as a serial port, needs a USB device stack. That is worth writing later, for convenience, but no part of the plan depends on it.
- **Timer and randomness.** The GPT gives microseconds, and the cycle counter (DWT) is used for benchmarks. The TRNG supplies TCP initial sequence numbers and the time nonce.

**Memory profile:** with 1 MiB, the budgets stop being a constraint.

| Teensy profile | Value |
|---|---|
| Published topics × subscribers each | 8 × 4 |
| Subscriptions | 8 |
| TX ring per topic | 16 KiB |
| `max_frame_bytes` | 16 KiB |
| qnnt RAM total | ≈ 260 KiB, in OCRAM |
| qnnet descriptors and packet buffers | ≈ 40 KiB, in uncached OCRAM |

The core's small state stays in data TCM. Ring and parser buffers are touched only by the CPU, so the data cache needs no maintenance for them. Only the ENET descriptors and packet buffers need uncached memory, or cache maintenance around DMA.

**What already checks out.** TOLD and HMAC were built as a Cortex-M7 static library (`-OReleaseSmall`):
- **Size:** 8.3 KiB of code.
- **ABI:** its build attributes declare the hard-float ABI.
- **External symbols:** with `-fno-unwind-tables`, the only ones it needs are the `__aeabi_memcpy`/`memclr`/`memmove` family. A Zig firmware provides those itself.

The same facts make the **optional Arduino package** possible: a precompiled `libqnnt_mcu.a` plus C++ glue over QNEthernet, for people who live in Teensyduino or PlatformIO. That package is no longer on the critical path. It comes after the native board support, built from the same core.

**Expected performance (estimates):**
- **Throughput:** limited by 100 Mbit Ethernet rather than the CPU. At 600 MHz the core and qnnet should not be the bottleneck below tens of thousands of small messages per second.
- **Latency:** sub-millisecond publish → host callback on a wired LAN.
- **CPU:** measured with the DWT cycle counter around `poll`.

## Live update on the Teensy

The Teensy should take new firmware the way it takes data: over qnnt, while it runs, without a USB cable, and without the risk that a bad image or a power cut leaves it unreachable.

### What makes it easy here

The Teensy port copies all of its code into ITCM and its data into DTCM at reset (boards/teensy41/link.ld), and nothing executes from flash afterwards. So the running firmware can erase and program flash freely, even the region it was loaded from, without stalling and without the RAM-resident flash routines other designs need. And a firmware's address in flash does not matter, because it runs from fixed RAM addresses wherever it is stored: any slot can hold any image.

### Flash layout

8 MiB of QSPI flash, of which 7936 KiB is usable; above that, from 0x607C0000, Teensy's EEPROM emulation and reserved area are left alone.

| Region | Size | Contents | Written by updates? |
| --- | --- | --- | --- |
| 0x60000000 | 64 KiB | the boot structures the ROM reads (FlexSPI block, IVT, boot data) and **stage 1**, a small loader | never |
| 0x60010000 | 2 × 4 KiB | the **slot table**, two copies | yes, alternately |
| 0x60020000 | 3 MiB | **slot A** | when B runs |
| 0x60320000 | 3 MiB | **slot B** | when A runs |
| 0x60620000 to 0x607C0000 | about 1.6 MiB | spare | no |

**Stage 1** runs from flash: it reads the slot table, picks the slot to boot, checks its image, splits FlexRAM for that image's code size, copies the image's code and data into ITCM and DTCM, and jumps to it -- what the reset handler does today, with the source chosen at run time. It is never updated over the network, so it is kept small and simple; changing it is a USB job.

**A slot image** is a signed header and a payload. The header holds the version, the code and data lengths and their load addresses, the entry point, the FlexRAM split, a SHA-256 of the payload, and an Ed25519 signature over all of that. The payload is the code bytes followed by the data bytes. A build step turns an application's ELF into a slot image; the application is linked without boot structures, which now belong to stage 1.

**The slot table** records, for each slot, its header's digest and its state (empty, trial, confirmed), plus which slot to boot and how many times a trial slot has been tried. Each update writes the copy not written last, with a sequence number and a CRC, so a power cut during a table write leaves the other copy intact and current.

### Delivery over qnnt

The image travels as ordinary qnnt traffic, on two topics per node:

- `<node>/update`, published by the host tool, subscribed by the node: TOLD frames `begin` (the signed header), `chunk` (offset and up to 1 KiB of payload) and `apply`;
- `<node>/update/state`, published by the node: its phase (idle, receiving, verifying, ready, applying, confirmed, rolled back, failed), the offset written so far, the target slot, the running version, and an error if any.

The host tool, `qnnt-flash <node> image.slot`, sends chunks only up to a window (8 KiB) beyond the offset the node last reported. That paces the transfer to flash speed rather than network speed: qnnet's receive window is constant, so pacing has to come from the application, and the state topic provides it. A dropped link is resumed, not restarted: a `begin` with the same digest continues from the reported offset.

Topics rather than request/reply because the microcontroller node has no request/reply yet (a later item). When it has, the transfer can move to it without changing anything below.

### Programming in the background

Writes go to the slot not running, through FlexSPI IP commands: write enable (0x06), sector erase (0x20, 4 KiB) and quad page program (0x32, 256 B), with status reads (0x05) -- the sequences PJRC's teensy4/eeprom.c uses for its EEPROM emulation. Teensy's code waits for each erase; here an erase is started and its status polled from the main loop, one flash operation per `poll`, so a 30-400 ms sector erase never stalls the node. Normal topics keep flowing throughout; only the switch interrupts service.

The node hashes the payload as it writes it, then reads the slot back from flash and hashes it again, which catches programming errors as well as transfer ones.

### Trust

The update topic is ordinary data-plane traffic, which SECURITY.txt describes as unauthenticated, and the cluster key only says "one of ours". So every image is **signed with Ed25519** by the operator, whose private key never leaves the machine that builds releases (`qnnt-image --sign key`). The public key is compiled into the firmware. The running firmware checks the signature once, when an image arrives, and only then records the header's digest in the slot table. Stage 1 checks integrity, not authenticity: it boots a slot only if its header matches the recorded digest and its payload matches the header's SHA-256. That split keeps the never-updated loader small -- measured on the Cortex-M7, Ed25519 verification with SHA-256 is 40.5 KiB, the loader's path without it 8.7 KiB -- and loses nothing: code already running on the board could write the table regardless, so a loader check would not stop it. Versions must increase; going back to an older one takes a signed header that says so.

### Switching, and getting back

1. Verified, the slot is written into the table as **trial**, and the node reports `ready`.
2. On `apply` (or at once, if the tool asks), the node reboots.
3. Stage 1 boots the trial slot, counting the attempt in the table first, with the watchdog (RT1062 RTWDOG) armed.
4. The new firmware **confirms** itself once it is healthy: gateway up, time synchronised, and an application hook if one is given, within a minute. Confirming marks the slot confirmed in the table.
5. If it hangs, the watchdog reboots it; if it never confirms, it reboots itself. After three unconfirmed attempts, stage 1 boots the previous confirmed slot instead, and that firmware reports `rolled back` with the failed version.

A power cut anywhere in this leaves a confirmed slot and a readable table. The worst case is a lost update, never a board that does not boot.

USB stays the recovery path for anything else: the Teensy's bootloader chip can always be reached with the button and `teensy_loader_cli`. The first installation is also by USB: stage 1 and slot A as one HEX.

### Downtime

The download costs no downtime. The switch is one reboot. Stage 1 copies an image of a few hundred KiB from flash in milliseconds; then come DHCP and the federation handshake. The estimate is 1-3 s before the node publishes again, and host subscribers reconnect by themselves, as they do after any publisher restart. Requesting the previous address straight away (DHCP INIT-REBOOT, a small addition to qnnet) would shorten it.

Changing code without a reboot -- swapping functions in ITCM under a running node -- is not attempted. Every connection, ring and clock would have to carry across into a new layout, for a saving of seconds.

### Testing

- **On the host, every commit:**
  - the slot table and stage 1's choice, as pure Zig against a simulated flash, with a power cut injected after every single erase and program step: the result must always boot a complete, verified image;
  - signatures with test keys, tampered headers and payloads;
  - the transfer state machine against a scripted host, including resume after a cut link.
- **Host interop:** the node on the POSIX port with a file standing in for flash, updated by `qnnt-flash` through a real qnnt gateway, killed and resumed midway.
- **QEMU, in CI:** stage 1 and two slots on `mps2-an386`, with a region of SSRAM that the ELF does not cover acting as flash. The scenario updates the leaf, reboots into it (SYSRESETREQ), confirms, then updates to a deliberately broken image and checks the rollback. Whether QEMU's system reset leaves that region intact is to be checked first.
- **On the Teensy,** after bring-up: real flash programming, then the same scenario, and power pulled during each step.

## Later: Espressif boards

Not scheduled: these follow live update on the Teensy, in this order. The plan for them is kept here so it is ready when they come.

### ESP32-S3

The ESP32-S3 comes first among the ESP32s. It is an Xtensa LX7, dual core at 240 MHz, with 512 KiB of SRAM, a hardware USB Serial/JTAG port and Wi-Fi, and no Ethernet MAC. The RISC-V ESP32-C6, which upstream Zig compiles natively, moves to the later items.

**Compiler.** Upstream Zig 0.16 has no Xtensa backend ("compiler backend unavailable", checked). There are two ways to keep the code in Zig, and a time-boxed spike chooses between them:

- **An Xtensa-enabled Zig fork.** `kassane/zig-espressif-bootstrap` builds Zig on Espressif's LLVM fork, which has the Xtensa backend, with `-Dtarget=xtensa-freestanding-none -Dcpu=esp32s3`. This is native Zig codegen, the preference throughout this plan. Its risk is that it is unofficial and must track the Zig version qnnt pins: it has a 0.16 tag and a newer development line, and which of them is current needs checking.
- **Zig's C backend plus Espressif's gcc.** `-ofmt=c` turns the core into C (checked: about 9,700 lines for TOLD and HMAC), and Espressif's official `xtensa-esp32s3-elf-gcc` compiles it. The sources stay Zig; only the last step is gcc. It keeps qnnt on upstream Zig, at the cost of a second compiler in the build and inline assembly written in gcc's syntax.

The spike builds the core both ways, boots each in QEMU, and compares correctness, size and build friction. The fork is taken if it builds qnnt unmodified on the pinned Zig version; the C backend is the dependable fallback.

**Boot.** The ROM loads an image straight from flash offset 0, with no second-stage bootloader: `esptool elf2image --ram-only-header`, the way NuttX's "simple boot" does it on the S3. The first version links everything, code and data, into internal SRAM, which the leaf fits with room to spare, so the ROM copies it all in and the startup needs no flash MMU or cache setup. Executing from flash comes later, if the code ever outgrows RAM.

**Board package** (`boards/esp32s3/`), in Zig:
- startup: the ROM leaves watchdogs running (the RTC watchdog, the super watchdog and the timer-group watchdogs), so they are disabled first; then the CPU clock to 240 MHz, the stack, and Xtensa's windowed-register exception vectors. Only core 0 runs; the second core stays in reset, as the ROM leaves it.
- clock: SYSTIMER's 52-bit counter at 16 MHz, for microseconds;
- console: UART0, which is QEMU's serial port, and on boards the built-in USB Serial/JTAG, a FIFO with registers rather than a USB stack;
- randomness: the RNG register, with the SAR ADC noise source enabled when Wi-Fi is not running to feed it;
- identity: the MAC address in eFuse, for the node id.

**Networking, in order:**
1. **`open_eth` in QEMU.** Espressif's QEMU emulates the OpenCores Ethernet MAC, a simple DMA-descriptor controller, and a Zig driver for it is small. It puts the S3 through the same `ping`, `leaf` and fault scenarios as the MPS2 boards, in the same container and in CI.
2. **W5500 over SPI on boards.** In raw-frame mode (MACRAW) it is just another NIC under qnnet: SPI transfers, a TX and RX buffer and an interrupt pin. This gives a wired S3 on the bus with no Espressif binaries.
3. **Wi-Fi.** It is the reason most people pick an ESP32, and the hard part.
   - **No Zig-only option.** Espressif ships the Wi-Fi MAC and PHY only as binary libraries, built for Xtensa on the S3, which call into an OS adaptation layer: about a hundred functions for tasks, queues, semaphores, timers, interrupts and memory, normally provided by ESP-IDF and FreeRTOS.
   - **Preferred: provide that layer in Zig.** The binaries' calls would run on a small cooperative scheduler, with qnnet carrying TCP/IP on top of the Wi-Fi driver's frame interface. The Rust embedded project did exactly this (esp-wifi, now esp-radio, without ESP-IDF, the S3 included), so it is feasible. It is the largest single item after qnnet, and it is tied to one binary version per release.
   - **Fallback:** an ESP-IDF component. The core is built for Xtensa as above, ESP-IDF supplies Wi-Fi, FreeRTOS and lwIP, and the core runs on the POSIX-style socket port inside one FreeRTOS task. Less native, but conventional and safe. Whether to take it is decided after a time-boxed spike on the native layer.

**Testing.** Espressif's QEMU fork has an `esp32s3` machine (`qemu-system-xtensa -M esp32s3`). It is not in Alpine's packages, so the QEMU image gains Espressif's prebuilt Linux release. A third-party ESP-IDF component runs that QEMU with `-nic ...,model=open_eth` on the S3 machine, but no Espressif source seen so far confirms it, so checking it is the spike's first step. If it does not hold, the S3's network scenarios are manual on a board with a W5500, and CI keeps building the images. Wi-Fi can only be tested on hardware.

### ESP32-C6

RISC-V (RV32IMAC), compiled by upstream Zig natively (TOLD and HMAC measured at 13.2 KiB). Most of the S3 work carries over: the W5500 driver, the console approach, and the Wi-Fi OS layer, which is architecture-neutral Zig, with the C6's RISC-V Wi-Fi binaries. What it adds is its own startup, and an Espressif QEMU machine if one exists by then.

## API

Zig, with a C ABI (`include/qnnt_mcu.h`) mirroring it:

```zig
const mcu = @import("qnnt").mcu;
const board = @import("board");            // boards/<name>, selected by -Dboard

const Config = board.profile;               // or a custom mcu.Config{ ... }
var arena: [mcu.arenaBytes(Config)]u8 align(8) linksection(board.bulk_ram) = undefined;
var node: mcu.Node(Config) = undefined;

pub fn main() noreturn {
    board.init();                           // clocks, caches, timer, UART, NIC
    node.init(&arena, .{
        .node_id = board.uniqueId(),
        .gateway = "192.168.1.10:2223",
        .cluster_key = board.clusterKey(),
        .publisher_ports = .{ 5100, 5199 },
        .ip = .dhcp,
    }, board.nic());

    const imu = node.publisher("robot/imu", .frames, .latest);
    _ = node.subscribe("robot/cmd_vel", .frames, onCmdVel, null);

    while (true) {
        if (board.imuReady()) _ = node.publish(imu, encodeImu(node.busNowUs()));
        const next_us = node.poll(board.nowUs());   // network, timers and callbacks
        board.sleepUntil(next_us);                  // WFI until then or a NIC interrupt
    }
}
```

Events (`link_up`, `link_down`, `address_acquired`, `gateway_up`, `gateway_down`, `subscriber_joined`, `subscriber_left`, `publisher_connected`, `skipped`, `frame_too_large`, `time_synced`, `time_lost`) are counted always, and delivered through an optional callback from `poll`. Counters are readable at any time for a diagnostics topic of the MCU's own.

Configuration is a compile-time value, not environment variables. The same settings that hosts read from `QNNT_*` keep their names in `Config`, so documentation stays shared.

## Performance

**What sets the limits**

- **The link, then the stack.**
  - On-chip 100 Mbit MACs (Teensy, ESP32-P4) should reach most of line rate.
  - A W5500 on SPI manages roughly 10–15 Mbit/s.
  - ESP32 Wi-Fi reaches 10–20 Mbit/s and varies.
- **Per-message cost in the core is small:** a copy into the ring and a few bookkeeping writes. With qnnet there is no second copy into a TCP send buffer, so a byte is copied once into the ring and once into the NIC's transmit buffer, or zero times where the NIC can DMA straight from the ring.
- **Per-write cost dominates for small messages.** That is why coalescing at `poll` granularity is the main lever, exactly as on the i.MX8M.

**Latency**
- Publish → wire takes at most one loop iteration plus qnnet's output path: tens of microseconds with an interrupt-woken loop.
- `poll` returns the next deadline, so an idle node sleeps instead of spinning.

**Host side**
- Each MCU topic a host subscribes to costs that host one subscription thread, as any remote topic does.
- An MCU publisher with `latest` never slows host publishers or other subscribers.

**Benchmarks to run** on each board, against the same host tools used so far, with figures saved to `bench/`:
- `qnnt-perf` on a host, subscribed to an MCU topic: rate, size, gaps (skips show as sequence gaps).
- Round trip with `qnnt-node-6`'s echo against an MCU echo firmware: p50/p99 latency for 64 B–1 KiB, at 100 Hz, 1 kHz and unpaced.
- MCU CPU from the cycle counter around `poll`, and RAM and flash from the linker map, per board profile.
- **qnnet against lwIP** on the same board, and coalescing on against off.
- Time offset and error bound against the gateway, with software and with hardware timestamps.

## Scope

**In:**
- text and TOLD publish and subscribe;
- the federation leaf with signed time;
- `latest` and `strict` publishing;
- events and counters;
- the C ABI;
- qnnet;
- board support for `mps2-an386`/`an500` and Teensy 4.1;
- live update for the Teensy: signed images over qnnt, A/B slots, automatic rollback.

**Later:**
- Request/reply. A responder is a listener plus a parser, so it's small, but it's not needed first.
- Pattern subscriptions, which become easy once `fed-sync-for` exists.
- A `keep_last(n)` subscriber.
- Publishing from an ISR, through an SPSC queue drained by `poll`.
- Espressif's boards: the ESP32-S3, then the ESP32-C6, then the classic ESP32 and its on-chip Ethernet MAC.
- The Arduino package; IPv6; request/reply on the microcontroller, which the update transfer would then use.

**Out:** holding or mirroring a registry; Unix sockets and shared-memory rings; relaying third-party federation entries; `QNNT_*` environment configuration; the tools (`qnnt-ls`, `-cat`, `-perf` run on hosts and already see MCU topics).

## Testing

- **On the host, every commit:** the core on the POSIX socket port against real qnnt nodes in the same test run.
  - A host subscriber receives every MCU message in order.
  - An MCU subscriber receives a host topic.
  - Gateway restart; MCU "reboot" (a new core instance with the same NodeId and a lower version); link flap; slow subscriber under `latest` and under `strict`.
  - Federation with an old gateway (no `fed-sync-for`, no time extension).
- **qnnet on the host, every commit:** the scripted segment tests, two instances over a lossy simulated wire, and fuzzers for every input parser.
- **Fuzzing of the core's parsers:** the incremental TOLD and line parsers, and the federation line reader, fed arbitrary splits of valid and invalid streams. They must agree byte-for-byte with `Told.readFrame` on the same input.
- **QEMU, every commit:** firmware for `mps2-an386` and `mps2-an500` in the Alpine QEMU container, on a TAP bridge with host qnnt nodes.
  - It runs the interop suite, MCU-to-MCU delivery through a host gateway, and the qnnet conformance tests under `netem`.
  - The same container runs locally under colima and on CI.
- **Static checks:** a build step that fails if the MCU core or qnnet links `std.Thread`, `std.Io.Threaded`, an allocator other than the arena, or anything from `std.posix`.
- **Boards, before each release:** Teensy 4.1 runs the interop suite and the benchmarks against a host. Results go to `bench/`, and any departure from the QEMU results is a bug.

## Phases

1. **Split out the protocol code** (done, Dec 1, 2026): `lib/proto/`, holding `fed-entry` format and parse, URIs and NodeId text, used by the host library. No behaviour change, existing tests unchanged.
2. **Host changes** (done, Dec 1, 2026), backward compatible: `fed-sync-for`, same-origin re-take after the serve window, and the time extension. The time extension covers the gateway's side (`cn=`, the signed `ok`, `fed-time`) and a connecting host's side (measuring the offset to each peer, shown in `peers`). Interop tests with the previous release on both sides, plus tests with injected clock offsets, a tampered signature, and a replayed `ok`.
3. **The MCU core on the POSIX port** (done, Dec 1, 2026; see "Phase 3 as built" below):
   - publisher with ring and cursors;
   - federation leaf with time;
   - subscriber with incremental parsing;
   - C ABI;
   - host interop tests and fuzzers;
   - the static "no threads, no heap" check.
4. **qnnet and the QEMU board** (done, Dec 2, 2026; see "Phase 4 as built" below):
   - First, prove the toolchain: the `docker/qemu` Alpine image, and a minimal Zig image booting on `mps2-an386` inside it, with one frame through the LAN9118 into `br0`. The container networking is already proven.
   - Then qnnet (ARP, IPv4, ICMP, DHCP, TCP), with its scripted tests and fuzzers on the host.
   - Then the `mps2-an386` and `an500` board support, and the interop suite in QEMU in CI.
   - lwIP as a second transport on the same QEMU board, for the comparison.
5. **Teensy 4.1** (running on the board, Dec 2, 2026 -- see boards/teensy41/README.md; IEEE 1588, interrupts and sleep, benchmarks and the Arduino package still open): boot header, clocks, FlexRAM, MPU and caches, ENET and PHY driver, IEEE 1588 timestamps, TRNG and UART. Then the interop suite and the benchmarks on the board, budgets written back here, and the optional Arduino package.
6. **Live update on the Teensy** (done, Dec 2, 2026; see "Live update on the Teensy" and "Phase 6 so far"):
   - **The slot logic first, on the host** (done, Dec 2, 2026): slot image format, slot table, stage 1's choice, with the power-cut tests against a simulated flash; Ed25519 signing and checking.
   - **The tools:** `qnnt-image` (ELF to signed slot image) and `qnnt-flash` (the transfer, with resume).
   - **The node side:** the update topics, background programming as a state machine, the confirm and rollback flow; tested on the POSIX port against a real gateway, with a file as flash.
   - **QEMU:** stage 1 and slots on `mps2-an386`, the update and rollback scenario in CI.
   - **Teensy:** stage 1 in Zig (the reset handler, choosing its source), FlexSPI programming, the watchdog; then the scenario on the board, with power cuts. This needs phase 5's bring-up first.
7. **Later items** as needed:
   - **Espressif boards** (see "Later: Espressif boards"): the ESP32-S3 first -- a spike choosing the Xtensa compiler route and checking Espressif's QEMU, its board package, `open_eth` in QEMU, a W5500 for wired boards, then Wi-Fi -- then the ESP32-C6, reusing the S3's W5500 driver and Wi-Fi layer, then the classic ESP32;
   - request/reply on the microcontroller, patterns, ISR publishing, IPv6.

### Phase 3 as built

- **Where it lives:** `lib/mcu.zig` (root), `lib/mcu/` (node, ring, parser, clock, transport, `ports/posix.zig`), `lib/mcu_c.zig` with `include/qnnt_mcu.h`. The root sits beside `lib/qnnt.zig` because Zig modules cannot import outside their root's directory, and the core shares `lib/proto/`.
- **Measured on a Cortex-M4** (`zig build mcu-cortex-m4`, `-OReleaseSmall`, the C ABI's default configuration): 18.2 KiB code and constants, 12.5 KiB static RAM, no data section. External symbols are the `__aeabi_mem*` helpers, `__aeabi_uldivmod` and `strlen`, which any C runtime provides. The first build was 31.7 KiB: resetting the node with `self.* = .{}` stored a 13 KiB zero template of it in flash, so resets are now field by field.
- **Differences from the text above:**
  - `poll()` takes no argument; the node reads the clock passed in `Options.now_us`, which also timestamps the time exchange.
  - Message callbacks get the raw bytes of a line (with its newline) or a whole TOLD frame; decoding is the application's, as `Told.decode` does it.
  - A `latest` subscriber stalled in the middle of a message is let go when the ring needs its space, rather than torn; it reconnects as a host subscriber does.
  - The clock filters, slews and rejects outliers, but does not estimate the crystal's frequency yet; its error bound assumes 50 ppm of drift instead.
  - The C ABI holds one node with the default limits (the header's `QNNT_MCU_*` numbers).
- **Tests:** 43 core tests against a mock transport (ring, parser with fuzzing against `Told.readFrame`, clock, publish policies, the leaf against a scripted gateway with a skewed clock, forged signatures, an older gateway and the `fed-sync-for` fallback), a source check that the core neither allocates nor reaches the OS, a C smoke test of the ABI, and an interop test: a real host node as gateway and an MCU node on the POSIX port, exchanging 100 frames and 20 text messages in order both ways, with the MCU's clock synchronised to the host's within the stated bound. Mutations of the allocator rule, the signature check and the endpoint substitution are each caught.

### Phase 4 as built

Done, Dec 1, 2026:

- **The toolchain.** `docker/qemu/` (Alpine, QEMU 10.0) and `boards/mps2_an386/` -- startup and vector table, linker script, SysTick clock, UART, LAN9118 driver -- all in Zig. `zig build firmware -Dboard=… -Dapp=…` builds an image; `docker/qemu.sh <scenario>` boots it on a bridged TAP. The board package serves the AN386 (Cortex-M4) and the AN500 (Cortex-M7), whose LAN9118 sits at 0xa0000000 rather than 0x40200000.
- **qnnet: Ethernet, ARP, IPv4, ICMP echo and TCP** (`lib/mcu/net/`), with `lib/mcu/ports/qnnet.zig` giving the node its transport on it. The stack holds one datagram per pending ARP resolution, so a first SYN is not lost. TCP keeps a send buffer per connection for now; sharing the topic ring, as designed above, comes later.
- **Tests: 25 for qnnet** -- frames byte for byte, and two complete endpoints on a simulated wire: a clean 200 KB transfer with no retransmission, one under 5% loss, 3% duplication and 10% reordering, 20 fuzzed seeds at 8/4/15%, refusal, SYN give-up, keepalive, a full send buffer, RST, zero-window probing, out-of-order segments -- plus fuzzing of every input parser.
- **In QEMU:** `ping` passes on both images; `leaf` -- the node over qnnet, against `qnnt-gateway-check`, a real qnnt gateway built for Linux -- passes on both images and under 5% loss with delay and reordering: signed time (bound about 150 µs, the gateway's key proven), 300 frames out and 100 in, in order. Firmware for the leaf: 29.6 KiB code, 49 KiB RAM with this profile.

Then, Dec 2, 2026:

- **DHCP** in qnnet (`lib/mcu/net/dhcp.zig`): discover, request, renew at T1 by unicast, rebind at T2, NAK and expiry; 7 tests against a scripted server. The leaf takes its address from `dnsmasq` before starting the node, and `dhcp-renew` shows a two-minute lease renewed and kept.
- **Impairment both ways:** `--netem` also shapes the firmware's own traffic, through an `ifb` device on the TAP's ingress. The leaf passes with 5% loss, 2±1 ms delay and 10% reordering in both directions (time bound about 2.8 ms).
- **CI:** `.github/workflows/mcu-qemu.yml` runs every scenario on both images.

- **lwIP as the comparison stack:** lwIP 2.2.1 as the `deps/lwip` submodule, NO_SYS with the raw API, compiled by zig cc into any firmware app named `*_lwip`, behind `lib/mcu/ports/lwip.zig`. `leaf_lwip` passes `leaf`. On `mps2-an386` it needs 66.6 KiB of code and 65 KiB of RAM against qnnet's 33.0 KiB and 49 KiB. Both pass at 5% loss in both directions; at 10%, qnnet passed every run with no gaps while lwIP, at default timers, stalled long enough for the `latest` ring to skip 1–4 messages per run. Details in docker/README.md, "qnnet against lwIP".

Found on the way, for later:

- **Host-side liveness timeouts end MCU connections under heavy loss.** At 10% loss both ways, the host closed some federation and subscription connections during long retransmission stalls (lwIP reported no error of its own). qnnet recovered before anything was lost, but the host's thresholds deserve a look before boards on lossy links (Wi-Fi) depend on them.

### Phase 5 as built

On the board, Dec 2, 2026: every bring-up step passed, through the qnnt node itself -- `leaf` against a gateway on a Mac, with time synchronised (bound ±327 µs, the gateway proven) and 301 frames out and 150 in, in order. Pings: 0.46-1.1 ms, no loss. Two bugs only the board could show, both fixed: the PHY's strap pins were muxed to RMII before its reset, so it latched another address; and the TRNG returned stale entropy until a read of ENT15 cleared ENT_VAL. Details and figures in boards/teensy41/README.md. Still to do: IEEE 1588 timestamps, interrupts and sleeping, benchmarks, the optional Arduino package.

Before the board arrived, phase 5 had been taken as far as building and static checks go. `boards/teensy41/` holds the whole board support in Zig: the boot image (FlexSPI configuration block, image vector table, boot data), the reset path into ITCM and DTCM, MPU and caches, the 600 MHz clock with its voltage step, a GPT1 microsecond clock, the LED, the TRNG, the fused MAC, a polled USB CDC serial port (with the 134-baud reboot into the bootloader), and the Ethernet MAC with the DP83825I PHY. `zig build firmware -Dboard=teensy41 -Dapp=…` builds `blink`, `usb_hello`, `ping` and `leaf` to Intel HEX for `teensy_loader_cli`, and CI builds them.

Values come from PJRC's Teensy core and, for the Ethernet wiring, the board facts QNEthernet relies on (AGPL; no code used). The boot structures were checked word for word against PJRC's, and the alignments the hardware needs against the linked image. Decisions made for this first version: logs over USB serial (no adapter needed), polling rather than interrupts, legacy Ethernet descriptors -- the enhanced ones, with IEEE 1588 timestamps, wait until their layout can be verified on the board. Bring-up order and what each failure points to: boards/teensy41/README.md.

### Phase 6 so far

Done, Dec 2, 2026 -- the slot logic, in `lib/mcu/update/`, pure Zig over a `Flash` interface:

- `image.zig`: the 256-byte signed header (magic, board, version, code and data lengths and load addresses, entry, board parameter, payload SHA-256, Ed25519 signature over the first 192 bytes); signing, and checking signature, board, version and size.
- `table.zig`: the two-copy slot table with sequence numbers and CRC; writes alternate copies; reading takes the newest intact one, across the u32 wrap.
- `boot.zig`: stage 1's decision -- trial boots counted before they happen, rollback after three or on a damaged image, a confirmed slot only booted when header and payload match what the table recorded -- plus `beginTrial` and `confirm` for the running firmware.
- `flash.zig`: the interface, and a simulated NOR flash that keeps NOR's rules (programming only clears bits) and cuts the power during any chosen operation, leaving it half done.
- **16 tests.** The central one runs a device's whole update life -- factory image, first boot and confirm, the update written and put on trial, the boot into it, the confirmation -- and cuts the power at each of its 64 flash operations in turn, plus a second cut during the recovery: every boot is of a complete image, and every run ends on the new version, confirmed. Others: rollback after three unconfirmed boots, a damaged trial never booted, a complete but unrecorded image never booted, tampered headers, another key, another board, a downgrade.
- **Mutations caught:** writing the table to one copy only, not counting trial attempts, skipping the header-digest check. The last one first went unnoticed, which is how the unrecorded-image test came to be written.
- **Bare metal:** the loader path builds for a Cortex-M7 at 8.7 KiB; `zig build test` builds it.

Done next, the same day -- the node-side updater and its messages:

- `flash.zig` gained `AsyncFlash`: an erase or program is started and `busy` polled, so the main loop never waits on a sector erase. The simulation takes a chosen number of polls per operation, and can have a weak cell that loses a bit while reporting success.
- `updater.zig`: `begin`, `chunk`, `apply` in, one flash operation per `poll`, `status` out. The header is checked (signature, board, version, size) before anything is erased; nothing is written while the running firmware is itself still on trial, since the other slot is its fallback; sectors are erased as the payload reaches them, the header's page left blank; the payload is read back and hashed; only then is the header programmed, read back, and the slot recorded as the trial. A cut anywhere before that leaves an erased header. A `begin` with the same digest resumes from what is in flash. Chunks beyond the staging buffer (4 KiB here) are refused as `busy`, which is the flow control: the sender keeps a window beyond the reported `written`.
- `update_wire.zig`: the messages as TOLD objects -- `{"op":"begin","header":…}`, `{"op":"chunk","at":n,"data":…}`, `{"op":"apply"}`, and the state object -- for both the node and the host tool.
- **10 more tests.** A transfer through the window to a booted trial; a sender that ignores the window still ends with a correct image; forged, misdirected and old images refused with no flash operation at all; no update while on trial; a dropped link resumed without rewriting; a corrupted transfer caught at verification with the header never written; a weak cell in the header caught by its read back; the power cut at every flash operation of a transfer, each followed by a reboot that boots a whole image and a resend that succeeds; the codec round trip and 2000 random inputs.
- **Mutations caught, six of six:** no digest check, no trial check, no staging limit, the header written first, no header read back (which survived until the weak cell was added), a resume that restarts from zero.
- **Bare metal:** the updater builds for a Cortex-M7 at 40 KiB of code, almost all of it Ed25519 -- in the application, not the loader.

Then the update over the bus, end to end on the host:

- `update_service.zig`: the updater bound to a node -- subscribes `<name>/update`, publishes `<name>/update/state` on every change and every half second, resets after an `apply` once the state has gone out. It confirms a trial itself when the node is healthy (joined, gateway proven, clock synchronised: the default answer to the plan's open question, which an application can replace) and resets a trial that is not healthy within a deadline, so the loader counts the attempt. On a board's first boot it writes the slot table, without which no update is accepted.
- `update_sender.zig`: the sending side as a pure state machine, shared by the tool and the tests. A `begin` is repeated until the node's state shows the image; chunks go out within the window; a stall resends from `written`.
- `ports/file_flash.zig`: a file as NOR flash, operations busy for a few polls.
- **Tools** (`zig build mcu-tools`): `qnnt-image keygen | make | show` makes Ed25519 keys and signed slot images and inspects them; `qnnt-flash <node> image.slot` sends one, applies it, and waits for the node to report the new version confirmed -- or the old one back. With `--key` and `--federation-port` it is the gateway itself. `qnnt-update-node` is a simulated board on a flash file, for trying them.
- **End-to-end test** (`lib/mcu_update.test.zig`), real sockets, a host gateway and an MCU node on the POSIX port: v1 boots on a fresh board; v2 (100 kB) arrives over the bus while the node runs, is applied, boots on trial, confirms; v3 arrives the same way, never confirms, and after three boots the loader is back on v2 by itself. The transfer itself takes 24 ms; joining the bus takes 2.2 s.
- **A bug the test found:** the sender kept a chunk's *start* inside the window but not its end, so the last chunk of each window overran the node's staging buffer, was refused, and cost a one-second stall: 12 s for 100 kB. With whole chunks inside the window, 24 ms, no stalls; a unit test pins the rule.
- **With the tools as separate processes:** 450 kB written and verified in 1.0 s, the simulated board rebooted on trial and confirmed; an image signed with another key refused (`bad_signature`), an older version refused (`downgrade`).
- The state message now says whether the running firmware is on trial, which is how `qnnt-flash` tells confirmed from pending. Waiting matters when `qnnt-flash` is the gateway: the node proves itself healthy by joining it, so a tool that left at the reboot would leave the trial to roll back.

Then the Teensy, Dec 2, 2026 -- the live update on the board, update and rollback both (details in boards/teensy41/README.md, "Live update"):

- **Loader** (`boards/teensy41/loader.zig`): the ROM's image, 18 KiB; runs from OCRAM, `boot.choose`, FlexRAM split 256/256 KiB, the slot copied into ITCM and DTCM, a handoff record at the top of OCRAM, WDOG1 at 8 s (paused under the bootloader), jump.
- **Slot firmware** (`-Dslot`, `link_slot.ld`): nothing linked to flash, so flash is programmed in the background while the node runs (`flexspi.zig`: PJRC's sequences, start and poll). The image is the same whichever slot it is written to.
- **`qnnt-image make --elf`** splits a slot firmware's ELF into code (ITCM) and data (DTCM) and refuses anything else; **`qnnt-image hex`** makes the factory HEX, loader plus slot A.
- **`update_leaf`**: the leaf with the update service; `-Dmisbehave=hang|no-confirm` for rollbacks.
- **On the board:** v1 → v2 → v3 over the bus, 83 kB in 0.9-1.0 s each, each confirmed and reported by `qnnt-flash`; v4 that hangs reset by the watchdog three times, then the loader back on v3 by itself, and `qnnt-flash` reporting the rollback.
- **Two bugs the board found:** the loader's code, copied into OCRAM, was still in the data cache when the core fetched it (now cleaned, and the instruction cache invalidated); and a host subscriber stayed on a half-open connection to the rebooted board for ever -- federation now breaks subscriptions to a topic whose remote publisher moved, and the end-to-end test leaks the simulated board's sockets on reset to keep it covered.

Phase 6 is done. Left for later: the update as request/reply once the node has it, delta images, encrypting images, and a key rotation story (the public key is compiled into the firmware today; a new one comes with an update signed by the old).

## Risks

| Risk | Mitigation |
|---|---|
| qnnet's TCP takes longer than planned, or misbehaves against some peer stacks | lwIP sits behind the same transport interface from phase 4, so boards can ship on lwIP while qnnet catches up; the conformance tests are run on both |
| QEMU's LAN9118 model behaves unlike real hardware | the AN500 and Teensy runs cross-check; TAP in the container keeps slirp out of every test, so only the device model is emulated, not the network |
| colima's VM kernel loses `tun`, `bridge` or `netem` after an upgrade | `run.sh` checks for all three at start and fails with the missing one named; CI runs the same image on a stock Linux kernel |
| The RT1062's boot and clock setup is fiddly, and a wrong FlexSPI block bricks nothing but boots nothing | the Teensy's bootloader chip always recovers the board; start from known-good register values cross-checked against Teensy's core and NXP's SDK |
| Espressif's Wi-Fi binaries change their OS-adaptation interface | pin one binary version per release; the ESP-IDF fallback stays available |
| A bad image or a power cut during an update leaves a Teensy unreachable | A/B slots with a never-updated stage 1, alternating table copies, trial boots under the watchdog with automatic rollback, power-cut tests at every step; USB recovery always remains |
| A stolen or careless push installs foreign code | Ed25519-signed images, key kept off the bus and off the devices; monotonic versions |
| The Xtensa-enabled Zig fork lags the Zig version qnnt pins, or stops | the C-backend route builds the same Zig sources with Espressif's gcc; the spike proves both before either is relied on |
| Espressif's QEMU lacks `open_eth` on the S3 machine | the S3's network scenarios run manually on a board with a W5500; CI still builds the images |
| Zig compiler changes (0.16 → next) break bare-metal builds | board images are built in CI on every commit; `minimum_zig_version` pins as today |

## Open questions

- **What "healthy" means before an update is confirmed.** Gateway up and time synchronised is the proposal; should applications be required to add their own check?
- **Who holds the signing key,** and should there be more than one (a release key and a development key the firmware accepts only in development builds)?
- **Apply at once, or on command?** The tool can do either; which should be its default?
- **Later, the ESP32-S3:** which board, and whether either Xtensa compiler route (the unofficial Zig fork, or the C backend with Espressif's gcc) is unacceptable before a spike measures them.
- **Wi-Fi route.** A native OS-adaptation layer in Zig is the preferred route, with ESP-IDF as the fallback. Is the fallback acceptable if the spike shows the native layer is too costly?
- **Require the gateway's proof?** Should an MCU refuse a gateway that can't sign its time, which means refusing older gateways, or accept it with a warning event? Refusing is safer on shared networks; accepting eases mixed-version rollouts.
- **Should hosts adjust anything from peer offsets?** The proposal only reports them. Using them to correct latency figures between hosts is possible, but it is a separate decision.
- **Default publishing policy:** `latest` everywhere, or `latest` only for topics marked as sensors, with `strict` as the default to match hosts?
- **Gateway redundancy:** one gateway address, or a list tried in turn. A list is cheap; it's a question of configuration style.
