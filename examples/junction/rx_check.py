#!/usr/bin/env python3
"""Receive/transmit through a junction (proposals/junction.md, phase 5), on one machine.

    zig build && python3 examples/junction/rx_check.py

Three sites, as in check.py: A and B behind `qnnt-uplink`, C a lone node whose processes
have QNNT_JUNCTION. Receivers and transmitters are ordinary applications
(examples/junction/site.py) that know nothing of the junction.

What it checks:

  * a transmitter at A reaches a receiver at B and one at C, the junction's fan-out:
    every message to both, in order, none twice;
  * strict credit across both hops: the transmitter is held to the pace of the slower
    receiver;
  * keep_last: a transmitter to a slow keep_last receiver never waits, and the receiver
    still gets the newest message;
  * exclusive: one holder at a time, decided at the junction; a peer at C is refused, a
    higher priority at C takes over, and when it goes silent the input frees and the
    first transmitter has it again;
  * routes: the receiver shows as going out at B and coming in at A.
"""
import os, re, subprocess, sys, time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check as h

h.JPORT, h.RA, h.RB, h.RC = 23824, 23810, 23820, 23830
SITE = h.SITE
BIN = h.BIN


def uplink(site, exports, imports, port):
    args = [os.path.join(BIN, "qnnt-uplink"), "--junction", f"127.0.0.1:{h.JPORT}",
            "--junction-key", h.PUB["junction"], "--identity", os.path.join(h.tmp, f"site-{site}.id")]
    for e in exports:
        args += ["--export", e]
    for i in imports:
        args += ["--import", i]
    return h.start(f"uplink-{site}", args, port)


class Got(h.Lines):
    """A receiver's `got <from> <seq>` lines, as (from, seq)."""

    def got(self, tag=None):
        with self.lock:
            out = [(l.split()[1], int(l.split()[2])) for l in self.lines if l.startswith("got ")]
        return [g for g in out if tag is None or g[0] == tag]

    def wait_got(self, pred, timeout):
        end = time.time() + timeout
        while time.time() < end:
            if pred(self.got()):
                return True
            time.sleep(0.1)
        return False


def receiver(name, label, args, env):
    return Got(h.start(label, [sys.executable, SITE, "receive", name] + args, capture=True, env=env))


def transmitter(name, label, args, env):
    return h.Lines(h.start(label, [sys.executable, SITE, "transmit", name] + args, capture=True, env=env))


def done_secs(lines):
    for l in lines.lines:
        if l.startswith("done "):
            return float(l.split()[1])
    return None


def junction_counts():
    """transmitted, delivered, superseded, from the junction's latest status line."""
    lines = [l for l in open(os.path.join(h.tmp, "junction.log")) if " superseded" in l]
    if not lines:
        return (0, 0, 0)
    tail = lines[-1].split(";")[-1]
    vals = {w: int(v) for v, w in re.findall(r"(\d+) (transmitted|delivered|superseded)", tail)}
    return (vals.get("transmitted", 0), vals.get("delivered", 0), vals.get("superseded", 0))


def in_order(seqs, n):
    return seqs == list(range(1, n + 1))


def main():
    if not os.path.exists(os.path.join(BIN, "qnnt-junction")):
        print("build first: zig build")
        return 2
    print(f"logs in {h.tmp}")
    for tool, name in (("qnnt-junction", "junction"), ("qnnt-uplink", "site-a"), ("qnnt-uplink", "site-b"),
                       ("qnnt-uplink", "site-c")):
        h.keygen(tool, name)
    with open(os.path.join(h.tmp, "keys"), "w") as f:
        f.write(f"""# name   public key                                                        publish subscribe serve request transmit receive
site-a   {h.PUB['site-a']}  -       -         -     -       arm/*    -
site-b   {h.PUB['site-b']}  -       -         -     -       -        arm/*
site-c   {h.PUB['site-c']}  -       -         -     -       arm/*    arm/x
""")
    env_a, env_b, env_c = h.env_for(h.RA), h.env_for(h.RB), h.junction_env(h.RC)
    h.start_junction()
    time.sleep(0.5)
    uplink("a", ["nothing/*"], ["arm/*"], h.RA)
    uplink("b", ["arm/*"], ["nothing/*"], h.RB)

    print("\n--- shared, strict: one transmitter, a receiver at each of two sites")
    # A Python receiver is a queued one: what it takes goes into the node's poll queue,
    # and only a full queue holds transmitters back. B's holds 16, and B takes one every
    # 20 ms.
    rx_b = receiver("arm/x", "rx-b", ["--credit", "8", "--slow", "20", "--queue", "16"], env_b)
    rx_c = receiver("arm/x", "rx-c", ["--credit", "8"], env_c)
    time.sleep(4)  # B's uplink scans its directory each second; A's relays what is offered
    n = 300
    tx_a = transmitter("arm/x", "tx-a", ["--count", str(n), "--tag", "a", "--timeout", "10"], env_a)
    finished = tx_a.wait_for(lambda l: l.startswith("done "), 60)
    took = done_secs(tx_a)
    errors = [l for l in tx_a.lines if l.startswith("error")]
    check_b = rx_b.wait_got(lambda g: len(g) >= n, 30)
    check_c = rx_c.wait_got(lambda g: len(g) >= n, 30)
    h.check(f"{n} transmitted from A, none refused or timed out", finished and not errors, str(errors[:3]))
    h.check("every one reached the receiver at B, in order, once",
            check_b and in_order([s for _, s in rx_b.got("a")], n), f"{len(rx_b.got())} got")
    h.check("and the receiver at C too: the junction gives each receiver its own copy",
            check_c and in_order([s for _, s in rx_c.got("a")], n), f"{len(rx_c.got())} got")
    # B's queue and the windows on the way (the junction's, the relay's, each local one)
    # let the transmitter be some 60 ahead; the rest wait for B, 20 ms each: 4.8 s at least.
    h.check(f"the transmitter was held to the slower receiver's pace ({took} s for {n}; B needs 6 s)",
            took is not None and took >= 4, str(took))

    print("\n--- keep_last: a slow receiver holds nobody back and still gets the newest")
    time.sleep(1.5)
    before = junction_counts()
    rx_set = receiver("arm/set", "rx-set", ["--credit", "1", "--delivery", "keep_last", "--keep", "1", "--slow", "20", "--queue", "16"], env_b)
    time.sleep(3)
    tx_set = transmitter("arm/set", "tx-set", ["--count", str(n), "--tag", "k"], env_a)
    tx_set.wait_for(lambda l: l.startswith("done "), 30)
    took = done_secs(tx_set)
    h.check(f"{n} transmitted in {took} s to a receiver taking one in 20 ms: never waited",
            took is not None and took < 2 and not [l for l in tx_set.lines if l.startswith("error")], str(tx_set.lines[-3:]))
    newest = rx_set.wait_got(lambda g: (("k", n) in g), 20)
    seqs = [s for _, s in rx_set.got("k")]
    h.check(f"the receiver got the newest, {len(seqs)} of {n} in all, in order",
            newest and 1 < len(seqs) < n and seqs == sorted(set(seqs)), f"{len(seqs)}, last {seqs[-3:]}")
    # The receiver's pace reaches the junction through B's uplink: the junction supersedes
    # what B has no room for, rather than sending everything for B's uplink to drop. What
    # crosses to B is what the receiver took, give or take B's window of 1. (Most of the
    # 300 never reach the junction: A's relay is keep_last too, and supersedes at A.)
    time.sleep(1.5)
    after = junction_counts()
    sent, delivered, superseded = (x - y for x, y in zip(after, before))
    h.check(f"only what the receiver takes crosses to B: {delivered} sent for {len(seqs)} taken; "
            f"the junction superseded {superseded} of the {sent} it got",
            superseded > 0 and delivered <= len(seqs) + 2, f"{delivered} delivered, {superseded} superseded")

    print("\n--- exclusive: priority, takeover and the lease, decided at the junction")
    rx_drive = receiver("arm/drive", "rx-drive", ["--mode", "exclusive", "--lease", "300", "--credit", "4"], env_b)
    time.sleep(3)
    low = transmitter("arm/drive", "tx-low", ["--priority", "1", "--every", "50", "--tag", "low", "--timeout", "1"], env_a)
    h.check("a transmitter at A holds the input", rx_drive.wait_got(lambda g: any(t == "low" for t, _ in g), 15))
    peer = transmitter("arm/drive", "tx-peer", ["--priority", "1", "--every", "50", "--tag", "peer", "--timeout", "1",
                                               "--count", "40"], env_c)
    peer.wait_for(lambda l: l.startswith("done "), 30)
    h.check("a peer of the same priority at C is refused while it does",
            not rx_drive.got("peer") and any(l.startswith("error") for l in peer.lines),
            f"{len(rx_drive.got('peer'))} got through; {peer.lines[-2:]}")
    t0 = time.time()
    high = transmitter("arm/drive", "tx-high", ["--priority", "9", "--every", "50", "--tag", "high", "--timeout", "1"], env_c)
    took_over = rx_drive.wait_got(lambda g: any(t == "high" for t, _ in g), 15)
    time.sleep(2)
    tail = [t for t, _ in rx_drive.got()[-20:]]
    h.check(f"a higher priority at C takes over ({time.time() - t0 - 2:.1f} s), and only it is heard then",
            took_over and set(tail) == {"high"}, str(tail))
    h.stop("tx-high")  # killed: it says nothing, and the lease runs out
    t0 = time.time()
    n_low = len(rx_drive.got("low"))
    back = rx_drive.wait_got(lambda g: len([1 for t, _ in g if t == "low"]) > n_low, 20)
    h.check(f"when it goes silent the input frees, and A's transmitter has it again ({time.time() - t0:.1f} s)", back)
    lows = [s for _, s in rx_drive.got("low")]
    h.check("what the first holder sent arrived in order", lows == sorted(lows), str(lows[-10:]))

    print("\n--- routes")
    ra, rb = h.ls_routes(env_a), h.ls_routes(env_b)
    h.check("the receiver goes out at B and comes in at A",
            rb.get("arm/x", "").startswith("junction-out") and ra.get("arm/x", "").startswith("junction-in"),
            f"A {ra.get('arm/x')}; B {rb.get('arm/x')}")

    for name in list(h.procs):
        h.stop(name)
    print(f"\n  {h.pass_count} passed, {h.fail_count} failed")
    return 0 if h.fail_count == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    finally:
        for name in list(h.procs):
            h.stop(name)
