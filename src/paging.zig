//! Page tables. The kernel is identity-mapped (code and constants
//! read-only, page 0 absent). The world is mapped exactly once, with 4 KiB
//! pages, because the hardware Dirty bits in those entries are how the
//! kernel knows what changed; the shadow and the journal get their own
//! separate large-page mappings.

const x86 = @import("x86.zig");
const layout = @import("layout.zig");
const multiboot = @import("multiboot.zig");
const gdt = @import("gdt.zig");
const P: u32 = 1;
const RW: u32 = 2;
const ACCESSED: u32 = 0x20;
pub const DIRTY: u32 = 0x40;
const PS: u32 = 0x80;
const BIG = 4 << 20;
const IDENT_TABLES = 2; // identity map covers 0..8 MiB
var pd: [1024]u32 align(4096) = @splat(0);
var ident_pt: [IDENT_TABLES][1024]u32 align(4096) = @splat(@splat(0));
var world_pt: [layout.WORLD_PAGES / 1024][1024]u32 align(4096) = @splat(@splat(0));

/// Physical addresses of the three regions carved out of free RAM at boot.
pub var world_phys: u32 = 0;
pub var shadow_phys: u32 = 0;
pub var journal_phys: u32 = 0;

/// Bytes of journal region actually mapped.
pub var journal_bytes: u32 = 0;

extern const __kernel_start: u8;
extern const __ro_end: u8;
extern const __kernel_end: u8;

fn alignUp(v: u64, a: u64) u64 {
    return (v + a - 1) & ~(a - 1);
}

/// Build the tables and turn paging on. `journal_region_bytes` is the total
/// size of the journal mapping (metadata plus page slots).
pub fn init(journal_region_bytes: usize) void {
    const kstart = @intFromPtr(&__kernel_start);
    const ro_end = @intFromPtr(&__ro_end);
    const kend = @intFromPtr(&__kernel_end);
    if (kend > IDENT_TABLES * BIG) @panic("kernel image too large for the identity map");

    // Carve the regions out of the RAM the loader told us about.
    var next = alignUp(@max(kend, multiboot.ram_base), BIG);
    world_phys = @intCast(next);
    next += layout.WORLD_SIZE;
    shadow_phys = @intCast(next);
    next += layout.WORLD_SIZE;
    journal_phys = @intCast(next);
    journal_bytes = @intCast(alignUp(journal_region_bytes, BIG));
    next += journal_bytes;
    if (next > multiboot.ram_end) @panic("not enough RAM for the world, shadow and journal (give the VM 1 GiB)");

    // Identity map: low memory (VGA, loader data) and the kernel image.
    // Page 0 stays unmapped so a null dereference faults.
    var page: usize = 1;

    while (page < (kend >> 12)) : (page += 1) {
        const addr = page << 12;
        const ro = addr >= kstart and addr < ro_end;
        ident_pt[page >> 10][page & 1023] = @as(u32, @intCast(addr)) | P | (if (ro) 0 else RW);
    }

    for (0..IDENT_TABLES) |i| pd[i] = @as(u32, @intCast(@intFromPtr(&ident_pt[i]))) | P | RW;

    // The world: 4 KiB pages, holes left absent, never the Global bit.
    for (0..layout.WORLD_PAGES) |wp| {
        if (layout.isHole(wp)) continue;
        world_pt[wp >> 10][wp & 1023] = (world_phys + @as(u32, @intCast(wp << 12))) | P | RW;
    }

    const wpd = layout.WORLD_BASE >> 22;
    for (0..world_pt.len) |i| pd[wpd + i] = @as(u32, @intCast(@intFromPtr(&world_pt[i]))) | P | RW;

    // Shadow and journal: 4 MiB pages.
    const spd = layout.SHADOW_BASE >> 22;
    for (0..layout.WORLD_SIZE / BIG) |i| pd[spd + i] = (shadow_phys + @as(u32, @intCast(i * BIG))) | P | RW | PS;
    const jpd = layout.JOURNAL_BASE >> 22;
    for (0..journal_bytes / BIG) |i| pd[jpd + i] = (journal_phys + @as(u32, @intCast(i * BIG))) | P | RW | PS;

    x86.writeCr4(x86.readCr4() | 0x10); // PSE
    x86.writeCr3(@intFromPtr(&pd));
    x86.writeCr0(x86.readCr0() | 0x8001_0000); // PG + WP
    gdt.setCr3(@intFromPtr(&pd));
}

pub inline fn flushTlb() void {
    x86.writeCr3(@intFromPtr(&pd));
}

pub inline fn worldPte(page: usize) *u32 {
    return &world_pt[page >> 10][page & 1023];
}

pub inline fn isMapped(page: usize) bool {
    return worldPte(page).* & P != 0;
}

pub inline fn isDirty(page: usize) bool {
    return worldPte(page).* & (P | DIRTY) == (P | DIRTY);
}

/// Clear the Dirty bit of one page (caller flushes the TLB afterwards).
pub inline fn clearDirty(page: usize) void {
    worldPte(page).* &= ~DIRTY;
}

/// Clear every Dirty bit in the world and flush the TLB. A stale TLB entry
/// that still says "dirty" would stop the CPU setting the bit again.
pub fn clearAllDirty() void {
    for (0..layout.WORLD_PAGES) |p| worldPte(p).* &= ~DIRTY;
    flushTlb();
}

pub fn countDirty() u32 {
    var n: u32 = 0;

    for (0..layout.WORLD_PAGES) |p| {
        if (isDirty(p)) n += 1;
    }

    return n;
}

pub fn mappedPages() u32 {
    var n: u32 = 0;

    for (0..layout.WORLD_PAGES) |p| {
        if (isMapped(p)) n += 1;
    }

    return n;
}

pub inline fn worldPage(page: usize) *[layout.PAGE]u8 {
    return @ptrFromInt(layout.WORLD_BASE + page * layout.PAGE);
}

pub inline fn shadowPage(page: usize) *[layout.PAGE]u8 {
    return @ptrFromInt(layout.SHADOW_BASE + page * layout.PAGE);
}
