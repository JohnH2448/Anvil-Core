OUTPUT_ARCH("riscv")
ENTRY(_start)

SECTIONS
{
    . = __ram_base;

    .text :
    {
        KEEP(*(.text.init))
        *(.text .text.*)
    }

    .rodata :
    {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    }

    .data : ALIGN(4)
    {
        __data_start = .;
        *(.data .data.*)
        . = ALIGN(8);
        /* Signed 12-bit offsets cover the first 4 KiB from this boundary. */
        __global_pointer$ = . + 0x800;
        *(.sdata .sdata.*)
        . = ALIGN(4);
        __data_end = .;
    }

    .preinit_array : ALIGN(4)
    {
        PROVIDE_HIDDEN(__preinit_array_start = .);
        KEEP(*(.preinit_array))
        PROVIDE_HIDDEN(__preinit_array_end = .);
    }

    .init_array : ALIGN(4)
    {
        PROVIDE_HIDDEN(__init_array_start = .);
        KEEP(*(SORT_BY_INIT_PRIORITY(.init_array.*)))
        KEEP(*(.init_array))
        PROVIDE_HIDDEN(__init_array_end = .);
    }

    /* Warm-reset support. The image is loaded into RAM once (bitstream /
       loader), so .data is only pristine on the first start. crt0 saves .data
       here on the first start (magic word absent: this NOLOAD area is zero in
       a fresh image) and restores it on every later start (e.g. the board's
       reset button, which keeps RAM). Not cleared with BSS. */
    .data_snapshot (NOLOAD) : ALIGN(4)
    {
        __data_snapshot_magic = .;
        . += 4;
        __data_snapshot = .;
        . += __data_end - __data_start;
    }

    .bss (NOLOAD) :
    {
        . = ALIGN(4);
        __bss_start = .;
        *(.sbss .sbss.*)
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
        __bss_end = .;
    }

    __heap_start = ALIGN(., 16);
    __stack_top = __ram_end & ~15;

    ASSERT(_start == __ram_base && LOADADDR(.text) == __ram_base,
           "Startup and image must begin at RAM_BASE")
    ASSERT(__heap_start < __stack_top,
           "Static allocations leave no space for heap or stack")
}
