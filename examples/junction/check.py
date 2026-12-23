#!/usr/bin/env python3
"""Two qnnt sites joined only through a junction, on one machine (proposals/junction.md).

    zig build && python3 examples/junction/check.py

Site A and site B are two registries on different ports with federation off, so the
junction is the only way between them. Each has a `qnnt-uplink`. On top of that, ordinary
applications (examples/junction/site.py) that know nothing of the junction, and a raw
client speaking the uplink protocol directly, for what an application cannot ask through
the library: `gather`, shared calls, and requests the rules refuse.

What it checks, in order:

  * nothing goes up before anyone subscribes;
  * a TOLD topic and a text topic cross, in order;
  * request/reply both ways, through the local API on each side;
  * `gather` over a glob reaches both sites, and counts;
  * identical requests in flight cost the responder one call;
  * the rules: a wrong key gets nothing, a denied verb is refused, a glob is narrowed;
  * restarts of every party in turn -- junction, uplink A, uplink B, the publisher -- each
    followed by delivery resuming, and across all of it no message twice or out of order.
"""
import glob, hashlib, hmac, os, socket, struct, subprocess, sys, tempfile, threading, time

REPO = os.getcwd()
BIN = os.path.join(REPO, "zig-out/bin")
SITE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "site.py")
JPORT, RA, RB = 23624, 23610, 23620

KEYS = {
    "site-a": "a0" * 16,
    "site-b": "b0" * 16,
    "dash": "d0" * 16,
}
KEYFILE = f"""# id     key                       publish   subscribe       serve     request
site-a   {KEYS['site-a']}  site-a/*  *               site-a/*  *
site-b   {KEYS['site-b']}  site-b/*  *               site-b/*  *
dash     {KEYS['dash']}    -         site-a/counter  -         */status,site-a/config
"""

pass_count = fail_count = 0
procs = {}
tmp = tempfile.mkdtemp(prefix="qnnt-junction-")


def check(what, ok, detail=""):
    global pass_count, fail_count
    if ok:
        pass_count += 1
        print(f"  ok    {what}")
    else:
        fail_count += 1
        print(f"  FAIL  {what}  {detail}")


def env_for(registry_port):
    env = dict(os.environ)
    env["QNNT_REGISTRY_PORT"] = str(registry_port)
    env["QNNT_FEDERATION_PORT"] = "0"
    env.pop("QNNT_CLUSTER_KEY", None)
    env.pop("QNNT_PEERS", None)
    libs = [p for p in glob.glob(os.path.join(REPO, "zig-out/lib/libqnnt_c.*")) if p.endswith((".dylib", ".so"))]
    if libs:
        env["QNNT_LIBRARY"] = libs[0]
    return env


def start(name, args, registry_port=None, capture=False):
    log = open(os.path.join(tmp, f"{name}.log"), "a")
    env = env_for(registry_port) if registry_port else dict(os.environ)
    p = subprocess.Popen(args, cwd=REPO, env=env, stdout=subprocess.PIPE if capture else log,
                         stderr=log, text=True)
    procs[name] = p
    return p


def stop(name):
    p = procs.pop(name, None)
    if p is None:
        return
    p.terminate()
    try:
        p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()


def start_junction():
    return start("junction", [os.path.join(BIN, "qnnt-junction"), "--keys", os.path.join(tmp, "keys"),
                              "--port", str(JPORT), "--bind", "127.0.0.1", "--status", "1"])


def start_uplink(site):
    other = "b" if site == "a" else "a"
    return start(f"uplink-{site}", [
        os.path.join(BIN, "qnnt-uplink"), "--junction", f"127.0.0.1:{JPORT}",
        "--key-id", f"site-{site}", "--key", KEYS[f"site-{site}"],
        "--export", f"site-{site}/*", "--import", f"site-{other}/*",
        "--lines", "site-a/log", "--share", "site-a/config", "--timeout", "2000",
    ], RA if site == "a" else RB)


def junction_stats():
    """The junction's last status line, as numbers: in, out, ..."""
    try:
        lines = [l for l in open(os.path.join(tmp, "junction.log")) if " uplink(s), " in l]
    except FileNotFoundError:
        return None
    if not lines:
        return None
    words = lines[-1].replace(",", "").split()
    return {"uplinks": int(words[1]), "in": int(words[5]), "out": int(words[7])}


class Reader:
    """Collects a subscriber's `seq N` lines as they come."""

    def __init__(self, proc):
        self.seqs = []
        self.lock = threading.Lock()
        threading.Thread(target=self.run, args=(proc,), daemon=True).start()

    def run(self, proc):
        for line in proc.stdout:
            if line.startswith("seq "):
                with self.lock:
                    self.seqs.append(int(line.split()[1]))

    def count(self):
        with self.lock:
            return len(self.seqs)

    def wait_more(self, than, timeout):
        end = time.time() + timeout
        while time.time() < end:
            if self.count() > than:
                return True
            time.sleep(0.1)
        return False


# ---------------------------------------------------------------- a raw client

class Raw:
    """The uplink protocol by hand, as any party could speak it."""

    def __init__(self, key_id, key_hex, node="ee" * 16):
        self.s = socket.create_connection(("127.0.0.1", JPORT), timeout=5)
        self.buf = b""
        hello = self.line()
        jn = bytes.fromhex(hello.split("nonce=")[1])
        key = bytes.fromhex(key_hex)
        un = os.urandom(16)
        mac = hmac.new(key, b"qnnt-jct-auth-v1" + jn + node.encode(), hashlib.sha256).hexdigest()
        self.send_line(f"jct-auth node={node} key={key_id} mac={mac} nonce={un.hex()} max_frame=65536")
        self.ok = self.line()
        want = hmac.new(key, b"qnnt-jct-ok-v1" + jn + un + node.encode(), hashlib.sha256).hexdigest()
        if self.ok is None or f"mac={want}" not in self.ok:
            raise ConnectionError("no valid jct-ok")

    def send(self, ftype, ch, payload):
        self.s.sendall(struct.pack(">IBI", len(payload) + 5, ftype, ch) + payload)

    def send_line(self, text):
        self.send(1, 0, text.encode())

    def frame(self):
        while True:
            if len(self.buf) >= 4:
                n = struct.unpack(">I", self.buf[:4])[0]
                if len(self.buf) >= 4 + n:
                    ftype, ch = struct.unpack(">BI", self.buf[4:9])
                    payload = self.buf[9:4 + n]
                    self.buf = self.buf[4 + n:]
                    return ftype, ch, payload
            try:
                chunk = self.s.recv(65536)
            except socket.timeout:
                return None
            if not chunk:
                return None
            self.buf += chunk

    def line(self):
        while True:
            f = self.frame()
            if f is None:
                return None
            if f[0] == 1:
                text = f[2].decode()
                if text == "ping":
                    self.send_line("pong")
                    continue
                return text

    def request(self, ch, target, payload, extra=""):
        """Lines and replies until `end`: ([(from, data)], end-line)."""
        self.send_line(f"req {ch} {target} timeout=3000{extra}")
        self.send(2, ch, payload)
        replies, who = [], None
        while True:
            f = self.frame()
            if f is None:
                return replies, None
            if f[0] == 1:
                text = f[2].decode()
                if text.startswith(f"from {ch} "):
                    who = text.split()[3]
                elif text.startswith(f"end {ch} "):
                    return replies, text
                elif text == "ping":
                    self.send_line("pong")
            elif f[1] == ch:
                replies.append((who, f[2].decode()))

    def close(self):
        self.s.close()


# ---------------------------------------------------------------- the run

def main():
    if not os.path.exists(os.path.join(BIN, "qnnt-junction")):
        print("build first: zig build")
        return 2
    with open(os.path.join(tmp, "keys"), "w") as f:
        f.write(KEYFILE)
    print(f"logs in {tmp}")

    start_junction()
    time.sleep(0.5)
    start_uplink("a")
    start_uplink("b")
    start("pub-a", [sys.executable, SITE, "publish", "site-a/counter"], RA)
    start("log-a", [sys.executable, SITE, "publish", "site-a/log", "--lines"], RA)
    start("serve-a", [sys.executable, SITE, "serve", "site-a/status"], RA)
    start("serve-b", [sys.executable, SITE, "serve", "site-b/status"], RB)
    start("config-a", [sys.executable, SITE, "serve", "site-a/config", "--slow", "600"], RA)
    time.sleep(4)

    print("\n--- interest")
    st = junction_stats()
    check("both uplinks joined the junction", st is not None and st["uplinks"] == 2, str(st))
    check("nothing goes up while nobody subscribes", st is not None and st["in"] == 0, str(st))

    print("\n--- pub/sub across the junction")
    sub_b = Reader(start("sub-b", [sys.executable, SITE, "subscribe", "site-a/counter"], RB, capture=True))
    log_b = Reader(start("log-b", [sys.executable, SITE, "subscribe", "site-a/log", "--lines"], RB, capture=True))
    check("a TOLD topic from A arrives at B", sub_b.wait_more(50, 15), f"{sub_b.count()} received")
    check("a text topic from A arrives at B", log_b.wait_more(50, 15), f"{log_b.count()} received")

    print("\n--- request/reply through the local API")
    for site, port, proc in (("B", RB, "site-a/status"), ("A", RA, "site-b/status")):
        out = subprocess.run([sys.executable, SITE, "request", proc, f"from {site}"], cwd=REPO,
                             env=env_for(port), capture_output=True, text=True, timeout=20).stdout.strip()
        check(f"{site} calls {proc} like a local procedure", out.startswith(f"reply {proc} #") and out.endswith(f"from {site}"), out)

    print("\n--- a raw client: gather, sharing, rules")
    dash = Raw("dash", KEYS["dash"])
    replies, end = dash.request(1, "*/status", b"roll call")
    who = sorted(r[1].split()[0] for r in replies)
    check("gather over */status reaches both sites and counts", who == ["site-a/status", "site-b/status"] and end == "end 1 2/2", f"{who} {end}")

    results = []
    def ask(i):
        c = Raw("dash", KEYS["dash"])
        results.append(c.request(1, "site-a/config", b"same question")[0])
        c.close()
    threads = [threading.Thread(target=ask, args=(i,)) for i in range(5)]
    for t in threads: t.start()
    for t in threads: t.join()
    texts = {r[0][1] if r else None for r in results}
    check("five identical requests in flight cost one call", len(results) == 5 and len(texts) == 1 and None not in texts, str(texts))
    replies, _ = dash.request(2, "site-a/config", b"same question")
    check("and the next one, after, is a call of its own", replies and replies[0][1].startswith("site-a/config #2"), str(replies))

    dash.send_line("pub 7 site-a/forged")
    check("a verb outside the key's rules is refused", dash.line() == "close 7 denied")
    dash.send_line("sub 8 *")
    matches = []
    dash.s.settimeout(0.5)
    end = time.time() + 2  # the matched topic keeps sending data, so stop by the clock
    while time.time() < end:
        f = dash.frame()
        if f is None: break
        if f[0] == 1 and f[2].startswith(b"match 8 "): matches.append(f[2].decode().split()[3])
    check("a glob is narrowed to what the rules allow", matches == ["site-a/counter"], str(matches))
    dash.close()
    try:
        Raw("dash", KEYS["site-a"])
        check("a wrong key gets no jct-ok", False)
    except (ConnectionError, OSError):
        check("a wrong key gets no jct-ok", True)

    print("\n--- restarts, each party in turn")
    for party in ("junction", "uplink-a", "uplink-b", "pub-a"):
        before = sub_b.count()
        stop(party)
        time.sleep(1)
        t0 = time.time()
        if party == "junction":
            start_junction()
        elif party.startswith("uplink"):
            start_uplink(party[-1])
        else:
            start("pub-a", [sys.executable, SITE, "publish", "site-a/counter"], RA)
        resumed = sub_b.wait_more(before + 20, 40)
        check(f"after {party} restarts, delivery resumes ({time.time() - t0:.1f} s)", resumed, f"{sub_b.count() - before} new")

    print("\n--- order")
    seqs = list(sub_b.seqs)
    drops = [i for i in range(1, len(seqs)) if seqs[i] <= seqs[i - 1]]
    # The publisher's restart starts its counter again: one step down, and only there.
    # What it published before the uplink noticed it (a directory scan a second) is not
    # seen, which is ordinary pub/sub: nobody was subscribed yet.
    check("no message twice, none out of order (one reset: the publisher's restart)",
          len(drops) == 1 and seqs[drops[0]] < 200, f"{len(seqs)} received, steps down at {[(seqs[i-1], seqs[i]) for i in drops][:5]}")
    lseqs = list(log_b.seqs)
    check("the text topic too, with no reset at all", all(b > a for a, b in zip(lseqs, lseqs[1:])),
          f"{len(lseqs)} received")

    for name in list(procs):
        stop(name)
    print(f"\n  {pass_count} passed, {fail_count} failed")
    return 0 if fail_count == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    finally:
        for name in list(procs):
            stop(name)
