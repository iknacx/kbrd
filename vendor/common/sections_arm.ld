PROVIDE(STACK_SIZE = 0x1000);

SECTIONS
{
    .vectors : ALIGN(4) {
        __vectors_start = .;
        KEEP(*(.isr_vector))
        KEEP(*(.vectors))
    } > REGION_CODE

    .text : ALIGN(4) {
        __text_start = .;
        *(.text .text.*)
        *(.gnu_extab* .gnu.linkonce.extab.*)
    } > REGION_CODE

    .rodata : ALIGN(4) {
        *(.rodata .rodata.*)
    } > REGION_CODE

    .data : ALIGN(4) {
        __data_start = .;
        *(.data .data.*)
        . = ALIGN(4);
    } > REGION_DATA AT > REGION_CODE
    __data_size = SIZEOF(.data);
    __data_load_start = LOADADDR(.data);

    __code_end = LOADADDR(.data) + SIZEOF(.data);
    __code_limit = ORIGIN(REGION_CODE) + LENGTH(REGION_CODE);

    .bss (NOLOAD) : ALIGN(4) {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
    } > REGION_RAM
    __bss_size = SIZEOF(.bss);

    .noinit (NOLOAD) : ALIGN(4) {
        *(.noinit .noinit.*)
    } > REGION_RAM

    .dma (NOLOAD) : ALIGN(4) {
        KEEP(*(.dma .dma.*))
    } > REGION_DMA

    __stack_start = ORIGIN(REGION_RAM) + LENGTH(REGION_RAM);
    __stack_limit = __stack_start - STACK_SIZE;

    . = ALIGN(8);
    __heap_start = .;
    __heap_limit = __stack_limit;
}
