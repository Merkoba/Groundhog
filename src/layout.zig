//! The fixed memory layout. None of this changes after boot: the world's
//! page mappings are part of the kernel, not the world, so they must never
//! depend on what programs do.

const build_options = @import("build_options");
pub const PAGE = 4096;

/// The world: one contiguous region at one virtual address, mapped once.
pub const WORLD_BASE: usize = 0x4000_0000;
pub const WORLD_PAGES = 4096; // 16 MiB
pub const WORLD_SIZE = WORLD_PAGES * PAGE;

/// The shadow: the world as it was at the last epoch.
pub const SHADOW_BASE: usize = 0x5000_0000;

/// The journal: epoch records, slot table and page pre-images.
pub const JOURNAL_BASE: usize = 0x6000_0000;
pub const JOURNAL_MB: usize = build_options.journal_mb;
pub const JOURNAL_SLOTS: usize = JOURNAL_MB * 256; // one 4 KiB page each

/// Bump this whenever the meaning of the world's bytes or the disk format
/// changes in a way the build ID would not catch.
pub const LAYOUT_VERSION: u32 = 1;

// Pages of the world, in order:
pub const PAGE_ROOT = 0; //      hot: clock, thread table, program counters
pub const PAGE_SCREEN = 1; //    the virtual text screen
pub const PAGE_COLD = 2; //      input queue, shell state, heap metadata, ...
pub const COLD_PAGES = 14;
pub const PAGE_STACKS = 16; //   thread stack slots
pub const MAX_THREADS = 16;
pub const STACK_SLOT_PAGES = 16; // 1 guard page (never mapped) + 15 stack pages
pub const PAGE_HEAP = PAGE_STACKS + MAX_THREADS * STACK_SLOT_PAGES;
pub const HEAP_PAGES = WORLD_PAGES - PAGE_HEAP;

pub const HEAP_START: usize = WORLD_BASE + PAGE_HEAP * PAGE;
pub const HEAP_END: usize = WORLD_BASE + WORLD_SIZE;

/// Holes in the world: the guard page below each stack slot. They are never
/// mapped, belong to nobody, and are skipped by snapshots, checksums and
/// the disk image alike.
pub fn isHole(page: usize) bool {
    if (page < PAGE_STACKS or page >= PAGE_HEAP) return false;
    return (page - PAGE_STACKS) % STACK_SLOT_PAGES == 0;
}

pub fn stackBottom(slot: usize) usize {
    return WORLD_BASE + (PAGE_STACKS + slot * STACK_SLOT_PAGES + 1) * PAGE;
}

pub fn stackTop(slot: usize) usize {
    return WORLD_BASE + (PAGE_STACKS + (slot + 1) * STACK_SLOT_PAGES) * PAGE;
}

/// An address that is guaranteed never to be mapped (used by `crash smash`).
pub const UNMAPPED_ADDR: usize = 0xDEAD_0000;
