/* The live-update loader (loader.zig): the image the ROM boots, in the first 64 KiB of
 * flash, below the slot table at 0x60010000. Headers as in link.ld; then a reset handler
 * that runs from flash just long enough to copy the rest into OCRAM, where the loader runs
 * so that it can write the slot table while nothing executes from flash. Its stack sits
 * below the handoff record at the top of OCRAM, clear of the TCMs it fills. */

MEMORY
{
    OCRAM (rwx) : ORIGIN = 0x20200000, LENGTH = 512K - 256
    FLASH (rx)  : ORIGIN = 0x60000000, LENGTH = 64K
}

ENTRY(loaderReset)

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

    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
    }

    .ram : {
        *(.text*)
        *(.rodata*)
        *(.data*)
        . = ALIGN(4);
    } > OCRAM AT> FLASH

    .bss (NOLOAD) : {
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
    } > OCRAM

    .text.csf : {
        FILL(0xFF)
        . = ALIGN(1024);
        KEEP(*(.csf))
        __text_csf_end = .;
    } > FLASH

    _sram = ADDR(.ram);
    _eram = ADDR(.ram) + SIZEOF(.ram);
    _sramload = LOADADDR(.ram);
    _sbss = ADDR(.bss);
    _ebss = ADDR(.bss) + SIZEOF(.bss);
    _estack = ORIGIN(OCRAM) + LENGTH(OCRAM);
    _flashimagelen = __text_csf_end - ORIGIN(FLASH);
}
