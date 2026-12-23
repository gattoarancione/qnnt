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

## Live update

Firmware updates over the bus, with rollback, running on the board (Dec 2, 2026).

**Flash layout** (offsets from 0x60000000):

| Offset | What |
| --- | --- |
| 0x000000 | the loader (`loader.zig`, about 18 KiB of a 64 KiB region) |
| 0x010000, 0x011000 | the slot table, two copies |
| 0x020000 | slot A, 3 MiB |
| 0x320000 | slot B, 3 MiB |
| 0x7C0000 | Teensy's: EEPROM emulation and the restore program, never touched |

**The loader** is what the ROM boots. It copies itself into OCRAM, runs `boot.choose`, splits FlexRAM half and half, copies the chosen slot's code into ITCM and data into DTCM, leaves its choice at the top of OCRAM, starts the watchdog (8 s, paused while the bootloader holds the core), and jumps. It is never updated over the bus.

**A slot firmware** (`-Dslot`, linked by `link_slot.ld`) lives entirely in ITCM and DTCM, so it never executes from flash, and it can therefore erase and program flash in the background while it runs (`flexspi.zig`, PJRC's IP-command sequences split into start and poll). `idle()` feeds the watchdog.

```sh
zig build mcu-tools
zig-out/bin/qnnt-image keygen sign.key > pubkey.txt                 # once; keep sign.key secret
zig build firmware -Dboard=teensy41 -Dapp=loader
zig build firmware -Dboard=teensy41 -Dapp=update_leaf -Dslot -Dfw-version=1 \
    -Dupdate-pubkey=$(cat pubkey.txt) -Dgateway=192.168.2.22 -Dstatic-ip=192.168.2.77
zig-out/bin/qnnt-image make --elf zig-out/firmware/teensy41-update_leaf-slot \
    --board teensy41 --version 1 --key sign.key -o v1.slot
zig-out/bin/qnnt-image hex zig-out/firmware/teensy41-loader.hex v1.slot -o factory.hex
boards/teensy41/flash.sh factory.hex                                # erases the whole flash

# later, over the network: build v2 the same way, then
zig-out/bin/qnnt-flash teensy41 v2.slot --key qemu-federation-key --federation-port 2223
```

**On the board:**

| Run | Result |
| --- | --- |
| factory image | the loader boots v1 from slot A; v1 writes the first table |
| v1 → v2 | 83 kB written into slot B over the bus in 0.9 s while the node ran; verified, reset, v2 booted on trial, joined, confirmed |
| v2 → v3 | into slot A the same way, in 1.0 s; confirmed; `qnnt-flash` saw it and exited 0 |
| v3 → v4 (`-Dmisbehave=hang`) | v4 booted on trial three times, each time hung and reset by the watchdog 8 s later; the fourth boot was v3, marked rolled back; `qnnt-flash`: "rolled back to v3: v4 did not confirm" |
| `flash.sh` over a running slot firmware | the 134-baud reboot still works with the watchdog armed |

**What the board found:**

- **The loader's copy of itself was still in the data cache.** The ROM leaves the data cache on, and the loader copies its code into OCRAM, which is cached; the core then fetched instructions from OCRAM that the copy had not written there yet, and the board sat dark. The reset handler now cleans the copied range out of the data cache and invalidates the instruction cache before jumping. A whole image never meets this, because ITCM is not cached.
- **A host subscriber waited for ever on a rebooted board.** A board that resets closes nothing, so the host's subscription to its state topic stayed on a half-open connection. Federation now breaks a node's subscriptions to a topic whose remote publisher has moved endpoint, and they redial; `lib/mcu_update.test.zig` leaks the simulated board's sockets on each reset to reproduce it.

**Through a junction** (proposals/junction.md, phase 4) the same firmware, built with
`-Djunction=192.168.2.22:2224 -Djunction-key=<the junction's public key>
-Djunction-secret=<the last line of a qnnt-uplink keygen file>`, joins a junction instead
of the gateway, and `qnnt-flash` runs with `QNNT_JUNCTION`, `QNNT_JUNCTION_KEY` and
`QNNT_JUNCTION_IDENTITY` set instead of `--key`. Built, not yet run on the board: it ran
on the simulated board (`examples/junction/mcu_check.py`) and on QEMU.

## Files

| File | What |
| --- | --- |
| `link.ld` | flash layout the ROM and the Teensy bootloader expect; ITCM/DTCM split |
| `board.zig` | boot headers, reset path, MPU and caches, 600 MHz clock, GPT1 microsecond clock, LED, TRNG, fused MAC, panic |
| `usb.zig` | USB serial (CDC-ACM), polled; 134 baud reboots into the bootloader |
| `enet.zig` | the on-chip Ethernet MAC with the DP83825I PHY over RMII |
| `regs.zig` | register addresses, each named as in `imxrt.h` |
| `flexspi.zig` | flash erase and program by FlexSPI IP commands, started and polled |
| `boot_headers.zig` | the FlexSPI configuration block, shared by whole images and the loader |
| `loader.zig`, `link_loader.ld` | stage 1 of the live update |
| `link_slot.ld` | slot images: everything in ITCM and DTCM |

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
- **The junction on the board:** the handshake's time on the M7, and a live update through
  a junction, as above.
