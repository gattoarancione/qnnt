"""One application on a site, for examples/junction/check.py. The site is whatever
QNNT_REGISTRY_PORT says; the application knows nothing of the junction.

    site.py publish <topic> [--lines]            a counter at 100 Hz
    site.py subscribe <topic> [--lines]          prints `seq N` for each message, as it comes
    site.py serve <procedure> [--slow MS] [--tag T]
                                                 answers `[T]<procedure> #<calls> <request>`
    site.py request <procedure> <payload>        prints `reply ...` or `error ...`
"""
import sys, time
sys.path.insert(0, "python")
import qnnt


def main() -> int:
    role, name = sys.argv[1], sys.argv[2]
    lines = "--lines" in sys.argv
    with qnnt.Node() as node:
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
