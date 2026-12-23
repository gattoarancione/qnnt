# Receive/transmit: a receiver-paced counterpart to pub/sub

Design proposal, 2026-11-27, revised 2026-12-22 against what adaptive-local-transport steps
1 to 3 built. Status: phases 1 to 4 built (2026-12-22), phase 5 built (2026-12-23) but for
the i.MX run, which waits for the board; see "Phase 1 as built" to "Phase 5 as built".

## Changes in this revision

The first draft predates the stream handshake, `keep_last` delivery and the shared-memory
ring. This revision builds on them instead of beside them:

- **One framing, not two.** Connections use the handshake lines and the 16-byte item header
  of `lib/proto/stream.zig`, with three new item kinds. The draft's own header, with TOLD
  objects for control, is gone.
- **Misdirected peers end in a named refusal.** A subscriber that dials a receiver sends
  `hello` and is refused by name. A transmitter that dials a publisher is refused too, once
  publishers refuse a `QNNT/` line that isn't `hello`.
- **The compatibility trap is narrower than the draft thought.** Current nodes' `sub` and
  `rpc-find` already refuse an entry of the wrong kind. Only peers that predate the new kind
  would hand a receiver out as a topic, and the receiver advertises `v=2`, so their
  subscribers too are refused by name.
- **`keep_last` follows pub/sub's,** with `keep=n` rather than a single slot, and skips are
  counted from sequence gaps by the same `messages_skipped` event.
- **Shared memory looks simpler now.** One ring per transmitter, written by the transmitter
  and read by the receiver, is the built `lib/ring.zig` with one reader. No new ring design
  is needed, only a reversed offer.
- **One receiver per name,** decided; several receivers of a name stay a junction
  feature (open question 7).

## Summary

qnnt gains a second paradigm beside pub/sub. A **receiver** declares a named input and what
it can accept: the framing, the largest message, an optional schema, and how many messages it
will take at a time. **Transmitters** dial it and push, but only as much as the receiver has
granted them. Pub/sub is producer-paced, and every subscriber takes what the publisher sends.
Receive/transmit is consumer-paced: the receiver decides what arrives and how fast.

It fits inputs rather than broadcasts: an actuator taking setpoints, a logger collecting
events from many nodes, a recorder that can only absorb so much. It reuses qnnt's directory,
listeners, local and remote transports, and the stream handshake and item header. The new
parts are a directory entry kind, credit-based flow control, and an exclusive mode with
leases for inputs that must have one controller at a time.

## Why

| | Pub/sub | Receive/transmit (proposed) |
|---|---|---|
| Registers in the directory | the publisher, a producer | the receiver, a consumer |
| Who dials whom | subscriber → publisher | transmitter → receiver |
| Who sets the pace | the producer | **the receiver**, by granting credit |
| Fan | one to many | many to one |
| Order | per topic | per transmitter |

Two things pub/sub cannot express:

- **A consumer that sets the pace for its own producers.** Since step 2 a pub/sub subscriber
  chooses between `strict`, which holds the publisher back for every subscriber at once, and
  `keep_last`, which drops. Neither lets one consumer say how much it will take from each
  producer, or lets a producer learn that before it sends.
- **An input with a contract.** A motor controller wants exactly one source of setpoints,
  of one schema, no larger than a known size, at most so many in flight. Pub/sub has no
  place to state any of that: a topic is whatever its publisher sends.

Request/reply is the nearest existing shape, and it stays as it is: one request, one reply,
a connection per call. Receive/transmit is a long-lived, one-way stream with flow control
and no reply.

## Goals and non-goals

Goals:

- A receiver states what it accepts; a transmitter that does not match is refused at connect,
  never mid-stream.
- A transmitter can never send more than the receiver has granted, so no receiver is
  overrun and no transmitter stalls another.
- An exclusive mode for inputs that must have one controller at a time, with priority
  takeover and a lease whose expiry the receiver hears about.
- Same reach as pub/sub: local over the Unix socket, remote over TCP, across federated hosts.
- Every binding: Zig, C, C++/Qt, Python. Every tool: `qnnt-ls`, `qnnt-cat`, `qnnt-perf`.

Non-goals:

- Replies or acknowledgements of individual messages. A transmitter that needs an answer
  uses request/reply.
- Persistence or replay. A message the receiver never granted credit for is never sent.
- Ordering across transmitters. Each transmitter's messages arrive in its order; how the
  receiver interleaves several transmitters is not specified beyond fairness.
- Text framing in the first version. Receivers carry TOLD frames only; text can follow.
- Shared memory in the first version (see Transports).

## The accept contract

A receiver declares, once, at registration:

| Field | Meaning | Default |
|---|---|---|
| `framing` | `told` (text later) | `told` |
| `max_bytes` | largest message accepted | the node's `QNNT_MAX_FRAME_BYTES` |
| `schema` | optional name and version, e.g. `arm.targets/2`, compared as an opaque string | none: any |
| `credit` | messages a transmitter may have in flight | 32 |
| `mode` | `shared` or `exclusive` | `shared` |
| `delivery` | `strict` or `keep_last` | `strict` |
| `keep` | `keep_last`: how many of the newest messages a transmitter holds while it has no credit, 1 to `max_keep` (1024) as in pub/sub | 1 |
| `lease_ms` | exclusive mode: silence after which the holder loses the input | 500 |

It is advertised to the registry, so `qnnt-ls` can show it and a transmitter can refuse
itself before dialling. The receiver enforces it at connect regardless: the advertisement is
a hint, the handshake is the authority. Federation carries the entry but not the contract in
the first version (see Directory and federation); a remote transmitter learns it from the
`welcome` or the `refuse`.

## Flow control: credit

The core mechanism, and what makes this "push what the receiver can accept".

1. At connect the receiver grants each transmitter an initial window of `credit` messages,
   in its `welcome`.
2. Each message the transmitter sends uses one credit. With none left it cannot send.
3. As the receiver consumes messages, it returns credit. It batches the grants, returning
   them once half the window has been consumed, so credit traffic stays a small fraction of
   data traffic.

"Consumed" means handed to the application: when a callback receiver's handler returns, or
when a queued receiver's message is drained by `poll`. A slow application therefore slows
its transmitters, which is the point, and the shared queue never holds more than the
windows it granted.

```
transmitter                                        receiver
    | -- QNNT/2 transmit arm/joint-targets ... -----> |  checks framing, schema, mode, size
    | <------- \xffQNNT/2 welcome credit=32 max=4096 -- |
    | -- data seq=1 count=32 -----------------------> |  handler runs per message
    |    (window empty: transmit waits)                |
    | <---------------------------- credit count=16 -- |  after 16 consumed
    | -- data seq=33 ... ---------------------------> |
```

What a transmitter does with an empty window depends on the call (see API) and the delivery
mode:

- **`strict`:** `transmit` waits for credit up to its timeout; `tryTransmit` returns
  `would_block` at once. Nothing is dropped.
- **`keep_last`:** the transmitter never waits. With no credit it holds the newest `keep`
  messages, dropping the oldest, and sends them once credit arrives. A `keep=1` receiver sees
  only the latest value, which is what a setpoint input wants. Skipped messages show as gaps
  in the sequence numbers, and the receiver reports them with `messages_skipped`, as a
  `keep_last` subscriber does.

With several transmitters in `shared` mode, each has its own window, so one transmitter's
burst uses only its own credit and cannot starve the others. The receiver serves ready
transmitters round-robin.

The receiver's own writes, credit and `lease_lost`, never wait on a transmitter: they are
small, and the receiver sends them as `keep_last` publishers send, on a non-blocking
descriptor. A transmitter whose socket will not take a credit item is not reading, and is
dropped.

## Admission: shared and exclusive

- **`shared`:** any number of transmitters, each with its own window.
- **`exclusive`:** one transmitter holds the input at a time.
  - A second transmitter is refused with `busy`, unless its priority is higher than the
    holder's: then the holder receives `lease_lost preempted` and is disconnected, and
    the newcomer takes over.
  - The holder keeps the lease by transmitting or sending a heartbeat at least every
    `lease_ms`. Silence past that raises `lease_expired` on the receiver, which is the
    moment an actuator should go to a safe state, and frees the input for the next
    transmitter.
  - Heartbeats come from the application, never from the library on its own. A lease
    stands for the liveness of the loop that controls the input: if the library's own
    thread kept it, a hung control loop would hold an actuator for as long as the process
    lived. The one exception is a `transmit` waiting for credit, which is the application
    still trying to send, so a slow receiver does not cost it the input.
  - Equal priorities: first come, first served; the holder is never preempted by a peer.

## Wire protocol

A receive/transmit connection is a version-2 stream (`lib/proto/stream.zig`): a handshake
of two lines, then items, each a 16-byte header and a body. Only the verbs and three item
kinds are new.

### Handshake

The transmitter speaks first, as a subscriber does, with a line of its own verb:

```
QNNT/2 transmit arm/joint-targets framing=told schema=arm.targets/2 priority=10 delivery=keep_last
```

`delivery` is optional (phase 3): left out, the transmitter takes whatever the receiver
declares, which its welcome then states. `keep` is the receiver's alone, and comes in the
welcome.

The receiver answers with the marker byte 0xFF, as a publisher does:

```
\xffQNNT/2 welcome credit=32 max=4096 delivery=keep_last keep=1 lease_ms=200
\xffQNNT/2 refuse <reason> <detail>
```

Reasons: `schema`, `framing`, `busy`, `too_large`, `delivery`, `not_a_receiver`, and
`not_a_topic` for a subscriber (below). Unknown keys are ignored on both lines, as they are
in `hello` and `welcome` today, so later versions can add some.

A transmitter names the receiver in its line because one Unix socket or port could later
serve several receivers; in the first version each receiver has its own listener, as each
publisher does, and the name is checked against it.

### Why its own verb

A transmitter sends `transmit` and not `hello` so that each side can tell a misdirected peer
from a real one by its first line:

- **A subscriber that dials a receiver** sends `hello`, and is refused with `not_a_topic`. A
  current subscriber reports that as `subscription_refused` and retries quietly, which is
  what it does today for a refusal. A subscriber that predates the handshake sends nothing,
  and the receiver closes the connection after 2 s. That is longer than a publisher's
  200 ms because nothing waits on it: the receiver polls every connection at once.
- **A transmitter that dials a publisher** sends a line that `Hello.parse` rejects. Today a
  publisher then serves the connection as an old subscriber and would send it topic data.
  Phase 1 changes `acceptHandshake` to refuse any `QNNT/` line that is not `hello`, with
  `not_a_receiver`. A publisher that predates this change still serves it as a subscriber;
  the transmitter sees a first byte that is not 0xFF, reports `transmit_refused`, and closes.

Both mistakes need a stale or wrong directory answer to happen at all, since `rx-find`
refuses topics and `sub` refuses receivers.

### Items

After `welcome`, both directions carry items with the existing header: length u32, kind u8,
flags u8, count u16, sequence u64, little-endian.

| Kind | Value | Direction | Body | `count`, `seq` |
|---|---|---|---|---|
| `data` | 1 (existing) | T → R | `count` whole TOLD frames, back to back, each at most `max_bytes` | messages in the item; seq of the first |
| `credit` | 4 | R → T | none | messages granted; 0 |
| `heartbeat` | 5 | T → R | none | 0; 0 |
| `lease_lost` | 6 | R → T | the reason as text: `preempted` or `expired`; then the receiver closes | 0; 0 |

Kinds 2 (`bell`) and 3 (`to_ring`) keep their pub/sub meaning and are not sent on a
receive/transmit connection in the first version. The values are disjoint across both
paradigms, so one reader can skip any kind it does not know, as it does today.

A `data` item may hold several messages: a transmitter with credit for several queued
messages writes them as one item, one write, the way a coalesced publish batch is written.
It uses `count` credits. The receiver reads it with the same framed reader subscribers use.

Credit rides in the header's `count` rather than a body. A grant is never more than a
window, and a window is at most 65535 messages, so it fits; the item is then a bare header.

## Directory and federation

- **A new entry kind,** `receiver` (2), beside `topic` (0) and `responder` (1), registered
  with a new verb that carries the accept contract as tokens, as `pub` carries `unix://`,
  `v=2` and `block=never` today:

  ```
  rx arm/joint-targets tcp://10.0.0.4:5120 unix:///tmp/qnnt-1000/3f9a-4.sock v=2 framing=told max=4096 schema=arm.targets/2 mode=exclusive credit=32 delivery=keep_last keep=1 lease_ms=200
  ```

- **`rx-find <name>`** resolves it: the TCP address first, then extra lines as `sub` gives
  them (`unix://...`, then the contract tokens), which an older client never reads. It
  refuses a topic or a procedure by name, so a transmitter never dials a publisher. `sub`
  and `rpc-find` already refuse any kind but their own, so they refuse receivers with no
  change.
- **Federation** carries receiver entries as fed-entries of kind 2 with `stream` 2, so a
  transmitter on another host reaches the receiver over TCP. Local-socket paths are never
  federated, as today. The contract is not carried: a fed-entry has no field for it, and
  adding one is a format change for every peer. A remote transmitter learns it from the
  handshake. *Decided in phase 5: no field.* `qnnt-ls --rx` lists a remote receiver as
  `remote` and its address, and the contract on the receiver's own host.
- **Peers that predate the kind.** `EntryKind.fromWire` makes such a peer read kind 2 as a
  `topic`, so its `sub` would hand a receiver out to its own subscribers. They dial, and:
  - a subscriber that speaks the handshake sends `hello`, because the entry says `stream` 2,
    and is refused with `not_a_topic`;
  - one that predates the handshake is closed after 200 ms and retries on its 2 s cycle.

  Either way it ends in a refusal and costs one connection per retry. Whether to also
  withhold receiver entries from such peers is open question 5.

## API

Zig, the reference; the other bindings mirror it.

```zig
// Receiver
try Qnnt.addReceiver("arm/joint-targets", .{
    .max_bytes = 4096, .schema = "arm.targets/2", .credit = 32,
    .mode = .exclusive, .delivery = .keep_last, .keep = 1, .lease_ms = 200,
}, onTarget, ctx);            // handler: fn (name, frame: Told.Frame, from: TransmitterInfo, ctx) void
Qnnt.removeReceiver("arm/joint-targets");

// Transmitter
const tx = try Qnnt.openTransmitter("arm/joint-targets", .{ .priority = 10, .schema = "arm.targets/2" });
defer tx.close();
try tx.transmit(frame_bytes, .{ .timeout_ms = 50 });  // strict: waits for credit, or error.TimedOut
switch (tx.tryTransmit(frame_bytes)) { .ok, .would_block => {} }
tx.credit();                  // credit currently available, for a caller pacing itself
```

| Binding | Receiver | Transmitter |
|---|---|---|
| C | `qnnt_add_receiver` with a callback, or the queue drained by `qnnt_poll` | `qnnt_transmitter_open`, `qnnt_transmit`, `qnnt_try_transmit`, `qnnt_transmitter_close` |
| C++/Qt | `QnntNode::addReceiver`, a `messageReceived` signal | `QnntTransmitter` with `transmit()` and a `canTransmit` signal |
| Python | `node.receiver(name, ...)`, then the existing `poll()` / `stream()` | `node.transmitter(name, ...)`, with `transmit()` and `try_transmit()` |

Events, through the existing handler and queue. The `Event` enum ends at
`messages_skipped` (7); these follow it:

| Event | Where | Meaning |
|---|---|---|
| `transmitter_attached` / `transmitter_detached` | receiver | a transmitter connected or left |
| `lease_expired` | receiver | the exclusive holder went silent |
| `receiver_attached` / `receiver_detached` | transmitter | the input became reachable or was lost |
| `credit_available` | transmitter | a waiting transmitter can send again |
| `transmit_refused` | transmitter | the handshake was refused; `peer` is the reason, once per run of refusals as for `subscription_refused` |
| `lease_lost` | transmitter | preempted, or the lease expired |
| `messages_skipped` (existing) | receiver | a `keep_last` transmitter skipped messages; how many, from the sequence gaps |

## Transports

- **Local and remote:** receivers listen on TCP and a Unix socket, exactly as publishers and
  responders do, with the same fallback.
- **Coalescing:** a transmitter with credit for several queued messages writes them as one
  `data` item (see Items).
- **Shared memory, later.** The built ring is one writer and up to 60 readers, each with a
  slot. A receiver doesn't need the inverse, a ring many transmitters write into: one ring
  per transmitter, created and written by the transmitter and read by the receiver, is the
  built `lib/ring.zig` with one reader. The offer travels the other way, a `to_ring` item
  from transmitter to receiver with the descriptor attached. Credit still bounds what is in
  flight, and the ring's space bounds bytes. The policy (threshold, growth, hand-back)
  would follow pub/sub's. This waits until the socket version has proven the protocol, and
  until rings are on by default in pub/sub.

## Failure modes

| Event | Outcome |
|---|---|
| Receiver restarts | Transmitters see the connection close, get `receiver_detached`, and redial on the 2 s cycle; their windows reset at the next `welcome` |
| Transmitter crashes | The receiver frees its window; in exclusive mode the input is free at once, without waiting out the lease |
| Exclusive holder goes silent | `lease_expired` after `lease_ms`; the input is free |
| Higher-priority transmitter arrives | The holder gets `lease_lost preempted`; the newcomer is welcomed |
| Message larger than `max_bytes` | Refused locally by `transmit`, never sent; the receiver also closes any connection that sends one |
| Transmitter sends past its window | The receiver closes the connection: a transmitter that ignores credit is broken, and serving it would let it starve the others |
| A transmitter stops reading | Its credit items stop fitting; the receiver drops it rather than wait |
| A subscriber dials a receiver | Refused with `not_a_topic`, or closed after 200 ms if it predates the handshake |
| A transmitter dials a publisher | Refused with `not_a_receiver` from phase 1 on; an older publisher's data is not a `welcome`, and the transmitter closes |

## Security

The same position as the data plane in SECURITY.txt: no authentication of transmitters.
Exclusive mode is not access control: any transmitter that claims a higher priority can
take over. An actuator input reachable from an untrusted network needs the measures
SECURITY.txt describes (a tunnel, a trusted segment), and is the strongest argument yet for
the authenticated data plane that document lists as the main gap. Locally, the 0700 socket
directory limits the fast path to the same user, as for publishers.

## Testing

As for the ring, misbehaving peers are played by hand in the tests: a socket that speaks the
protocol directly, so the library's real code meets them. Each mechanism gets a mutation
that must fail a test.

- Credit: a transmitter never sends past its window, under load and across credit batching;
  a fake transmitter that ignores credit is disconnected; a queued receiver returns credit
  only as `poll` drains.
- Fairness: with several shared transmitters, a fast one cannot starve a slow one.
- `keep_last`: a stalled receiver gets only the newest `keep` messages per transmitter, and
  the sequence gaps equal the skips exactly.
- Exclusive: refusal at equal priority, takeover at higher priority, `lease_expired` after
  silence, immediate release on a crash.
- Misdirection: a subscriber's `hello` to a receiver is refused by name; a transmitter's line
  to a publisher is refused by name; a fake old publisher's data makes the transmitter close.
- Compatibility: a receiver entry survives federation to a current peer; a fake old peer that
  reads it as a topic sends subscribers that are refused cleanly.
- Bindings: the C, C++ and Python demos each run a receiver and a transmitter.
- On the i.MX: an exclusive setpoint receiver fed from a remote transmitter, with latency
  and lease timing measured.

## Phases

1. **Core:**
   - the `receiver` entry kind, with `rx` and `rx-find`;
   - the listener and the handshake;
   - the `credit` kind, `transmit` and `tryTransmit`;
   - shared mode and strict delivery;
   - publishers refusing a `QNNT/` line that isn't `hello`;
   - the credit, fairness and misdirection tests.
2. **Exclusive mode:** leases, heartbeats, priority takeover, `lease_expired`.
3. **`keep_last` delivery.** The schema refusal, first planned here, came with phase 1.
4. **Bindings and tools:** C, C++/Qt, Python; `qnnt-ls` lists receivers and their contract,
   `qnnt-cat --transmit` pushes stdin, `qnnt-perf` reports credit stalls.
5. **Federation and documentation,** and the i.MX run.

Shared memory is not a phase here; it follows once rings are on by default for pub/sub.

## Phase 1 as built

Done, Dec 22, 2026, in `lib/qnnt.zig` ("receive / transmit") and `lib/proto/stream.zig`.
Zig only: the C, Qt and Python bindings are phase 4.

**API.** `Qnnt.addReceiver(name, options, handler, context)`, `Qnnt.removeReceiver(name)`
and `Qnnt.openTransmitter(name, options)`, which returns a `*Transmitter`:
- `transmit(bytes, timeout_ms)` waits for credit, which includes waiting for a receiver to
  connect. It fails with `NotAFrame`, `TooLarge`, `TimedOut`, `Disconnected` or `Closed`.
- `tryTransmit(bytes)` never waits, and returns `ok`, `would_block`, `not_a_frame`,
  `too_large`, `disconnected` or `closed`.
- `availableCredit()`, `connected()` and `close()`.

A message is one TOLD frame, and the handler gets it decoded, with a `TransmitterInfo`
(connection id, peer, priority, sequence number). Options: receivers take `max_bytes`,
`schema` and `credit`; transmitters take `schema` and `priority`, the latter carried but
unused until phase 2.

**How it works.**
- **The receiver is one thread** polling its two listeners and every transmitter's socket.
  The handler runs on it, one message at a time, as a responder's does. Delivery goes in
  passes, one message from each transmitter per pass, starting one further on each time.
  A transmitter with nothing buffered is read again, without waiting, before it is passed
  over. Without that, one whose buffer ran dry mid-round watched the others be served
  alone, in runs of 8 to 16; the fairness test found it.
- **Credit** goes back in `credit` items once half the window has been consumed, that is
  once handlers have returned. The receiver checks every item before a byte reaches the
  handler, and drops a transmitter that sends:
  - more messages than its credit;
  - a gap in its sequence numbers;
  - a malformed frame, or one over `max_bytes`;
  - more bytes than its window could hold;
  - or that will not take a credit item.
- **The transmitter** is a handle and a thread. The thread resolves with `rx-find`, dials (the
  Unix socket first), does the handshake, reads credit, and reconnects every 2 s when the
  receiver is gone. The caller's thread writes each message as one `sendmsg`, header and
  frame together, so a message is on the wire when `transmit` returns. A caller waiting for
  credit waits on a pipe the reader thread writes to, since `Io.Condition` has no timed
  wait. Calls are serialised, so messages keep the order of the calls.
- **TCP connections** both ways set `TCP_NODELAY`: credit one way and small messages the
  other is the pattern Nagle's algorithm stalls on.
- **The registry** has `rx` and `rx-find`. The contract is stored on the entry (at most 200
  bytes) and given by `rx-find` one token a line. `sub` and `rpc-find` name the kind they
  found when they refuse. The entry kind `receiver` (2) federates like any other, but no test
  covers that end to end yet.
- **Publishers refuse** any `QNNT/` line they cannot read as a `hello`: a `transmit` line with
  `not_a_receiver`, anything else as "an unreadable hello". Before this, an unreadable hello
  was served as a subscriber that predates the handshake, as strict; now its sender gets a
  refusal it can report.
- **Events** 8 to 13: `transmitter_attached`, `transmitter_detached`, `receiver_attached`,
  `receiver_detached`, `credit_available`, `transmit_refused`. They are in the Zig `Event`
  enum only; `qnnt.h` and the bindings get them in phase 4, and nothing a binding can create
  emits them before then.

**Departures from the design above.**
- **The schema refusal** is in phase 1, not phase 3: the handshake already carried it.
- **A transmitter asking for `keep_last`** is refused with `delivery` until phase 3 (since built: see "Phase 3 as built").
- **A silent connection** is closed after 2 s, not 200 ms (see "Why its own verb").
- **`transmit` sends one message per item.** The receiver takes items of several messages, and
  a test sends one, but the transmitter does not coalesce yet.

**Tests,** in `lib/qnnt.test.zig` ("receive / transmit"). Every frame carries its index, and
the receiver's checker also checks each connection's numbers start at 1 with no gap:
- 200 frames, over six windows, arrive in order, and both sides get their attach events;
  `rx-find` shows the contract, and `sub` and `rpc-find` refuse the receiver;
- with the handler held, exactly the window (4) goes out, then `tryTransmit` would block and
  `transmit` times out; releasing it brings credit, `credit_available`, and the rest;
- two transmitters blasting 400 frames each, at 300 µs a message, are never served more
  than 6 times in a row through the middle of the run;
- hand-played transmitters that send more than their credit, a gap, or a malformed frame are
  dropped with nothing delivered; one sending a valid three-message item is served; then a
  real transmitter is served, and `TooLarge` and `NotAFrame` are refused locally;
- a subscriber's `hello` at a receiver is refused `not_a_topic`, a `transmit` line at a
  publisher is refused `not_a_receiver`, and `rx-find` refuses a topic;
- a schema mismatch is refused, reported once, and leaves `transmit` timing out; the right
  schema is served. A directory entry that says receiver, in front of something answering
  with data, is reported as refused;
- a transmitter follows its receiver through `removeReceiver` and `addReceiver`, with both
  detach events, and numbers from 1 again;
- closing a transmitter releases a caller blocked in `transmit` with `Closed`, and one
  closed after the node's `deinit` is only freed.

**Results.**
- **macOS:** 428 tests pass, on four runs in a row.
- **Linux** (the Alpine container): 263 tests pass.
- **Mutations:** six were each caught:
  - a transmitter ignoring credit;
  - a receiver not checking credit;
  - a receiver not checking sequence numbers;
  - credit never returned;
  - no re-read during delivery passes;
  - publishers serving a `transmit` line as a subscriber.

  The first one hung at first, because the credit test's failing check left the handler
  holding the receiver's thread. The test now releases it on the way out, and the mutation
  fails instead.

**Not yet.**
- Bindings, `qnnt.h`'s event values, queued receivers, and the tools (phase 4).
- Exclusive mode and leases (phase 2, since built); `keep_last` (phase 3, since built).
- Federation end to end, and the i.MX run (phase 5).
- A transmitter that coalesces several messages into one item.
- Any measurement of throughput or latency.

## Phase 2 as built

Done, Dec 22, 2026: exclusive receivers, leases, heartbeats and priority takeover.

**API.**
- `ReceiverOptions` gains `mode` (`shared`, the default, or `exclusive`) and `lease_ms`
  (default 500, 10 ms to 10 minutes).
- `Transmitter` gains:
  - `heartbeat()`, which never waits and returns a `TryTransmit`;
  - `lease()`, the connected receiver's lease in ms, or 0 for a shared receiver.
- Events 14 and 15: `lease_expired` on the receiver, whose `peer` is the holder, and
  `lease_lost` on the transmitter, whose `peer` is `preempted` or `expired`.

**How it works.**
- **The welcome** of an exclusive receiver carries `lease_ms`, so the transmitter knows how
  often to heartbeat. The contract in the directory adds `mode=exclusive lease_ms=…`.
- **A second transmitter** of the same priority or lower is refused with `busy`. A higher one
  takes over: the holder is sent a `lease_lost` item with the body `preempted` and dropped,
  along with its messages not yet delivered, and the newcomer is welcomed. The receiver
  prints who took over from whom.
- **The lease runs from the last bytes read from the holder,** message or heartbeat. It is
  checked after each delivery round, so what the holder sent before falling silent is
  delivered first. The poll wakes for the lease's end, so expiry is on time to within a
  poll round. On expiry the holder is sent `lease_lost expired` and dropped, and
  `lease_expired` is emitted.
- **A holder whose connection closes** frees the input at once, without waiting out the
  lease.
- **`transmit` waiting for credit** sends a heartbeat a third of the way into the lease and
  then waits on. `heartbeat()` is for when there is nothing to send. Neither uses credit.
- **A transmitter that lost the lease** reconnects on its usual 2 s cycle. If the input is
  free it takes it again; otherwise it is refused `busy`, reported once.

**Tests.**
- **Takeover:** a peer of the same priority is refused and times out. A higher priority takes
  over; the holder gets `lease_lost` and `receiver_detached`, and is then refused while the
  new holder has the input. Every message from both arrives in order.
- **Expiry, on the wire:** a hand-played holder that says nothing gets `lease_lost expired`
  after 150 ms to 1 s against a 200 ms lease, then the connection closes, and the receiver
  emits `lease_expired`.
- **Heartbeats:** a library holder heartbeating every 50 ms for a second keeps the lease;
  then, silent, it loses it, with `lease_expired` and `lease_lost`.
- **Waiting for credit:** with credit 1 and the handler held, a `transmit` waits 800 ms, four
  leases, without losing the lease.
- **Closing:** a holder that closes is followed at once by a welcome for the next transmitter.

**Results.**
- macOS: 433 tests pass. Linux, in the container: 268.
- **Mutations:** five were each caught:
  - no takeover;
  - leases never expiring;
  - what arrives not renewing the lease;
  - no heartbeats while `transmit` waits;
  - equal priority taking over.

  The heartbeat one first crashed the test with an integer overflow rather than failing it:
  with its guard removed, the wait computation underflowed. That subtraction is now
  saturating, so the mutation fails the test it should.

**Not yet.**
- Bindings for all of this (phase 4).
- An event on the receiver when one transmitter takes over from another: it sees
  `transmitter_detached` and `transmitter_attached`, and the printed line.
- Lease timing measured on the i.MX (phase 5).

## Phase 3 as built

Done, Dec 22, 2026: `keep_last` delivery.

**Who decides.**
- The receiver declares `delivery` and `keep`. Both go into its contract and its welcome.
- A transmitter's `delivery` option defaults to null, meaning "follow the receiver".
  - Naming one makes it a requirement: `strict` means "never drop my messages", and
    `keep_last` means "never make me wait".
  - A receiver that declares the other one refuses the transmitter with `delivery`, and
    the reason names both modes.
- This replaces phase 1's handshake, which always sent `delivery=strict`. A missing field is
  now the way to say "follow".

**API.**
- `ReceiverOptions` gains `delivery` and `keep` (1 to 1024).
- `TransmitterOptions` gains `delivery: ?Delivery`.
- `Transmitter` gains `dropped()`.
- `TransmitError` gains `OutOfMemory`, for when a held copy cannot be allocated.
- `Delivery` is exported.

**Sending.**
- **`transmit` and `tryTransmit` never wait.** `transmit`'s timeout is not used. A message is
  written at once if there is credit and nothing is held. Otherwise it is copied and held
  with the newest `keep`, and the oldest beyond that are dropped and counted.
- **The transmitter's own thread sends held messages** when credit arrives, so the newest
  setpoint goes out without another `transmit` call.
- **On a reconnect:**
  - to a `keep_last` receiver, the newest `keep` held messages go;
  - to a strict one, held messages are dropped, since a strict receiver numbers from 1.
- **A transmitter opened before any receiver exists** holds what it is given, and the first
  receiver gets the newest.
- **A held message over a new receiver's `max`** is dropped and counted.
- A `strict` wait that finds the receiver is `keep_last` once connected hands the message to
  the `keep_last` path, on the next pass round its loop.

**Numbering and gaps.**
- A `keep_last` transmitter numbers each message when `transmit` is called, so a dropped one
  leaves a gap.
- The number is never reset, not even on a reconnect. The receiver therefore accepts any
  first number, and after that any number higher than the last.
- A number that goes back, or is 0, is a violation, and the transmitter is dropped.
- Gaps are added up per transmitter. The receiver emits `messages_skipped`, with the
  transmitter as `peer`, at most once a second, and once more as the transmitter leaves.
- Messages dropped while no receiver was connected are counted only by `dropped()`, not by
  any receiver.

**Tests.**
- **A stuck receiver** (credit 1, the handler held):
  - 100 `transmit` calls return in under 1 s, with `dropped() == 98`;
  - once released, the handler gets message 0 and message 99, and nothing else;
  - `messages_skipped` adds up to 98.
- **`keep = 4`, credit 2:** of 50 sent, delivered plus skipped is exactly 50, and the
  receiver's skip count equals the transmitter's `dropped()`.
- **Refusals both ways:** `keep_last` to a strict receiver, and `strict` to a `keep_last` one.
  A transmitter holding 10 messages before the receiver exists has the newest delivered once
  the receiver appears.
- **On the wire,** a hand-played transmitter sends numbers 5, 9, 7: 5 is accepted as a first
  number, 9 counts a gap of 3, and 7 gets the transmitter dropped.

**Results.**
- macOS: 437 tests pass. Linux, in the container: 272.
- **Mutations:** six were each caught by at least one test:
  - the receiver checking numbers as strict;
  - the transmitter never dropping;
  - no flush when credit arrives;
  - gaps not counted;
  - no delivery refusal;
  - numbers allowed to go back.

  The last one first crashed the test instead of failing it: the gap subtraction
  underflowed. That subtraction is now saturating.

**Not yet.**
- Bindings (phase 4).
- A transmitter-side event for drops: `dropped()` is polled.
- Coalescing several held messages into one item. Each goes out in its own write, which
  costs little at the small `keep` a setpoint uses.

## Phase 4 as built

Done, Dec 22, 2026: bindings and tools, plus two fixes to earlier phases that the bindings'
demos turned up.

**Queued receivers (core).** `Qnnt.addReceiverQueue(name, options)` delivers into the queue
`poll` drains, for a caller that must not be called on a library thread: C via
`qnnt_poll`, Python, and Qt's poller.
- Each message is a whole TOLD frame, with the receiver's name as its topic. Who sent it
  is not kept.
- **Unlike a queued subscription, it never drops.** With the queue full, the receiver's
  thread waits for room. It wakes on a futex that `poll` bumps, and checks the stop flag
  every 50 ms. While it waits it grants no credit, so the transmitters wait instead.
- A queued message keeps its topic's slice until the next poll, which can come after
  `removeReceiver`, so each distinct receiver name is interned for the life of the process.

**C** (`include/qnnt.h`):
- events 8 to 15;
- `qnnt_receiver_options` and `qnnt_transmitter_options`, whose zero value means the
  defaults;
- `qnnt_add_receiver` (callback with a `told_frame` and `qnnt_transmitter_info`),
  `qnnt_add_receiver_queue` and `qnnt_remove_receiver`;
- an opaque `qnnt_transmitter`, with `qnnt_transmit`, `qnnt_try_transmit`,
  `qnnt_transmitter_heartbeat`, `_credit`, `_connected`, `_lease`, `_dropped` and `_close`;
- `qnnt_transmit_status` and its names.

`QNNT_DELIVERY_ANY` is strict for a receiver and "follow" for a transmitter, so that zero
keeps both defaults. Out-of-range enum values are refused with `QNNT_INVALID_ARGUMENT`.

**Python:**
- `node.receiver(name, credit=, mode=, lease=, delivery=, keep=, schema=, max_bytes=)`,
  delivered through `poll()`;
- `node.remove_receiver`;
- `node.transmitter(name, priority=, schema=, delivery=)`, which returns a `Transmitter`
  (a context manager) with `transmit` (raises `TransmitError`), `transmit_object`,
  `try_transmit`, `heartbeat`, `credit`, `connected`, `lease`, `dropped` and
  `wait_connected`;
- `EventKind` 8 to 15 and `TransmitStatus`.

ctypes releases the GIL during calls, so a `transmit` blocked on credit holds up only its
own thread. `Node.close` closes open transmitters first.

**Qt:**
- `ReceiverOptions` and `TransmitterOptions`, at namespace scope so `= {}` works as a
  default argument;
- `QnntNode::addReceiver` and `removeReceiver`, with a `messageReceived(name, frame)` signal
  delivered on the node's thread. A receiver's name wins over a subscription of the same
  name, since both arrive on one queue;
- signals for the eight new events;
- `QnntTransmitter`, with `transmit`, `tryTransmit`, `transmitPacked<T>`, `heartbeat`,
  `credit`, `isConnected`, `leaseMs`, `droppedCount` and `close`, and the signals
  `canTransmit()` and `connectedChanged(bool)`, filtered from the node's events by name.

**Tools:**
- **`qnnt-ls --rx`** lists receivers with their contract, asking `rx-find` about each listed
  name.
- **`qnnt-cat --transmit <name>`** pushes stdin to a receiver: each line as a TOLD string,
  or `--raw` frames, or `--hex` frames, with `--timeout` and `--priority`. It stops at the
  first message refused or timed out.
- **`qnnt-cat --receive <name>`** (not in the plan) is a receiver that writes what it is
  sent to stdout, in any of qnnt-cat's output formats, with `--credit`. Without it nothing
  could receive from the shell, so `--transmit` could not be tried there.
- **`qnnt-perf --transmit <name>`** pushes `{seq, pad}` frames (`--size`, `--rate`,
  `--duration`) and reports messages and bytes a second, credit stalls, the share of time
  spent waiting, and the longest wait, as a table or as TSV.

  A receiver cannot be watched the way a topic is, having one input, so stalls are measured
  from the transmitter side. Each frame is tried without waiting first, and one that finds
  no credit counts as a stall, timed until it goes.

**Fixes to phases 1 and 2.**
- **A strict transmitter that closed straight after its last `transmit` could lose messages.**
  Python's demo lost 2 of 300 this way. The Zig tests had missed it, because each waited for
  delivery before closing. There were two causes:
  - The receiver dropped a connection at EOF along with what it had buffered. It now marks
    the connection ended: it delivers what is buffered, grants it no more credit, leaves it
    out of the poll set (where its hang-up would spin the loop), and drops it once only a
    partial item is left. A reset is treated the same way.
  - Closing a socket with credit still unread on it resets the connection, and the receiver
    can lose messages it had not read yet. `close` now half-closes (`SHUT_WR`), keeps reading
    credit, and waits up to 2 s (`tx_close_linger_ms`) for the receiver to close its end,
    which it does once it has delivered everything.

  So `close` means "let the receiver take what was sent". The reader thread's `keep_last`
  flush no longer blocks on a `close` that holds the send lock.
- **A holder whose lease expired came straight back.** It reconnected at once, took the input
  again, and lost it a lease later, over and over: seven expiries in two seconds in the Qt
  demo. That is an actuator flapping between its safe state and held. After `lease_lost
  expired` the transmitter is now dormant, and does not reconnect until its caller calls
  `transmit`, `tryTransmit` or `heartbeat` again. A preempted transmitter keeps its 2 s
  retry: being preempted is not its caller's fault.

**Tests and demos.**
- **Zig:**
  - a queued receiver with a queue of 4 and a slow drainer gets 200 strict messages in
    order, with `queueDropped` 0, and `removeReceiver` returns in under 2 s while its
    thread waits for room;
  - five transmitters each close straight after 40 transmits to a slow handler, and all
    200 messages arrive;
  - a holder silent for ten leases expires once, is not connected, and its next `transmit`
    reconnects and is delivered.
- **C demo:** bad options refused; 500 frames through a callback receiver with credit 4,
  checking order, bytes and `seq`; 500 through a queued receiver, drained while sending,
  with none dropped; exclusive refusal, heartbeats and expiry seen through
  `qnnt_poll_events`; `keep_last` with 100 sent in 13 ms and 98 dropped.
- **Python demo:** 300 through a queue of 8 from a sending thread, in order, none dropped;
  a non-frame refused; the lease seen as 0.2 s, kept by heartbeats, then lost silently with
  both events; `keep_last` never waiting, with the newest arriving; strict refused by a
  `keep_last` receiver.
- **Qt demo:** 200 `transmitPacked` commands received in order through `messageReceived`;
  an exclusive holder's lease of 200 ms, expired once and lost once.
- **Tools, by hand:**
  - `qnnt-ls --rx` shows the contract;
  - 1000 lines through `qnnt-cat --transmit` arrive in order at `qnnt-cat --receive`;
  - a missing receiver times out and stops the run;
  - `qnnt-perf --transmit` shows a 383 ms stall while the receiver's stdout was not read,
    and holds 1 kHz with no stalls when paced.

  `contractOf` in qnnt-ls has a unit test.

**Results.**
- macOS: 441 tests pass, with the C and Python demos, which `zig build test` runs; the Qt
  demo passes against Qt 6.10.3. Linux, in the container: 275 tests. The demos were run
  on macOS only.
- **Mutations:** four were each caught:
  - a full queue dropping a received message;
  - a closed transmitter's connection dropped undrained;
  - `close` not lingering;
  - an expired transmitter coming straight back.

**Not yet.**
- Who sent a message is not available to queued receivers, in any binding.
- The Python and Qt bindings have no callback receiver, deliberately (see Python's module
  notes); C has both.
- `qnnt-perf` cannot watch a receiver without being one of its transmitters.

## Phase 5 as built

Done, Dec 23, 2026, but for the i.MX run, which waits for the board.

**Federation needed no code.** Receiver entries already federated as kind 2 with `stream`
2 (phase 1), and `rx-find` already answered for them. Phase 5 is the proof that it works end
to end, and the two fixes that proof found.

- **`examples/federation/`:** `node.py` gains receiver and transmitter roles, and
  `topologies.py` two checks.
  - `receive`, in all four topologies: a receiver on site A and an application on each other
    site transmitting 300 messages. Every message arrives, in order, from sites one and two
    federation hops away alike, since each dials A directly. Z, the control, cannot find
    it. `rx-find` elsewhere answers with A's address and `v=2`, and no contract.
  - `takeover`, on hybrid: an exclusive receiver on A, held by E at priority 1, taken
    over by C at priority 5. E hears `lease_lost`, is refused while C holds the input, and
    attaches again once C has closed; the receiver sees exactly three attaches.
- **`docker/federation.sh receive`:** the same across six containers. Every host is
  given alpha's real container address, not loopback; `qnnt-ls --rx` on bravo lists the
  receiver as remote at that address; 300 from each of four hosts arrive in order; zulu
  never connects.
- **`qnnt-ls --rx`:** a receiver learned from a peer used to print a blank contract. It
  now prints `remote <address>`.
- **Open questions 5 and the `qnnt-ls` field:** decided, see above.

**Found and fixed.**
- **A closing transmitter dialled again.** `close` half-closes and waits for the receiver
  to hang up (phase 4). The transmitter's thread took that hang-up for a lost receiver
  and dialled again, attaching for an instant before the close finished. The cross-site
  takeover showed it as five attaches where three were due. At a priority above the
  holder's, that instant would preempt the holder: an actuator input taken away by a
  transmitter on its way out. The thread now never dials once `close` has begun. New
  test: "a closing transmitter does not dial again on its way out".
- **A timing assumption in the phase 2 takeover test.** On a loaded machine (load 7) the
  steps after the takeover outlasted the 5 s lease. The boss lost the input by expiry,
  and the old holder rightly took it back, so the test failed. The boss now heartbeats
  before that last step.

**Learned, not changed.** An application that leaves federation to its host's registry
holder, and sets neither `QNNT_BIND_ADDR` nor `QNNT_ADVERTISE_ADDR`, listens on loopback:
the default that keeps an unconfigured host closed. Its registry holder federates its
entries all the same, so every other host is handed its address and every dial is refused.
The first container run failed exactly so. It holds for publishers too: the topology runs
never showed it because there the publisher is the site process, which federates. It is
documented (EXAMPLES.txt §7 and §8, SECURITY.txt §4, docker/README.md) rather than changed.
Changing it would mean a registry withholding or marking entries whose node listens only
on loopback, and that is a pub/sub decision, not this proposal's.

**Documentation.** README (languages table, tools, topologies, testing), EXAMPLES.txt
(§7 receivers across hosts and the bind address, §8 a remote transmitter that never
connects, §17 and §20), SECURITY.txt §4 (receivers are inputs anyone who reaches them can
write to; exclusive mode is not access control), docker/README.md.

**Results.**
- macOS: 442 tests pass, with the C and Python demos. One run under the same load also
  missed the MCU gateway test's 100-frame deadline (`lib/mcu.test.zig`): a fixed-time
  test unrelated to receivers, left as it is.
- Linux, in the container: 276 tests.
- Loopback federation: `receive` passes on star, ring, mesh and hybrid; `takeover` passes
  (six runs in a row after the fix).
- Containers: `docker/federation.sh receive` 7/7; `hybrid` 2/2 with the compose change
  (`TOLD_LIBRARY`, which no earlier container check needed).
- **Mutation:** with the closed check removed, the new test fails ("expected 3, found 6").

**Not yet.**
- The i.MX run: an exclusive setpoint receiver fed from a remote transmitter, with
  latency and lease timing measured.
- Who sent a message is not available to queued receivers (phase 4's note stands).
- Whether a non-federating application's loopback-only entries should be federated at
  all (above).

## Open questions

Questions 1, 3, 4 and 7, which phase 1 needs, were decided on 2026-12-22, each as proposed.
The rest can wait for the phase that needs them.

1. **Names.** *Decided: receiver and transmitter,* with the verbs `rx`, `rx-find` and
   `transmit`. Sink and source were set aside because `source` already names a publisher's
   callback in the C API.
2. **Default mode.** `shared` is proposed, with `exclusive` explicit, since a takeover is a
   safety-relevant choice. (Phase 2.)
3. **Default transmit behaviour.** *Decided:* `transmit` waits for credit with a required
   timeout, and `tryTransmit` never waits, for real-time loops.
4. **Credit unit.** *Decided: messages.* With `max_bytes` bounding each message, messages
   also bound bytes, at `credit × max_bytes`, and a grant fits the header's `count`. Byte
   credit, for receivers whose cost is per byte, can be added later as a second window.
5. **Old peers.** Withhold receiver entries from federation peers that do not know the kind,
   or rely on the refusal? The refusal is now by name and costs one connection per retry,
   so relying on it is proposed. *Decided in phase 5: rely on the refusal,* as proposed.
   Withholding would need a peer to advertise which kinds it knows, a federation change
   for every peer, to save one refused connection per retry.
6. **Text framing.** Needed in the first version, or later? Later is proposed.
7. **One receiver per name, or several.** *Decided: one per name,* keeping the directory's
   first-wins rule and a single credit window per transmitter on the direct path. Several
   receivers of one name (a controller and a logger of the same setpoints) is a junction
   feature: the junction proposal (proposals/junction.md) fans a transmitter's messages
   out to all of them, built in its phase 5.
