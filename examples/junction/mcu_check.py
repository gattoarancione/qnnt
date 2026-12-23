#!/usr/bin/env python3
"""A microcontroller node alone behind a junction, updated through it (proposals/junction.md,
phase 4).

    zig build && zig build mcu-tools && python3 examples/junction/mcu_check.py

`qnnt-update-node` is the Teensy's live-update firmware on this machine: the real
microcontroller core (lib/mcu), a flash file for a flash chip. Here it joins a junction
instead of a gateway, so the junction is its only way onto the bus. `qnnt-flash` runs as a
node with QNNT_JUNCTION set, on a registry port of its own with federation off, and
updates it from v1 to v2 through the junction; the board reboots into v2 on trial and
confirms itself once healthy -- joined, the junction's key proven, its clock set from the
junction's. Then an image the board's key did not sign is refused, through the same path.
"""
import os, subprocess, sys, tempfile, time

REPO = os.getcwd()
BIN = os.path.join(REPO, "zig-out/bin")
JPORT, RPORT = 23724, 23710

passed = failed = 0
procs = []
tmp = tempfile.mkdtemp(prefix="qnnt-mcu-junction-")


def check(what, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print(f"  ok    {what}")
    else:
        failed += 1
        print(f"  FAIL  {what}  {detail}")


def run(*args, **kw):
    return subprocess.run([os.path.join(BIN, args[0]), *args[1:]], capture_output=True, text=True, **kw)


def keygen(tool, name):
    return run(tool, "keygen", os.path.join(tmp, f"{name}.id"), check=True).stdout.strip()


def start(name, args, env=None):
    log = open(os.path.join(tmp, f"{name}.log"), "w")
    p = subprocess.Popen([os.path.join(BIN, args[0]), *args[1:]], cwd=REPO, env=env, stdout=log, stderr=log)
    procs.append(p)
    return p


def log_of(name):
    try:
        return open(os.path.join(tmp, f"{name}.log")).read()
    except FileNotFoundError:
        return ""


def wait_log(name, text, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if text in log_of(name):
            return True
        time.sleep(0.1)
    return False


def flash(image, junction_key):
    env = dict(os.environ)
    env.update({
        "QNNT_REGISTRY_PORT": str(RPORT), "QNNT_FEDERATION_PORT": "0",
        "QNNT_JUNCTION": f"127.0.0.1:{JPORT}", "QNNT_JUNCTION_KEY": junction_key,
        "QNNT_JUNCTION_IDENTITY": os.path.join(tmp, "bench.id"),
    })
    env.pop("QNNT_CLUSTER_KEY", None)
    env.pop("QNNT_PEERS", None)
    t0 = time.time()
    r = subprocess.run([os.path.join(BIN, "qnnt-flash"), "dev", image, "--timeout", "60"], cwd=REPO, env=env,
                       capture_output=True, text=True, timeout=90)
    return r, time.time() - t0


def main():
    for tool in ("qnnt-junction", "qnnt-flash", "qnnt-image", "qnnt-update-node"):
        if not os.path.exists(os.path.join(BIN, tool)):
            print("build first: zig build && zig build mcu-tools")
            return 2
    print(f"logs in {tmp}")

    jkey = keygen("qnnt-junction", "junction")
    dev = keygen("qnnt-uplink", "dev")      # the board's identity
    bench = keygen("qnnt-uplink", "bench")  # the workstation that updates it
    with open(os.path.join(tmp, "keys"), "w") as f:
        f.write(f"""# name  public key  publish  subscribe  serve  request
dev    {dev}    dev/update/state  dev/update        -  -
bench  {bench}  dev/update        dev/update/state  -  -
""")

    sign_pub = run("qnnt-image", "keygen", os.path.join(tmp, "sign.key"), check=True).stdout.strip().split()[-1]
    other_pub = run("qnnt-image", "keygen", os.path.join(tmp, "other.key"), check=True).stdout.strip().split()[-1]
    del other_pub
    for v in (1, 2):
        code = os.path.join(tmp, f"code{v}.bin")
        with open(code, "wb") as f:
            f.write(os.urandom(48 * 1024))
        run("qnnt-image", "make", "--board", "teensy41", "--version", str(v), "--key", os.path.join(tmp, "sign.key"),
            "--code", code, "-o", os.path.join(tmp, f"v{v}.slot"), check=True)
    run("qnnt-image", "make", "--board", "teensy41", "--version", "3", "--key", os.path.join(tmp, "other.key"),
        "--code", os.path.join(tmp, "code2.bin"), "-o", os.path.join(tmp, "forged.slot"), check=True)

    start("junction", ["qnnt-junction", "--identity", os.path.join(tmp, "junction.id"), "--keys", os.path.join(tmp, "keys"),
                       "--port", str(JPORT), "--bind", "127.0.0.1", "--status", "5"])
    time.sleep(0.5)
    start("board", ["qnnt-update-node", os.path.join(tmp, "flash.bin"), sign_pub, "unused-cluster-key",
                    "--factory", os.path.join(tmp, "v1.slot"),
                    "--junction", f"127.0.0.1:{JPORT}", "--junction-key", jkey, "--identity", os.path.join(tmp, "dev.id")])

    print("\n--- the board joins the junction")
    check("the board boots v1 and the junction knows it by its key", wait_log("board", "boot 1: v1", 10)
          and wait_log("junction", "dev: connected", 10), log_of("junction")[-300:])
    check("its frame limit is its own: the protocol's floor or more, not a host's megabyte",
          "max_frame 2048" in log_of("junction"), log_of("junction")[-300:])

    print("\n--- a live update through the junction")
    r, took = flash(os.path.join(tmp, "v2.slot"), jkey)
    check(f"qnnt-flash, reaching the board only through the junction, completes ({took:.1f} s)", r.returncode == 0,
          (r.stdout + r.stderr)[-600:])
    check("the board rebooted into v2 on trial", wait_log("board", "boot 2: v2 from slot B (on trial)", 10), log_of("board")[-400:])
    check("and confirmed itself once healthy: joined, the junction proven, its clock set",
          wait_log("board", "v2 healthy, confirmed", 30), log_of("board")[-400:])

    print("\n--- an image the board's key did not sign")
    r, _ = flash(os.path.join(tmp, "forged.slot"), jkey)
    out = r.stdout + r.stderr
    check("is refused by the board, and the refusal comes back through the junction",
          r.returncode != 0 and "refused the image" in out, out[-400:])
    check("and the board stays on v2", "boot 3" not in log_of("board"), log_of("board")[-300:])

    print(f"\n  {passed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    finally:
        for p in procs:
            p.terminate()
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()
