/* Arm MPS2 with the AN386 FPGA image (Cortex-M4), as QEMU's mps2-an386 emulates it:
 * ZBT SSRAM1 at 0x00000000 holds code and the vector table, SSRAM2/3 at 0x20000000 data.
 * Laid out as a flash board would be -- .data loaded after the code and copied at reset --
 * so the startup code is the same one a real board needs. */

ENTRY(resetHandler)

MEMORY
{
    CODE (rx)  : ORIGIN = 0x00000000, LENGTH = 4M
    RAM  (rwx) : ORIGIN = 0x20000000, LENGTH = 4M
}

SECTIONS
{
    .vectors : { KEEP(*(.vectors)) } > CODE
    .text    : { *(.text*) } > CODE
    .rodata  : { *(.rodata*) } > CODE
    .ARM.exidx : { *(.ARM.exidx*) } > CODE

    .data : {
        _sdata = .;
        *(.data*)
        . = ALIGN(4);
        _edata = .;
    } > RAM AT > CODE
    _sidata = LOADADDR(.data);

    .bss (NOLOAD) : {
        . = ALIGN(4);
        _sbss = .;
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _ebss = .;
    } > RAM

    _estack = ORIGIN(RAM) + LENGTH(RAM);
}
