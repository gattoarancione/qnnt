#!/usr/bin/env bash
# Flash a Teensy 4.1 that runs qnnt firmware, without pressing its button.
#
#   boards/teensy41/flash.sh zig-out/firmware/teensy41-leaf.hex
#
# qnnt's USB serial port reboots into the Teensy bootloader when the host sets it to
# 134 baud. teensy_loader_cli's own -s does that on Linux and Windows but not on macOS
# ("Soft reboot is not implemented for OSX"), so this sets the speed itself, then waits
# for the bootloader. With no qnnt firmware running, press the button instead.
set -euo pipefail
hex=${1:?usage: flash.sh firmware.hex}
port=$(ls /dev/cu.usbmodem* /dev/ttyACM* 2>/dev/null | head -1 || true)
if [ -n "$port" ]; then
  python3 - "$port" <<'PY'
import os, sys, termios, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
a = termios.tcgetattr(fd); a[4] = a[5] = termios.B134
termios.tcsetattr(fd, termios.TCSANOW, a)
time.sleep(0.3)
os.close(fd)
PY
else
  echo "no serial port: press the button on the Teensy"
fi
exec teensy_loader_cli --mcu=TEENSY41 -w -v "$hex"
