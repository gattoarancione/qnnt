#!/usr/bin/env python3
"""Two junctions in a tree (proposals/junction.md, phase 5), on one machine.

    zig build && python3 examples/junction/tree_check.py

A root junction, and a child junction started with --parent. Site A's uplink joins the
child, site B's the root, so everything between A and B crosses the link between the two
junctions. Each junction's key file names the other: the root's says what the child may
do there, the child's what the parent may bring in and take out.

What it checks:

  * the child joins its parent;
  * a topic from A reaches a subscriber at B, and a name the child's rules keep in does
    not;
  * request/reply both ways;
  * a transmitter at A reaches a receiver at B through both junctions, every message in
    order;
  * the root restarting, then the child: the link comes back by itself each time and
    delivery resumes, never out of order.
"""
import os, subprocess, sys, time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check as h
from rx_check import receiver, transmitter, in_order  # sets check's ports: set ours after

ROOT_PORT, CHILD_PORT = 23924, 23925
h.RA, h.RB = 23910, 23920
SITE, BIN = h.SITE, h.BIN


def start_root():
    return h.start("root", [os.path.join(BIN, "qnnt-junction"), "--keys", os.path.join(h.tmp, "root.keys"),
                            "--identity", os.path.join(h.tmp, "root.id"), "--port", str(ROOT_PORT),
                            "--bind", "127.0.0.1", "--status", "1"])


def start_child():
    return h.start("child", [os.path.join(BIN, "qnnt-junction"), "--keys", os.path.join(h.tmp, "child.keys"),
                             "--identity", os.path.join(h.tmp, "child.id"), "--port", str(CHILD_PORT),
                             "--bind", "127.0.0.1", "--status", "1",
                             "--parent", f"127.0.0.1:{ROOT_PORT}", "--parent-key", h.PUB["root"]])


def uplink(site, port, junction_port, junction_key, exports, imports):
    args = [os.path.join(BIN, "qnnt-uplink"), "--junction", f"127.0.0.1:{junction_port}",
            "--junction-key", junction_key, "--identity", os.path.join(h.tmp, f"site-{site}.id")]
    for e in exports:
        args += ["--export", e]
    for i in imports:
        args += ["--import", i]
    return h.start(f"uplink-{site}", args, port)


def log_has(name, text, timeout):
    end = time.time() + timeout
    while time.time() < end:
        try:
            if text in open(os.path.join(h.tmp, f"{name}.log")).read():
                return True
        except FileNotFoundError:
            pass
        time.sleep(0.1)
    return False


def main():
    if not os.path.exists(os.path.join(BIN, "qnnt-junction")):
        print("build first: zig build")
        return 2
    print(f"logs in {h.tmp}")
    h.keygen("qnnt-junction", "root")
    h.keygen("qnnt-junction", "child")
    h.keygen("qnnt-uplink", "site-a")
    h.keygen("qnnt-uplink", "site-b")
    with open(os.path.join(h.tmp, "root.keys"), "w") as f:
        f.write(f"""# name   public key  publish subscribe serve request transmit receive
child    {h.PUB['child']}   *  *  *  *  *  *
site-b   {h.PUB['site-b']}  site-b/*  *  site-b/*  *  -  arm/*
""")
    # What crosses the link is the child's to bound as well: the parent may bring in B's
    # topics and procedures, take out A's, and carry transmissions to receivers beyond it.
    with open(os.path.join(h.tmp, "child.keys"), "w") as f:
        f.write(f"""# name   public key  publish subscribe serve request transmit receive
parent   {h.PUB['root']}    site-b/*  site-a/*  site-b/*  site-a/*  -  arm/*
site-a   {h.PUB['site-a']}  site-a/*,secret/*  *  site-a/*  *  arm/*  -
""")
    start_root()
    start_child()
    h.check("the child joins its parent", log_has("child", "joined the parent junction", 10))
    uplink("a", h.RA, CHILD_PORT, h.PUB["child"], ["site-a/*", "secret/*"], ["site-b/*", "arm/*"])
    uplink("b", h.RB, ROOT_PORT, h.PUB["root"], ["site-b/*", "arm/*"], ["site-a/*", "secret/*"])
    env_a, env_b = h.env_for(h.RA), h.env_for(h.RB)
    h.start("pub-a", [sys.executable, SITE, "publish", "site-a/counter"], h.RA)
    h.start("secret-a", [sys.executable, SITE, "publish", "secret/x"], h.RA)
    h.start("serve-a", [sys.executable, SITE, "serve", "site-a/status"], h.RA)
    h.start("serve-b", [sys.executable, SITE, "serve", "site-b/status"], h.RB)
    time.sleep(3)

    print("\n--- pub/sub through two junctions")
    sub_b = h.Reader(h.start("sub-b", [sys.executable, SITE, "subscribe", "site-a/counter"], h.RB, capture=True))
    secret_b = h.Reader(h.start("secret-b", [sys.executable, SITE, "subscribe", "secret/x"], h.RB, capture=True))
    h.check("a topic from A reaches B", sub_b.wait_more(50, 20), f"{sub_b.count()} received")
    h.check("a name the child's key file keeps in does not", secret_b.count() == 0, f"{secret_b.count()} received")

    print("\n--- request/reply")
    for site, env, proc in (("B", env_b, "site-a/status"), ("A", env_a, "site-b/status")):
        out = ""
        end = time.time() + 15
        while time.time() < end and not out.startswith("reply"):
            out = subprocess.run([sys.executable, SITE, "request", proc, f"from {site}"], cwd=h.REPO,
                                               env=env, capture_output=True, text=True, timeout=20).stdout.strip()
        h.check(f"{site} calls {proc} through both junctions", out.startswith(f"reply {proc} #") and out.endswith(f"from {site}"), out)

    print("\n--- receive/transmit")
    rx = receiver("arm/x", "rx-b", ["--credit", "8"], env_b)
    time.sleep(4)
    tx = transmitter("arm/x", "tx-a", ["--count", "100", "--tag", "a", "--timeout", "10"], env_a)
    tx.wait_for(lambda l: l.startswith("done "), 40)
    got = rx.wait_got(lambda g: len(g) >= 100, 20)
    errors = [l for l in tx.lines if l.startswith("error")]
    h.check("a transmitter at A reaches a receiver at B: 100 of 100, in order, none refused",
            got and in_order([s for _, s in rx.got("a")], 100) and not errors, f"{len(rx.got())} got; {errors[:2]}")

    print("\n--- restarts")
    for party, starter in (("root", start_root), ("child", start_child)):
        before = sub_b.count()
        h.stop(party)
        time.sleep(1)
        t0 = time.time()
        starter()
        resumed = sub_b.wait_more(before + 20, 60)
        h.check(f"after the {party} restarts, the link and delivery come back ({time.time() - t0:.1f} s)",
                resumed, f"{sub_b.count() - before} new")
    seqs = list(sub_b.seqs)
    h.check("across all of it, no message twice and none out of order",
            all(b > a for a, b in zip(seqs, seqs[1:])), f"{len(seqs)} received")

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
