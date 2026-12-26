//! Multiboot 1: the header that makes `qemu -kernel` load us, and the
//! information block the loader hands over.

const MAGIC = 0x1BADB002;
const FLAGS = 0x3; // page-align modules, give us a memory map

export const multiboot_header align(4) linksection(".multiboot") = [3]u32{
    MAGIC,
    FLAGS,
    @as(u32, 0) -% @as(u32, MAGIC + FLAGS),
};

pub const LOADER_MAGIC = 0x2BADB002;

pub const Info = extern struct {
    flags: u32,
    mem_lower: u32,
    mem_upper: u32,
    boot_device: u32,
    cmdline: u32,
    mods_count: u32,
    mods_addr: u32,
    syms: [4]u32,
    mmap_length: u32,
    mmap_addr: u32,
};

pub const MmapEntry = extern struct {
    size: u32 align(1),
    base: u64 align(1),
    len: u64 align(1),
    kind: u32 align(1),
};

/// The kernel command line (after `-append`), copied out of loader memory.
var cmdline_buf: [128]u8 = @splat(0);
var cmdline_len: usize = 0;

/// Largest usable RAM region above 1 MiB: [base, end).
pub var ram_base: u64 = 0;
pub var ram_end: u64 = 0;

pub fn parse(magic: u32, info: *const Info) bool {
    if (magic != LOADER_MAGIC) return false;

    if (info.flags & (1 << 2) != 0 and info.cmdline != 0) {
        const p: [*]const u8 = @ptrFromInt(info.cmdline);
        var n: usize = 0;
        while (n < cmdline_buf.len and p[n] != 0) : (n += 1) cmdline_buf[n] = p[n];
        cmdline_len = n;
    }

    if (info.flags & (1 << 6) != 0) {
        var off: u32 = 0;

        while (off < info.mmap_length) {
            const e: *const MmapEntry = @ptrFromInt(info.mmap_addr + off);

            if (e.kind == 1 and e.base >= 0x100000 and e.len > ram_end - ram_base) {
                ram_base = e.base;
                ram_end = e.base + e.len;
            }

            off += e.size + 4;
        }
    } else if (info.flags & 1 != 0) {
        ram_base = 0x100000;
        ram_end = 0x100000 + @as(u64, info.mem_upper) * 1024;
    }

    return true;
}

pub fn cmdline() []const u8 {
    return cmdline_buf[0..cmdline_len];
}

/// Is `word` one of the space-separated words on the command line?
pub fn hasWord(word: []const u8) bool {
    const s = cmdline();
    var i: usize = 0;

    while (i < s.len) {
        while (i < s.len and s[i] == ' ') i += 1;
        const start = i;
        while (i < s.len and s[i] != ' ') i += 1;
        const w = s[start..i];

        if (w.len == word.len) {
            var same = true;

            for (w, word) |a, b| {
                if (a != b) same = false;
            }

            if (same) return true;
        }
    }

    return false;
}
