//! The world heap: a first-fit allocator whose every byte of state lives in
//! the world. Each block carries check words; a scribble past the end of a
//! block is found as an assertion failure at the next allocation or free
//! that walks past it, instead of going unnoticed.

const x86 = @import("../x86.zig");
const layout = @import("../layout.zig");
const root = @import("root.zig");
const HDR_MAGIC: u32 = 0x4845_4150; // "HEAP"
const USED: u32 = 0x5553_4544;
const FREE: u32 = 0x4652_4545;
const CANARY: u32 = 0xC0DE_CAFE;

const Header = extern struct {
    magic: u32,

    /// Payload bytes (a multiple of 16).
    size: u32,

    /// Address of the previous block's header, 0 for the first block.
    prev: u32,

    state: u32,
};

const HDR = @sizeOf(Header);
const FOOT = 16;
const OVERHEAD = HDR + FOOT;
const MIN_SPLIT = OVERHEAD + 32;

pub const Meta = struct {
    start: u32,
    end: u32,
    used_bytes: u32,
    used_blocks: u32,
};

pub const Stats = struct {
    used_bytes: u32,
    used_blocks: u32,
    free_bytes: u32,
    free_blocks: u32,
    largest_free: u32,
};

fn meta() *Meta {
    return &root.cold().heap;
}

inline fn hdrAt(addr: u32) *Header {
    return @ptrFromInt(addr);
}

fn footAt(h: *Header) *[4]u32 {
    return @ptrFromInt(@intFromPtr(h) + HDR + h.size);
}

fn nextAddr(h: *Header) u32 {
    return @intFromPtr(h) + OVERHEAD + h.size;
}

fn verify(h: *Header) void {
    const m = meta();
    const a = @intFromPtr(h);
    if (h.magic != HDR_MAGIC) @panic("heap corruption: bad block header");
    if (h.state != USED and h.state != FREE) @panic("heap corruption: bad block state");
    if (h.size & 15 != 0 or h.size > m.end - a - OVERHEAD) @panic("heap corruption: bad block size");

    if (h.state == USED) {
        for (footAt(h)) |w| {
            if (w != CANARY) @panic("heap corruption: something wrote past the end of a block");
        }
    }
}

/// Called once for a fresh world.
pub fn init() void {
    const m = meta();
    m.* = .{ .start = layout.HEAP_START, .end = layout.HEAP_END, .used_bytes = 0, .used_blocks = 0 };
    const h = hdrAt(m.start);
    h.* = .{ .magic = HDR_MAGIC, .size = m.end - m.start - OVERHEAD, .prev = 0, .state = FREE };
}

pub fn alloc(n: usize) ?[*]u8 {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    const m = meta();
    const want: u32 = @intCast((@max(n, 1) + 15) & ~@as(usize, 15));
    var a = m.start;

    while (a < m.end) {
        const h = hdrAt(a);
        verify(h);

        if (h.state == FREE and h.size >= want) {
            if (h.size - want >= MIN_SPLIT) {
                const rest = h.size - want - OVERHEAD;
                h.size = want;
                const n2 = hdrAt(nextAddr(h));
                n2.* = .{ .magic = HDR_MAGIC, .size = rest, .prev = a, .state = FREE };
                const after = nextAddr(n2);
                if (after < m.end) hdrAt(after).prev = @intFromPtr(n2);
            }

            h.state = USED;
            footAt(h).* = @splat(CANARY);
            m.used_bytes += h.size;
            m.used_blocks += 1;
            return @ptrFromInt(a + HDR);
        }

        a = nextAddr(h);
    }

    return null;
}

pub fn free(p: [*]u8) void {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    const m = meta();
    const pa = @intFromPtr(p);
    if (pa < m.start + HDR or pa >= m.end) @panic("heap: free of a pointer outside the heap");
    var h = hdrAt(@intCast(pa - HDR));
    verify(h);
    if (h.state != USED) @panic("heap: double free");
    h.state = FREE;
    m.used_bytes -= h.size;
    m.used_blocks -= 1;

    // Merge with the next block if it is free.
    const na = nextAddr(h);

    if (na < m.end) {
        const n = hdrAt(na);
        verify(n);
        if (n.state == FREE) h.size += OVERHEAD + n.size;
    }

    // Merge into the previous block if it is free.
    if (h.prev != 0) {
        const pv = hdrAt(h.prev);
        verify(pv);

        if (pv.state == FREE) {
            pv.size += OVERHEAD + h.size;
            h = pv;
        }
    }

    const after = nextAddr(h);
    if (after < m.end) hdrAt(after).prev = @intFromPtr(h);
}

/// Walk the whole heap, verifying every block.
pub fn stats() Stats {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    const m = meta();
    var s: Stats = .{ .used_bytes = 0, .used_blocks = 0, .free_bytes = 0, .free_blocks = 0, .largest_free = 0 };
    var a = m.start;
    var prev: u32 = 0;

    while (a < m.end) {
        const h = hdrAt(a);
        verify(h);
        if (h.prev != prev) @panic("heap corruption: broken back link");

        if (h.state == USED) {
            s.used_bytes += h.size;
            s.used_blocks += 1;
        } else {
            s.free_bytes += h.size;
            s.free_blocks += 1;
            if (h.size > s.largest_free) s.largest_free = h.size;
        }

        prev = a;
        a = nextAddr(h);
    }

    if (s.used_bytes != m.used_bytes or s.used_blocks != m.used_blocks) @panic("heap corruption: accounting mismatch");
    return s;
}
