//! History: the shadow, the journal, and moving the world through time.
//!
//! The shadow is a second copy of the world that always holds the world as
//! it was at the last epoch. At each snapshot every page whose hardware
//! Dirty bit is set has its shadow copy (the pre-image) appended to the
//! journal, the live page copied into the shadow, and the Dirty bit
//! cleared. Stepping back one epoch swaps each of that epoch's journal
//! pages with the shadow page and copies it to the live world; the journal
//! then holds what the step replaced, so stepping forward is the same swap
//! again.
//!
//! Everything here runs on the kernel stack with interrupts off.

const std = @import("std");
const layout = @import("layout.zig");
const paging = @import("paging.zig");
const root = @import("world/root.zig");
const PAGE = layout.PAGE;
const PAGES = layout.WORLD_PAGES;
pub const SLOTS: u32 = layout.JOURNAL_SLOTS;
const REC_CAP: u32 = SLOTS;

comptime {
    if (SLOTS < 2 * PAGES) @compileError("journal too small: it must hold an epoch in which every page changed (journal-mb >= 32)");
}

/// One record per epoch. Epoch n's record holds the checksum of the world
/// as of epoch n and the journal slots with the pages that changed between
/// epoch n-1 and n.
const Rec = extern struct {
    /// Monotonic slot counter of the first page; index is `% SLOTS`.
    first_slot: u32,
    count: u32,
    sum: u32,

    /// World tick at which the epoch was recorded.
    tick: u32,
};

const REC_BYTES = REC_CAP * @sizeOf(Rec);
const SLOTPAGE_BYTES = SLOTS * @sizeOf(u16);
const DATA_OFFSET = (REC_BYTES + SLOTPAGE_BYTES + PAGE - 1) & ~@as(usize, PAGE - 1);

/// Size of the whole journal mapping.
pub const REGION_BYTES = DATA_OFFSET + SLOTS * PAGE;

const recs: [*]Rec = @ptrFromInt(layout.JOURNAL_BASE);
const slot_page: [*]u16 = @ptrFromInt(layout.JOURNAL_BASE + REC_BYTES);

inline fn rec(epoch_no: u32) *Rec {
    return &recs[epoch_no % REC_CAP];
}

inline fn slotData(counter: u32) *[PAGE]u8 {
    return @ptrFromInt(layout.JOURNAL_BASE + DATA_OFFSET + @as(usize, counter % SLOTS) * PAGE);
}

/// Where the world is in history. Epoch numbers are positions, not names:
/// once time runs on from an earlier epoch the numbers after it are reused
/// for a different future, and `gen` goes up.
pub var epoch: u32 = 0;

/// Oldest epoch that can still be reached.
pub var base: u32 = 0;

/// Newest epoch in the journal (greater than `epoch` only while time is
/// stopped somewhere in the past).
pub var top: u32 = 0;

/// Timeline generation: incremented whenever a future is discarded.
pub var gen: u32 = 0;

var slot_head: u32 = 0; // next free slot (monotonic)
var slot_tail: u32 = 0; // oldest slot in use (monotonic)

/// Checksum of every page as it is in the shadow, and their fold.
pub var page_crc: [PAGES]u32 = @splat(0);
pub var page_zero: [PAGES]bool = @splat(false);
pub var world_sum: u32 = 0;

/// Per disk slot: pages changed since that slot was last written.
pub const DISK_SLOTS = 2;
pub var stale: [DISK_SLOTS][PAGES]bool = @splat(@splat(true));

/// Pages copied by the most recent snapshot.
pub var last_dirty: u32 = 0;

/// True exactly while the shadow, the journal or their bookkeeping are
/// part-way through a change. A fault with this set cannot be cured by a
/// rewind.
pub var critical: bool = false;

const ZERO_CRC: u32 = blk: {
    @setEvalBranchQuota(200000);
    const z: [PAGE]u8 = @splat(0);
    break :blk std.hash.Crc32.hash(&z);
};

fn isZero(p: *const [PAGE]u8) bool {
    const w: *const [PAGE / 4]u32 = @ptrCast(@alignCast(p));

    for (w) |x| {
        if (x != 0) return false;
    }

    return true;
}

fn crcOf(p: *const [PAGE]u8) u32 {
    if (isZero(p)) return ZERO_CRC;
    return std.hash.Crc32.hash(p);
}

/// A page's contribution to the whole-world checksum. The page number is
/// mixed in so two pages with swapped contents do not cancel out.
pub fn mix(crc: u32, page: usize) u32 {
    var h: u32 = crc ^ (@as(u32, @intCast(page)) *% 0x9E37_79B1 +% 0x7F4A_7C15);
    h ^= h >> 16;
    h *%= 0x85EB_CA6B;
    h ^= h >> 13;
    h *%= 0xC2B2_AE35;
    h ^= h >> 16;
    return h;
}

/// Re-checksum one page from the shadow and fold it into the world sum.
fn refresh(p: usize) void {
    const sp = paging.shadowPage(p);
    const zero = isZero(sp);
    const new = if (zero) ZERO_CRC else std.hash.Crc32.hash(sp);
    world_sum = world_sum -% mix(page_crc[p], p) +% mix(new, p);
    page_crc[p] = new;
    page_zero[p] = zero;
    for (&stale) |*s| s[p] = true;
}

fn copyPage(dst: *[PAGE]u8, src: *const [PAGE]u8) void {
    @memcpy(dst, src);
}

fn swapPages(a: *[PAGE]u8, b: *[PAGE]u8) void {
    const wa: *[PAGE / 4]u32 = @ptrCast(@alignCast(a));
    const wb: *[PAGE / 4]u32 = @ptrCast(@alignCast(b));

    for (wa, wb) |*x, *y| {
        const t = x.*;
        x.* = y.*;
        y.* = t;
    }
}

/// Start history afresh from whatever is in the world right now (fresh
/// world, or one just loaded from disk): fill the shadow, compute every
/// checksum, empty the journal. Every disk slot becomes entirely stale.
pub fn reset() void {
    critical = true;
    world_sum = 0;

    for (0..PAGES) |p| {
        if (!paging.isMapped(p)) {
            page_crc[p] = 0;
            page_zero[p] = false;
            continue;
        }

        const wp = paging.worldPage(p);
        copyPage(paging.shadowPage(p), wp);
        const zero = isZero(wp);
        page_crc[p] = if (zero) ZERO_CRC else std.hash.Crc32.hash(wp);
        page_zero[p] = zero;
        world_sum +%= mix(page_crc[p], p);
    }

    paging.clearAllDirty();
    stale = @splat(@splat(true));
    base = epoch;
    top = epoch;
    slot_tail = slot_head;
    rec(epoch).* = .{ .first_slot = slot_head, .count = 0, .sum = world_sum, .tick = root.root().ticks };
    last_dirty = 0;
    critical = false;
}

fn dropOldest() void {
    if (base >= epoch) @panic("journal cannot hold even one epoch");
    slot_tail +%= rec(base + 1).count;
    base += 1;
}

/// Record a new epoch. Every thread's context must already be saved in the
/// world.
pub fn snapshot() void {
    if (top != epoch) @panic("snapshot while standing in the past");
    critical = true;
    const dirty = paging.countDirty();
    while (SLOTS - (slot_head -% slot_tail) < dirty or epoch + 1 - base >= REC_CAP) dropOldest();
    const n = epoch + 1;
    const r = rec(n);
    r.first_slot = slot_head;
    var count: u32 = 0;

    for (0..PAGES) |p| {
        if (!paging.isDirty(p)) continue;
        const sp = paging.shadowPage(p);
        copyPage(slotData(slot_head), sp);
        slot_page[slot_head % SLOTS] = @intCast(p);
        slot_head +%= 1;
        copyPage(sp, paging.worldPage(p));
        paging.clearDirty(p);
        refresh(p);
        count += 1;
    }

    // Not optional: a TLB entry that still remembers a page as dirty would
    // stop the CPU from setting the bit again, and later writes would be
    // missed.
    paging.flushTlb();

    r.count = count;
    r.sum = world_sum;
    r.tick = root.root().ticks;
    epoch = n;
    top = n;
    last_dirty = count;
    critical = false;
}

/// Throw away whatever happened since the last epoch: restore every dirty
/// page from the shadow.
pub fn discardDirty() void {
    critical = true;

    for (0..PAGES) |p| {
        if (paging.isDirty(p)) copyPage(paging.worldPage(p), paging.shadowPage(p));
    }

    paging.clearAllDirty();
    critical = false;
}

fn stepBack() void {
    const r = rec(epoch);
    var i: u32 = 0;

    while (i < r.count) : (i += 1) {
        const s = r.first_slot +% i;
        const p = slot_page[s % SLOTS];
        const sp = paging.shadowPage(p);
        swapPages(slotData(s), sp);
        copyPage(paging.worldPage(p), sp);
        refresh(p);
    }

    epoch -= 1;
}

fn stepForward() void {
    const r = rec(epoch + 1);
    var i: u32 = 0;

    while (i < r.count) : (i += 1) {
        const s = r.first_slot +% i;
        const p = slot_page[s % SLOTS];
        const sp = paging.shadowPage(p);
        swapPages(slotData(s), sp);
        copyPage(paging.worldPage(p), sp);
        refresh(p);
    }

    epoch += 1;
}

/// Move the world and the shadow to epoch `n` (base <= n <= top). There
/// must be nothing dirty. Afterwards world == shadow, nothing is marked
/// dirty, and the folded checksum has been compared with the one recorded
/// when that epoch was made.
pub fn moveTo(n: u32) void {
    if (n < base or n > top) @panic("moveTo: epoch out of range");
    assertClean();
    critical = true;
    while (epoch > n) stepBack();
    while (epoch < n) stepForward();

    // The restore wrote through the world mapping and set Dirty bits.
    paging.clearAllDirty();

    if (world_sum != rec(epoch).sum) @panic("journal checksum mismatch after a time step");
    critical = false;
}

/// Let time run on from here: the future beyond the current epoch is gone.
pub fn truncateFuture() void {
    critical = true;

    if (top > epoch) {
        slot_head = rec(epoch + 1).first_slot;
        top = epoch;
    }

    gen += 1;
    critical = false;
}

/// The rule that nothing writes to the world while time is stopped,
/// checked mechanically.
pub fn assertClean() void {
    if (paging.countDirty() != 0) @panic("something wrote to the world while time was stopped");
}

pub const Scan = struct { sum: u32, recorded: u32, shadow_equal: bool, cached: u32 };

/// The expensive check: read every mapped byte of the live world, trusting
/// no cached value, and compare with the recorded checksum and with the
/// shadow byte for byte.
pub fn fullScan() Scan {
    var sum: u32 = 0;
    var equal = true;

    for (0..PAGES) |p| {
        if (!paging.isMapped(p)) continue;
        const wp = paging.worldPage(p);
        sum +%= mix(crcOf(wp), p);
        if (!std.mem.eql(u8, wp, paging.shadowPage(p))) equal = false;
    }

    return .{ .sum = sum, .recorded = rec(epoch).sum, .shadow_equal = equal, .cached = world_sum };
}

pub fn recordedSum(e: u32) u32 {
    return rec(e).sum;
}

pub fn tickOf(e: u32) u32 {
    return rec(e).tick;
}

pub fn pagesOf(e: u32) u32 {
    return rec(e).count;
}

/// How far back the journal reaches from the current epoch, in ticks.
pub fn ticksBack() u32 {
    return rec(epoch).tick -% rec(base).tick;
}

pub fn slotsUsed() u32 {
    return slot_head -% slot_tail;
}
