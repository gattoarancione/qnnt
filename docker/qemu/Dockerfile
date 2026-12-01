# Firmware under QEMU, on a real network: Cortex-M images on TAP devices bridged to Linux
# networking inside the container. See docker/qemu.sh and proposals/mcu-main-loop.md,
# "Running QEMU in colima".
FROM alpine:3.22
RUN apk add --no-cache qemu-system-arm iproute2 iproute2-tc dnsmasq tcpdump bash
COPY run.sh /usr/local/bin/qnnt-qemu
ENTRYPOINT ["qnnt-qemu"]
