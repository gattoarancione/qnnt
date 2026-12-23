#!/usr/bin/env bash
# Firmware under QEMU in a container, on a bridged network (docker/qemu/).
#
#   zig build firmware -Dboard=mps2_an386 -Dapp=ping && docker/qemu.sh ping
#   docker/qemu.sh ping --board mps2-an500           # the Cortex-M7 image
#   docker/qemu.sh ping --netem "loss 5%" --pcap     # with faults, capture in zig-out/qemu
#
# The junction scenario's leaf takes fixed test keys (the junction's secret is 0x10
# repeated, the leaf's 0x4d; run.sh writes the matching key file):
#
#   zig build qemu-gateway && zig build firmware -Dboard=mps2_an386 -Dapp=leaf \
#     -Djunction=192.168.77.1:2224 \
#     -Djunction-key=781faab908430150daccdd6f9d6c5086e34f73a93ebbaa271765e5036edfc519 \
#     -Djunction-secret=4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d
#   docker/qemu.sh junction
#
# Needs colima prepared by docker/colima.sh (bridge and netem modules). The container
# needs NET_ADMIN and /dev/net/tun for the bridge and the TAP devices, nothing more.
set -euo pipefail
cd "$(dirname "$0")/.."

image=qnnt-qemu
docker build -q -t "$image" docker/qemu >/dev/null
exec docker run --rm --cap-add NET_ADMIN --device /dev/net/tun \
  -v "$PWD/zig-out:/work" "$image" "$@"
