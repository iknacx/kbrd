MEMORY
{
    BOOT2 (rx) : ORIGIN = 0x10000000, LENGTH = 256
    FLASH (rx) : ORIGIN = 0x10000100, LENGTH = 2048k - 256
    RAM (rwx) : ORIGIN = 0x20000000, LENGTH = 264k
}

STACK_SIZE = 0x2000;

SECTIONS
{
    .boot2 : ALIGN(4)
    {
        KEEP(*(.boot2))
        . = ORIGIN(BOOT2) + LENGTH(BOOT2) - 4;
        LONG(0xcccccccc)
    } > BOOT2

    .vectors : ALIGN(4)
    {
        KEEP(*(.isr_vector))
        KEEP(*(.vectors))
    } > FLASH

    .text : ALIGN(4)
    {
        *(.text .text.*)
    } > FLASH

    .rodata : ALIGN(4)
    {
        *(.rodata .rodata.*)
    } > FLASH

    .data : ALIGN(4)
    {
        __data_start = .;
        *(.data .data.*)
        . = ALIGN(4);
    } > RAM AT> FLASH
    __data_size = SIZEOF(.data);
    __data_load_start = LOADADDR(.data);

    .bss (NOLOAD) : ALIGN(4)
    {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
    } > RAM
    __bss_size = SIZEOF(.bss);

    .dma (NOLOAD) : ALIGN(4)
    {
        *(.dma .dma.*)
    } > RAM

    __stack_start = ORIGIN(RAM) + LENGTH(RAM);
    __stack_limit = __stack_start - STACK_SIZE;

    . = ALIGN(8);
    __heap_start = .;
    __heap_limit = __stack_limit;
}
