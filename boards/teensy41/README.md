# Teensy 4.1 board support

Zig board support for PJRC's Teensy 4.1 (NXP i.MX RT1062, Cortex-M7 at 600 MHz), booting
straight from the ROM: no Teensyduino core, no Arduino. The interface is the one
`boards/mps2_an386` provides, so `ping`, `leaf` and every other firmware app builds for
it unchanged.

**Status, Dec 2, 2026: written and checked statically, never run on a board.** Every
register value comes from a written source -- PJRC's Teensy core (`teensy4/bootdata.c`,
`startup.c`, `clockspeed.c`, `usb.c`, `imxrt.h`) for boot, clocks, MPU and USB, and for the
Ethernet wiring the board facts QNEthernet's driver relies on (QNEthernet is AGPL; none of
its code is used). What has been checked without hardware:

- the image links with no warnings, and the boot structures match PJRC's word for word:
  FlexSPI configuration block, image vector table (entry = the reset handler, Thumb bit
  set), boot data with the image length running to the end of the signature block;
- the alignments the hardware needs: vector table 1 KiB, USB queue heads 4 KiB, Ethernet
  descriptors 64 bytes;
- code in ITCM after the 32-byte NULL trap, data and `.bss` in DTCM, FlexRAM split computed
  by the linker from the code size, as Teensy's own linker script does.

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

Press the button on the board when the loader waits. Once a firmware with USB serial runs,
`teensy_loader_cli -s` reboots it into the bootloader by itself (the 134-baud convention).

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
3. **`ping`**, with the Ethernet kit on -- the board takes 192.168.77.2/24; ping it from a
   host on that subnet.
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
