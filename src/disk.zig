//! Persistence: the world on disk, crash-consistent at every instant.
//!
//! Two slots. Each holds a header (sequence number, RTC time, build ID, a
//! checksum per page and one over the header itself) followed by room for
//! every world page at a fixed position. A flush always overwrites the slot
//! the running world was NOT most recently loaded from or written to, in
//! the order: changed pages, cache flush, header, cache flush. So one
//! complete image of this world exists at every instant; a slot caught
//! mid-write fails its header or page checksums at the next boot and the
//! other one is used.
//!
//! Flushes write from the shadow (a point-in-time image) with the world
//! paused: interrupts are off for the whole flush.

const std = @import("std");
const x86 = @import("x86.zig");
const ata = @import("ata.zig");
const rtc = @import("rtc.zig");
const pit = @import("pit.zig");
const layout = @import("layout.zig");
const paging = @import("paging.zig");
const history = @import("history.zig");
const multiboot = @import("multiboot.zig");
const root = @import("world/root.zig");
const PAGE = layout.PAGE;
const PAGES = layout.WORLD_PAGES;
pub const SLOTS = history.DISK_SLOTS;
pub const HEADER_SECTORS = 48;
const SECTORS_PER_PAGE = PAGE / 512;
pub const SLOT_SECTORS = HEADER_SECTORS + PAGES * SECTORS_PER_PAGE;
pub const FORMAT_VERSION: u32 = 1;
const MAGIC = "GROUNDHG";
pub const FLAG_HOLE: u8 = 0; // not part of the world (guard page)
pub const FLAG_ZERO: u8 = 1; // all zero: its sectors are neither written nor read
pub const FLAG_DATA: u8 = 2;

pub const Header = extern struct {
    magic: [8]u8,
    format: u32,
    layout: u32,
    build_id: [20]u8,
    seq: u32,

    /// Real-time clock at the flush: "how long was I away".
    rtc: u32,

    world_ticks: u32,
    world_pages: u32,

    /// CRC32 of the whole header with this field as zero.
    header_crc: u32,

    page_crc: [PAGES]u32,
    page_flag: [PAGES]u8,
};

comptime {
    if (@sizeOf(Header) > HEADER_SECTORS * 512) @compileError("header does not fit");
}

var hdr_buf: [HEADER_SECTORS * 512]u8 align(4096) = @splat(0);

inline fn hdr() *Header {
    return @ptrCast(&hdr_buf);
}

pub const NO_SLOT: u8 = 0xFF;

pub const SlotInfo = struct {
    /// Header magic and checksum are good.
    intact: bool = false,

    /// ...and it was written by this exact kernel and layout.
    compatible: bool = false,

    seq: u32 = 0,
    rtc: u32 = 0,

    /// This slot was loaded, and the world in it panicked with no history
    /// to rewind to. Do not offer it again this boot.
    rejected: bool = false,
};

pub var slots: [SLOTS]SlotInfo = @splat(.{});

/// Slot the running world was most recently loaded from or written to.
pub var cur_slot: u8 = NO_SLOT;

pub var next_seq: u32 = 1;

/// An incompatible (or deliberately skipped) world is on the disk and is
/// being kept: nothing is written until `forget`.
pub var blocked: bool = false;

/// Ticks of probation left: a resumed world must run this long without a
/// panic before anything overwrites the older slot.
pub var probation: u32 = 0;
pub const PROBATION_TICKS = 10 * pit.HZ;

const FLUSH_EPOCHS = 20; // periodic flush every 2 s of world time
var epochs_since_flush: u32 = 0;
pub const Boot = enum { fresh, resumed, set_aside };
pub var boot_kind: Boot = .fresh;
pub var away_secs: u32 = 0;

/// True while a slot is being written. A fault in here cannot be cured by
/// rewinding.
pub var critical: bool = false;

// Statistics for the status bar and the control channel.
pub var last_seq: u32 = 0; // sequence number of the last completed flush

/// World tick of the image written by the last completed flush.
pub var last_ticks: u32 = 0;

pub var last_ok: bool = true;

/// How long the world was paused by the last flush, and how long that
/// flush took from first write to durable header.
pub var last_ms: u32 = 0;
pub var last_total_ms: u32 = 0;
pub var last_pages: u32 = 0;
pub var last_full_ms: u32 = 0;
pub var last_full_pages: u32 = 0;
pub var last_incr_ms: u32 = 0;
pub var max_incr_ms: u32 = 0;
pub var flushes: u32 = 0;
var tsc_per_ms: u64 = 1;

extern const __build_id_start: u8;
extern const __build_id_end: u8;

/// The linker's hash of this kernel image (the last 20 bytes of the note).
pub fn buildId() *const [20]u8 {
    const end = @intFromPtr(&__build_id_end);
    return @ptrFromInt(end - 20);
}

fn slotLba(slot: u8) u32 {
    return @as(u32, slot) * SLOT_SECTORS;
}

fn pageLba(slot: u8, page: usize) u32 {
    return slotLba(slot) + HEADER_SECTORS + @as(u32, @intCast(page)) * SECTORS_PER_PAGE;
}

fn headerCrc() u32 {
    const h = hdr();
    const saved = h.header_crc;
    h.header_crc = 0;
    const c = std.hash.Crc32.hash(hdr_buf[0..@sizeOf(Header)]);
    h.header_crc = saved;
    return c;
}

/// Read a slot's header into hdr_buf and classify it.
fn readHeader(slot: u8) SlotInfo {
    var info: SlotInfo = .{ .rejected = slots[slot].rejected };
    if (!ata.read(slotLba(slot), HEADER_SECTORS, &hdr_buf)) return info;
    const h = hdr();
    if (!std.mem.eql(u8, &h.magic, MAGIC)) return info;
    if (h.header_crc != headerCrc()) return info;
    info.intact = true;
    info.seq = h.seq;
    info.rtc = h.rtc;

    info.compatible = h.format == FORMAT_VERSION and h.layout == layout.LAYOUT_VERSION and
        h.world_pages == PAGES and std.mem.eql(u8, &h.build_id, buildId());

    return info;
}

/// Load a slot into the world, verifying every page. On failure the world
/// is left in an undefined state and must be replaced.
fn loadSlot(slot: u8) bool {
    const info = readHeader(slot);
    if (!info.intact or !info.compatible) return false;
    const h = hdr();

    for (0..PAGES) |p| {
        const mapped = paging.isMapped(p);

        switch (h.page_flag[p]) {
            FLAG_HOLE => if (mapped) return false,

            FLAG_ZERO => {
                if (!mapped) return false;
                @memset(paging.worldPage(p), 0);
            },

            FLAG_DATA => {
                if (!mapped) return false;
                const wp = paging.worldPage(p);
                if (!ata.read(pageLba(slot, p), SECTORS_PER_PAGE, wp)) return false;
                if (std.hash.Crc32.hash(wp) != h.page_crc[p]) return false;
            },

            else => return false,
        }
    }

    if (root.root().magic != root.MAGIC) return false;
    return true;
}

/// A slot has just been loaded into the world: start its history, mark it
/// as the current slot (in sync) and the other as entirely stale, and put
/// the world on probation.
fn adopt(slot: u8) void {
    history.reset(); // fills the shadow, clears Dirty bits, marks every slot stale
    history.stale[slot] = @splat(false);
    cur_slot = slot;
    probation = PROBATION_TICKS;
    epochs_since_flush = 0;
}

pub const Why = enum { none, probation, incompatible, nodisk };

/// Is periodic flushing held back right now, and why?
pub fn hold() Why {
    if (!ata.present) return .nodisk;
    if (blocked) return .incompatible;
    if (probation > 0) return .probation;
    return .none;
}

/// Which slot the next flush overwrites.
pub fn targetSlot() u8 {
    if (cur_slot != NO_SLOT) return 1 - cur_slot;

    // Nothing loaded or written yet: prefer a slot with nothing in it.
    if (!slots[0].intact) return 0;
    if (!slots[1].intact) return 1;
    return if (slots[0].seq <= slots[1].seq) 0 else 1;
}

/// A flush in progress. The page and header writes are done with the world
/// paused, but the two CACHE FLUSH commands can take a long time on the
/// host (an fsync each), and nothing needs to hold still while the drive
/// works on them: the pages are already written from the shadow as of one
/// epoch, and the header for that epoch is already built in hdr_buf. So a
/// periodic flush issues each CACHE FLUSH and lets the world run, checking
/// on the drive at every timer tick.
const Stage = enum { idle, data_sync, header_sync };
var stage: Stage = .idle;
var pend_target: u8 = 0;
var pend_full: bool = false;
var pend_pages: u32 = 0;
var pend_pause_tsc: u64 = 0; // time the world has been paused for this flush
var pend_start_tsc: u64 = 0;

fn tscMs(d: u64) u32 {
    return @intCast(@min(d / tsc_per_ms, 0xFFFF_FFFF));
}

fn fail() void {
    stage = .idle;
    last_ok = false;
    ata.reset();

    // The disk reported an error: assume nothing about the target slot.
    slots[pend_target].intact = false;
    history.stale[pend_target] = @splat(true);
}

/// Stage 1 (world paused): write the pages that changed since the target
/// slot was last written, build the header, issue the first CACHE FLUSH.
fn begin() bool {
    if (!ata.present or stage != .idle) return false;
    critical = true;
    defer critical = false;
    const t0 = x86.rdtsc();
    const target = targetSlot();
    const stale = &history.stale[target];
    pend_target = target;
    pend_start_tsc = t0;
    epochs_since_flush = 0;
    var full = true;
    var written: u32 = 0;
    var ok = true;

    // Data: only pages changed since this slot was last written, and never
    // the sectors of all-zero pages.
    var p: usize = 0;

    while (p < PAGES and ok) {
        if (!paging.isMapped(p)) {
            p += 1;
            continue;
        }

        if (!stale[p]) {
            full = false;
            p += 1;
            continue;
        }

        if (history.page_zero[p]) {
            stale[p] = false;
            p += 1;
            continue;
        }

        // Batch a run of consecutive pages into one command (the shadow is
        // contiguous, so a run of pages is a run of bytes).
        var run: usize = 1;
        while (run < 32 and p + run < PAGES and paging.isMapped(p + run) and stale[p + run] and !history.page_zero[p + run]) run += 1;
        ok = ata.writeFrom(pageLba(target, p), @intCast(run * SECTORS_PER_PAGE), paging.shadowPage(p), paging.shadow_phys + @as(u32, @intCast(p * PAGE)));

        if (ok) {
            // The slot's data area now holds this page as of this epoch;
            // any later change marks it stale again.
            for (p..p + run) |i| stale[i] = false;
        }

        written += @intCast(run);
        p += run;
    }

    pend_full = full;
    pend_pages = written;

    if (ok) {
        // The header for exactly this epoch, built now while the checksums
        // describe what was just written.
        const h = hdr();
        @memset(&hdr_buf, 0);
        h.magic = MAGIC.*;
        h.format = FORMAT_VERSION;
        h.layout = layout.LAYOUT_VERSION;
        h.build_id = buildId().*;
        h.seq = next_seq;
        h.rtc = rtc.now();
        const shadow_root: *const root.Root = @ptrFromInt(layout.SHADOW_BASE + layout.PAGE_ROOT * PAGE);
        h.world_ticks = shadow_root.ticks;
        h.world_pages = PAGES;

        for (0..PAGES) |i| {
            if (!paging.isMapped(i)) {
                h.page_flag[i] = FLAG_HOLE;
                h.page_crc[i] = 0;
            } else {
                h.page_flag[i] = if (history.page_zero[i]) FLAG_ZERO else FLAG_DATA;
                h.page_crc[i] = history.page_crc[i];
            }
        }

        h.header_crc = headerCrc();

        // Make the data durable before anything points at it.
        ok = ata.flushCacheStart();
    }

    pend_pause_tsc = x86.rdtsc() - t0;

    if (!ok) {
        fail();
        return false;
    }

    stage = .data_sync;
    return true;
}

/// Advance a flush in progress if the drive is ready. Stage 2 (paused):
/// write the header, issue the second CACHE FLUSH. Stage 3: commit.
fn advance() void {
    switch (stage) {
        .idle => {},

        .data_sync => {
            const done = ata.flushCacheDone() orelse return;
            critical = true;
            defer critical = false;
            const t0 = x86.rdtsc();

            // The header is what makes the new image the current one.
            // (hdr_buf is in the identity-mapped kernel image: virtual == physical.)
            const ok = done and ata.writeFrom(slotLba(pend_target), HEADER_SECTORS, &hdr_buf, @intFromPtr(&hdr_buf)) and ata.flushCacheStart();
            pend_pause_tsc += x86.rdtsc() - t0;
            if (!ok) return fail();
            stage = .header_sync;
        },

        .header_sync => {
            const done = ata.flushCacheDone() orelse return;
            if (!done) return fail();
            critical = true;
            defer critical = false;
            stage = .idle;
            slots[pend_target] = .{ .intact = true, .compatible = true, .seq = next_seq, .rtc = hdr().rtc };
            cur_slot = pend_target;
            last_seq = next_seq;
            last_ticks = hdr().world_ticks;
            next_seq += 1;
            flushes += 1;
            last_ok = true;
            last_pages = pend_pages;
            last_ms = tscMs(pend_pause_tsc);
            last_total_ms = tscMs(x86.rdtsc() - pend_start_tsc);

            if (pend_full) {
                last_full_ms = last_ms;
                last_full_pages = pend_pages;
            } else {
                last_incr_ms = last_ms;
                if (last_ms > max_incr_ms) max_incr_ms = last_ms;
            }
        },
    }
}

/// Drive a flush in progress to completion, waiting for the drive (the
/// world stays paused: the caller has interrupts off).
fn finish() void {
    var spins: u32 = 0;

    while (stage != .idle) : (spins += 1) {
        advance();
        if (spins > 400_000_000) fail();
    }
}

/// A complete flush, start to finish, with the world paused throughout.
/// Returns false if the disk failed; the previous image is intact either
/// way.
pub fn flush() bool {
    if (!ata.present) return false;
    finish();
    const t0 = x86.rdtsc();
    if (!begin()) return false;
    finish();

    if (last_ok) {
        // Synchronous: the world was paused for all of it.
        last_ms = tscMs(x86.rdtsc() - t0);
        last_total_ms = last_ms;
    }

    return last_ok;
}

/// Give up on a flush in progress without touching the disk again (panic
/// path). The target slot keeps its old header over partly new pages, so
/// it fails its checksums at the next boot; the other slot is intact.
pub fn abandon() void {
    if (stage != .idle) {
        stage = .idle;
        slots[pend_target].intact = false;
    }
}

pub fn tscPerMs() u64 {
    return tsc_per_ms;
}

/// A resumed world that panics starts its ten quiet seconds again.
pub fn restartProbation() void {
    if (probation > 0) probation = PROBATION_TICKS;
}

pub fn pending() bool {
    return stage != .idle;
}

/// Called after each periodic snapshot: start a flush every couple of
/// seconds, unless flushing is held back.
pub fn afterSnapshot() void {
    epochs_since_flush += 1;
    if (epochs_since_flush >= FLUSH_EPOCHS and hold() == .none and stage == .idle) _ = begin();
}

/// Called on every timer tick while time runs.
pub fn tick() void {
    if (probation > 0) probation -= 1;
    advance();
}

/// Time has just been stopped at the present: the disk should hold the
/// present (unless flushing is held back).
pub fn onStop() void {
    if (hold() == .none) {
        _ = flush();
    } else {
        finish();
    }
}

/// An explicit request (`sync`, control channel) ends probation at once.
pub const SyncResult = enum(u32) { ok = 0, failed = 1, incompatible = 2, nodisk = 3 };

pub fn sync() SyncResult {
    if (!ata.present) return .nodisk;
    if (blocked) return .incompatible;
    probation = 0;
    return if (flush()) .ok else .failed;
}

/// Destroy a slot's header so it can never be loaded again.
fn invalidate(slot: u8) void {
    @memset(&hdr_buf, 0);
    _ = ata.write(slotLba(slot), HEADER_SECTORS, &hdr_buf);
    _ = ata.flushCache();
    slots[slot] = .{};
}

/// `forget`: the fresh world that has just been created becomes the one on
/// disk. First flush it (with the next sequence number), and only then
/// invalidate the other slot: a kill in between boots one world or the
/// other, whole.
pub fn forget() bool {
    blocked = false;
    probation = 0;
    if (!ata.present) return false;
    if (!flush()) return false;
    critical = true;
    invalidate(1 - cur_slot);
    critical = false;
    return true;
}

/// Load the slot the running world was not loaded from or written to (the
/// older image), at run time. A new timeline. Returns false if that slot
/// has no loadable image; the world is then garbage and must be replaced.
pub fn loadOlder() bool {
    finish();
    const slot = targetSlot();
    if (!loadSlot(slot)) return false;
    history.gen += 1;
    away_secs = rtc.now() -| slots[slot].rtc;
    adopt(slot);
    return true;
}

/// Is there an older image worth offering?
pub fn olderAvailable() bool {
    if (!ata.present or cur_slot == NO_SLOT) return false;
    const s = slots[1 - cur_slot];
    return s.intact and s.compatible and !s.rejected;
}

/// The world loaded from the current slot panicked with nothing to rewind
/// to: do not offer that slot again.
pub fn rejectCurrent() void {
    if (cur_slot != NO_SLOT) slots[cur_slot].rejected = true;
}

/// A fresh world was started at run time over the user's objections to the
/// old one (panic prompt): it runs unpersisted until `forget`, like a
/// mismatch, if there is anything on the disk to keep.
pub fn blockForFresh() void {
    cur_slot = NO_SLOT;
    probation = 0;
    blocked = ata.present and (slots[0].intact or slots[1].intact);
}

pub const BootResult = struct { kind: Boot, slot: u8, seq: u32, away: u32, mismatch: bool };

/// Decide what this boot starts from. Returns true if a world was loaded;
/// otherwise the caller creates a fresh one.
pub fn boot() BootResult {
    tsc_per_ms = pit.calibrateTscPerMs();
    ata.init();
    var res: BootResult = .{ .kind = .fresh, .slot = NO_SLOT, .seq = 0, .away = 0, .mismatch = false };

    if (!ata.present or ata.sectors < SLOTS * SLOT_SECTORS) {
        ata.present = false;
        return res;
    }

    // Sequence numbers only go up: continue from the highest one in any
    // intact header, even one we will not or cannot load.
    var max_seq: u32 = 0;
    var any_intact = false;
    var any_incompatible = false;

    for (0..SLOTS) |s| {
        slots[s] = readHeader(@intCast(s));

        if (slots[s].intact) {
            any_intact = true;
            if (slots[s].seq > max_seq) max_seq = slots[s].seq;
            if (!slots[s].compatible) any_incompatible = true;
        }
    }

    next_seq = max_seq + 1;
    const want_fresh = multiboot.hasWord("fresh");
    const want_old = multiboot.hasWord("oldslot");

    if (!want_fresh) {
        // Newest first; `oldslot` turns the order round.
        var order: [SLOTS]u8 = .{ 0, 1 };
        const newer_is_1 = slots[1].seq > slots[0].seq;
        if (newer_is_1 != want_old) order = .{ 1, 0 };

        for (order) |s| {
            if (!slots[s].intact or !slots[s].compatible) continue;

            if (loadSlot(s)) {
                const now = rtc.now();
                res = .{ .kind = .resumed, .slot = s, .seq = slots[s].seq, .away = now -| slots[s].rtc, .mismatch = false };
                adopt(s);
                boot_kind = .resumed;
                away_secs = res.away;
                return res;
            }

            // Header was fine but the pages were not: a flush was cut
            // short. This slot is fair game for the next flush.
            slots[s].compatible = false;
            slots[s].intact = false;
        }
    }

    // No world loaded. If the disk holds a world we could not or were told
    // not to use, keep it: run unpersisted until `forget`.
    if (any_incompatible or (want_fresh and any_intact)) {
        blocked = true;
        res.kind = .set_aside;
        res.mismatch = any_incompatible;
        boot_kind = .set_aside;
    }

    return res;
}
