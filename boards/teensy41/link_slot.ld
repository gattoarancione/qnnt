/* A Teensy 4.1 slot image for the live update: booted by the loader (link_loader.ld,
 * loader.zig), which copies its code into ITCM and its data into DTCM and jumps to
 * slotReset. Nothing is linked to flash, so the firmware never executes from it -- which is
 * what makes erasing and programming flash in the background safe while it runs.
 *
 * FlexRAM is split half and half, fixed, so the loader can set it without knowing the
 * image: 256 KiB of ITCM for code, 256 KiB of DTCM for data, .bss and the stack. The top
 * 64 bytes of OCRAM hold the loader's handoff (board.zig, Handoff). */

MEMORY
{
    ITCM  (rx) : ORIGIN = 0x00000000, LENGTH = 256K
    DTCM  (rw) : ORIGIN = 0x20000000, LENGTH = 256K
    OCRAM (rw) : ORIGIN = 0x20200000, LENGTH = 512K - 64
}

ENTRY(slotReset)

SECTIONS
{
    .text.itcm : {
        . = . + 32;            /* left unmapped by the MPU, to trap NULL dereferences */
        *(.text*)
        . = ALIGN(16);
    } > ITCM

    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
    }

    .data : {
        KEEP(*(.vectors))
        *(.rodata*)
        *(.data*)
        . = ALIGN(4);
    } > DTCM

    .bss (NOLOAD) : {
        *(.bss*)
        *(COMMON)
        . = ALIGN(32);
        . = . + 32;            /* the stack's floor, trapped by the MPU */
    } > DTCM

    .bss.ocram (NOLOAD) : {
        *(.ocram*)
        . = ALIGN(32);
    } > OCRAM

    _sbss = ADDR(.bss);
    _ebss = ADDR(.bss) + SIZEOF(.bss);
    _estack = ORIGIN(DTCM) + LENGTH(DTCM);
}
