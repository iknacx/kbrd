MEMORY
{
  FLASH (rx) : ORIGIN = 0x00000000, LENGTH = 0x1FD000
  XIP   (rx) : ORIGIN = 0x10000000, LENGTH = 0x1FD000
  RAM0 (rwx) : ORIGIN = 0x20000000, LENGTH = 0x40000
  RAM1 (rwx) : ORIGIN = 0x20040000, LENGTH = 0x3FD40 /* before VPR saved context, 0x3FC00, 0x3F000 for 1k and 4k alignment */
}

