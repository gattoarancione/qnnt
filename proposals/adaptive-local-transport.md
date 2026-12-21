# qnnt adaptive local transport — design

Nov 26, 2026, updated Nov 27, 2026 with the i.MX8M Plus results, and Dec 21, 2026 with rollout steps 1 to 3 built · Claudio Russo

## Summary

Local topics stay on Unix sockets until a message reaches 16 KiB; from then on that topic moves, for good, to a shared-memory record ring that subscribers read in place. Remote subscribers keep using TCP throughout.

The split follows the measurements. Below about 4 KiB a ring costs the same CPU and latency as a socket, because waking the reader dominates. On the target, an i.MX8M Plus, the ring wins from 4 KiB with four subscribers and from 16 KiB with one, using a third of the socket's CPU from 64 KiB up. A mixed topic of small telemetry and large snapshots runs 3.4× faster under the adaptive policy than on sockets there. Small messages are served by write coalescing instead, which qnnt 0.2.0 already ships for scheduled publishers.

The handover is one-way per topic, ordered by a marker in the subscriber's own stream, and was verified exactly-once across 200 up/down cycles with four subscribers on macOS and Linux.

## Background and evidence

Today a publisher listens on TCP and on a Unix socket; a same-host subscriber connects over the Unix socket and the publisher writes every message to every subscriber, one write each (`publishAll`). Delivery is lossless with backpressure: a slow subscriber blocks the publisher, and a broken one is dropped. That cost grows with message size and with the number of local subscribers.

The design rests on three benchmarks, all in `bench/` with raw tables beside them:

- **`shmbench` 6.2 MB frames** — a latest-wins ring cut 30 Hz CPU from 38% to 7–26% (Mac) and 30% to 16–28% (Linux VM) with four subscribers.
- **`shmbench sweep`** — 64 B to 8 MiB, one and four subscribers, Unix socket vs a lossless record ring with copy-out or in-place reads. Results in the chart below.
- **`shmbench handover`** — the adaptive policy itself on three workloads; ordering checked on every message, with the checker mutation-tested.

The Linux figures in this section come from a 4-vCPU colima VM on an M4 Pro, and Mac aggregates above DRAM bandwidth are cache effects. The target's own figures, which set the threshold, follow in "On the target".

**From 64 KiB the ring uses about half the CPU; below 4 KiB it saves nothing.** CPU at a paced rate, 4 subscribers, Linux VM: 10,000 messages/s up to 16 KiB, then 200 MB/s. Source: `shmbench sweep`, colima Linux VM, 4 vCPU, kernel 6.8, 26 Nov 2026.

| Message size | 64 B | 256 B | 1 KiB | 4 KiB | 16 KiB | 64 KiB | 256 KiB | 1 MiB | 4 MiB | 8 MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Unix socket | 15% | 16% | 16% | 22% | 35% | 38% | 51% | 46% | 33% | 32% |
| Shared-memory ring | 16% | 17% | 17% | 18% | 25% | 26% | 22% | 20% | 16% | 19% |

In the VM the rows part between 16 and 64 KiB. On the target they part sooner, which is why the threshold is 16 KiB.

The socket's CPU climbs with message size while the ring's stays near flat; the threshold sits where the gap opens. With one subscriber the throughput gain is smaller (1.15–1.3×), but from 256 KiB CPU still drops by about a third (26% to 17%) and latency by half or more.

### On the target

Engicam SmarCore i.MX8M Plus: 4× Cortex-A53 up to 1.6 GHz, 1.9 GB, kernel 6.1.36, `ondemand` governor. Paced CPU (10,000 messages/s up to 16 KiB, then 200 MB/s) and median latency, 4 subscribers, 26 Nov 2026. Tables in `bench/*-imx8mp.txt`.

| Message size | 64 B | 1 KiB | 4 KiB | 16 KiB | 64 KiB | 256 KiB | 1 MiB | 8 MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Unix socket, CPU | 65% | 74% | 88% | 155% | 246% | 231% | 226% | 216% |
| TCP, CPU | 78% | 41% | 67% | 181% | 228% | 189% | 193% | 180% |
| Ring, in place, CPU | 67% | 71% | 71% | 89% | 75% | 70% | 74% | 84% |
| Ring, copy-out, CPU | 67% | 74% | 81% | 104% | 107% | 134% | 137% | 178% |
| Unix socket, median latency | < 33 µs | < 33 µs | < 66 µs | < 66 µs | < 524 µs | < 1 ms | < 4.2 ms | < 34 ms |
| Ring, in place, median latency | < 33 µs | < 33 µs | < 33 µs | < 33 µs | < 66 µs | < 262 µs | < 1 ms | < 4.2 ms |

What the target changes:

- **The crossover is lower than in the VM.** Every copy goes to DRAM on the A53, so the ring pays from 4 KiB with four subscribers and from 16 KiB with one. The default threshold is 16 KiB, where it wins on every measure.
- **Reading in place is required, not optional.** Copying records out costs about twice the CPU of reading in place with four subscribers from 64 KiB up: 178% against 84% at 8 MiB.
- **The downgrade must not wait.** Draining a full ring before handing back stalled the publisher for up to 11.4 ms here, against 0.85 ms in the VM. See Downgrade.
- **Ordering held:** 200 up/down cycles with four subscribers, every message exactly once, in order.
- **TCP is slow at mid sizes for a different reason:** qnnt leaves Nagle's algorithm on, which delays 1–16 KiB messages by 0.5–1 ms at this rate. That concerns remote subscribers and is left to its own change.

## Goals and non-goals

Goals:

- Large messages to local subscribers cost one write by the publisher, however many subscribers read them.
- No change for callers: same API, same lossless delivery, same order within a topic.
- Small-message topics keep exactly today's path and performance.
- Every failure falls back to the socket path rather than losing data.
- Works on 32-bit targets, riscv32 included, and within a memory budget on the i.MX.

Non-goals:

- Faster small messages through the ring. The sweep found no gain below 4 KiB at realistic rates, and busy-polling would cost a core per subscriber. Small messages are served by write coalescing instead: qnnt 0.2.0 merges a scheduled publisher's small messages into shared writes, which took 64 B frames over a Unix socket from 205k to 848k per second on the target. Direct `publish()` calls are not coalesced yet.
- Unordered delivery. Every path is one ordered stream; revisit only with a multi-path or datagram transport.
- Zero-copy for Python and Qt. Both copy into their queues by design; they gain the saved kernel copies only.
- Anything across hosts. Remote traffic stays TCP, and ring details are never federated.

## Design: selection and handover

The publisher decides, per topic, from the size of the message it is about to send; each subscriber then follows the markers in its own stream.

A topic moves to the ring once, and back only to free memory:

```
                     message over half the ring:
                     hand back, then a bigger ring
                            +-----+
                            |     |
                            v     |
+-------------------+  message of 16 KiB or more   +----------------------+
|    Unix socket    | ---------------------------> |  Shared-memory ring  |
|  every topic      |     TO_RING + descriptor     |  one write, read in  |
|  starts here; one |                              |  place; 8x largest   |
|  write per        | <--------------------------- |  message, >= 4 MiB   |
|  subscriber       |     quiet window passes:     |                      |
+-------------------+   TO_SOCKET, drain, unmap    +----------------------+

Remote subscribers stay on TCP throughout; older or opted-out local subscribers stay on the socket.
```

Each arrow is a marker in the subscriber's own stream, which is what keeps every message in order across it.

### Who uses the ring

| Subscriber | Path |
| --- | --- |
| Remote | TCP, always |
| Local, current version, can map the segment | Unix socket, then the ring once the topic upgrades |
| Local, older version, opted out, or the mapping failed | Unix socket, always |

The publisher serves both groups at once: ring readers through the ring, everyone else with today's per-subscriber writes.

### Upgrade

1. A message of at least the threshold (default 16 KiB) is about to be published.
2. The publisher creates a segment — `memfd_create` on Linux, `shm_open` plus an immediate unlink on macOS — sized at 8× the largest message seen, 4 MiB minimum.
3. It writes a TO\_RING item down each ring-capable subscriber's socket, with the segment's descriptor attached (SCM\_RIGHTS).
4. Only then does it publish the triggering message, into the ring. No large message crosses a ring reader's socket.

### Growth

A message larger than half the ring hands back to the socket and immediately upgrades to a ring sized from it. The mechanism is the downgrade followed by the upgrade.

### Downgrade

When no message above a quarter of the threshold has been published for the quiet window, the publisher writes a TO\_SOCKET record into the ring and carries on over the socket at once. The old segment is retired, not waited for: it is unmapped once every reader's position has passed the TO\_SOCKET record, which the publisher checks as it goes. This exists to return memory, not for speed: small messages cost the same on the ring.

The first prototype waited for every reader to drain before carrying on, and on the target that stalled the publisher for up to 11.4 ms when the ring was full. Not waiting changes nothing about order: messages sent after TO\_SOCKET wait in each subscriber's socket buffer until it has finished the ring. Growth retires its old ring the same way.

### Why order holds

A subscriber reads exactly one path at a time and moves only on a marker. Everything before TO\_RING arrived on the socket; everything after it is in the ring. Everything before TO\_SOCKET is in the ring; everything after it is on the socket, where it waited in the kernel buffer while the subscriber finished the ring. No message can be read on the wrong side of a marker, so no reordering is possible and none needs repairing.

### Why not per message, or by median

The costs are lopsided: a large message on the socket is 1.4–2.9× slower, a small one on the ring costs nothing extra. Flipping back for small messages gains nothing and adds handovers. A median ignores exactly the messages that matter: in the mixed workload (256 B with a 4 MiB snapshot every 100th) the median stays small, yet `auto` ran 97k messages/s per subscriber against 31k on sockets.

## The ring

One ring per upgraded topic: a single contiguous buffer of variable-length records, written once by the publisher and read in place by every subscriber. Records are freed in the order they were written, so it never fragments and needs no slab, buddy allocator or reference counts.

### Layout

| Part | Contents |
| --- | --- |
| Control block (4 KiB) | publisher's head position; a sleeping flag for the publisher; per subscriber a read position and a sleeping flag, each on its own cache line |
| Data (power of two, ≥ 4 MiB) | records of: length u32, flags u32, sequence u64, ready time u64, payload, padded to 8 bytes |
| Wrap marker | a length of 0xFFFFFFFF where a record would not fit before the end; readers skip to offset 0 |

Flags carry END and TO\_SOCKET; data records carry none.

### Reclamation

A subscriber reads a record in place, runs the callback, then advances its position. The publisher may reuse bytes once every live subscriber's position is past them. This is safe zero-copy because qnnt's callback contract already says a message is valid only during the call. A full ring blocks the publisher, the same backpressure a slow socket subscriber exerts today.

Reading in place is the default and is what the target needs: copying each record out before the callback cost about twice the CPU on the A53 with four subscribers from 64 KiB up.

### Wakeups

An eventcount: a subscriber with nothing to read sets its sleeping flag, re-checks the head, and only then blocks on its socket; the publisher sends a bell item only to subscribers whose flag is set. A busy stream therefore makes no system calls. A publisher facing a full ring sleeps the same way on the subscribers' sockets.

### Sizing and memory

The ring is 8× the largest message seen, rounded up to a power of two, minimum 4 MiB: 64 MiB for 8 MiB frames. That matters on the i.MX, and more with `QNNT_LOCK_MEMORY`, so a per-topic cap is needed (Open questions). The lazy downgrade returns the memory when large messages stop.

### 32-bit targets

Positions must be shared across processes as atomics. riscv32 has no 64-bit atomic, and qnnt's `Atomic64` fallback adds a lock byte that would change the shared layout. Positions are therefore 32-bit offsets with wrap-around comparison, which bounds a ring at 2 GiB.

## Configuration and API

The defaults need no configuration; every knob follows the existing pattern of an environment variable plus a setter in each binding, refused once the node runs. The names below are proposals.

| Setting | Default | Environment | Meaning |
| --- | --- | --- | --- |
| Ring threshold | 16 KiB | `QNNT_RING_THRESHOLD` | First message at or above it upgrades the topic; 0 = never use rings |
| Quiet window | 60 s | `QNNT_RING_QUIET_MS` | No message above threshold/4 for this long returns the ring |
| Ring memory cap | open | `QNNT_RING_MAX_BYTES` | Upper bound per ring; a message that cannot fit stays on the socket |
| Accept rings | on | `QNNT_RING` | A subscriber that turns it off ignores TO\_RING and stays on the socket |

Per topic, at publisher creation, a mode overrides the global threshold:

- `auto` with its own threshold (the default behaviour);
- `always` — upgrade before the first message, for topics known to be large, such as a camera;
- `never` — stay on sockets.

The delivery settings follow the same pattern: `block` on each binding's publisher call, `delivery` on each subscribe call, with `QNNT_DELIVERY` as the process-wide default for subscriptions.

Bindings follow `setLocalSockets`: `Qnnt.setRingThreshold` in Zig, `qnnt_set_ring_threshold` in C, `QnntNode::setRingThreshold` in Qt, `ring_threshold=` on Python's `Node`, plus a per-topic mode argument on each binding's publisher call. Callers see no other change: callbacks receive the same borrowed slice, now pointing into the ring, and queued deliveries copy as before.

Ring state should be visible: `subs` marks ring readers, `qnnt-perf` gains a transport column, and an event reports each upgrade and downgrade.

## Delivery semantics

The publisher declares whether it may be blocked; each subscriber chooses whether it needs every message or only the newest. Ordering is not a setting: every qnnt path is one ordered stream, and a lossy reader only ever skips forward.

| Side | Setting | Values |
| --- | --- | --- |
| Publisher, per topic | `block` | `allowed` (default, today's behaviour) or `never` (sensors, which cannot be throttled) |
| Subscriber, per subscription | `delivery` | `strict` (every message, in order, with backpressure) or `keep_last(n)` (the newest n, oldest dropped) |

`keep_last(1)` is latest-wins. Which pairs work:

|  | `strict` subscriber | `keep_last(n)` subscriber |
| --- | --- | --- |
| `block = allowed` | today: the subscriber can slow the publisher | never slows the publisher; skips what it cannot keep up with |
| `block = never` | refused at connect, with an event naming the reason | latest-wins sensor delivery |

The refusal is deliberate: a strict subscriber silently downgraded would lose data while believing it had all of it.

### Why this is worth having before the ring

`publishAll` writes to each subscriber in turn, blocking. One stalled subscriber — a viewer on poor Wi-Fi — therefore stalls the publisher and every other subscriber of the topic. `keep_last` on the socket and TCP paths removes that, independently of shared memory.

### How each path implements it

- **Socket or TCP, `keep_last`:** non-blocking writes, plus one pending newest-message slot per subscriber, overwritten while its socket is full. A message already partly written is always finished, so framing stays intact.
- **Ring, `strict`:** the record ring described above.
- **Ring, `keep_last`, beside strict readers:** lossy readers' positions do not hold back reclamation. A lossy reader the publisher has overtaken jumps to the newest record. It must copy the record out and validate it afterwards — the latest-wins `copy` mode in shmbench — because reading in place is unsafe behind a callback without slot pinning.
- **Skips are visible:** every message carries a transport sequence number (next section), so a subscriber and `qnnt-perf` can count exactly what `keep_last` dropped.

## Connect handshake and registry advertisement

Each connection is negotiated by a handshake between subscriber and publisher; the registry only advertises what a topic offers. The handshake is authoritative, the advertisement a hint.

### Why negotiation stays out of the registry

- Delivery mode and ring capability belong to one connection, and the registry never sees connections.
- Registry entries refresh every 2 s, a failover serves a mirrored copy, and federated entries come from other hosts: semantics must be right from a connection's first message, not eventually.
- The ring's descriptor can only travel over the subscriber's own socket.
- Remote subscribers ask their own host's registry, so anything negotiated there would have to be federated and versioned across hosts.

### The advertisement

Optional tokens after the URIs in a registration, ignored by older registries and subscribers exactly as the `unix://` token is:

```
pub cam/front tcp://10.0.0.4:5101 unix:///tmp/qnnt-1000/3f9a-0.sock v=2 framing=told block=never
```

It tells a new subscriber whether to handshake at all, lets `qnnt-ls` and `qnnt-perf` show a topic's semantics before connecting — `framing` ends `qnnt-perf`'s text-or-TOLD guess — and lets a strict subscriber report a `block=never` topic before it dials.

### The handshake

One round trip per connection, which happens rarely.

| Message | Direction | Carries |
| --- | --- | --- |
| `hello` | subscriber to publisher | magic and version; delivery mode; ring capable; expected framing |
| `welcome` | publisher to subscriber | version; accepted mode; sequence numbers on |
| `refuse` | publisher to subscriber | the reason, such as strict on a `block=never` topic |

After `welcome`, every message carries a transport header with its sequence number, which is what makes `keep_last` skips countable. The stream items prototyped in shmbench (length, kind, sequence, time) are a starting point.

### Mixed versions

| Subscriber → publisher | Outcome |
| --- | --- |
| new → new | registry shows `v=2`; hello and welcome |
| new → old | no `v=2`; no hello; a legacy stream, strict |
| old → new | the publisher waits briefly for a `hello` (200 ms proposed), then treats the connection as legacy; only old subscribers pay, once per connection |

## Failure modes, security and compatibility

Every failure ends on the socket path or in a clean disconnect; none loses a message silently.

| Event | What happens |
| --- | --- |
| Segment cannot be created or sized | Topic stays on sockets; a notice says why |
| A subscriber cannot map the segment | It reports back and stays on the socket; the others upgrade |
| A subscriber crashes on the ring | Its socket closes; the publisher drops its position, so it can no longer hold the ring full |
| The publisher crashes | Subscribers see the socket close, unmap, and reconnect as today; the segment is freed with the last mapping, leaving no file behind |
| A slow subscriber | The ring fills and the publisher blocks: today's backpressure, with more buffering |
| A message larger than the cap | That topic hands back to the socket for it |

### Security

The segment has no name: its descriptor travels only over the Unix socket, which a subscriber reaches through the 0700 socket directory. Access therefore follows the same rule as local sockets today — same user, real directory — with nothing new in `/tmp` or `/dev/shm`. A subscriber maps the ring read-only; the control block, where it writes its position, is a separate writable mapping. The TCP endpoint stays open exactly as before, as SECURITY.txt says.

### Compatibility

This mechanism is separate from the codec. Since qnnt 0.2.0 every node on a bus must already run the same TOLD version, because TOLD 1.1 floats are rejected by older decoders; the decision was to upgrade all nodes together rather than negotiate the codec version. The ring adds no new constraint of that kind.

Older subscribers never receive a TO\_RING item, because the publisher upgrades only subscribers that announced ring support in their hello (Connect handshake). Older publishers never send one. A registry needs no change: ring details live entirely between publisher and subscriber. On a registry failover nothing about rings is lost, for the same reason.

## Open questions, validation and rollout

The i.MX run set the threshold at 16 KiB and changed the downgrade; what remains below can be designed in parallel.

### Open questions

- **Rollout default.** Ship rings off by default for one release, or on from the start now that the board results are in? Still open.
- **Memory cap.** What budget per ring, and per node, is acceptable on the i.MX, especially with `QNNT_LOCK_MEMORY`?
- **Legacy wait.** 200 ms for an old subscriber's missing hello is a guess: too short misreads a slow new subscriber as legacy, too long delays every old one.
- **Holding messages past the callback.** If an API ever lets subscribers keep a message, in-order release no longer suffices and a pool with reference counts returns.
- **Quiet window.** 60 s is a guess; the benchmark used 0.25 s and 20 ms to force switches.

### Validation

- [x] Run `shmbench sweep` and `shmbench handover` on the i.MX (26 Nov 2026; `bench/*-imx8mp.txt`)
- [x] Set the default threshold from the i.MX crossover: 16 KiB
- [ ] Downgrade and growth retire the old segment without waiting, and the publisher never stalls on a full ring (step 3: retiring without waiting is built and tested; a full ring blocks the publisher by design, as a full socket does)
- [ ] Library tests: upgrade, growth and downgrade ordering under the existing end-to-end suite, in every binding (step 3: in the Zig suite, on macOS and Linux; the bindings share that code but have no ring tests of their own)
- [x] Failure tests: subscriber killed mid-ring, mapping refused, cap exceeded, publisher killed (Dec 21, 2026, on macOS and Linux; see "Step 3 as built")
- [ ] A 32-bit build with 32-bit positions, on riscv32 under emulation
- [ ] `qnnt-perf` and node-5/node-6 before and after on the board
- [ ] Interop: each pair of old and new subscriber and publisher, over the socket and TCP
- [x] `keep_last`: a stalled subscriber no longer slows the publisher or its other subscribers, and its skips are counted exactly (step 2, Dec 21, 2026)
- [x] Refusal: a strict subscriber on a `block=never` topic is refused with its reason (step 2, Dec 21, 2026)

### Rollout

1. Connect handshake, registry advertisement and per-message sequence numbers: the base everything else negotiates on. **Done, Dec 21, 2026; see "Step 1 as built".**
2. keep\_last on the socket and TCP paths, which removes the slow-subscriber stall on its own. **Done, Dec 21, 2026; see "Step 2 as built".**
3. The strict ring, behind `QNNT_RING_THRESHOLD`, default 0 (off), for one release. **Built, Dec 21, 2026; see "Step 3 as built".**
4. The ring on by default once the failure tests are in; the board results are.
5. keep\_last readers on the ring.

### Step 1 as built

Done, Dec 21, 2026. The wire format is in `lib/proto/stream.zig`, beside the other pure protocol code, so the microcontroller core can use it later. The library's two read loops (`subscribeLoop` and `subscribeFramesLoop`) and the publisher's two accept loops use it, so every binding and tool gets it with no change of its own.

- **The handshake.** A subscriber sends `QNNT/2 hello delivery=strict ring=0` as it connects, but only to a publisher the registry advertised as `v=2`. The publisher answers with a line that starts with the byte 0xFF, `welcome` or `refuse <reason>`. 0xFF can't start a text message (it isn't UTF-8) or a TOLD frame (type 0xF is the extension type, which nothing writes). So a subscriber that said `hello` to a publisher that doesn't know it tells the answer from data by its first byte, and carries on with a bare stream. That covers a stale advertisement, such as an old publisher restarted on the same address, which the table under Mixed versions doesn't.
- **The legacy wait.** The publisher waits up to 200 ms for `hello`, in its accept loop rather than on a thread per connection: a thread per connection would leave one finished thread to join for every reconnect. A current subscriber sends `hello` at once and doesn't wait; an old one waits once per connection. A stopping loop skips the wait for its own waker, so removing a publisher isn't slowed down.
- **Items.** After `welcome`, every write is one item: a 16-byte header (length, kind, flags, count, sequence number of the first message) and then the data.
  - A coalesced batch is one item holding `count` messages, numbered by message, so it is still one write. Header and data go out in one `sendmsg`.
  - Item kinds the reader doesn't know are skipped whole, which leaves room for the ring's markers.
  - The header has no time field: nothing uses one yet, and it would cost 8 bytes per write.
- **The advertisement.** The registration line carries `v=2`, and the `sub` reply returns it on a line of its own, which older clients ignore. Federation carries it as an optional 8th `fed-entry` field, so a subscriber on another host learns it too. A peer that predates the field drops it, and the stream between those hosts then stays version 1, which works.
- **Differences from the design above:**
  - **No `framing` token.** A publisher doesn't know its framing: the subscriber chooses it, with `subscribe` or `subscribeFrames`.
  - **No `block` token,** and `delivery` is always answered `strict`: both arrive with `keep_last` in step 2. A `keep_last` hello is welcomed as `strict`, which gives that subscriber more than it asked for and never less.
- **The subscriber's reader** takes the headers out in place, in the buffer the socket is read into, so the line and TOLD readers above it are unchanged. Large bodies go from the socket straight into the caller's memory, as on a bare stream. Gaps in the numbering are counted and printed. A strict stream never has one, so there is no event or API for them until step 2 makes them possible.

**Cost.** node-3 → node-4, unpaced, ReleaseFast, on the Mac (M4 Pro); median of node-4's one-second reports, two rounds alternating builds, 21 Dec 2026. Frames per second:

| Payload | Path | Before | After | Change |
| --- | --- | --- | --- | --- |
| 64 B | Unix socket | 11.96 M | 11.83 M | −1.1% |
| 1 KiB | Unix socket | 2.17 M | 2.20 M | +1.4% |
| 16 KiB | Unix socket | 179 k | 177 k | −1.1% |
| 256 KiB | Unix socket | 13.7 k | 13.4 k | −1.5% |
| 64 B | TCP | 10.20 M | 10.21 M | 0% |
| 16 KiB | TCP | 180 k | 186 k | +3% (noise) |

Within run-to-run noise. Two earlier versions of the reader were not:
- a wrapper over the socket reader with a 64-byte buffer of its own refilled once per frame, and cost **22%** at 64 B;
- with a 64 KiB buffer instead, every byte was copied once more, and it cost **7%**.

Reading in place removed the copy. A wrapper over a *buffered* socket reader also hung: `Io.Reader.readVec` blocks on the socket after handing over the bytes it already holds. So the framed reader reads through an unbuffered one.

**Tests.**
- Pure: the header, `hello` and the answers round trip, and what can't be read safely is refused. A `fed-entry` with and without the new field parses, and the module builds for a bare-metal Cortex-M4.
- The framed reader alone: a line split over two items, an unknown item kind, a body larger than the buffer, and a gap counted exactly.
- End to end:
  - a current subscriber is welcomed, and lines arrive exactly as on a bare stream, including a message split over two publishes;
  - a subscriber that says nothing gets the bare stream after the wait;
  - a raw `hello` over TCP gets numbered items from a coalescing publisher, with no gap or repeat and batches counted by message;
  - a publisher advertised as `v=2` that doesn't answer is read as a bare stream.

  The MCU interop tests cover a version-1 peer in both directions, since the MCU core doesn't speak version 2.
- Three mutations are caught: numbering by write instead of by message, a subscriber that reads framed bytes as bare ones, and the header sent as a write of its own.

**Not yet.** Skips have no event or API, since nothing produces one before step 2. `qnnt-perf` still counts misses from a field in the payload, not from the transport's numbers. The 200 ms wait isn't configurable (the open question stands). An old subscriber over the Unix socket isn't tested on its own: it goes through the same accept code as over TCP.


### Step 2 as built

Done, Dec 21, 2026: `keep_last(n)` on the socket and TCP paths, publishers that never block, and the refusal between them. As in step 1, it lives in the library's accept and read loops, so every binding and tool gets it.

- **Configuration is by topic glob, not by call.** `QNNT_KEEP_LAST="camera/**=1 lidar/*=4"` makes subscriptions to matching topics ask for `keep_last(n)`, `n` defaulting to 1. `QNNT_NEVER_BLOCK="sensors/**"` makes publishers of matching topics never block. The setters are `setKeepLast`/`setNeverBlock` in Zig, `qnnt_set_keep_last`/`qnnt_set_never_block` in C, `setKeepLast`/`setNeverBlock` in Qt, and `keep_last=`/`never_block=` on Python's `Node`. All of them follow the pre-start pattern: refused once the node runs, and a malformed rule is refused whole. This departs from "Configuration and API", which put `block` and `delivery` on each publish and subscribe call. A glob setting needed no new call in any binding, and lets a deployment change delivery without a rebuild. A per-call argument can still be added on top. The first matching rule wins, and `*` spans `/`, as in every qnnt glob.
- **The handshake carries the depth.** `hello delivery=keep_last keep=n`, and `welcome` echoes it. `n` must be 1–1024; outside that, `hello` is refused as unreadable.
- **The publisher's decision:**
  - A `keep_last` hello is served `keep_last(n)`.
  - A strict hello on a never-block topic gets `refuse strict delivery on a topic whose publisher never blocks; subscribe with keep_last`.
  - A subscriber that predates the handshake can't be told, so on a never-block topic it is served `keep_last(1)`, with a notice on stderr, rather than left able to stall a sensor. That is the one place a subscriber gets less than it asked for, and it can't have asked.
  - `block=never` is added to the registration and the `sub` reply, so tools see it. It isn't federated: the handshake says the same thing on every connection.
- **Delivery.** A `keep_last` subscriber stays in the topic's subscriber list, with a queue of at most `n` pending writes. `deliver` first sends what is waiting, then the new write.
  - **Socket full:** a write that hasn't been sent yet is queued, and when the queue is full the oldest is dropped and counted.
  - **Partly sent:** the rest is held and always finished, so the stream never tears.
  - **Draining:** the same work happens on the publisher's call, since it holds the lock and the socket can't block. One sender thread per topic, started with its first `keep_last` subscriber, polls the sockets of subscribers with a backlog and drains them between publishes. It is woken through a pipe only when a backlog appears, not on every message.
  - **Counting:** depth counts writes, as the header numbers do, so a coalesced batch is one item.
- **Non-blocking needs the descriptor, not the flag.** macOS ignores `MSG_DONTWAIT` on `sendmsg`: a 1000-byte sendmsg loop on a full socketpair blocks (checked on Darwin 27). So a `keep_last` subscriber's descriptor is made `O_NONBLOCK` when it is accepted, and the flag stays for platforms that honor it. Strict subscribers keep blocking descriptors, and their path is unchanged.
- **The subscriber.** The framed reader already counted gaps. On a `keep_last` stream a gap is expected, so it is reported, not printed:
  - **`messages_skipped`** (event 7): `subscribers` carries the number skipped since the previous report. At most one a second per subscription, and a last one when the stream ends, so the reports add up to exactly what was dropped.
  - **`subscription_refused`** (event 6): `peer` carries the publisher's reason. Emitted once per run of refusals; the subscription keeps retrying quietly at the probe interval, in case the publisher's setting changes.

  Both events are in `qnnt.h`, the Python `EventKind` and Qt signals (`subscriptionRefused`, `messagesSkipped`). `publisher_connected` is now emitted only once the handshake succeeds, so a refused subscription never looks connected.

**Cost and behaviour.** node-3 → node-4 over the Unix socket, ReleaseFast, on the Mac (M4 Pro), 21 Dec 2026; median of node-4's one-second reports, two rounds. Unpaced publisher, frames per second received:

| Payload | Step 1, strict | Step 2, strict | Step 2, `keep_last(1)` |
| --- | --- | --- | --- |
| 64 B | 11.8 M | 11.5–11.6 M | 9.0 M |
| 1 KiB | 2.10–2.19 M | 2.15–2.16 M | 2.10–2.13 M |
| 16 KiB | 164–176 k | 170–173 k | 162 k |
| 256 KiB | 12.6–13.3 k | 13.1–13.2 k | 11.6 k |

- **Strict is unchanged:** within noise of step 1 at every size.
- **`keep_last` against an unpaced publisher** is a different measure: the publisher no longer waits, so it outruns the reader and the reader skips. At 64 B the reader gets about 78% of the strict rate. A publisher that never sleeps keeps retrying sends on a full socket, where a strict one would sleep. My unverified guess is that those retries compete with the reader for the socket. At 1 KiB and up it is within 1–12% of strict.
- **Paced below the reader's capacity, `keep_last` costs nothing:** 64 B at 100 kHz, 16 KiB at 10 kHz, 256 KiB at 1 kHz and 1 MiB at 30 fps all delivered every frame (0 gaps), at the same rate and latency as strict.
- **Two first versions fell short:**
  - **Sender thread only:** the backlog was drained by the sender thread alone. An unpaced publisher holds the subscriber lock nearly all the time, so the thread starved, and at 256 KiB the reader got 1.4 k frames/s against 13 k strict. Draining on the publisher's own call brought it to 11 k.
  - **A wake per message:** with that cost a pipe write and a lock contest each; 1 KiB went from 1.95 M to 2.1 M once only a new backlog woke the thread.

**Tests.**
- **Rules:** globs, depths, first match, malformed rules refused whole.
- **A stalled raw `keep_last(1)` subscriber over TCP**, beside a strict raw subscriber drained on its own thread. A 400 × 48 KiB burst finishes without waiting for the stalled one. The strict one gets all 400 in order. The stalled one, drained afterwards, has intact items (kind, length, every body byte), received + gaps = 400, and ends on the newest. The messages are 48 KiB because on Darwin a non-blocking stream send below the 2 KiB low-water mark is all or nothing, so 1000-byte messages never tested the finished partial write.
- **A slow library subscriber with `QNNT_KEEP_LAST=…=2`** gets two bursts 300 ms apart, the second inside the one-second report spacing. Received + `messages_skipped` totals = 3000 exactly.
- **On a never-block topic:** a strict library subscriber is refused, gets one `subscription_refused` naming `keep_last` across several retries, and isn't counted. A raw `keep_last` one is accepted, and `block=never` is in the `sub` reply.
- **A subscriber that predates the handshake** cannot stall a never-block publisher.
- **Four mutations are caught:**
  - a queue that never drops;
  - a partly sent write abandoned rather than finished (the 48 KiB messages are what catch it);
  - the end-of-stream skip report dropped (the second burst is what catches it);
  - refusal turned off.

**Not yet.**
- `qnnt-perf` doesn't show delivery mode or skips.
- `subs` doesn't mark `keep_last` subscribers.
- The sender thread polls at most 64 backlogged subscribers per pass; more are served by the publisher's own calls and later passes.
- The MCU core neither speaks version 2 nor refuses.
- The 64 B unpaced gap above is unexplained beyond a guess, and unmeasured on the i.MX.

### Step 3 as built

Built Dec 21, 2026, off by default: a local topic moves to a shared-memory ring at its first message of at least `QNNT_RING_THRESHOLD` bytes. The ring itself is `lib/ring.zig`: segment, layout, writer, reader and descriptor passing, with no policy. The policy — when to move, grow or hand back, and what to do about a reader that is gone — is in `lib/qnnt.zig`, inside `deliver` and `addSubscriber`, under the subscriber lock they already hold.

**Who reads a ring.** A subscriber that says `ring=1` in its `hello`. The library's subscriptions do that when all of these hold:
- it is a TOLD-frame subscription;
- it is strict;
- it is connected over the Unix socket;
- `QNNT_RING` is on.

The publisher offers a ring only to such a subscriber that reached it over the Unix socket. Remote ones stay on TCP. So do line subscriptions, which can't carry a 16 KiB message (a line is at most 1 KiB), and `keep_last` ones, which are step 5. Up to 60 readers per ring; any beyond that stay on their sockets.

**The handover, as designed:**
- **Upgrade.** The first message at or over the threshold creates the ring, 8× the largest message, 4 MiB at least, `QNNT_RING_MAX_BYTES` (64 MiB) at most. Every ring-capable subscriber gets a `to_ring` item with the segment's descriptor attached (`SCM_RIGHTS`). Then that message goes into the ring.
- **Late joiners.** A subscriber that joins a topic already on a ring gets its `to_ring` as it is added, under the same lock as publishing.
- **Growth.** A message over half the ring hands back, then moves to a bigger ring.
- **Hand-back.** After `QNNT_RING_QUIET_MS` (60 s) with nothing above a quarter of the threshold, a `to_socket` record ends the ring, and the topic carries on over the sockets at once. The old ring is retired and unmapped once every reader has passed its end, checked as later messages are published. The publisher never waits for it.
- **Visibility.** Each move is printed: `publisher cam/front: on a 4096 KiB shared-memory ring, 2 local reader(s)`.

**The segment and layout:**
- **Creation.** `memfd_create` on Linux. `shm_open` plus an immediate unlink on Darwin. Nothing is left in `/dev/shm` or `/tmp`.
- **Control block.** One page, not the prototype's 4 KiB. Apple Silicon pages are 16 KiB, and readers map the data read-only with only the control block writable, as Security requires. That needs the control block to be whole pages.
- **Positions are 32-bit and wrap,** so the shared layout is the same on 32-bit targets. That bounds a ring at 2 GiB.
- **Records** carry a count and no time field: a 24-byte header (length, flags, sequence, count). A coalesced batch is one record, as it is one item on a socket.

**Wake-ups.** Each reader and the publisher has a sleeping flag. A reader with nothing to read sets its flag, looks again, and only then blocks on its socket; the publisher sends a `bell` item only to readers whose flag is set. A publisher facing a full ring sets its own flag and polls the readers' sockets, and a reader that frees room while it is set sends one byte upstream. The flags and positions use sequentially consistent atomics.

**Reading in place.**
- **The common case.** A ring record's whole frames go straight to the frame handler, decoded where they lie in the shared memory. The record is released after the handler returns, which the callback contract already allows.
- **A straddling frame.** Only a frame that straddles records, which needs a publisher writing partial frames, goes through the reader's buffer as a copy.
- **The descriptor.** A ring-capable subscription reads its socket with `recvmsg`, which keeps the descriptor; a plain read drops it. It also reads the publisher's answer line exactly, with a peek, because a `to_ring` and its descriptor may follow straight after.
- **Stopping.** The frames loop checks for a stop on every record, since on a ring it may never touch the socket that a stop closes.

**A reader that is gone** can't hold the ring:
- **It leaves cleanly:** it marks its slot `left` as it unmaps. The publisher stops counting it at once and drops it at the next publish, as a socket subscriber is dropped.
- **Its socket closes** while the publisher waits for room: the publisher sees that on the socket and drops it.
- **Until then, a stalled reader blocks the publisher.** That is strict delivery's backpressure, as with a full socket.

**Departures from the design above:**
- **A subscriber that can't map the ring** reconnects with rings off for that subscription, rather than reporting back and staying connected. Staying connected would need the publisher to replay that subscriber's ring records onto its socket. The reconnect is visible (`publisher_disconnected`, then `publisher_connected`), not silent. Messages published in between are lost, as on any reconnect.
- **The control block** is a page; see above.
- **The configuration** is the four process-wide settings, without the per-topic `auto`/`always`/`never` mode. A topic's mode can be added later.
- **No upgrade or downgrade event,** only the printed line, and `subs` and `qnnt-perf` don't show ring readers yet. Marking them in `subs` needs the node-to-registry peer report extended.

**Results.** node-3 → node-4 over the Unix socket, rings off against `QNNT_RING_THRESHOLD=16384`, ReleaseFast, 21 Dec 2026. Raw lines in `bench/ring-qnnt-*.txt`. No run had a gap or a bad payload.

Linux (the colima VM, 4 vCPU, kernel 6.8, aarch64 musl), four subscribers. Unpaced frames/s of the slowest subscriber, and CPU of all five processes at a paced 200 MB/s:

| Payload | Frames/s, sockets | Frames/s, ring | Change | CPU paced, sockets | CPU paced, ring | Change |
| --- | --- | --- | --- | --- | --- | --- |
| 16 KiB | 86.9 k | 156 k | 1.8× | 4.17 s | 3.49 s | −16% |
| 64 KiB | 21.7 k | 39.5 k | 1.8× | 5.36 s | 4.69 s | −12% |
| 256 KiB | 5.84 k | 11.4 k | 2.0× | 9.35 s | 8.58 s | −8% |
| 1 MiB | 1.54 k | 3.32 k | 2.2× | 8.44 s | 8.53 s | +1% |

The Mac (M4 Pro): +17% (64 KiB) and +13% (1 MiB) unpaced with one subscriber, +20% and +22% with four. Paced CPU at 1 MiB fell 30% with one subscriber and 14% with four.

- **Throughput roughly doubles on Linux** with four subscribers, as the prototype found.
- **The CPU saving is much smaller than the prototype's** (half from 64 KiB up). The prototype's subscribers only summed the bytes; node-4 decodes every frame and checks every byte. Its own work dominates, and is the same on either path. My guess is that the saving matches the prototype for a subscriber that does little per byte; that is unmeasured.
- **Not measured on the i.MX** yet, where the proposal expects the most.

**Tests.**
- **`lib/ring.zig` on its own:**
  - capacities;
  - records in order across a wrap, with a reader holding the writer back when the ring is full;
  - readers that left or were freed no longer holding it;
  - offers that don't match the segment, refused;
  - a corrupt length or head, refused rather than followed;
  - a descriptor passed over a socketpair with its bytes.
- **End to end,** with every frame carrying its index and a pattern from it:
  - a topic moves and grows (16 KiB → 4 MiB → 32 MiB) with two readers, while a strict TCP subscriber that offered `ring=1` stays on TCP, never offered a ring, with no gap;
  - a quiet ring hands back, the retired ring goes once read, and the topic moves again;
  - a subscriber joining a topic already on a ring is moved at once;
  - readers that leave free the ring and are no longer counted;
  - a raw reader that takes the ring and never reads it holds the publisher, and closing it frees the publisher;
  - a subscription with rings off stays on its socket.
- **Failure modes,** the table above, one test each:
  - **A subscriber is killed mid-ring:** a raw reader that takes the ring and never reads it, then closes, as above.
  - **A mapping is refused:** a fake publisher, a Unix socket registered as `v=2` and speaking the protocol by hand, offers a pipe instead of a segment. The subscriber prints why, hangs up, and comes back with `ring=0`. It is then served on its socket with no frame lost or out of order.
  - **The cap is exceeded:** with `QNNT_RING_MAX_BYTES` at 4 MiB, a 3 MiB frame would need a 32 MiB ring. The topic hands back and the frame goes over the socket, with a notice naming the setting. The next 64 KiB frame moves the topic to a ring again.
  - **The publisher is killed:** the fake offers a real ring, writes ten records, and then closes its socket and unmaps the ring. It never sends a hand-back record, and the segment's last descriptor goes with it. The subscriber reads all ten from its own mapping, sees the socket close, and reconnects still offering a ring, since the crash was not its failure.
- **The bindings,** each in the program the build already runs for it. Each one publishes forty 64 KiB frames, each carrying its index, through its own API. It checks that the topic moved to a 4 MiB ring and that every frame arrived in order and intact:
  - **C** (`examples/node_demo.c`, in `zig build test`): a callback subscriber, which reads the frame in place in the ring, and a queue subscriber, which gets a copy. It also checks that rings are off by default and that the threshold is fixed once the node runs.
  - **Python** (`python/demo.py`, in `zig build test` and again from the installed wheel in `wheel-test`): `Node(ring_threshold=...)`, `poll`, and the new `Node.ring(topic)`.
  - **Qt** (`examples/qt_demo.cpp`, `zig build qt-demo -Dqt=...`, so not part of `zig build test`): `setRingThreshold`, `publishPacked` and `frameAvailable`, with the new `ringState(topic)`.

  All three report a topic's ring through `qnnt_topic_ring` (C), `Node.ring` (Python) and `ringState` (Qt), all mirroring the Zig `ringInfo`. With one byte of every large record corrupted in the writer, all three fail, as do the Zig tests. The C demo also passes on Linux.
- **Linux:** the whole Zig suite in that root (252 tests) passes in the Alpine container, so `memfd`, the Linux `cmsghdr` layout and descriptor passing are covered.
- **Nine mutations are caught:**
  - subscribers never offering;
  - no hand-back record;
  - ring readers also written on their sockets;
  - readers that left still counted;
  - a closed reader never noticed (hangs the test);
  - no bells (hangs the test);
  - a failed mapping not turning rings off for the retry;
  - the cap ignored;
  - the descriptor closed before it is mapped.

  A closed reader never noticed and missing bells show as hangs rather than failures, which is worth knowing for CI.

**Not yet.**
- A crash of a real publisher process: the test plays it in-process, which is the same to the subscriber.
- A topic's own mode.
- An event for each move.
- Ring readers in `subs` and `qnnt-perf`.
- The i.MX run.
- Whether to turn rings on by default, which stays the open question it was.
