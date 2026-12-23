# Testing the Linux build from macOS

Zig cross-compiles the whole library, so the binaries are built on the host and only
*run* in the container. The image carries no toolchain, and what gets tested is exactly
the artefact that would ship.

## The runtime: colima, not Docker Desktop

Everything in this directory runs on a colima VM. One command sets it up:

    brew install colima
    docker/colima.sh              # start it, load the CAN modules, select the context
    docker/colima.sh stop         # when you are done

**Why not Docker Desktop.** Its LinuxKit kernel is built without `CONFIG_CAN`, so
`ip link add type vcan` fails there however many capabilities you grant, and
[examples/can/](../examples/can/) cannot run on it at all — see [A CAN gateway
mesh](#a-can-gateway-mesh) below. Since one runtime has to be able to run all of it, it is
colima. Everything else works identically on both; these harnesses were run on Docker
Desktop for months and were moved, not rewritten.

There is a second, quieter reason. colima boots an ordinary Ubuntu kernel with its own
module set and its own network stack, so what runs there is closer to a deployment than
Docker Desktop's tuned VM is.

`docker/colima.sh` pins 4 CPUs and 6 GB, because colima's 2/2 default is not enough:
`docker/federation.sh` runs six containers and `docker/can.sh` five, each a full node with
its own registry. Kernel modules do not survive a VM restart, so run the script again after
every `colima start` — that is all it does the second time.

To go back to Docker Desktop for everything except the CAN harness:
`docker context use desktop-linux`. Note the two keep **separate image stores**, so an
image built under one is not there under the other; rebuild after switching.

One sharp edge worth knowing: `colima stop` resets the docker context to `default`, which
points at `/var/run/docker.sock` — a socket nothing is listening on unless Docker Desktop
is running. `docker` then fails with a missing-file error that says nothing about why.
`docker/colima.sh stop` prints the context and the two ways back.

## The smoke tests

    # build Linux binaries (glibc; use -linux-musl with an alpine base instead)
    zig build -Dtarget=aarch64-linux-gnu         # or x86_64-linux-gnu

    docker build -f docker/Dockerfile.linux-test -t qnnt-linux-test .
    docker run --rm qnnt-linux-test

To federate a container node with a node running on the macOS host, publish the
container's port and point it at the host:

    # on the host
    QNNT_CLUSTER_KEY=secret QNNT_FEDERATION_PORT=2223 ./zig-out/bin/qnnt-node-0

    docker run --rm -p 31107:31107 -e HOST_FEDERATION_PORT=2223 qnnt-linux-test

`host.docker.internal` resolves to the macOS host from inside the container under both
runtimes — 192.168.5.2 on colima, 192.168.65.254 on Docker Desktop, and neither number is
worth memorising. Note this exercises the observed-address path in earnest: the container
reaches the host at one address and the host sees the container at another, and neither has
to be told its own.

Match the target to the container's architecture — `aarch64-linux-gnu` for the default
arm64 images on Apple silicon, `x86_64-linux-gnu` with `--platform linux/amd64`. The sample
output below was captured on Docker Desktop; the addresses differ on colima, nothing else
does.

## Peers by name

`QNNT_PEERS` accepts hostnames as well as addresses, resolved through libc, so the
container can dial the host by the name Docker gives it:

```bash
docker run --rm --entrypoint /bin/bash qnnt-linux-test -c '
  cd /qnnt
  QNNT_CLUSTER_KEY=secret QNNT_REGISTRY_PORT=31901 QNNT_FEDERATION_PORT=31902 \
    QNNT_PEERS=host.docker.internal:2223 ./bin/qnnt-node-2'
```

Verified this way against a node on the macOS host:

```
federation: synced with host.docker.internal:2223 (192.168.65.254)
  test/topic-a  tcp://192.168.65.254:59366  0  4.0s  9.0s  da628480  live
```

Two things worth noting in that output. The name resolved inside the container, and the
address it resolved to is reported next to it. And the topic the host taught the container
is recorded at a numeric address -- the one the container reached the host on -- which is
the observed-address substitution doing its job: neither side was told its own public
address, and the entry stays dialable by nodes that never heard the name.

---

# Federation across real hosts

Six containers on one bridge network, each a host with its own address. One command:

```bash
docker/colima.sh                         # the VM, once per boot

zig build -Dtarget=aarch64-linux-gnu     # Apple silicon / arm64 images
# zig build -Dtarget=x86_64-linux-gnu    # amd64 images

bash docker/federation.sh
```

That builds the image, then runs four topologies and, on each, cuts a host off the
network and puts it back:

```
  sees      alpha    bravo    charlie  delta    echo     zulu
  alpha     ok       ok       ok       ok       ok       ok
  ...
  ok    every linked host sees every linked topic, and the control stays alone
  ok    learned endpoints are the peer's real container address, not loopback
  ok    a cut host's topic stops being handed out once its 30s lease lapses
  ok    and is learned again when the network comes back (took 15s)

  16 passed, 0 failed
```

Narrow it down while working on something:

```bash
bash docker/federation.sh ring                # one topology, no partition
bash docker/federation.sh "star mesh"         # two
bash docker/federation.sh hybrid partition    # one, with the cable pulled
bash docker/federation.sh receive             # receivers and transmitters across hosts
```

## Why containers, when there is already a loopback harness

`examples/federation/topologies.py` runs the same four topologies as ports on one
machine, in a couple of minutes and with no Docker. It is the faster check and it stays
the right one for most work. Three things it *cannot* reach:

* **Observed-address substitution.** No node here is told its own address — none sets
  `QNNT_ADVERTISE_ADDR` — so an entry travels with an empty host and the receiver fills
  in the address it was reached on. On loopback every address is `127.0.0.1`, so a wrong
  answer is indistinguishable from a right one. Here a wrong answer is a wrong container,
  and the script checks every learned endpoint against the peer's real address.
* **The default ports.** Every container uses registry 2222 and federation 2223, because
  each has an address of its own. The loopback harness has to give every site different
  ports, which is not how anything is deployed.
* **A partition.** `docker network disconnect` removes a host the way a cable does: the
  process keeps running and keeps thinking it is fine. Killing a process, which is all
  the loopback harness can do, is a different failure.

Peers are also named rather than numbered here (`QNNT_PEERS=alpha,charlie`), which
exercises the libc resolution path an address literal skips.

## What it measured

| | |
|---|---|
| all four topologies converge | every linked host sees every linked topic |
| learned endpoints | the peer's real container address, never loopback |
| a cut host stops being served | inside its 30s lease (`fed_serve_until_us`) |
| and is re-learned after healing | 15–20s |

The recovery time is polled and reported rather than asserted against a fixed deadline.
A 12s wait reported a failure that turned out to be impatience, which is worth knowing
before trusting a red result here.

## Site zulu is the control

It carries the cluster key, has no peers, and nobody dials it. It must see only its own
topic, and nothing may see its topic. Without it, "every host sees every topic" would
equally be the result of a misconfiguration that merged them all — which is the easiest
way for a test like this to pass while proving nothing.

## Changing the shape

The topology is entirely in `*_PEERS` environment variables, so
`docker/compose.federation.yml` never changes. `set_topology` in `docker/federation.sh`
holds the four presets; a fifth is four lines. To add a host, copy a service block, give
it a name, and add it to `SITES` and `LINKED` in the script.

To keep a stack up and poke at it by hand:

```bash
export ALPHA_PEERS="" BRAVO_PEERS=alpha CHARLIE_PEERS=alpha DELTA_PEERS=alpha ECHO_PEERS=alpha
docker compose -f docker/compose.federation.yml -p qnntfed up -d

docker compose -f docker/compose.federation.yml -p qnntfed exec alpha /qnnt/bin/qnnt-ls --tree
docker compose -f docker/compose.federation.yml -p qnntfed exec alpha \
  sh -c "printf 'status\n' | nc -q1 127.0.0.1 2222"

docker compose -f docker/compose.federation.yml -p qnntfed down
```

The registry listens on loopback by design, so it is asked from *inside* a container.
Mapping the port out would change the thing being tested.

## If it does not run

The script checks first and says so, but the usual causes:

* **Architecture.** The image inherits the host's, so an `x86_64-linux-gnu` build under an
  arm64 daemon runs nothing. Rebuild for the container's architecture, or pass
  `--platform linux/amd64` consistently.
* **Stale binaries.** The image copies `zig-out/`; a `zig build` for macOS leaves host
  binaries there and the script will tell you they are not ELF.
* **The entrypoint.** `Dockerfile.linux-test` runs the Linux smoke tests by default, so the
  compose file overrides `entrypoint` — without that every container runs `run-tests.sh`
  and none is a federation site. The same trap catches ad-hoc `docker run` probes: a
  `command` is appended to an entrypoint, not substituted for it, so pass
  `--entrypoint bash` when you want a shell.
* **The wrong daemon.** colima and Docker Desktop keep separate image stores, so a
  `docker build` under one is invisible to the other. `docker context show` says which you
  are on; `docker/colima.sh` selects colima.
* **Too small a VM.** colima's 2 CPU / 2 GB default cannot hold six nodes. `docker/colima.sh`
  asks for 4 and 6.

## The publisher port range

```sh
docker/federation.sh ports
```

Federation crosses a firewall because it needs one well-known port per host. The data plane
does not — a publisher takes whatever ephemeral port the OS gives it, and nobody can forward
a port they cannot predict. `QNNT_PUBLISHER_PORTS` fixes that half; this mode checks it
where only real hosts can:

- the endpoint a **peer** would dial carries a port from the range — that is the number a
  forwarding rule is written against, and it has to survive the trip through federation;
- five hosts run the **same** range at once without interfering.

The second one is subtler than it looks, and the first version of this check was worthless.
Every site landing on 2300 proves nothing: each allocates at startup, before federation has
taught it anything, so a broken allocator gives the same answer. I found that by breaking
the accounting on purpose and watching the check still pass.

It now spreads alpha across 2301–2303, waits until bravo has *learned* those entries, and
only then asks bravo for a new port. Bravo should answer 2301 — its own next free, a port it
can plainly see alpha using. With peers' entries wrongly counted it answers 2304, which is
what the broken build produces.

## Receivers

```sh
docker/federation.sh receive
```

A receiver on alpha, and a transmitter on every other host pushing 300 messages to it
(`proposals/receive-transmit.md`), on the hybrid shape, so echo's is two federation hops
from alpha and still dials alpha directly. Receiver entries federate as kind 2, with an
empty host like a topic's, so the point is the same: what another host is given must be
alpha's real container address.

```
  ok    rx-find on every linked host gives alpha's real address, and no contract
  ok    on alpha itself the contract is there
  qnnt-ls --rx on bravo: fed/alpha/rx        remote 172.19.0.5:34975
  ok    qnnt-ls --rx elsewhere lists it as remote, at alpha's address
  ok    zulu, the control, cannot find it
  ok    every linked host transmitted 300, and alpha received them all
  ok    in order
  ok    zulu never connected

  7 passed, 0 failed
```

The accept contract is not federated (a fed-entry has no field for it, and the handshake
states it to every transmitter), so `rx-find` elsewhere answers with an address and `v=2`
only.

The receiver runs as an ordinary application, with no cluster key and federation port 0,
and such a node listens on loopback (see SECURITY.txt section 4). So it is started with
`QNNT_BIND_ADDR=0.0.0.0`. Without that, alpha's registry still federates the entry, every
host is handed alpha's address, and every dial is refused: the first run of this check
failed exactly so. Publishers in an application behave the same; the topology runs never
showed it because there the site process, which federates, is the publisher.

## Latency and packet loss

```bash
bash docker/federation.sh netem
```

Puts a real network underneath federation with `tc netem`, on a mesh. Needs `NET_ADMIN`,
which `compose.federation.yml` grants to these containers only.

```
  a perfect network (the baseline)               2s
  100ms added to every host                      1s
  10% packet loss on every host                  9s
  one host at 2000ms: the four unaffected        8s
    and the slow host itself                     21s
```

Each number is how long a brand-new topic published on `alpha` takes to reach every host
being waited for. A fresh name each time, because a topic already in the directory would
measure nothing. The probe publisher carries no cluster key — it is an ordinary
application on alpha's host — and `docker exec` reaches it over the daemon's channel
rather than the container network, so the instrument is not slowed by the condition under
test.

**Latency and loss are unremarkable.** 100ms on every link changes nothing measurable,
and 10% loss costs a few seconds: the exchange is TCP, so loss becomes retransmission
rather than lost entries.

**A slow peer costs nothing measurable — the earlier claim here was wrong.** An earlier
version of this document reported that one slow host cost the others 4–7× their
convergence. That was an artefact of the instrument, not behaviour of the library, and it
is retracted.

The instrument was `docker exec <host> qnnt-ls`, and `qnnt-ls` is itself a qnnt node: it
starts up, contends for the registry port, becomes a standby and pulls a directory mirror.
That startup gets slower when the host is busier, and a slow peer makes every host busier
(connectors re-exchange immediately when the change counter has already moved on). So the
probe timed itself.

Timing the events *inside* the system instead — from the publisher's registration to each
host applying the entry — shows no difference:

```
MESH, registration -> applied
  healthy      bravo=419ms charlie=419ms echo=418ms
  healthy      bravo=83ms  charlie=83ms  echo=83ms
  delta SLOW   bravo=329ms charlie=328ms echo=330ms
  delta SLOW   bravo=145ms charlie=308ms echo=310ms
```

**What the chase did find is a real defect, in relaying.** Only two places called
`notifyChange`: a node's own outbound exchanges, and its own publishers. A host that
learned an entry by being *pushed* to updated its directory and told nobody, so it did not
relay onward until its 5s anti-entropy deadline. One hop hid this completely — in a star or
a mesh every host hears the publisher directly and nothing needs relaying — but a chain
paid it per hop:

```
RING, publisher -> third host
  before   5119ms   1252ms   5597ms     <- the 5s deadline, not a wake
  after     767ms   1050ms   1162ms
```

End to end, the ring in `examples/federation/topologies.py` went from 2.7s to 0.7s, which
is now in line with the star and the mesh. That 2.7s had been sitting in the docs as "the
cost of multi-hop relay" since the topology harness was written; it was this.

That measurement is reported, not asserted. Only "did everyone converge at all" is a
pass/fail, because printing a red FAIL for behaviour nobody has shown to be a defect
trains people to ignore the output.

### Doing your own

```bash
docker compose -f docker/compose.federation.yml -p qnntfed exec delta \
  tc qdisc replace dev eth0 root netem delay 200ms loss 5% duplicate 1%
docker compose -f docker/compose.federation.yml -p qnntfed exec delta \
  tc qdisc del dev eth0 root      # back to normal
```

`netem` also does reordering, corruption and rate limiting; `man tc-netem` has the list.
Note the delay applies to the container's own interface, so it affects both directions for
that host.

## What this still does not cover

Anything about *sustained* behaviour: these runs last minutes, so a slow leak, a
descriptor that is never closed, or an entry that ages out wrongly over hours would not
show. And every container is on one bridge with the same MTU and no middlebox, so nothing
here says anything about a real WAN path, a NAT that rewrites addresses, or a firewall
that drops idle connections.

# A CAN gateway mesh

```sh
zig build can -Dtarget=aarch64-linux-gnu    # Apple silicon
zig build can -Dtarget=x86_64-linux-gnu     # Intel, or --platform linux/amd64
docker/can.sh
```

Four hosts, each with its own `vcan0` and `vcan1` (at MTU 72, so they carry CAN FD as well
as classic frames), bridged so that a frame put on one appears on all the others. Two logical buses ride the same mesh and never mix, and one host
bridges only the first — it is federated with hosts carrying the second and must never see
any of it. Full documentation in EXAMPLES.txt section 21.

Each container has its own network namespace, so each has its own interfaces. That is the
point of running it here: on one machine with one set of interfaces every gateway would
already be sharing a bus, and a broken gateway would look like a working one.

```
docker/can.sh            # the gateways
docker/can.sh wire       # the qnnt half only — no kernel CAN needed
docker/can.sh shell alpha
```

## This needs a kernel with CAN, and Docker Desktop does not have one

`vcan` needs `CONFIG_CAN` and `CONFIG_CAN_VCAN`. Every mainstream distribution kernel has
them as modules. **Docker Desktop's LinuxKit kernel has neither** — not as a module, not
built in — so no amount of `--privileged` will create a vcan interface on a Mac or a Windows
box. One line to check:

```sh
docker run --rm --privileged --entrypoint bash debian:bookworm-slim \
  -c 'ip link add dev p type vcan && echo yes || echo no'
```

This is upstream, not a setting: [linuxkit/linuxkit#3486](https://github.com/linuxkit/linuxkit/pull/3486)
has proposed exactly these options since March 2020 and is still open. The workaround in
that thread builds a custom LinuxKit image and boots it under `linuxkit run qemu` — a VM of
your own beside Docker Desktop, not a change to it, since Docker Desktop ships its own
signed VM with no way to swap the kernel. If the PR merges, nothing here needs changing:
the harness probes for vcan and stops skipping.

This is why everything here runs on colima, whose Ubuntu kernel has CAN as a loadable
module. `docker/colima.sh` does the setup; `docker/can.sh` then passes 15 checks.

The one trap it hides for you: the Ubuntu **cloud** image ships a trimmed module set, so
`modprobe vcan` on a fresh VM fails with "Module vcan not found" — which reads exactly like
a kernel without CAN, and is not. `linux-modules-extra` supplies it. It loads in the VM,
never in a container: a container has no `/lib/modules` and can only `ip link add` against
a subsystem the kernel already has.

`docker/can.sh` asks this first and says so plainly rather than failing obscurely, then runs
`wire` instead — which exercises the topics, the glob subscriptions, the federated directory
and the frame format, everything except the socket. Run the full harness on a Linux host, or
in a VM with a stock distribution kernel.

## What it found

**A dangling read.** `Bus.read` returned a frame whose payload borrowed its own stack, so it
dangled the instant it returned. The gateway then published whatever was left there: every
frame arrived at every host with a correct identifier, a correct length, and eight bytes of
a leftover pointer. Every check above the socket passed. Only a real vcan interface showed
it, which is why `examples/can/socketcan.zig` now has round-trip tests that the harness runs.

**A missing epoch bump.** Federation merged a peer's directory entries without moving
`directory_epoch`. A
`subscribePattern` re-lists only when that number moves, so every topic reached through
federation was invisible to every glob subscription on the receiving host: the gateways each
saw only their own traffic. Nothing before this had subscribed to a *pattern* across a
federation boundary — a named subscription resolves its topic directly and never consults
the epoch — so the bug had nowhere to show.


# Firmware under QEMU

`docker/qemu.sh` boots Cortex-M firmware under QEMU inside an Alpine container, on TAP
devices bridged to real Linux networking, and runs a scenario against it:

```sh
bash docker/colima.sh                                    # once per VM start: bridge, netem, ifb
zig build firmware -Dapp=ping && bash docker/qemu.sh ping
zig build firmware -Dapp=leaf && zig build qemu-gateway && bash docker/qemu.sh leaf
bash docker/qemu.sh leaf --board mps2-an500              # the Cortex-M7 image
bash docker/qemu.sh leaf --netem "loss 5% reorder 10%" --pcap
bash docker/qemu.sh dhcp-renew                           # takes a little over a minute
zig build firmware -Dapp=leaf_lwip && bash docker/qemu.sh leaf --stack lwip   # on lwIP
```

The bridge is 192.168.77.1/24 and the firmware takes .2. Each image's UART is echoed with a
prefix and kept in `zig-out/qemu/uart-<name>.log`; `--pcap` records the bridge to
`zig-out/qemu/capture.pcap`, which opens in Wireshark on the Mac.

| Scenario | What passes |
| --- | --- |
| `ping` | the image boots, brings up its LAN9118, announces itself, and answers ARP and five pings |
| `leaf` | the firmware takes its address from `dnsmasq` by DHCP, then the microcontroller node, over qnnet, joins a real qnnt gateway (`qnnt-gateway-check`, a Linux build) through federation: time synchronised and the gateway's key proven, 300 `mcu/imu` frames out and 100 `host/cmd` messages in, all in order |
| `dhcp-renew` | with a two-minute lease the firmware renews by unicast at T1, is acknowledged again, and keeps its address |

All pass on `mps2-an386` (Cortex-M4) and `mps2-an500` (Cortex-M7), and `leaf` with 5% loss,
2±1 ms delay and 10% reordering in both directions. `.github/workflows/mcu-qemu.yml` runs the
same scenarios on a Linux runner, where the TAP device and the modules are native.

`--netem` shapes both directions: the TAP device itself for traffic towards the firmware, and
for traffic from it the TAP's ingress redirected to an `ifb` device with the same `netem` on
it. A 10 ms delay gives a 20 ms round trip.

## qnnet against lwIP

`leaf_lwip` is the same firmware on lwIP 2.2.1 (`deps/lwip`, NO_SYS, raw API, configured in
`lib/mcu/ports/lwip/lwipopts.h` to match qnnet's leaf: eight connections, about 4 KiB of send
buffer each, Nagle off, DHCP). Both pass `leaf`. Measured Dec 2, 2026 on `mps2-an386`:

| | qnnet | lwIP |
| --- | --- | --- |
| Firmware code + constants | 33.0 KiB | 66.6 KiB |
| Firmware RAM (data + bss) | 49 KiB | 65 KiB |
| `leaf`, clean | pass | pass |
| `leaf`, 5% loss, 2±1 ms, 10% reorder, both ways | pass | pass |
| `leaf`, 10% loss, same, both ways, 3–4 runs | pass every time, 0 gaps | 1–4 gaps every run |

Under 10% loss both stacks deliver every byte they carry, in order. lwIP's gaps come from the
`latest` policy: its transmissions stall for longer than the 4 KiB topic ring holds at 100 Hz
(a little over a second), so the ring skips forward, as designed. Some of its connections
were also ended -- by the host, not by lwIP, which reported no error -- because the stalls
outlasted a host-side liveness timeout; qnnet runs saw that too, but recovered before the
stream lost anything. QEMU's timing is not cycle-accurate, so these are robustness results,
not throughput or latency figures; those come from the boards. lwIP's own timers (its TCP
timer runs every 250 ms) were left at their defaults.

## Why a container, and why TAP

macOS has no simple TAP device, and QEMU's user networking terminates TCP inside QEMU, which
is far too forgiving to test a TCP stack against. In the container the firmware's TCP talks
to Linux's own, the same image runs on a Linux CI runner, and `netem` makes faults
reproducible. The container needs `NET_ADMIN` and `/dev/net/tun`, nothing more.

## What it found

**The first packet to a new host was lost.** qnnet resolved the next hop by ARP and dropped
the datagram that needed it, so every first connection -- the leaf's SYN to the gateway --
waited out a full retransmission timeout. The stack now holds one datagram per resolution
and sends it the moment the reply arrives.

**A stack that heard nothing never asked again.** ARP retries were timed by a clock that only
moved when a frame arrived; with the request lost and nothing else on the wire, time stood
still and no retry ever came. The stack now has a `poll` of its own, driven by TCP's.

**The AN500's LAN9118 is not where the AN386's is.** 0xa0000000 rather than 0x40200000, as
QEMU's `info mtree` shows; the first Cortex-M7 image hard-faulted reading a hole. The board
package now takes the address from the build.

## What this still does not cover

Timing figures are not meaningful under emulation -- QEMU is not cycle-accurate -- so
performance numbers come from the boards.
