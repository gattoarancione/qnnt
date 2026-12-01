/* PJRC Teensy 4.1: NXP i.MX RT1062, 8 MiB QSPI flash at 0x60000000.
 *
 * The layout follows what the RT1062 boot ROM and the Teensy bootloader expect, as PJRC's
 * own imxrt1062_t41.ld lays it out (used here as the reference for the values):
 *   0x60000000  FlexSPI NOR configuration block (the ROM reads it to set up the flash)
 *   0x60001000  image vector table, then the boot data
 *   then        the reset handler, which runs from flash, and the images of ITCM code and
 *               DTCM data, copied into place by it
 *   the end     a placeholder for a HAB signature block, which marks the image's length
 *
 * FlexRAM's 512 KiB is split at reset between instruction TCM (code) and data TCM in
 * 32 KiB banks: just enough ITCM banks for the code, the rest DTCM. The 512 KiB of OCRAM
 * at 0x20200000 is separate. */

MEMORY
{
    ITCM  (rx) : ORIGIN = 0x00000000, LENGTH = 512K
    DTCM  (rw) : ORIGIN = 0x20000000, LENGTH = 512K
    OCRAM (rw) : ORIGIN = 0x20200000, LENGTH = 512K
    FLASH (rx) : ORIGIN = 0x60000000, LENGTH = 7936K
}

ENTRY(resetHandler)

SECTIONS
{
    .text.headers : {
        KEEP(*(.flashconfig))
        FILL(0xFF)
        . = ORIGIN(FLASH) + 0x1000;
        KEEP(*(.ivt))
        KEEP(*(.bootdata))
        . = ALIGN(1024);
    } > FLASH

    .text.startup : {
        KEEP(*(.startup))
        . = ALIGN(4);
    } > FLASH

    .text.itcm : {
        . = . + 32;            /* left unmapped by the MPU, to trap NULL dereferences */
        *(.text*)
        . = ALIGN(16);
    } > ITCM AT> FLASH

    /* No unwinding on a bare board. Kept, these tables would also be extended by the
     * linker over the flash-resident startup code, which is out of their reach from ITCM. */
    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
    }

    .data : {
        KEEP(*(.vectors))
        *(.rodata*)
        *(.data*)
        . = ALIGN(4);
    } > DTCM AT> FLASH

    /* No explicit alignment: the section takes its strictest input, the 4 KiB the USB
     * queue heads need. */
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

    .text.csf : {
        FILL(0xFF)
        . = ALIGN(1024);
        KEEP(*(.csf))
        __text_csf_end = .;
    } > FLASH

    _stext = ADDR(.text.itcm);
    _etext = ADDR(.text.itcm) + SIZEOF(.text.itcm);
    _stextload = LOADADDR(.text.itcm);
    _sdata = ADDR(.data);
    _edata = ADDR(.data) + SIZEOF(.data);
    _sdataload = LOADADDR(.data);
    _sbss = ADDR(.bss);
    _ebss = ADDR(.bss) + SIZEOF(.bss);

    _itcm_block_count = (SIZEOF(.text.itcm) + 0x7FFF) >> 15;
    _flexram_bank_config = 0xAAAAAAAA | ((1 << (_itcm_block_count * 2)) - 1);
    _estack = ORIGIN(DTCM) + ((16 - _itcm_block_count) << 15);
    _flashimagelen = __text_csf_end - ORIGIN(FLASH);
}
