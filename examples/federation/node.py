"""One node in a federation test: a site's registry holder, or an app on top of it.

Two roles, because federation only ever runs in one of them:

  --publish / plain   a SITE. Holds its own registry on its own port, carries the cluster
                      key, dials its peers. This is the process that federates.
  --subscribe         an APP on that site. No cluster key, federation port 0. It reaches
                      remote publishers through the directory its site's registry holder
                      federated, which is the realistic shape -- and it keeps a test honest,
                      since an app that federated on its own account could carry entries
                      between sites and manufacture the result.
  --receive           an APP running a receiver of that name, counting what each transmitter
                      sent and whether it came in order. `--exclusive` makes it one.
  --transmit          an APP transmitting `--count` messages to that receiver, wherever it
                      runs, with `--priority`. `--hold` keeps heartbeating afterwards.

Configuration is entirely through QNNT_* variables, so a topology is nothing but a set of
QNNT_PEERS lists. Several sites fit on one machine because the registry is host-local by
design: here "host" means "registry port".
"""
import sys, time
sys.path.insert(0, "python")
import qnnt


def arg(name, default):
    for i, a in enumerate(sys.argv):
        if a == name:
            return type(default)(sys.argv[i + 1])
    return default


def receive(node, name, seconds):
    exclusive = "--exclusive" in sys.argv
    node.receiver(name, credit=8, mode="exclusive" if exclusive else "shared", lease=0.5)
    print(f"ready {name}", flush=True)
    counts, last, disorder, events = {}, {}, 0, []
    end = time.time() + seconds
    while time.time() < end:
        for msg in node.poll(timeout=0.1):
            if msg.topic != name:
                continue
            v = msg.value()
            sender, i = v["from"], v["i"]
            counts[sender] = counts.get(sender, 0) + 1
            if i != last.get(sender, -1) + 1:
                disorder += 1
            last[sender] = i
        for e in node.poll_events():
            if e.topic == name:
                events.append(e.kind.name + (f"@{e.peer}@{time.time() % 100:.2f}" if "--trace" in sys.argv else ""))
    got = ",".join(f"{k}:{v}" for k, v in sorted(counts.items())) or "-"
    print(f"RESULT got={got} disorder={disorder} events={','.join(events) or '-'}", flush=True)


def transmit(node, name, seconds):
    me, count = arg("--from", "?"), arg("--count", 100)
    started = time.time()
    with node.transmitter(name, priority=arg("--priority", 0)) as tx:
        connected = tx.wait_connected(seconds)
        took = time.time() - started
        if connected:
            print(f"ready {name}", flush=True)
        sent, error = 0, "-"
        if connected:
            try:
                for i in range(count):
                    tx.transmit_object({"from": me, "i": i}, timeout=5.0)
                    sent += 1
            except qnnt.TransmitError as err:
                error = err.status.name
        events = []
        end = time.time() + (arg("--hold", 0.0) if connected else 0.0)
        while time.time() < end:
            tx.heartbeat()
            events += [e.kind.name for e in node.poll_events() if e.topic == name]
            time.sleep(0.1)
        events += [e.kind.name for e in node.poll_events() if e.topic == name]
        print(f"RESULT connected={int(connected)} after={took:.2f} sent={sent} error={error} "
              f"events={','.join(events) or '-'}", flush=True)


def main() -> int:
    topic = sys.argv[1]
    publishing = "--publish" in sys.argv
    subscribing = "--subscribe" in sys.argv
    seconds = arg("--seconds", 0.0)

    with qnnt.Node() as node:
        if "--receive" in sys.argv:
            receive(node, topic, seconds)
            return 0
        if "--transmit" in sys.argv:
            transmit(node, topic, seconds)
            return 0
        if subscribing:
            node.subscribe(topic, frames=True)
            received, last_seq = 0, 0
            end = time.time() + seconds
            while time.time() < end:
                for msg in node.poll(timeout=0.25):
                    received += 1
                    try:
                        last_seq = msg.value().get("seq", 0)
                    except Exception:
                        pass
            print(f"RESULT received={received} last_seq={last_seq}", flush=True)
            return 0

        node.publisher(topic)
        print(f"ready {topic}", flush=True)
        seq = 0
        while True:
            if publishing:
                seq += 1
                node.publish_object(topic, {"seq": seq, "from": topic})
                time.sleep(0.1)
            else:
                time.sleep(1)


if __name__ == "__main__":
    sys.exit(main())
