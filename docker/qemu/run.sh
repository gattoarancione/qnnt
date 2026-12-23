#!/usr/bin/env bash
# Inside the container: build the network, boot firmware under QEMU, run a scenario, and
# exit with its result. Started by docker/qemu.sh, which mounts zig-out at /work.
#
#   qnnt-qemu ping [--board mps2-an386] [--netem "loss 1%"] [--pcap] [--stack qnnet|lwip]
#
# The network: br0 at 192.168.77.1/24, one TAP device per firmware image attached to it.
# Firmware UART output is written to /work/qemu/uart-<name>.log and echoed with a prefix.
set -uo pipefail

scenario=${1:-ping}
shift || true
board=mps2-an386
stack=qnnet
netem=""
pcap=0
while [ $# -gt 0 ]; do
  case "$1" in
    --board) board=$2; shift 2 ;;
    --netem) netem=$2; shift 2 ;;
    --pcap) pcap=1; shift ;;
    --stack) stack=$2; shift 2 ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
done

out=/work/qemu
mkdir -p "$out"
pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT

fail() { echo "FAIL: $*"; exit 1; }

# -- the network ---------------------------------------------------------------------
[ -c /dev/net/tun ] || fail "no /dev/net/tun: run with --device /dev/net/tun"
ip link add br0 type bridge 2>/dev/null || fail "cannot create a bridge: run with --cap-add NET_ADMIN, and docker/colima.sh first"
ip addr add 192.168.77.1/24 dev br0
ip link set br0 up

# tap <name>: a TAP device on br0, with netem if asked for.
tap() {
  ip tuntap add dev "$1" mode tap || fail "cannot create $1"
  ip link set "$1" master br0
  ip link set "$1" up
  if [ -n "$netem" ]; then
    # Towards the firmware: netem on the TAP itself. From it: the TAP's ingress redirected
    # to an ifb device, and netem there, so both directions see the same faults.
    tc qdisc add dev "$1" root netem $netem || fail "netem unavailable: run docker/colima.sh"
    ip link add "ifb-$1" type ifb || fail "no ifb: run docker/colima.sh"
    ip link set "ifb-$1" up
    tc qdisc add dev "$1" handle ffff: ingress
    tc filter add dev "$1" parent ffff: matchall action mirred egress redirect dev "ifb-$1" || fail "no ingress redirect: run docker/colima.sh"
    tc qdisc add dev "ifb-$1" root netem $netem
  fi
}

if [ "$pcap" = 1 ]; then
  tcpdump -i br0 -U -w "$out/capture.pcap" >/dev/null 2>&1 &
  pids+=($!)
fi

# boot <name> <board> <firmware> <mac> <tap>
boot() {
  local name=$1 machine=$2 fw=$3 mac=$4 dev=$5
  [ -f "$fw" ] || fail "no firmware at $fw: zig build firmware first"
  tap "$dev"
  : > "$out/uart-$name.log"
  qemu-system-arm -M "$machine" -display none -monitor none -serial stdio \
    -kernel "$fw" \
    -netdev tap,id=n0,ifname="$dev",script=no,downscript=no \
    -net nic,netdev=n0,macaddr="$mac" \
    > "$out/uart-$name.log" 2>&1 &
  pids+=($!)
  # Echo the UART with a prefix as it arrives.
  tail -n +1 -f "$out/uart-$name.log" 2>/dev/null | awk -v p="[$name] " '{ print p $0; fflush() }' &
  pids+=($!)
}

# wait_for <name> <text> <seconds>
wait_for() {
  local i=0
  while [ $i -lt $(( $3 * 10 )) ]; do
    grep -q "$2" "$out/uart-$1.log" && return 0
    sleep 0.1
    i=$((i + 1))
  done
  fail "$1 never printed '$2' within $3 s"
}

# -- scenarios -----------------------------------------------------------------------
case "$scenario" in
  ping)
    # The toolchain proof: the image boots, brings up the LAN9118, announces itself with a
    # gratuitous ARP, and answers ARP and ICMP from the Linux side of the bridge.
    fw="/work/firmware/${board//-/_}-ping"
    boot A "$board" "$fw" 52:54:00:12:34:02 tap0
    wait_for A "qnnet up" 15
    ping -c 5 -W 2 192.168.77.2 || fail "no echo replies from 192.168.77.2"
    sleep 0.5
    ip neigh show 192.168.77.2 | grep -qi 52:54:00:12:34:02 || fail "ARP did not learn the firmware's MAC"
    echo "PASS: $board answers ARP and ping through qnnet"
    ;;
  leaf)
    # The node itself over qnnet: the firmware joins the bus through a real qnnt gateway on
    # this side of the bridge, publishes mcu/imu, receives host/cmd, and takes signed time.
    gw=/work/firmware/qnnt-gateway-check
    [ -x "$gw" ] || fail "no gateway at $gw: zig build qemu-gateway first"
    "$gw" 300 90 > "$out/gateway.log" 2>&1 &
    gw_pid=$!
    tail -n +1 -f "$out/gateway.log" 2>/dev/null | awk '{ print "[gw] " $0; fflush() }' &
    pids+=($!)
    # The leaf takes its address by DHCP; the reservation keeps it at .2.
    dnsmasq --interface=br0 --bind-interfaces --port=0 --no-daemon --log-dhcp \
      --dhcp-range=192.168.77.10,192.168.77.50,255.255.255.0,2m \
      --dhcp-host=52:54:00:12:34:02,192.168.77.2 \
      --dhcp-option=option:router,192.168.77.1 > "$out/dnsmasq.log" 2>&1 &
    pids+=($!)
    app=leaf
    [ "$stack" = lwip ] && app=leaf_lwip
    boot A "$board" "/work/firmware/${board//-/_}-$app" 52:54:00:12:34:02 tap0
    wait_for A "dhcp: bound 192.168.77.2" 20
    wait_for A "node started" 15
    wait_for A "time synced" 30
    grep -q "gateway proved true" "$out/uart-A.log" || fail "the gateway's time was not proven"
    wait "$gw_pid" || fail "the gateway did not receive 300 mcu/imu frames in order"
    wait_for A "host/cmd: 100 received, 0 gaps" 30
    echo "PASS: $board runs a qnnt leaf over $stack: 300 frames out and 100 in, in order, signed time"
    ;;
  junction)
    # Phase 4 of proposals/junction.md: the leaf joins a junction instead of a gateway, and
    # the checker reaches it only through the junction, as a node with QNNT_JUNCTION set.
    # Keys are fixed test secrets, matching the firmware's build options (the header of
    # docker/qemu.sh has the command): the junction's is 0x10 repeated, the leaf's 0x4d,
    # the checker's 0x4e.
    jct=/work/firmware/qnnt-junction
    gw=/work/firmware/qnnt-gateway-check
    [ -x "$jct" ] && [ -x "$gw" ] || fail "no junction or gateway: zig build qemu-gateway first"
    keys=$(mktemp -d)
    printf '%s\n' "$(printf '10%.0s' $(seq 32))" > "$keys/junction.id"
    printf '%s\n' "$(printf '4e%.0s' $(seq 32))" > "$keys/host.id"
    chmod 600 "$keys"/*.id
    cat > "$keys/keys" <<KEYS
mcu   f24a1450d7f84eb6112dfc800c8ee33dd74139f6b66ef2b5f03d2cd7de76f93b  mcu/*   host/*
host  1a61189b2818f9111a3280b9cee17fe2edc11271f54c1187e80ddefae590df7d  host/*  mcu/*
KEYS
    "$jct" --identity "$keys/junction.id" --keys "$keys/keys" --port 2224 --bind 0.0.0.0 --status 5 > "$out/junction.log" 2>&1 &
    pids+=($!)
    tail -n +1 -f "$out/junction.log" 2>/dev/null | awk '{ print "[jct] " $0; fflush() }' &
    pids+=($!)
    sleep 0.5
    # The checker: no federation peer, its own registry, the junction its only way out.
    QNNT_REGISTRY_PORT=2322 QNNT_JUNCTION=127.0.0.1:2224 \
      QNNT_JUNCTION_KEY=781faab908430150daccdd6f9d6c5086e34f73a93ebbaa271765e5036edfc519 \
      QNNT_JUNCTION_IDENTITY="$keys/host.id" "$gw" 300 90 > "$out/gateway.log" 2>&1 &
    gw_pid=$!
    tail -n +1 -f "$out/gateway.log" 2>/dev/null | awk '{ print "[host] " $0; fflush() }' &
    pids+=($!)
    dnsmasq --interface=br0 --bind-interfaces --port=0 --no-daemon --log-dhcp \
      --dhcp-range=192.168.77.10,192.168.77.50,255.255.255.0,2m \
      --dhcp-host=52:54:00:12:34:02,192.168.77.2 \
      --dhcp-option=option:router,192.168.77.1 > "$out/dnsmasq.log" 2>&1 &
    pids+=($!)
    boot A "$board" "/work/firmware/${board//-/_}-leaf-junction" 52:54:00:12:34:02 tap0
    wait_for A "dhcp: bound 192.168.77.2" 20
    wait_for A "junction 192.168.77.1:2224" 15
    wait_for A "event gateway_up" 30
    wait_for A "time synced" 30
    grep -q "gateway proved true" "$out/uart-A.log" || fail "the junction's key was not proven"
    wait "$gw_pid" || fail "the host did not receive 300 mcu/imu frames in order through the junction"
    wait_for A "host/cmd: 100 received, 0 gaps" 30
    grep -q "mcu: connected" "$out/junction.log" || fail "the junction did not log the leaf by its key's name"
    echo "PASS: $board joins a junction over $stack: Noise handshake, 300 frames out and 100 in, in order, time from the junction"
    ;;
  dhcp-renew)
    # The lease is two minutes, dnsmasq's shortest, so T1 comes at one minute: the firmware
    # must renew by unicast and be acknowledged again, keeping its address.
    dnsmasq --interface=br0 --bind-interfaces --port=0 --no-daemon --log-dhcp \
      --dhcp-range=192.168.77.10,192.168.77.50,255.255.255.0,2m \
      --dhcp-host=52:54:00:12:34:02,192.168.77.2,2m \
      --dhcp-option=option:router,192.168.77.1 > "$out/dnsmasq.log" 2>&1 &
    pids+=($!)
    boot A "$board" "/work/firmware/${board//-/_}-leaf" 52:54:00:12:34:02 tap0
    wait_for A "dhcp: bound 192.168.77.2" 20
    i=0
    while [ "$(grep -c 'DHCPACK(br0) 192.168.77.2' "$out/dnsmasq.log")" -lt 2 ]; do
      [ $i -lt 900 ] || fail "no renewal within 90 s"
      sleep 0.1; i=$((i + 1))
    done
    ping -c 2 -W 2 192.168.77.2 >/dev/null || fail "the address did not survive the renewal"
    echo "PASS: $board renewed its DHCP lease and kept 192.168.77.2"
    ;;
  *)
    fail "unknown scenario '$scenario'"
    ;;
esac
