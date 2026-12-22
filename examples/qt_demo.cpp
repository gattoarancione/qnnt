// Drives the proposed Qt interface in include/qnnt_qt.hpp end to end: configure, start,
// publish, receive through signals on the Qt thread, unpack a struct carrying QString and
// QList members, stop.
//
//   zig build qt-demo -Dqt=/path/to/Qt/6.10.3/macos
//
// Qt is not a dependency of qnnt, so this step only exists when -Dqt points at a kit. It
// was developed against Qt 6.10.3 on macOS.
#include "qnnt_qt.hpp"

#include <QCoreApplication>
#include <QTimer>
#include <QDebug>

struct Telemetry {
    QString name;
    QList<double> samples;
    QByteArray blob;
    int mode{};
    TOLD_DEFINE_MAP(name, samples, blob, mode)
};

// Large enough to move qt/ring to a shared-memory ring: an index, and that index's low byte
// repeated, so a frame lost, reordered or damaged on the ring shows.
struct RingFrame {
    quint64 index{};
    QByteArray body;
    TOLD_DEFINE_MAP(index, body)
};
constexpr int kRingFrames = 40;

// Transmitted to qt/rx; the index checks order.
struct Command {
    quint64 index{};
    QString text;
    TOLD_DEFINE_MAP(index, text)
};
constexpr int kCommands = 200;
constexpr int kRingBody = 64 * 1024;

class Probe : public QObject {
    Q_OBJECT
public:
    int text_seen = 0;
    int frames_seen = 0;
    bool struct_ok = false;
    int ring_seen = 0;
    int ring_bad = 0;
    int commands_seen = 0;
    int commands_bad = 0;
    int lease_expired = 0;
    int lease_lost = 0;

public Q_SLOTS:
    void onReceived(const QString& name, const QByteArray& frame) {
        if (name != QLatin1String("qt/rx")) return; // the exclusive holder's one message
        const Command c = qnnt::QnntNode::unpacked<Command>(frame);
        if (name != QLatin1String("qt/rx") || c.index != static_cast<quint64>(commands_seen)
            || c.text != QStringLiteral("move %1").arg(commands_seen)) {
            ++commands_bad;
        }
        ++commands_seen;
    }
    void onLeaseExpired(const QString& name, const QString&) {
        if (name == QLatin1String("qt/rx-exclusive")) ++lease_expired;
    }
    void onLeaseLost(const QString& name, const QString&) {
        if (name == QLatin1String("qt/rx-exclusive")) ++lease_lost;
    }
    void onMessage(const QString& topic, const QByteArray& data) {
        ++text_seen;
        if (text_seen == 1) qInfo() << "  text message on" << topic << ":" << data.trimmed();
    }
    void onFrame(const QString& topic, const QByteArray& frame) {
        if (topic == QLatin1String("qt/ring")) {
            const RingFrame r = qnnt::QnntNode::unpacked<RingFrame>(frame);
            if (r.index != static_cast<quint64>(ring_seen)
                || r.body != QByteArray(kRingBody, static_cast<char>(ring_seen & 0xFF))) {
                ++ring_bad;
            }
            ++ring_seen;
            return;
        }
        ++frames_seen;
        const Telemetry t = qnnt::QnntNode::unpacked<Telemetry>(frame);
        if (t.name == "probe" && t.samples.size() == 3 && t.samples[2] == 3.5
            && t.blob == QByteArray::fromRawData("\x00\xFF\x0A", 3) && t.mode == 2) {
            struct_ok = true;
        }
        if (frames_seen == 1) {
            qInfo() << "  frame on" << topic << ": name" << t.name
                    << "samples" << t.samples.size() << "mode" << t.mode;
        }
    }
    void onError(const QString& context, int status, const QString& name) {
        qWarning() << "  ERROR" << context << status << name;
    }
};

int main(int argc, char** argv) {
    QCoreApplication app(argc, argv);

    auto* node = qnnt::QnntNode::instance();
    Probe probe;
    QObject::connect(node, &qnnt::QnntNode::messageAvailable, &probe, &Probe::onMessage);
    QObject::connect(node, &qnnt::QnntNode::frameAvailable, &probe, &Probe::onFrame);
    QObject::connect(node, &qnnt::QnntNode::errorOccurred, &probe, &Probe::onError);
    QObject::connect(node, &qnnt::QnntNode::messageReceived, &probe, &Probe::onReceived);
    QObject::connect(node, &qnnt::QnntNode::leaseExpired, &probe, &Probe::onLeaseExpired);
    QObject::connect(node, &qnnt::QnntNode::leaseLost, &probe, &Probe::onLeaseLost);

    node->setRegistryPort(22450);
    // Small handler stacks, so the demo's registry connections are served on them.
    // Explicitly on (it is the default): same-host traffic over a Unix socket.
    if (!node->setLocalSockets(true)) {
        qCritical() << "setLocalSockets refused";
        return 1;
    }
    // Frames of 16 KiB and up move to a shared-memory ring between local nodes. Off unless
    // asked for, and fixed once the node starts.
    if (!node->setRingThreshold(16 * 1024)) {
        qCritical() << "setRingThreshold refused";
        return 1;
    }
    if (!node->setHandlerStackBytes(256 * 1024)) {
        qCritical() << "setHandlerStackBytes refused";
        return 1;
    }
    if (!node->start()) {
        qCritical() << "start failed";
        return 1;
    }
    qInfo() << "  started, node" << node->nodeId()
            << "registry" << node->registryPort()
            << "advertise" << node->advertiseAddress()
            << "federation" << node->federationEnabled();

    node->addPublisher("qt/text");
    node->addPublisher("qt/frames");
    node->addSubscriber("qt/text", qnnt::QnntNode::Delivery::Text);
    node->addSubscriber("qt/frames", qnnt::QnntNode::Delivery::Frames);
    node->addPublisher("qt/ring");
    node->addSubscriber("qt/ring", qnnt::QnntNode::Delivery::Frames);
    bool ring_moved = false;

    // Receive/transmit: a strict receiver with a small window, and an exclusive one.
    qnnt::ReceiverOptions rx;
    rx.credit = 4;
    node->addReceiver("qt/rx", rx);
    qnnt::ReceiverOptions ex;
    ex.exclusive = true;
    ex.leaseMs = 200;
    node->addReceiver("qt/rx-exclusive", ex);
    int transmitted = 0;
    int lease_seen = 0;

    Telemetry sample;
    sample.name = "probe";
    sample.samples = {1.0, 2.25, 3.5};
    sample.blob = QByteArray::fromRawData("\x00\xFF\x0A", 3);
    sample.mode = 2;

    // Give the subscriptions a moment to resolve through the registry, then publish.
    QTimer::singleShot(700, [&] {
        for (int i = 0; i < 5; ++i) {
            node->publish("qt/text", QByteArray("hello from Qt\n"));
            node->publishPacked("qt/frames", sample);
        }
        if (!node->waitForSubscriber("qt/ring", 3000)) return;
        for (int i = 0; i < kRingFrames; ++i) {
            RingFrame r;
            r.index = static_cast<quint64>(i);
            r.body = QByteArray(kRingBody, static_cast<char>(i & 0xFF));
            node->publishPacked("qt/ring", r);
        }
        const qnnt_ring_state ring = node->ringState("qt/ring");
        qInfo() << "  qt/ring:" << ring.readers << "reader(s) on a" << ring.capacity / 1024
                << "KiB ring," << ring.upgrades << "move(s)";
        ring_moved = ring.readers == 1 && ring.capacity == (4u << 20) && ring.upgrades == 1;

        // Blocking here is safe: the poller drains the queue on its own thread, so credit
        // comes back while this thread waits; the frames reach the slot afterwards.
        qnnt::QnntTransmitter tx("qt/rx");
        for (int i = 0; i < kCommands; ++i) {
            Command c;
            c.index = static_cast<quint64>(i);
            c.text = QStringLiteral("move %1").arg(i);
            if (tx.transmitPacked(c, 3000) == QNNT_TRANSMIT_OK) ++transmitted;
        }

        // An exclusive holder that sends once and then says nothing loses the input.
        auto* holder = new qnnt::QnntTransmitter("qt/rx-exclusive", {}, node);
        Command hello;
        if (holder->transmitPacked(hello, 3000) == QNNT_TRANSMIT_OK) lease_seen = holder->leaseMs();
    });

    QTimer::singleShot(2200, [&] {
        qInfo() << "  received" << probe.text_seen << "text and" << probe.frames_seen
                << "frames; dropped" << node->droppedCount();
        qInfo() << "  ring: received" << probe.ring_seen << "of" << kRingFrames << "frames,"
                << probe.ring_bad << "out of order or damaged";
        qInfo() << "  receiver: transmitted" << transmitted << "received" << probe.commands_seen
                << "of" << kCommands << "," << probe.commands_bad << "out of order or damaged";
        qInfo() << "  exclusive: lease" << lease_seen << "ms, expired" << probe.lease_expired
                << "lost" << probe.lease_lost;
        const bool ok = probe.text_seen >= 5 && probe.frames_seen >= 5 && probe.struct_ok
            && ring_moved && probe.ring_seen == kRingFrames && probe.ring_bad == 0
            && transmitted == kCommands && probe.commands_seen == kCommands
            && probe.commands_bad == 0 && lease_seen == 200 && probe.lease_expired >= 1
            && probe.lease_lost >= 1;
        qInfo() << (ok ? "  all Qt interface checks passed" : "  FAILED");
        node->stop();
        app.exit(ok ? 0 : 1);
    });

    return app.exec();
}

#include "qt_demo.moc"
