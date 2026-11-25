file zig-out/bin/stub_l15
source vendor/common/slots.py

define dfu
    mon halt
    mon mww 0x5010e500 0xDF
    mon mww 0xE000ED0C 0x05FA0004
end
document dfu
Reboot into boot.recover (GPREGRET[0] = 0xDF + SYSRESETREQ).
end

tar ext :3333
