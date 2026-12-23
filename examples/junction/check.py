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
  * the rules: an unknown key gets nothing, a denied verb is refused, a glob is narrowed;
  * a lone node (phase 3): site C has no uplink, only QNNT_JUNCTION in its applications'
    environment, and through it subscribes to A, calls B, publishes to B with qnnt-cat,
    lets a local procedure win over a remote one of the same name until it goes, and
    shows all of it in `qnnt-ls --routes`;
  * encryption (phase 2): through a recording proxy in front of site B's uplink, no topic
    name, payload or protocol word is visible on the wire; an uplink pinned to another
    junction key refuses to go on; a phase-1 client gets nothing; a bit flipped in
    transit drops the link, which comes back by itself;
  * restarts of every party in turn -- junction, uplink A, uplink B, the publisher -- each
    followed by delivery resuming, and across all of it no message twice or out of order.
"""
import glob, os, socket, struct, subprocess, sys, tempfile, threading, time

sys.dont_write_bytecode = True  # no __pycache__ in the repository
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import noise

REPO = os.getcwd()
BIN = os.path.join(REPO, "zig-out/bin")
SITE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "site.py")
JPORT, PPORT, RA, RB, RC = 23624, 23625, 23610, 23620, 23630
PROLOGUE = b"qnnt-jct-2"

# Made fresh each run: identity files by the tools' own `keygen`, and the raw clients'
# secrets here. PUB holds the public halves.
PUB = {}
DASH_SECRET = os.urandom(32)
STRANGER_SECRET = os.urandom(32)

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


def junction_env(registry_port):
    """A lone node's environment: its applications use the junction themselves."""
    env = env_for(registry_port)
    env["QNNT_JUNCTION"] = f"127.0.0.1:{JPORT}"
    env["QNNT_JUNCTION_KEY"] = PUB["junction"]
    env["QNNT_JUNCTION_IDENTITY"] = os.path.join(tmp, "site-c.id")
    return env


def start(name, args, registry_port=None, capture=False, env=None, stdin=None):
    log = open(os.path.join(tmp, f"{name}.log"), "a")
    if env is None:
        env = env_for(registry_port) if registry_port else dict(os.environ)
    p = subprocess.Popen(args, cwd=REPO, env=env, stdout=subprocess.PIPE if capture else log,
                         stderr=log, text=True, stdin=stdin)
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


def keygen(tool, name):
    out = subprocess.run([os.path.join(BIN, tool), "keygen", os.path.join(tmp, f"{name}.id")],
                         capture_output=True, text=True, check=True).stdout.strip()
    PUB[name] = out
    return out


def start_junction():
    return start("junction", [os.path.join(BIN, "qnnt-junction"), "--keys", os.path.join(tmp, "keys"),
                              "--identity", os.path.join(tmp, "junction.id"),
                              "--port", str(JPORT), "--bind", "127.0.0.1", "--status", "1"])


def start_uplink(site, junction_key=None, name=None):
    other = "b" if site == "a" else "a"
    # Site B goes through the recording proxy; site A straight to the junction.
    port = PPORT if site == "b" else JPORT
    return start(name or f"uplink-{site}", [
        os.path.join(BIN, "qnnt-uplink"), "--junction", f"127.0.0.1:{port}",
        "--junction-key", junction_key or PUB["junction"], "--identity", os.path.join(tmp, f"site-{site}.id"),
        "--export", f"site-{site}/*", "--import", f"site-{other}/*", "--import", "site-c/*",
        "--lines", "site-a/log", "--share", "site-a/config", "--timeout", "2000",
    ], RA if site == "a" else RB)


class Proxy:
    """A TCP relay in front of the junction that keeps what crosses it (both ways, up to
    4 MB) and can flip one bit in the next record the junction sends."""

    def __init__(self):
        self.captured = bytearray()
        self.lock = threading.Lock()
        self.corrupt_next = False
        self.ls = socket.socket()
        self.ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.ls.bind(("127.0.0.1", PPORT))
        self.ls.listen(8)
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            down, _ = self.ls.accept()
            try:
                up = socket.create_connection(("127.0.0.1", JPORT))
            except OSError:
                down.close()
                continue
            threading.Thread(target=self.pump, args=(down, up, False), daemon=True).start()
            threading.Thread(target=self.pump, args=(up, down, True), daemon=True).start()

    def pump(self, src, dst, from_junction):
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                with self.lock:
                    if len(self.captured) < 4 << 20:
                        self.captured += data
                    if from_junction and self.corrupt_next and len(data) > 40:
                        self.corrupt_next = False
                        data = bytearray(data)
                        data[30] ^= 0x01
                        data = bytes(data)
                dst.sendall(data)
        except OSError:
            pass
        for sock in (src, dst):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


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
    """The uplink protocol by hand, as any party could speak it: Noise_XX (noise.py),
    then frames inside encrypted records."""

    def __init__(self, secret, node="ee" * 16, junction_key=None):
        self.s = socket.create_connection(("127.0.0.1", JPORT), timeout=5)
        self.raw = b""
        self.buf = b""
        hs = noise.Initiator(PROLOGUE, secret, os.urandom(32))
        self.send_record(hs.write1())
        m2 = self.record()
        if m2 is None:
            raise ConnectionError("no answer to the first handshake message")
        hs.read2(m2)
        if hs.rs != bytes.fromhex(junction_key or PUB["junction"]):
            raise ConnectionError("the junction proved another key")
        self.send_record(hs.write3(f"jct-auth node={node} max_frame=65536".encode()))
        self.tx, self.rx = hs.send, hs.recv
        self.ok = self.line()
        if self.ok is None or not self.ok.startswith("jct-ok "):
            raise ConnectionError("no jct-ok")

    def send_record(self, body):
        self.s.sendall(struct.pack(">H", len(body)) + body)

    def record(self):
        while True:
            if len(self.raw) >= 2:
                n = struct.unpack(">H", self.raw[:2])[0]
                if len(self.raw) >= 2 + n:
                    body, self.raw = self.raw[2:2 + n], self.raw[2 + n:]
                    return body
            try:
                chunk = self.s.recv(65536)
            except (socket.timeout, OSError):
                return None
            if not chunk:
                return None
            self.raw += chunk

    def send(self, ftype, ch, payload):
        stream = struct.pack(">IBI", len(payload) + 5, ftype, ch) + payload
        for i in range(0, len(stream), 65519):
            self.send_record(self.tx.encrypt(b"", stream[i:i + 65519]))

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
            body = self.record()
            if body is None:
                return None
            self.buf += self.rx.decrypt(b"", body)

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


# ---------------------------------------------------------------- a lone node

class Lines:
    """Collects a process's stdout lines as they come."""

    def __init__(self, proc):
        self.lines = []
        self.lock = threading.Lock()
        threading.Thread(target=self.run, args=(proc,), daemon=True).start()

    def run(self, proc):
        for line in proc.stdout:
            with self.lock:
                self.lines.append(line.rstrip("\n"))

    def wait_for(self, pred, timeout):
        end = time.time() + timeout
        while time.time() < end:
            with self.lock:
                if any(pred(l) for l in self.lines):
                    return True
            time.sleep(0.1)
        return False


def ls_routes(env):
    out = subprocess.run([os.path.join(BIN, "qnnt-ls"), "--routes"], cwd=REPO, env=env,
                         capture_output=True, text=True, timeout=20).stdout
    return dict((l.split(None, 1) + [""])[:2] for l in out.splitlines() if l and not l.startswith("#"))


def lone_node():
    print("\n--- a lone node: QNNT_JUNCTION and nothing else")
    env_c = junction_env(RC)
    # A plain local application first, serving a name the junction also offers (B's): the
    # directory comes first, so C's requests stay local while it runs.
    start("local-c", [sys.executable, SITE, "serve", "site-b/status", "--tag", "local:"], RC)
    time.sleep(1)

    sub_c = Reader(start("sub-c", [sys.executable, SITE, "subscribe", "site-a/counter"], capture=True, env=env_c))
    check("a node at C subscribes to A's topic as if it were local", sub_c.wait_more(30, 15), f"{sub_c.count()} received")

    def request_c(payload):
        t0 = time.time()
        out = subprocess.run([sys.executable, SITE, "request", "site-b/status", payload], cwd=REPO,
                             env=env_c, capture_output=True, text=True, timeout=20).stdout.strip()
        return out, time.time() - t0

    out, _ = request_c("from C")
    check("a local procedure wins over the junction's of the same name", out.startswith("reply local:site-b/status #"), out)
    stop("local-c")
    # Killed, so it never unregistered: the name stays in the directory until the registry
    # finds it stale (6 s), and the relay takes it within a second of that.
    t0 = time.time()
    while time.time() - t0 < 15:
        out, took = request_c("from C")
        if out.startswith("reply site-b/status #"):
            break
        time.sleep(0.5)
    check(f"once it goes, the same call reaches B through the junction ({time.time() - t0:.1f} s after; "
          f"{took:.1f} s for the call, from a fresh process)",
          out.startswith("reply site-b/status #") and out.endswith("from C"), out)

    # qnnt-cat both ways: published at C, read at B (whose uplink imports site-c/*), and
    # read at C from A.
    cat_b = Lines(start("cat-b", [os.path.join(BIN, "qnnt-cat"), "--text", "site-c/notes"], RB, capture=True))
    pub_c = start("cat-pub-c", [os.path.join(BIN, "qnnt-cat"), "--text", "--publish", "site-c/notes"],
                  env=env_c, stdin=subprocess.PIPE)
    got = False
    end = time.time() + 20
    while time.time() < end and not got:
        try:
            pub_c.stdin.write("hello from C\n")
            pub_c.stdin.flush()
        except OSError:
            break
        got = cat_b.wait_for(lambda l: "hello from C" in l, 0.5)
    check("qnnt-cat --publish at C reaches qnnt-cat at B", got, str(cat_b.lines[-3:]))
    cat_c = Lines(start("cat-c", [os.path.join(BIN, "qnnt-cat"), "--text", "site-a/log"], capture=True, env=env_c))
    check("qnnt-cat at C reads A's text topic", cat_c.wait_for(lambda l: l.split()[-1:] and l.split()[-1].isdigit(), 15),
          str(cat_c.lines[-3:]))

    routes_c = ls_routes(env_c)
    want_c = {"site-a/counter": "junction-in", "site-b/status": "junction-in", "site-c/notes": "junction-out"}
    check("qnnt-ls --routes at C: what comes in and what goes out, and through which junction",
          all(routes_c.get(k, "").startswith(v + f" 127.0.0.1:{JPORT}") for k, v in want_c.items()), str(routes_c))
    routes_a = ls_routes(env_for(RA))
    check("and at A, behind a site uplink: its own topics out, B's procedure in",
          routes_a.get("site-a/counter", "").startswith("junction-out") and routes_a.get("site-b/status", "").startswith("junction-in")
          and routes_a.get("site-a/log", "").startswith("junction-out"), str(routes_a))
    # A name nobody routes: an application on A's own host that its uplink does not export.
    start("plain-a", [sys.executable, SITE, "publish", "plain/a"], RA)
    time.sleep(1.5)
    check("a name no junction carries is plain local", ls_routes(env_for(RA)).get("plain/a") == "local",
          str(ls_routes(env_for(RA)).get("plain/a")))
    stop("plain-a")

    # Without --junction, qnnt-ls on an empty lone node joins nothing; with it, it lists
    # what the junction offers.
    for name in ("sub-c", "cat-pub-c", "cat-c"):
        stop(name)
    time.sleep(6)  # route notes expire, the registry holder goes with the last process
    bare = subprocess.run([os.path.join(BIN, "qnnt-ls")], cwd=REPO, env=env_c, capture_output=True, text=True, timeout=20).stdout
    joined = subprocess.run([os.path.join(BIN, "qnnt-ls"), "--junction"], cwd=REPO, env=env_c, capture_output=True, text=True, timeout=20).stdout
    check("qnnt-ls alone at C joins no junction", "site-a/counter" not in bare, bare)
    check("qnnt-ls --junction at C lists what the junction offers", "site-a/counter" in joined and "site-b/status" in joined, joined)
    # Nothing at C relays B's procedure now, so this one call needs its own uplink to have
    # heard from the junction first: request waits for that rather than failing at once.
    out, took = request_c("alone")
    check(f"a process alone at C calls B straight away: request waits for its uplink's first sync ({took:.1f} s)",
          out.startswith("reply site-b/status #") and out.endswith("alone"), out)


# ---------------------------------------------------------------- the run

def main():
    if not os.path.exists(os.path.join(BIN, "qnnt-junction")):
        print("build first: zig build")
        return 2
    print(f"logs in {tmp}")
    noise.check_vector()
    keygen("qnnt-junction", "junction")
    keygen("qnnt-uplink", "site-a")
    keygen("qnnt-uplink", "site-b")
    keygen("qnnt-uplink", "site-c")
    with open(os.path.join(tmp, "keys"), "w") as f:
        f.write(f"""# name   public key                                                        publish   subscribe       serve     request
site-a   {PUB['site-a']}  site-a/*  *               site-a/*  *
site-b   {PUB['site-b']}  site-b/*  *               site-b/*  *
site-c   {PUB['site-c']}  site-c/*  *               site-c/*  *
dash     {noise.public_of(DASH_SECRET).hex()}  -         site-a/counter  -         */status,site-a/config
""")
    proxy = Proxy()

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
    dash = Raw(DASH_SECRET)
    replies, end = dash.request(1, "*/status", b"roll call")
    who = sorted(r[1].split()[0] for r in replies)
    check("gather over */status reaches both sites and counts", who == ["site-a/status", "site-b/status"] and end == "end 1 2/2", f"{who} {end}")

    results = []
    def ask(i):
        c = Raw(DASH_SECRET)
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
    t0 = time.time()
    try:
        Raw(STRANGER_SECRET)
        check("a key not in the key file gets no jct-ok", False)
    except (ConnectionError, OSError):
        check(f"a key not in the key file gets no jct-ok, only a close ({time.time() - t0:.1f} s)", True)

    lone_node()

    print("\n--- encryption")
    with proxy.lock:
        wire = bytes(proxy.captured)
    visible = [w for w in (b"site-a/counter", b"site-a/log", b"site-b/status", b"jct-", b"match ", b"want", b"seq", b"from B")
               if w in wire]
    check(f"site B's link, {len(wire) // 1024} KiB of it recorded, shows no topic, payload or protocol word",
          len(wire) > 10_000 and not visible, f"{len(wire)} bytes, visible: {visible}")

    wrong = noise.public_of(os.urandom(32)).hex()
    start_uplink("a", junction_key=wrong, name="uplink-impostor")
    time.sleep(2)
    stop("uplink-impostor")
    log = open(os.path.join(tmp, "uplink-impostor.log")).read()
    check("an uplink pinned to another junction key refuses to go on", "not trusting it" in log and "joined" not in log,
          log[-300:])

    old = socket.create_connection(("127.0.0.1", JPORT), timeout=3)
    old.sendall(struct.pack(">IBI", 5 + 9, 1, 0) + b"jct-auth ")
    try:
        got = old.recv(100)
    except socket.timeout:
        got = b"(timeout)"
    old.close()
    check("a phase-1 client is answered with nothing", got in (b"", b"(timeout)"), repr(got))

    before = sub_b.count()
    with proxy.lock:
        proxy.corrupt_next = True
    time.sleep(3)
    log = open(os.path.join(tmp, "uplink-b.log")).read()
    check("one bit flipped in transit drops site B's link", "failed to authenticate" in log, log[-300:])
    check("and it comes back by itself, delivery resuming", sub_b.wait_more(before + 20, 20), f"{sub_b.count() - before} new")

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
