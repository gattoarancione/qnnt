# Teensy 4.1 board support

Zig board support for PJRC's Teensy 4.1 (NXP i.MX RT1062, Cortex-M7 at 600 MHz), booting
straight from the ROM: no Teensyduino core, no Arduino. The interface is the one
`boards/mps2_an386` provides, so `ping`, `leaf` and every other firmware app builds for
it unchanged.

**Status, Dec 2, 2026: running on a Teensy 4.1.** Every bring-up step below passed on
the board, the qnnt node included:

| Step | Result on the board |
| --- | --- |
| `blink` | boots from our image; the clock tree and GPT1 are right: over 9.5 s of host time the board's clock advanced 9.500 s, lines 498-501 ms apart |
| USB serial | enumerates as "qnnt Teensy 4.1"; echo both ways; the 134-baud reboot into the bootloader works, so flashing needs no button (`flash.sh`) |
| `usb_hello` | fused MAC `04:e9:e5:…` (PJRC's prefix); TRNG gives a fresh value every boot; PHY found, link up |
| `net_hello` | no DHCP on the bench network, so the static fallback; 70 pings, no loss: 0.46-1.1 ms, 0.88-1.28 ms at 1400 bytes |
| `leaf` | against `qnnt-gateway-check` on a Mac: time synced, bound ±327 µs, gateway proved; 301 `mcu/imu` frames out and 150 `host/cmd` in, all in order |

The leaf firmware is 34.1 KiB of code in ITCM, 2.2 KiB of data and 73.7 KiB of `.bss` in
DTCM.

Values came from PJRC's Teensy core (`teensy4/bootdata.c`, `startup.c`, `clockspeed.c`,
`usb.c`, `eeprom.c`, `imxrt.h`) and, for the Ethernet wiring and the TRNG, the board facts
QNEthernet relies on (QNEthernet is AGPL; none of its code is used).

### What the board found

Two bugs no static check could have shown:

- **The PHY latched the wrong straps.** The DP83825I reads its address and mode from its RX
  pins as it leaves reset. The first driver muxed those pins to RMII, with pull-ups on all
  of them, before resetting the PHY, which then answered at another address: `NoPhy`. The
  straps are now held (RXD0, CRS_DV and RX_ER low, RXD1 high) through power-up and reset,
  and the RMII function goes on afterwards. MDC is also push-pull now, not open drain.
- **The TRNG repeated itself.** The same 64 bits on every boot: ENT_VAL was still set from
  before, so the first read returned stale entropy. Reading ENT15 once first clears it and
  starts a fresh generation, which is what the driver now waits for.

## Files

| File | What |
| --- | --- |
| `link.ld` | flash layout the ROM and the Teensy bootloader expect; ITCM/DTCM split |
| `board.zig` | boot headers, reset path, MPU and caches, 600 MHz clock, GPT1 microsecond clock, LED, TRNG, fused MAC, panic |
| `usb.zig` | USB serial (CDC-ACM), polled; 134 baud reboots into the bootloader |
| `enet.zig` | the on-chip Ethernet MAC with the DP83825I PHY over RMII |
| `regs.zig` | register addresses, each named as in `imxrt.h` |

## Building and flashing

```sh
brew install teensy_loader_cli
zig build firmware -Dboard=teensy41 -Dapp=blink          # zig-out/firmware/teensy41-blink.hex
teensy_loader_cli --mcu=TEENSY41 -w -v zig-out/firmware/teensy41-blink.hex
```

Press the button on the board when the loader waits. Once qnnt firmware runs, `flash.sh`
reboots it into the bootloader by setting its serial port to 134 baud, so no button is
needed: `boards/teensy41/flash.sh zig-out/firmware/teensy41-leaf.hex`. (teensy_loader_cli's
own `-s` does the same on Linux, but says "Soft reboot is not implemented for OSX".)

For a bench network without DHCP, build with a gateway and a static fallback:
`zig build firmware -Dboard=teensy41 -Dapp=leaf -Dgateway=192.168.2.22 -Dstatic-ip=192.168.2.77`,
and run `zig build mcu-gateway && zig-out/bin/qnnt-gateway-check` on that gateway.

## Bring-up, in order

Each step proves one layer; do not go on until it passes.

1. **`blink`** -- the LED (pin 13) toggles every 500 ms.
   - Steady 1 Hz: the boot header was accepted, FlexRAM, MPU, caches and the 600 MHz clock
     came up, and GPT1 counts microseconds at the right rate. Time 20 toggles with a watch.
   - Nothing at all: the ROM refused the image or the reset path faulted before the LED.
     Check the boot data and FlexSPI block first (they decide whether the ROM runs us at
     all), then `start2`'s first lines.
   - A fast flicker: the fault handler. The image boots; something after it faults.
   - Twice too fast or slow: the GPT prescaler or the peripheral clock selection.
2. **`usb_hello`** -- the board enumerates as "qnnt Teensy 4.1" (`/dev/cu.usbmodem*`).
   Open it at any speed: it prints the fused MAC, a TRNG sample and whether the PHY was
   found, then echoes what you type. Then try `teensy_loader_cli -s`.
   - Not enumerating: `usb.zig`'s `init` and `setup` (`system_profiler SPUSBDataType` shows
     whether it attaches at all).
3. **`net_hello`** (or `ping`, fixed at 192.168.77.2), with the Ethernet kit on -- DHCP,
   or after eight seconds 192.168.2.77; it reports which over USB and answers pings.
   - `usb_hello` reports `NoPhy`: the PHY power/reset sequence or MDIO (`enet.zig`).
   - PHY found but no replies: the RMII clock (PLL6 and GPR1) or the descriptor rings.
4. **`leaf`** -- the node itself, by DHCP, against a qnnt gateway at 192.168.77.1 with the
   key `qemu-federation-key`: the same checks `docker/qemu.sh leaf` makes in QEMU.
   `qnnt-gateway-check` from `zig build qemu-gateway` is that gateway.

## Not yet

- **IEEE 1588 hardware timestamps.** They need the enhanced buffer descriptors, whose
  layout is to be verified on the board; the legacy descriptors are used until then.
- **Sleeping.** `idle()` services USB and returns; nothing sleeps until USB and Ethernet
  have interrupts to wake the core.
- **Benchmarks** (`qnnt-perf`, round trips, CPU from the cycle counter): with the board.
