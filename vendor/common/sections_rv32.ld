PROVIDE(STACK_SIZE = 0x1000);

SECTIONS
{
    .init : ALIGN(4) {
        __init_start = .;
        KEEP(*(.init))
    } > REGION_CODE

    .vectors : ALIGN(64) {
        __vectors_start = .;
        KEEP(*(.vectors))
    } > REGION_CODE

    .text : ALIGN(4) {
        __text_start = .;
        *(.text .text.*)
    } > REGION_CODE

    .rodata : ALIGN(4) {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } > REGION_CODE

    .data : ALIGN(4) {
        __data_start = .;
        *(.data .data.*)
        *(.sdata .sdata.*)
        . = ALIGN(4);
    } > REGION_DATA AT > REGION_CODE
    __data_size = SIZEOF(.data);
    __data_load_start = LOADADDR(.data);

    __code_end = LOADADDR(.data) + SIZEOF(.data);
    __code_limit = ORIGIN(REGION_CODE) + LENGTH(REGION_CODE);

    .bss (NOLOAD) : ALIGN(4) {
        __bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        . = ALIGN(4);
    } > REGION_RAM
    __bss_size = SIZEOF(.bss);

    PROVIDE(__global_pointer$ = __data_start + 0x800);

    .noinit (NOLOAD) : ALIGN(4) {
        *(.noinit .noinit.*)
    } > REGION_RAM

    .dma (NOLOAD) : ALIGN(4) {
        KEEP(*(.dma .dma.*))
    } > REGION_DMA

    __stack_start = ORIGIN(REGION_RAM) + LENGTH(REGION_RAM);
    __stack_limit = __stack_start - STACK_SIZE;

    . = ALIGN(4);
    __heap_start = .;
    __heap_limit = __stack_limit;

    /DISCARD/ : {
        *(.eh_frame*)
    }
}
