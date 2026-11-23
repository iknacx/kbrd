pub const CHUNK_SIZE: u32 = 8 * 1024;
pub const MAX_RETRIES: u8 = 3;

pub const Alloc = extern struct {
    size: u32,
    slot: u16,
    _pad: u16 = 0,
};

pub const Id = enum(u8) {
    alloc = 0,
    addr = 1,
    flash = 2,
    status = 3,
    boot = 4,
    cancel = 5,
    _,
};

pub const Status = enum(u8) {
    ok = 0,
    bad_crc = 1,
    oom = 2,
    invalid_state = 3,
    bad_cmd = 4,
    _,
};

pub const Command = extern union {
    alloc: Alloc,
    addr: u32,
    flash: void,
    status: Status,
    boot: void,
    cancel: void,
};

pub const Header = extern struct {
    id: Id,
    _pad: [3]u8 = .{ 0, 0, 0 },
    payload: Command,
};

comptime {
    if (@sizeOf(Header) != 12) @compileError("unexpected Header wire size");
}
