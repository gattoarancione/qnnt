# The junction: a public concentrator for a qnnt federation

Design proposal, 2026-12-19. Status: phases 1 to 5 built (2026-12-23). Two runs wait for
hardware: the one through NAT with the junction on the i.MX8M Plus, and phase 4 on the
Teensy itself, which was not connected. Phase 4 ran on the emulated Cortex-M and on the
Teensy's firmware simulated on the Mac. See the "as built" sections.

## Summary

A **junction** is a qnnt node at a public address with one well-known port. Nodes that
cannot accept connections, such as those behind NAT, on a cellular link, behind a firewall
or on a microcontroller, dial it and keep one connection open: the **uplink**. Everything
those nodes publish, subscribe to, serve and request goes over that one connection, and the
junction replicates it:

- **pub/sub:** each message a publisher sends up once goes to every subscriber whose topic
  or glob matches, on every uplink;
- **transmit/receive:** each message a transmitter sends goes to every receiver of that name;
- **request/reply:** a request for a procedure, or for a glob of procedures, goes to every
  matching responder, and every reply comes back to the requester. Identical requests from
  several requesters at the same time are answered by one call, and each of them gets the
  replies.

Nobody needs a port forward, a tunnel or a reachable address except the junction. The
directory keeps its current role: federation still carries the address book between hosts
that can reach each other, and the junction carries the messages for those that can't.

The first phase needs no change to the library. It is two programs on the public API: the
junction itself, and `qnnt-uplink`, which joins a site's whole federation to it. Uplinks
built into the library and into the MCU core come after, once the protocol has been proved.

## Why

Today a subscriber dials the publisher's endpoint, as learned from the directory (SECURITY.txt
section 4). That works on a LAN, inside a VPN, or with `QNNT_PUBLISHER_PORTS` forwarded
through a firewall (EXAMPLES.txt section 7). It does not work when:

| Situation | What fails today |
|---|---|
| A publisher behind NAT or CGNAT (a vehicle, a field device on LTE) | Nothing outside can dial its endpoint, and there is nothing to forward |
| Two sites, each behind its own NAT | Federation can't connect either way, so neither the directory nor the data crosses |
| Many subscribers of one remote topic (a dashboard fleet, several engineers) | Each one dials the publisher, which sends each message once per subscriber over its uplink, often a slow one |
| An MCU leaf | It has to dial a gateway on its own LAN; with no gateway there, it has no bus at all |
| Several responders for one name, such as `status` on each device | The directory allows one responder per name, so there's no way to ask all of them at once |

What all of these need is a meeting point that everyone can dial out to. That's the
junction.

## Goals and non-goals

Goals:

- One public TCP port per junction, the only listener that has to be reachable. Every
  other party only dials out.
- One copy per message on each uplink, whatever the number of subscribers behind the
  junction. A publisher on a 100 kbit/s link serves a thousand subscribers at the cost of
  one.
- **Nothing sent upstream that nobody wants.** A publisher's messages go up only while
  some subscription matches them.
- **A slow subscriber never slows the others,** nor the publisher.
- Authenticated, and with per-node access rules: being on the internet is the point, so
  "anyone who can reach the port gets everything" (SECURITY.txt section 4) is not acceptable
  here.
- The same topic names, globs, framings (lines, TOLD) and semantics as the rest of qnnt. An
  application doesn't know its subscription goes through a junction.

Non-goals:

- **Not a replacement for direct connections.** Nodes that can reach each other keep talking
  directly; the junction is the path when they can't.
- **Not a store.** No persistence, no replay of history, no delivery to a subscriber that
  wasn't connected. That's a recorder, and a recorder can be an ordinary subscriber.
- **Not a message queue** with acknowledgements or exactly-once delivery: delivery is as
  qnnt's is today, in order per publisher, while connected.
- **Not a NAT traversal service.** No hole punching or STUN to connect nodes directly: the
  data goes through the junction. That costs bandwidth on the junction, and it's what
  makes it work on every network.

## Roles and topology

```
   site A (NAT)                         public                          site B (NAT)
 ┌─────────────────────┐          ┌──────────────────┐          ┌─────────────────────┐
 │ nodes ─federation─┐ │          │     junction     │          │ ┌─federation─ nodes │
 │                   ▼ │  uplink  │  :2224 (TCP)     │  uplink  │ ▼                   │
 │            qnnt-uplink ──────────▶ route table   ◀────────── qnnt-uplink         │
 │                     │          │  rings, fan-out  │          │                     │
 └─────────────────────┘          └──────────────────┘          └─────────────────────┘
                                     ▲          ▲
                       uplink        │          │      uplink
               MCU leaf on LTE ──────┘          └────── laptop with a dashboard
```

Three kinds of party dial the junction, all speaking the same uplink protocol:

| Party | What it is | Phase |
|---|---|---|
| **Site uplink** | `qnnt-uplink`, a qnnt node on a site. It subscribes locally to what the junction wants from the site, and republishes locally what the site wants from elsewhere | 1 |
| **Node uplink** | Any qnnt process with `QNNT_JUNCTION=host:port`, alone on its network | 3 |
| **MCU uplink** | The MCU core, using the junction as its gateway and data path | 4 |

A site that has a `qnnt-uplink` doesn't need its nodes to know about the junction:
remote topics show up in the site's directory as ordinary publishers on the uplink's host,
and local topics wanted elsewhere are read from their publishers like any subscription.
That's why phase 1 can be built on the public API alone.

## Ports

| Port | Plane | Binds |
|---|---|---|
| 2222 | registry | loopback, as today |
| 2223 | federation | as today |
| **2224** | **junction uplinks**, TCP | 0.0.0.0, on the junction only |

2224 continues the series. It's configurable (`QNNT_JUNCTION_PORT`) for networks
that block it; whether to also offer 443 is an open question below.

A junction is also an ordinary qnnt node of its own site: it can have a registry,
federation and local publishers, which is how its own process can publish and subscribe. It
doesn't need any of them to relay.

## The uplink protocol

One TCP connection per uplink, carrying many **channels**. Every frame is

```
u32 length (big-endian, of what follows) · u8 type · u32 channel · payload
```

Channel 0 is control: text lines in the conventions the registry and federation already use.
Other channels are allocated by whoever opens them and carry data frames, so a message costs
9 bytes of header and no parsing beyond its length. Frames are capped at the uplink's
negotiated `max_frame` (the same limit as `QNNT_MAX_FRAME_BYTES`); a declared length above it
ends the connection, because nothing after it can be trusted to be in step.

### Handshake

Federation's challenge, extended to prove both sides (as the MCU time extension does):

```
J: jct-hello 1 nonce=<hex32>
U: jct-auth node=<node-id> key=<key-id> mac=<HMAC-SHA256(key, nonce‖node-id)> nonce=<hex32> max_frame=65536
J: jct-ok mac=<HMAC-SHA256(key, nonce_U‖node-id)> max_frame=65536 time=<µs>
```

Keys are **per node or per site**, not one cluster key: the junction has a key file
mapping key ids to keys and access rules (see Access). A wrong MAC is answered by closing
the connection, with no reason given, after a delay. The junction's own MAC lets an uplink
refuse an impostor before it believes any routes.

### Declarations (channel 0)

| Line | From | Meaning |
|---|---|---|
| `pub <ch> <topic> framing=lines\|told policy=latest\|strict` | U | I publish this topic; its messages will come on `<ch>` |
| `sub <ch> <topic-or-glob> framing=…` | U | Deliver what matches on `<ch>` |
| `serve <ch> <procedure>` | U | I answer this procedure; requests come on `<ch>` |
| `rx <ch> <name> credit=<n> mode=shared\|exclusive delivery=… keep=… lease_ms=… max=… [schema=…]` | U | I'm a receiver, on these terms; transmitters reach me as `attach` |
| `tx <ch> <name> priority=<n> [schema=…] [delivery=…]` | U | I transmit to this name on `<ch>`, as `grant`ed |
| `receivers <ch> <glob>` | U | Tell me the receivers I may transmit to: `offer <ch> <name> <terms>`, `withdraw` |
| `attach <rx_ch> <ch> priority=<n>` | J | A transmitter now sends to your receiver, on `<ch>` |
| `grant <ch> <n>` | either | Credit for `<n>` more messages: a receiver's party on an attachment, the junction to a transmitter |
| `beat <ch>` | either | An exclusive holder's heartbeat, passed on to each receiver |
| `want <ch>` / `quiet <ch>` | J | Start or stop sending on a `pub` or `tx` channel: someone is (or no longer is) interested |
| `skipped <ch> <n>` | J | `<n>` whole messages on this subscription were dropped by the `latest` policy |
| `close <ch> [reason]` | either | The channel is gone |
| `ping` / `pong` | either | Keepalive, every 10 s; three missed and the connection is dead |

`pub` before `want` is the interest rule: a publisher declares, then stays silent until the
junction says a subscription somewhere matches. A sensor on LTE publishing 40 topics, of
which one is being watched, sends one.

## Replication

### Pub/sub

- **Route table:** topic → publishing channel, and glob → subscribing channels. On each `pub`
  and `sub`, the junction matches the new entry against the other side with the shared
  matcher (`lib/topics.zig`), so globs mean here what they mean to `subscribePattern` and
  `qnnt-ls`. A topic with at least one match is sent `want`.
- **One ring per topic, cursors per subscriber.** A message read from a publisher's channel is
  copied once into the topic's ring. Each subscribing channel holds a cursor, and each uplink's
  writer takes one contiguous span per subscription per pass: coalesced writes, as in the
  MCU data plane and the adaptive-transport ring. Memory grows with topics, not with
  topics × subscribers.
- **Never blocked by the slowest reader.** When a message doesn't fit because a cursor is too far
  behind, the topic's policy decides, as on the MCU:
  - `latest` (default): the lagging cursor jumps to the newest whole message, and the
    subscriber is sent `skipped <ch> <n>`.
  - `strict`: the lagging subscription is closed with `close <ch> slow`, and the subscriber
    resubscribes. Strict means "never silently lose", not "stall everyone".
- **Order:** per topic, as the publisher sent it. There's no ordering across topics, as today.
- **One publisher per topic.** A second `pub` for a topic already published is refused with
  `close <ch> conflict` and logged, matching the directory's first-wins rule and its CONFLICT
  report. See the open questions for merging instead.

### Transmit/receive

Built in phase 5, on `proposals/receive-transmit.md` (see "Phase 5 as built"). The
junction's part:

- A transmitter's message is replicated to **every receiver** of that name. Several receivers
  are expected here: a controller and a logger, or the same setpoint to several drives. This
  is the junction's own feature: on the direct path a name has one receiver
  (`proposals/receive-transmit.md`, open question 7).
- **Credit across the hop:** the junction grants a transmitter the smallest credit any
  `strict` receiver of the name has left, and refills it as they grant more. A `keep_last`
  receiver doesn't hold the transmitter back; it gets the newest message per transmitter.
- **Exclusive receivers:** the junction runs the lease and priority rules on their behalf,
  so a takeover is decided once, at the junction, and every receiver sees the same holder.

### Request/reply

A request names a procedure or a glob, and a mode:

```
req <ch> <procedure-or-glob> mode=gather|first timeout=<ms>
```

followed by the payload on `<ch>`. The replies come back on the same channel, each prefixed
by a line naming the responder (`from <node-id> <procedure>`), then `end <ch> <answered>/<asked>`.

| Mode | Sent to | Replies | Ends |
|---|---|---|---|
| `first` (default for a plain name) | one responder of the name | the first reply | at the first reply or the timeout |
| `gather` (default for a glob) | every matching responder | every reply, as it arrives | when all have answered or at the timeout, with the count |

- **Several responders per name.** The junction, unlike the directory, accepts more than
  one `serve` of the same procedure. That's what makes `gather` useful: `status` served by
  every device, asked once.
- **Shared requests.** When a request arrives for the same procedure and the same payload (by
  hash) as one already in flight, it isn't sent again: the new requester is attached to
  the call in flight and gets every reply from then on, plus the replies already received.
  A hundred dashboards opening at once cost each responder one call.
  - It's opt-in per procedure on the responder's side (`serve <ch> <procedure> share=1`),
    because sharing is only correct when the reply depends on nothing but the payload.
    `get-config` can be shared; `next-id` can't.
  - The shared window is the call's own duration. Nothing is cached after `end`, because
    caching would be a store, which is a non-goal.
- **Timeouts:** the requester's timeout bounds the whole request. A responder that answers
  late is ignored, and its channel stays open.

## Access

Every key in the junction's key file carries rules, as globs, for each verb:

```
# key id     key (hex)         publish            subscribe            serve      request    transmit   receive
site-a       9f3c…             site-a/**          **                   site-a/**  **         -          -
lte-17       41ab…             vehicle/17/**      vehicle/17/cmd       -          -          -          vehicle/17/setpoint
dashboard    77d0…             -                  vehicle/*/pos        -          */status   -          -
```

- A declaration outside its key's rules is refused (`close <ch> denied`) and logged.
- A `sub` with a glob is narrowed, not refused: `**` under the rule `vehicle/*/pos` matches
  only `vehicle/*/pos`. The subscriber gets what it may have, and the log notes the narrowing.
- The file is reread on `SIGHUP`. A rule change closes the channels it no longer allows.

This is the access control SECURITY.txt section 4 says the data plane can't express ("this
node may read sensors/* but not control/*"), for traffic through a junction. Direct
connections are as before.

## Confidentiality

Authentication is required from phase 1, but payloads aren't encrypted until phase 2. Until
then, a junction on the open internet must sit behind TLS termination or a WireGuard
endpoint, and its README says so. Phase 2 adds a Noise handshake (`Noise_XX`, with
X25519, ChaCha20-Poly1305 and BLAKE2s from `std.crypto`) per uplink, which is the per-stream
encryption SECURITY.txt section 9 asks for. It also turns node identities into keys, which is
item 2 there. Encryption is per uplink, not per message, so a small frame pays no extra bytes
beyond the 16-byte tag per write.

The junction itself sees every payload. End-to-end encryption between publisher and
subscribers, with the junction only forwarding, is possible on top. It's not proposed: its
keys would have to be distributed to every subscriber, which is a different system.

## Failure and recovery

| Event | What happens |
|---|---|
| Uplink drops | The junction closes its channels: subscribers of its topics get `close <ch> gone`, and pending requests to its responders count them as unanswered. The uplink redials with backoff (1 s, doubling to 30 s) and declares everything again. |
| Junction restarts | Every uplink redials and redeclares. The junction has no state to recover, by design. |
| A publisher reappears | Its `pub` replaces the closed channel; subscribers' cursors start at its next message. No duplicates and no replay, matching a reconnecting subscriber today. |
| Half-open connection | Caught by the keepalive within 30 s. The same failure that hid the Teensy's reboot (`breakSubscriptionsTo`) is why the keepalive is in the protocol from the start. |
| Junction overloaded | Per-uplink caps (channels, ring bytes, frames per second) and a global ring budget. An uplink that exceeds its cap has new declarations refused with `close <ch> limit`; existing traffic continues. |

**More than one junction** for availability is an uplink listing several addresses and
using the first that answers. Two junctions each serving part of the uplinks need to
exchange routes and traffic between themselves, so a junction has to uplink into another
one. *Built in phase 5 as a tree:* a junction may have one parent, and the link is an
ordinary party at both ends, so it needs no origin ids or hop counts (open question 6).

## Implementation

- **`tools/qnnt_junction.zig`**, a standalone program in phase 1:
  - an event loop over the uplinks: one thread for I/O with non-blocking sockets, and a
    worker for the crypto in phase 2;
  - the route table, the topic rings (the record ring of the adaptive-transport proposal),
    request tracking.
  - Its core is sans-I/O, as the MCU core is, so tests drive it with byte streams and no
    sockets.
- **`tools/qnnt_uplink.zig`**, the site bridge: a qnnt node built on the public API.
  - A `want` for a local topic is an ordinary `subscribe`, whose messages go up the channel.
  - A remote topic the site wants is an ordinary publisher, from `QNNT_PUBLISHER_PORTS` if
    set.
  - It never re-uplinks a topic it republished: it knows its own publishers, so a loop
    through the site is impossible by construction.
  - Its glob interest is the site's: what local subscribers have asked for, which it learns
    from the registry's subscriber reports.
- **`lib/proto/junction.zig`:** the framing, the declaration lines, the handshake, pure and
  shared by the junction, the uplink tool, and later the library and the MCU core, so the
  parties can't drift apart on the wire.
- **Library uplink (phase 3):** `QNNT_JUNCTION=host:port` and a key make a node use the
  junction for any topic or procedure its own directory doesn't have.
- **MCU uplink (phase 4):** the uplink protocol replaces federation as the MCU's way onto
  the bus when no gateway is on its LAN. Its one connection carries everything, which suits
  a device with eight TCP connections better than one per topic.

## Testing

- **The core alone**, driven by scripted byte streams:
  - fan-out to many subscribers;
  - glob matching identical to `topics.zig`'s, checked against the same cases;
  - `want`/`quiet` following interest exactly;
  - `latest` skipping whole messages, with the skip counts equal to the gaps;
  - `strict` closing only the slow subscriber;
  - `gather` counting answers;
  - shared requests calling the responder once.
- A mutation that removes the slow-reader rule (a lagging cursor stalls the ring) must fail a
  test.
- **Access:** every verb denied outside its rule, glob narrowing, rule reload closing
  channels.
- **End to end on one host:** two qnnt clusters on separate registry ports, each with a
  `qnnt-uplink`, joined only through a junction. A publisher in one, subscribers in both,
  through restarts of every party in turn. Delivery checked in order, with no duplicates.
- **Through NAT:** the colima VM behind its NAT as one site, the Mac as the other, the
  junction on the i.MX8M Plus. Fan-out throughput and latency measured against direct
  connections, for the record in `bench/`.
- **The Teensy over the junction** in phase 4, including a live update through it.
- **Fuzzing** the frame parser and the declaration lines, since they face the internet.

## Phases

1. **Pub/sub and request/reply through a junction:** `lib/proto/junction.zig`, the
   junction with authentication and access rules, `qnnt-uplink`; `first` and `gather`,
   shared requests; the end-to-end test. Deploy behind TLS or WireGuard.
2. **Encryption:** the Noise handshake, node identities as keys.
3. **Library uplink:** `QNNT_JUNCTION` for nodes alone on their network; `qnnt-ls`
   shows routes through a junction, `qnnt-cat` works through one.
4. **MCU uplink**, on the Teensy.
5. **Transmit/receive through the junction**, once receive/transmit exists; and several
   junctions exchanging routes.

## Open questions

1. **The name.** *Decided: junction* (2026-12-23), first drafted as "broadcaster", which
   said only replication. Not "broker": the library is brokerless, and the junction is
   where sites meet and pass traffic under access rules, not a party that owns the
   messages; it is also meant as an interconnection between protected sites, not only a
   meeting point for clients. Gateway, bridge, hub, station, relay and exchange already
   name other things in this repository. The protocol verbs are `jct-…`, as federation's
   are `fed-…`.
2. **Port 443.** Offering the uplink on 443, inside TLS, reaches networks that block
   everything else, at the cost of TLS in the junction or a terminator in front of it.
3. **Several publishers on one topic.** First-wins matches the directory. A junction could
   instead merge them, which some fleets (every vehicle on `fleet/pos`) would want, though
   per-vehicle topics with a glob subscription already give them that.
4. **Shared replies beyond identical requests.** As proposed, a requester gets only the replies
   to its own request (or an identical one). Should a requester be able to *watch* a
   procedure and see every reply to anyone, as a subscription? That's useful for
   monitoring, and it means replies are no longer private to the requester, which access
   rules would have to cover.
5. **Direct when possible.** When two parties of a junction could reach each other directly,
   should the junction tell them so and step out of the data path, saving its bandwidth?
   That's the NAT traversal declared a non-goal above, and the first thing users will ask for.
6. **Junction to junction:** a full mesh, a tree, or gossip like federation? *Decided: a
   tree* (2026-12-23). A junction has at most one parent, and its link to it is a party at
   both ends, under each junction's key file. Loops are impossible on a link, because a
   junction never sends a party its own names; a tree has only such links. A mesh would
   need names carrying their origin and hop count, and first-wins would then pick paths
   by timing. Several roots, for availability, stay the uplink's list of addresses.

## Phase 1 as built

Built 2026-12-23: `lib/proto/junction.zig` (the wire), `lib/junction/` (the sans-I/O core,
the key file), `tools/qnnt_junction.zig` (a poll loop around the core) and
`tools/qnnt_uplink.zig`. The library itself is unchanged but for exporting them.

**The wire.** Every frame is `u32 length · u8 type · u32 channel · payload`, as proposed.
Type 1 is a line and goes only on channel 0; type 2 is data and never on channel 0;
an unknown type is skipped, so later phases can add some. Channels the junction opens
(match, call) have bit 31 set, the uplink's have it clear, so neither can collide with the
other's. Before authentication frames are capped at 1024 bytes, so an unauthenticated
peer cannot make the junction buffer a megabyte.

**The handshake differs from the proposal** in two ways, both for safety (phase 2
replaced it with Noise):

```
J: jct-hello 1 nonce=<nonce_J>
U: jct-auth node=<id> key=<key-id> mac=<HMAC(K, "qnnt-jct-auth-v1"‖nonce_J‖id)> nonce=<nonce_U> max_frame=<n>
J: jct-ok mac=<HMAC(K, "qnnt-jct-ok-v1"‖nonce_J‖nonce_U‖id)> max_frame=<n> time=<µs>
```

The two MACs carry different domain labels, so neither can be replayed as the other, and
the junction's binds both nonces, so a recorded `jct-ok` proves nothing in another session.
MACs are compared in constant time. A wrong key gets no reason and is closed after a second.

**Lines as built**, beyond the proposal's table:

| Line | From | Meaning |
|---|---|---|
| `sub <ch> <glob> lazy=1` | U | As `sub`, but nothing is sent until the uplink says `want <match-ch>` |
| `serve <ch> <procedure> share=1` | U | Identical requests in flight may share one call of this procedure |
| `req <ch> <target> mode=first\|gather timeout=<ms>` | U | A request; its payload is the next data frame on `<ch>` |
| `procs <ch> <glob>` | U | Tell me what is served elsewhere that matches |
| `match <sub-ch> <ch> <topic> framing=…` | J | A topic matching subscription `<sub-ch>`; its messages come on `<ch>` |
| `offer <ch> <procedure>` / `withdraw …` | J | A procedure matching `procs <ch>` is served, or no longer is |
| `call <serve-ch> <call-ch>` | J | A request for that procedure; payload on `<call-ch>`, the reply goes back on it |
| `from <ch> <node> <procedure>` | J | The next data frame on request `<ch>` is that responder's reply |
| `end <ch> <answered>/<asked>` | J | The request is over |

Data frames carry no topic, so a glob subscription gets one `match` and one channel per
topic it matches. `want`/`quiet` also go from a lazy subscriber to the junction, per match
channel, and the junction folds them into the publisher's `want`. `procs`, `offer` and
`withdraw` are new: without them an uplink cannot learn which remote procedures to serve
locally. A responder refuses with `close <call-ch> refused`.

**No loops.** The junction never matches a party with its own topics, never offers it its
own procedures and never calls it for its own requests; a gather over a glob that covers a
party's own procedures asks only the others. The uplink never exports what it republished.

**Rings and slow readers** as proposed: each topic is copied once into a ring bounded by
`--ring-bytes` and `--ring-messages`, trimmed to the slowest active cursor. Under `latest`,
a cursor the ring is about to overrun skips to now, and its subscriber is told `skipped`;
under `strict`, it is closed with `close <ch> slow` and matched again from now, so the
uplink sees the gap. Mutations removing either rule, the self-loop rules or the MAC check
each fail a test.

**The uplink** departs from the proposal in what it learns from the site:

- Imports are explicit: `--import <glob>` is a lazy `sub` and a `procs` for that glob. The
  registry knows which topics have subscribers, not which globs local subscribers would
  like, so "the site's glob interest" was not available on the public API. A remote topic
  is republished locally once matched, and the uplink says `want` only while it has local
  subscribers (`subscriberCount`).
- Exports are what the directory lists and `--export` matches (all of it by default),
  rescanned each second. A topic is subscribed to locally only while the junction says
  `want`. A topic's kind comes from `rpc-find`/`sub`.
- The directory does not record framing, so topics are TOLD unless `--lines` matches them,
  and `latest` unless `--strict` matches them; `--share` marks procedures shareable.
- One writer thread drains a 4 MiB queue: a `latest` topic's messages are dropped, and
  counted, when the link cannot keep up; a `strict` one waits.
- It reconnects after 1 s, doubling to 30 s, and redeclares everything.
- The junction port and keys come from `--junction`, `--key-id`, `--key`/`--key-file` or
  `QNNT_JUNCTION`, `QNNT_JUNCTION_KEY_ID`, `QNNT_JUNCTION_KEY` (in phase 2, `--junction-key`
  and `--identity`; see "Phase 2 as built").

**Messages lost on a restart.** Nothing is retransmitted across a reconnect: what was
published while a link was down, or before the uplink's next directory scan noticed a
restarted publisher (up to a second), does not arrive. What arrives is in order and never
twice. That is the pub/sub contract, and the end-to-end check holds it to that.

**Confidentiality.** None in phase 1: lines and data cross in clear, authenticated but not
encrypted. Run the junction behind a TLS terminator or a WireGuard endpoint on an open
network (SECURITY.txt).

**Tests.**

- The core alone (`lib/junction/core.test.zig`, 13 tests): fan-out, globs, no self-match,
  want/quiet with lazy subscriptions, latest skip counts, strict closes, conflicts,
  gather/first/timeouts, shared calls and latecomers, every verb denied, narrowing, reload,
  pings, procs, connections dropping mid-call. The wire has its own tests and a PRNG fuzz
  of 20 000 frames and lines.
- `examples/junction/check.py`, on one host: two sites on separate registries with
  federation off, joined only through a junction. TOLD and text topics cross, procedures
  are called both ways through the local API, a raw client checks gather, sharing and the
  rules, and junction, both uplinks and the publisher are restarted in turn, each followed
  by delivery resuming within two seconds; 18 checks.
- Not run: the NAT run with the junction on the i.MX8M Plus, which waits for the board.

## Phase 2 as built

Built 2026-12-23: `lib/proto/noise.zig`, Noise_XX_25519_ChaChaPoly_BLAKE2s on `std.crypto`
alone, with no allocator, no I/O and no randomness of its own, so it builds for the
Cortex-M4 as it is (phase 4 will need it there). Every link is encrypted; there is no
unencrypted mode left to fall back to, and the phase-1 MAC handshake is gone.

**The wire, version 2.** Everything is a record, `u16 length · bytes`:

```
U → J   e                                   32 bytes
J → U   e, ee, s, es                        the junction's static key, encrypted
U → J   s, se, "jct-auth node=<id> max_frame=<n>"
J → U   [jct-ok max_frame=<n> time=<µs> name=<key-file name>]   the first transport record
```

The prologue `qnnt-jct-2` is bound into the handshake, so a party of another version fails
it rather than misreading it. After the handshake the phase-1 frame stream is unchanged,
cut into records of at most 65 519 bytes and sealed, one nonce per record in each
direction: a frame larger than a record spans several, a record carries several small
frames, and a small frame costs the 16-byte tag and 2 bytes of length per write. Before
the handshake ends, records are capped at 1024 bytes.

**Identities are keys.** Each party has an X25519 key pair (`qnnt-junction keygen`,
`qnnt-uplink keygen`, written mode 0600; the public half goes to stdout). The junction's
key file lists names and **public** keys, so it holds no secret and can be shared, reviewed
and kept in version control; a party is whoever proves the private half. The uplink pins
the junction's public key (`--junction-key`, `QNNT_JUNCTION_KEY`) and checks it after the
second message, before it sends its own identity; a junction that proves another key is
refused with its key in the log. `jct-ok` carries the name the key file gives the party,
so an uplink can say what it was taken for. A reload finds each connection's entry again
by its key, so renaming an entry keeps its connections; removing it drops them.

**Refusals.** An unknown key completes the handshake -- Noise cannot tell before the third
message -- and then gets nothing, and a close after a second. So do a phase-1 client, a
replayed third message (it fails to decrypt: the junction's ephemeral is new) and a
low-order public key. After the handshake, a record that fails to open ends the
connection at once: nothing after it can be trusted.

**Not as proposed.** The proposal planned a crypto worker beside the I/O thread. Measured
on the M-series Mac (ReleaseFast): a whole handshake costs 193 µs for both sides, sealing
and opening a full 64 KiB record 195 µs, about 0.7 GB/s per direction, and a 64-byte
record 0.7 µs. The junction opens each message once and seals it once per subscriber, so
one thread carries several hundred MB/s of fan-out; the worker waits until a measurement
on a real deployment asks for it.

**What a passive observer still learns:** that a site talks to the junction, when, and
how much -- record sizes follow message sizes. Not who it is (static keys travel
encrypted), nor which topics, nor what they carry. The junction itself still sees every
payload, as proposed under Confidentiality.

**Tests.**

- `lib/proto/noise.zig` against the published vector for this protocol (cacophony's,
  which snow and noise-c are checked against): all three handshake messages, the
  handshake hash and three transport messages, byte for byte, in both roles. Tampering,
  a wrong prologue, a replayed record, a message out of turn and a low-order key fail.
- `examples/junction/noise.py`, a second implementation written from the spec on Python's
  `cryptography`, checked against the same vector; the end-to-end harness's raw client
  uses it, so the two implementations meet on a real socket.
- The core's handshake test: an unknown key, phase-1 bytes, a replayed third message, a
  flipped bit after the handshake, an oversized record before it, silence. A 200 000-byte
  message crosses in pieces both ways, intact.
- Mutations that each fail a test: accepting any static key; no pre-authentication record
  cap; leaving `es` out of the handshake; a transport nonce that does not advance; a
  reload that keeps a removed key's rules.
- `examples/junction/check.py` gains an encryption section, through a recording proxy in
  front of site B's uplink: no topic name, payload or protocol word in the recorded bytes;
  an uplink pinned to another junction key refuses to go on; a phase-1 client gets
  nothing; one bit flipped in transit drops the link, which comes back by itself and
  delivery resumes. 23 checks.

## Phase 3 as built

Built 2026-12-23. The uplink's engine moved out of `tools/qnnt_uplink.zig` into the
library, `lib/junction/uplink.zig`, and runs in one of two scopes:

- **node:** set from the environment by `configureFromEnvironment`, so every tool and every
  binding has it without a line of code:

  ```
  QNNT_JUNCTION=j.example.org:2224        host[:port]
  QNNT_JUNCTION_KEY=781faab9…             the junction's public key
  QNNT_JUNCTION_IDENTITY=node.id          this node's key pair (qnnt-uplink keygen)
  QNNT_JUNCTION_IMPORT / _EXPORT / _LINES / _STRICT / _SHARE    globs, space-separated
  ```

  It offers only this process's own publishers and responders, and imports everything its
  key may have (`*`) that the directory does not already have from someone else.
- **site:** `qnnt-uplink`, now a thin `main` that sets this scope over whatever the
  environment said. It offers the whole directory, as before.

The node starts the engine in `run()` and joins it in `deinit()`, like its other workers.

**The directory comes first.** A remote name that is live in the directory, offered by
anyone here, is not relayed. The uplink keeps it in mind, and relays it within a second of
that offer going away. "Live" matters: the registry never removes an entry whose process
was killed. It lists it as `stale` and goes on resolving it, so `rpc-find` hands out a
dead address indefinitely. The uplink reads `list` once a second and treats a stale entry
as absent; its relay then re-registers the name over the dead one. Measured in the
harness: 5.7 s from killing a local responder to its name answering through the junction,
6 s of which is the registry's stale threshold. Other clients are still sent to the dead
address in the meantime; that is the registry's behaviour, older than the junction, and
recorded here rather than changed.

**Own topics are tapped, not subscribed to.** In node scope, the publisher of an exported
topic is in the same process. The library gained an internal publish tap (`setPublishTap`):
while the junction wants a topic, each `publish` hands its message to the uplink before any
subscriber gets it. That costs one atomic load per publish in a process with no tap. No
socket is needed, and neither is a guess at the framing. `--lines` is still needed in
site scope, which subscribes.

**Requests wait for the first sync.** A process that asks for a remote procedure as soon as
it starts would otherwise get `no_procedure`: its uplink has not heard the offer yet. On a
miss, `request` waits up to 3 s, bounded by its own timeout, for the uplink's first sync.
That is marked by the `pong` to a `ping` sent after the first `sub`, `procs` and
declarations, so every offer for them has arrived. It then resolves again. Without an
uplink, a miss is still immediate.

**Calls from the junction** are served by two worker threads making blocking requests,
not `requestBegin`. That one's replies come through `pollReplies`, which belongs to the
application.

**Connects have a deadline.** A non-blocking connect polled for up to 5 s. Reads time out
each second, so a link with nothing to say still notices a stop. A stopping node does not
tear its relays down itself: `deinit` removes them with everything else, and doing it from
both sides raced.

**Route notes.** Two registry verbs:

- `route in|out <junction> <name>...` is an uplink saying what it relays or offers,
  refreshed each second.
- `routes` lists the notes younger than 5 s whose name the directory still has.

Notes are not federated, and a stopped uplink's notes expire by themselves. A site uplink
also skips any name another uplink on its host has a note for. Relaying a relay back would
loop, and offering what a node already offers would be refused as a conflict.

`qnnt-ls --routes` shows each name as `local`, `remote` (another host, through federation),
`junction-in <junction>` or `junction-out <junction>`. `qnnt-ls` never joins a junction
itself, since a listing must not bring remote names onto the site. `qnnt-ls --junction`
does join one, for the listing, to show what the junction offers.

**One host, several processes.** Each process with `QNNT_JUNCTION` set has its own link.
Sharing one identity file is allowed: the junction tells connections apart, and the
directory-first rule leaves one relay per name on the host. The first process to import a
name relays it, and the others see it in the directory.

**Tests.**

- Unit: route notes (listed while fresh and present, expired when old, bad direction
  refused); the publish tap (gets its topic's messages, nothing after it is cleared).
- `examples/junction/check.py` gains a lone-node section. Site C has no uplink and no
  federation, only the environment above in its applications. It checks:
  - a subscriber at C receives A's topic;
  - a local responder at C wins over B's procedure of the same name;
  - when that responder is killed, the same call reaches B;
  - `qnnt-cat --publish` at C reaches `qnnt-cat` at B, and `qnnt-cat` at C reads A's text
    topic;
  - `qnnt-ls --routes` at C and at A shows the routes, and a name no junction carries shows
    as local;
  - bare `qnnt-ls` joins nothing, while `qnnt-ls --junction` lists the junction's offers;
  - a process alone at C calls B at once.

  34 checks.
- Mutations that each fail a check: no first-sync wait in `request`; stale entries
  counted as present; nothing offered in node scope; the publish tap never called.

**Not done.** The C and Python bindings get the node uplink through the environment only;
there is no call to configure it in code outside Zig (`Qnnt.setJunction`). Nothing is
retransmitted across a reconnect, as before.

## Phase 4 as built

Built 2026-12-23. A microcontroller node can join a junction instead of a gateway: one
encrypted TCP connection out, carrying every topic it publishes or subscribes to.

**In the core** (`lib/mcu`), with no allocation, no threads and no OS:

- `junction_link.zig` is the byte level. It runs the Noise_XX initiator, reassembles and
  opens records, splits frames, and seals each outgoing frame into a record of its own.
  Its buffers are sized at compile time from the largest frame, at least the protocol's
  1024 bytes: one record in, two frames of stream, two records out. About 6 KiB at that
  floor.
- `node.zig` drives it when built with `Config.junction` and given `Options.junction`. The
  two ways onto the bus are exclusive.
  - Each publisher is declared (`pub`). While the junction says `want`, its messages
    leave whole from the publisher's ring, through a reader of the ring that only ever
    stands on a message boundary. Under `latest` that reader is skipped forward like any
    slow subscriber; under `strict` a full ring refuses the publish.
  - Each subscription is declared (`sub`). Its matched topic's data frames go through the
    subscription's parser, so a text topic arrives line by line exactly as over a direct
    connection.
  - `subscriberCount` counts a wanting junction as one subscriber, so an application that
    publishes only when someone listens does so.
  - `gatewayUp` and `gatewayProved` mean joined, with the junction's key proven by the
    handshake. The update service's health check, which asks for both and a set clock,
    therefore works unchanged.
- `Options.random` is required in this mode: the ephemeral keys must be unpredictable, or
  a listener can open the whole session.

**Time.** `jct-ok` already carried the junction's clock. `pong` now carries it too
(`pong time=<µs>`), so the node pings once per sync interval, 5 s, and feeds each round
trip to the same clock filter federation fed. The junction answers a ping with its time.
Other parties ignore the field.

**The junction, for small parties.** Two changes, both in `core.zig`:

- It cuts a party's records at that party's `max_frame` plus a frame header, not 64 KiB,
  so a device can hold any record it is sent.
- A message larger than a party's `max_frame` is skipped and counted (`skipped` on the
  wire, `oversized` in the stats). Sent, it would have ended the connection at the far end.

**Firmware.** `leaf` and `update_leaf` take
`-Djunction=host:port -Djunction-key=<hex> -Djunction-secret=<hex>` and are then installed
as `…-leaf-junction`. The secret is compiled into the image, and a slot image is signed,
not encrypted: fine for a bench, not for a fleet, which needs the key generated on the
device and kept in its flash. On the Teensy (`update_leaf`, ReleaseSmall), junction mode
adds 23.0 KB of code (X25519, ChaChaPoly, BLAKE2s), 1.2 KB of data and 10.7 KB of RAM.
The handshake's cost on the Cortex-M7 is not measured yet; the board was not connected.

**`qnnt-flash`** reads the environment now, so with `QNNT_JUNCTION` set it updates a board
reached only through a junction. `qnnt-update-node`, the Teensy's update firmware on the
Mac with a file for its flash, takes `--junction`, `--junction-key` and `--identity`.

**Tests.**

- **Unit** (`lib/mcu/junction.test.zig`): two MCU nodes in junction mode, each with a
  transport wired to a real junction core in the same test. Nothing is mocked above the
  transport. Covered:
  - the handshake, time from `jct-ok`, declarations, and data both ways, through a
    transport that takes 50 bytes a call;
  - a time sample from a pong;
  - the link dropping, and coming back by itself with data resuming;
  - a junction proving another key, refused before the node sends its identity;
  - an unknown key getting silence and a backoff;
  - a slow link skipping whole messages, never tearing one.
- **Junction core:** a party announcing 1024 bytes gets no record larger than one of its
  frames, and a 3000-byte message is skipped and counted. A pong carries the time.
- **QEMU** (`docker/qemu.sh junction`): the leaf on the emulated Cortex-M4 (mps2-an386),
  on qnnet and DHCP, joins a Linux `qnnt-junction` with the handshake. The checker reaches
  it only as a node with `QNNT_JUNCTION` set, on its own registry. 300 frames go out and
  100 come in, in order. Time is set from the junction (bound 4.7 ms), and the junction
  logs the leaf by its key's name. The gateway `leaf` scenario still passes.
- **Live update** (`examples/junction/mcu_check.py`): `qnnt-update-node` alone behind a
  junction. `qnnt-flash`, with `QNNT_JUNCTION` and its own key, writes a 48 KiB v2 through
  the junction. The board reboots into it on trial and confirms itself once healthy, all
  in 5.1 s. An image signed with another key is refused, the refusal comes back through
  the junction, and the board stays on v2. 7 checks.
- **Mutations** that each fail a test:
  - records not capped per party;
  - oversized messages sent anyway;
  - the junction not counted as a subscriber;
  - any junction key accepted;
  - `jct-ok`'s time ignored;
  - a newly wanted publisher's reader not started at the ring's head.
- **Linux build:** it found that `identity.zig`'s permission check used `std.c.fstat`,
  which Zig's std does not declare for Linux. It now uses `statx` there. It had never been
  built for Linux before, since only the tools load identity files.

**Not done.** The run on the Teensy, the C ABI (`qnnt_mcu.h` has no junction options
yet), request/reply on the MCU (the core has none either way), and on-device key
generation.

## Phase 5 as built

Built 2026-12-23: receive/transmit through a junction, and junctions in a tree.

### Receive/transmit

**In the core** (`core.zig`): each name is an input, with its receivers, its transmitters
and, if exclusive, its holder.

- A receiver declares `rx` with its contract. Several receivers of one name must agree on
  every term but credit, or the newcomer is refused (`close <ch> contract`): a transmitter
  is told the terms once, in its offer.
- A transmitter declares `tx`. Before it may send, it is attached to every receiver of the
  name on another connection: each attachment is a channel on the receiver's connection
  (`attach`), with its own credit, as a direct connection would have.
- **Fan-out.** Each message goes to every attachment: the feature the direct path does not
  have, where a name has one receiver.
- **Credit.** The transmitter is granted what the most constrained `strict` receiver has
  room for, topped up once at least half a window is due. A `keep_last` receiver holds no
  one back; with no credit it is kept its newest `keep` messages, and told how many it
  missed (`skipped` on the attachment). A message beyond the transmitter's credit is
  dropped and counted. Credit already given is never taken back: a receiver attaching
  after a grant gets its share of the surplus held for it.
- **Exclusive.** One holder for all the receivers. A higher priority takes over
  (`close <ch> preempted`); the same or lower is refused with `busy <holder's priority>`.
  Transmitters that came before any receiver meet the terms when the first one comes, and
  the highest of them is elected. The holder keeps the lease by sending or beating; one
  with no credit is waiting for its receivers, which costs it nothing, and its lease
  starts over at the next grant.
- `receivers <ch> <glob>` offers each reachable receiver with its terms, never one on the
  watcher's own connection.
- Rules: `transmit` for `tx` and `receivers`, `receive` for `rx`; a reload closes what
  they no longer allow.

**In the uplink** (`uplink.zig`), node and site scope alike:

- *A local receiver* is offered with its contract, read from `rx-find`. Each attachment
  becomes a local transmitter at the attachment's priority, fed by a thread from a queue
  the junction's credit bounds. Credit goes back as the local transmitter takes each
  message, so the receiver's pace reaches the junction. For a keep_last receiver the
  thread takes a message only when the local transmitter has credit: its `transmit`
  never waits, and would otherwise accept everything and drop the older messages in the
  uplink, after they crossed the link (found with dormotics' simulation, fixed
  2026-12-23). Waiting instead, the junction gets no grant and supersedes them before
  they are sent.
- *A remote receiver* becomes a local relay receiver with the same contract, as a remote
  procedure becomes a relay responder. Each local transmitter attached to the relay gets
  its own `tx` at the junction, at its priority. The relay's handler forwards a message
  only against the junction's credit, waiting for it, so the local transmitter is held
  back through the relay's own window. Busy, preempted and expired come back as the
  remote receiver's own answers would: a busy holder is refused at the relay's handshake
  for a second, so the local transmitter is told `busy` and retries on its usual cycle.
- The relay learns of its transmitters through an internal hook on the receiver loop,
  `ReceiverRelay`: attached, heartbeat, detached, admit, and a kick it is asked each round.

**Two library changes** came with it:

- A queued or relaying receiver's handler can take longer than a lease. A holder's lease
  now runs from when its message was taken, not from when the bytes arrived: a slow
  handler is the receiver's slowness, not the transmitter's silence.
- `ownedNames` lists the node's receivers, for the node-scope export.

### Junctions in a tree

`qnnt-junction --parent host:port --parent-key <hex>` makes a junction a child. The link
(`bridge.zig`) is a party at both ends:

- **At the parent** it is the child, by the child's own key: the parent's key file says
  what the child may do there.
- **In the child** it is an internal connection, with no Noise, under the parent's public
  key: the child's key file must list it, and says what the parent may bring in and take
  out. A parent missing from the file is refused, and logged so.

Between the two, the bridge passes each side's names to the other:

- a topic matched on one side is published on the other; `want` and `quiet` go back;
- a procedure offered on one side is served on the other, each call a `first` request
  there;
- a receiver offered on one side is a receiver on the other, each attached transmitter a
  transmitter on the first side, with credit and lease answers coming back the way the
  messages went. A lease answer passed back along an attachment ends the transmitter at
  its own junction, as one from a receiver of its own would.

What follows from it:

- **Credit is per hop,** as through an uplink: a transmitter may be a window per hop
  ahead of its receiver, never more.
- **Gather** across the link counts the far junction as one responder: a `first` request
  there answers for all of its side.
- **No cycles.** A junction has one parent. Junctions arranged in a cycle by hand would
  pass names around it; nothing detects that.

### Tests

- **Core** (`core.test.zig`), eight new tests:
  - fan-out with per-receiver pace;
  - shared terms, and the schema, delivery and rules refusals;
  - keep_last holding the newest and reporting skips;
  - exclusive election, takeover, busy, beats, expiry, and a holder waiting on credit
    keeping its lease;
  - offers, never a party's own;
  - a receiver's connection dropping;
  - two cores joined by a real bridge and Noise session: a topic, a call and a
    transmission crossing, credit per hop, the child's file bounding what comes in, and
    busy and preempted crossing back.
- **`examples/junction/rx_check.py`**, 13 checks across processes. Site A and site B
  each sit behind `qnnt-uplink`; C is a lone node.
  - Strict: 300 messages from A reach a receiver at B and one at C, each in order. The
    transmitter is held to B's pace: 6.6 s, against the 6 s B needs.
  - keep_last: 300 messages leave in 0.04 s, and the receiver gets the newest. Only
    what it takes crosses to B (22 sent for 22 taken); the junction supersedes the
    rest, and A's relay, keep_last as well, most before they reach the junction.
  - Exclusive: a peer at C is refused; a higher priority at C takes over in 0.1 s; when it
    is killed, A's transmitter has the input again in 0.3 s.
  - Routes show the receiver going out at B and coming in at A.
  - A Python receiver is a queued one, and holds transmitters back only once its poll
    queue is full. The harness therefore gives the slow receivers a 16-message queue
    (`site.py --queue`); with the default 4096, pacing shows only past 4096.
- **`examples/junction/tree_check.py`**, 9 checks with a root and a child junction:
  - A's topic reaches B, and a name the child's file keeps in does not;
  - calls work both ways;
  - 100 transmissions arrive in order;
  - the root restarting, then the child: delivery resumes after each, in 1.7 s and
    6.2 s, never out of order.
- **Mutations**, each failing a test:
  - credit from the most generous receiver, not the strictest;
  - keep_last unbounded;
  - a peer preempting;
  - waiting for credit counted as silence;
  - a lease answer lost on the way back;
  - the link forwarding without credit;
  - a party offered its own receiver (which first passed, and showed the test leaned on
    a rule; it now uses a party that may both receive and transmit);
  - a party attached to its own receiver;
  - the uplink's relay forwarding without the junction's credit (failing `rx_check.py`:
    the junction drops the overrun);
  - a keep_last feed returning credit as soon as `transmit` returns (failing
    `rx_check.py`: 41 sent to B for 21 taken).
- **Not covered by a failing test:** the library's lease-from-consumption change. Its
  effect needs a relay handler waiting past a lease, which the harness does not arrange.

**Not done:**

- receive/transmit on the microcontroller, which has no receiver or transmitter of its
  own yet;
- several parents, or a mesh;
- the i.MX and NAT runs, as before.

