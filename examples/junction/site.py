"""One application on a site, for examples/junction/check.py. The site is whatever
QNNT_REGISTRY_PORT says; the application knows nothing of the junction.

    site.py publish <topic> [--lines]            a counter at 100 Hz
    site.py subscribe <topic> [--lines]          prints `seq N` for each message, as it comes
    site.py serve <procedure> [--slow MS] [--tag T]
                                                 answers `[T]<procedure> #<calls> <request>`
    site.py request <procedure> <payload>        prints `reply ...` or `error ...`
    site.py receive <name> [--credit N] [--slow MS] [--mode exclusive] [--lease MS]
                    [--delivery keep_last] [--keep K] [--queue N]
                                                 prints `got <from> <seq>` for each message
    site.py transmit <name> [--priority P] [--count N] [--every MS] [--tag T] [--timeout S]
                                                 sends {"from": T, "seq": i}; prints `sent i`
                                                 or `error i <status>`, then `done <seconds>`
"""
import sys, time
sys.path.insert(0, "python")
import qnnt


def opt(flag, default):
    return type(default)(sys.argv[sys.argv.index(flag) + 1]) if flag in sys.argv else default


def main() -> int:
    role, name = sys.argv[1], sys.argv[2]
    lines = "--lines" in sys.argv
    # A queued receiver holds transmitters back only once the poll queue is full: small
    # with --queue, so a slow receiver's pace shows after a few messages, not thousands.
    with qnnt.Node(queue_capacity=opt("--queue", 4096)) as node:
        if role == "publish":
            node.publisher(name)
            print("ready", flush=True)
            seq = 0
            while True:
                seq += 1
                if lines:
                    node.publish(name, f"{seq}\n".encode())
                else:
                    node.publish_object(name, {"seq": seq})
                time.sleep(0.01)
        if role == "subscribe":
            node.subscribe(name, frames=not lines)
            print("ready", flush=True)
            while True:
                for m in node.poll(timeout=0.2):
                    seq = int(m.text()) if lines else m.value()["seq"]
                    print(f"seq {seq}", flush=True)
        if role == "serve":
            slow = 0.0
            if "--slow" in sys.argv:
                slow = float(sys.argv[sys.argv.index("--slow") + 1]) / 1000
            tag = sys.argv[sys.argv.index("--tag") + 1] if "--tag" in sys.argv else ""
            calls = [0]

            def handler(procedure, request):
                calls[0] += 1
                time.sleep(slow)
                return f"{tag}{procedure} #{calls[0]} {request.decode()}".encode()

            node.add_responder(name, handler)
            print("ready", flush=True)
            while True:
                time.sleep(1)
        if role == "receive":
            node.receiver(name, credit=opt("--credit", 32), mode=opt("--mode", "shared"),
                          lease=opt("--lease", 500) / 1000, delivery=opt("--delivery", "strict"),
                          keep=opt("--keep", 1))
            slow = opt("--slow", 0) / 1000
            print("ready", flush=True)
            while True:
                for m in node.poll(timeout=0.2, max_messages=1):
                    v = m.value()
                    print(f"got {v['from']} {v['seq']}", flush=True)
                    time.sleep(slow)
        if role == "transmit":
            count, every = opt("--count", 0), opt("--every", 0) / 1000
            tag, timeout = opt("--tag", "t"), opt("--timeout", 5.0)
            tx = node.transmitter(name, priority=opt("--priority", 0))
            print("ready", flush=True)
            t0 = time.time()
            seq = 0
            while count == 0 or seq < count:
                seq += 1
                try:
                    tx.transmit_object({"from": tag, "seq": seq}, timeout=timeout)
                    print(f"sent {seq}", flush=True)
                except qnnt.TransmitError as err:
                    print(f"error {seq} {err}", flush=True)
                time.sleep(every)
            print(f"done {time.time() - t0:.2f}", flush=True)
            time.sleep(1)  # let the last messages leave before the node goes
            tx.close()
            return 0
        if role == "request":
            try:
                reply = node.request(name, sys.argv[3].encode(), timeout=5.0)
                print("reply", reply.decode(), flush=True)
            except qnnt.Error as err:
                print("error", err, flush=True)
            return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
