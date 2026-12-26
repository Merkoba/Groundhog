//! ATA on the legacy primary IDE channel, polled, LBA28, master only.
//! Reads use PIO. Writes use bus-master DMA when the controller offers it
//! (QEMU's PIIX3 does), because under KVM every word of a PIO write is its
//! own trip into the emulator (about 2 ms per sector, measured), and the
//! world is paused while its pages are written. PIO writes remain as the
//! fallback. Only the kernel's flush and load code calls this, never a
//! world thread.

const x86 = @import("x86.zig");
const IO = 0x1F0;
const CTL = 0x3F6;
const ST_ERR = 0x01;
const ST_DRQ = 0x08;
const ST_DF = 0x20;
const ST_BSY = 0x80;
pub var present: bool = false;
pub var sectors: u32 = 0;

/// CACHE FLUSH commands issued and completed since boot. Lets a test check
/// that the data-flush-header-flush ordering really sends them.
pub var cache_flushes: u32 = 0;

pub var sectors_written: u32 = 0;

/// I/O base of the bus-master registers for the primary channel (0: none).
pub var bm_base: u16 = 0;

const Prd = extern struct { addr: u32, count: u16, flags: u16 };

/// Physical region descriptors for one DMA transfer (at most 128 KiB, in
/// pieces that do not cross a 64 KiB boundary).
var prdt: [8]Prd align(64) = @splat(.{ .addr = 0, .count = 0, .flags = 0 });

const SPIN_LIMIT = 20_000_000;

fn delay400ns() void {
    for (0..4) |_| _ = x86.inb(CTL);
}

/// Burn a little time without leaving the guest. Polling the status port
/// in a tight loop makes every iteration a trip into the emulator, which
/// starves the emulator thread that would complete the request we are
/// waiting for; a short pause between polls is much faster overall.
fn relax() void {
    var i: u32 = 0;
    while (i < 200) : (i += 1) asm volatile ("pause");
}

fn waitNotBusy() bool {
    var i: u32 = 0;

    while (i < SPIN_LIMIT) : (i += 1) {
        if (x86.inb(IO + 7) & ST_BSY == 0) return true;
        relax();
    }

    return false;
}

fn waitDrq() bool {
    var i: u32 = 0;

    while (i < SPIN_LIMIT) : (i += 1) {
        const st = x86.inb(IO + 7);

        if (st & ST_BSY != 0) {
            relax();
            continue;
        }

        if (st & (ST_ERR | ST_DF) != 0) return false;
        if (st & ST_DRQ != 0) return true;
    }

    return false;
}

pub fn init() void {
    present = false;
    x86.outb(CTL, 0x02); // no interrupts: we poll
    x86.outb(IO + 6, 0xE0);
    delay400ns();
    x86.outb(IO + 2, 0);
    x86.outb(IO + 3, 0);
    x86.outb(IO + 4, 0);
    x86.outb(IO + 5, 0);
    x86.outb(IO + 7, 0xEC); // IDENTIFY
    delay400ns();
    const st = x86.inb(IO + 7);
    if (st == 0 or st == 0xFF) return;
    if (!waitNotBusy()) return;
    if (x86.inb(IO + 4) != 0 or x86.inb(IO + 5) != 0) return; // not ATA
    if (!waitDrq()) return;
    var id: [512]u8 align(2) = undefined;
    x86.insw(IO, &id, 256);
    sectors = @as(u32, id[120]) | (@as(u32, id[121]) << 8) | (@as(u32, id[122]) << 16) | (@as(u32, id[123]) << 24);
    present = sectors != 0;
    const dma_capable = id[99] & 0x01 != 0; // word 49 bit 8
    if (present and dma_capable) findBusMaster();
}

fn pciRead(dev: u32, func: u32, reg: u32) u32 {
    x86.outl(0xCF8, 0x8000_0000 | (dev << 11) | (func << 8) | (reg & 0xFC));
    return x86.inl(0xCFC);
}

fn pciWrite(dev: u32, func: u32, reg: u32, val: u32) void {
    x86.outl(0xCF8, 0x8000_0000 | (dev << 11) | (func << 8) | (reg & 0xFC));
    x86.outl(0xCFC, val);
}

/// Look on PCI bus 0 for an IDE controller with bus-master registers and
/// switch bus mastering on.
fn findBusMaster() void {
    var dev: u32 = 0;

    while (dev < 32) : (dev += 1) {
        var func: u32 = 0;

        while (func < 8) : (func += 1) {
            const id = pciRead(dev, func, 0x00);
            if (id & 0xFFFF == 0xFFFF) continue;
            if (pciRead(dev, func, 0x08) >> 16 != 0x0101) continue; // class: IDE
            const bar4 = pciRead(dev, func, 0x20);
            if (bar4 & 1 == 0 or bar4 & 0xFFFC == 0) continue;
            pciWrite(dev, func, 0x04, pciRead(dev, func, 0x04) | 0x05); // I/O + bus master
            bm_base = @intCast(bar4 & 0xFFFC);
            x86.outb(bm_base, 0);
            return;
        }
    }
}

/// Abandon whatever command may have been half-issued (soft reset).
pub fn reset() void {
    if (!present) return;
    x86.outb(CTL, 0x06);
    delay400ns();
    x86.outb(CTL, 0x02);
    delay400ns();
    _ = waitNotBusy();
}

/// Wait for the drive to finish whatever it was doing (after a flush has
/// been abandoned mid-command).
pub fn settle() void {
    if (present) _ = waitNotBusy();
}

fn setup(lba: u32, count: u32, cmd: u8) bool {
    if (!waitNotBusy()) return false;
    x86.outb(IO + 6, 0xE0 | @as(u8, @truncate((lba >> 24) & 0x0F)));
    delay400ns();
    x86.outb(IO + 2, @truncate(count)); // 0 means 256
    x86.outb(IO + 3, @truncate(lba));
    x86.outb(IO + 4, @truncate(lba >> 8));
    x86.outb(IO + 5, @truncate(lba >> 16));
    x86.outb(IO + 7, cmd);
    return true;
}

/// Read `count` sectors (1..256) into `buf`.
pub fn read(lba: u32, count: u32, buf: [*]u8) bool {
    if (!present or count == 0 or count > 256 or lba + count > sectors) return false;
    if (!setup(lba, count, 0x20)) return false;
    var i: u32 = 0;

    while (i < count) : (i += 1) {
        if (!waitDrq()) return false;
        x86.insw(IO, buf + i * 512, 256);
    }

    return true;
}

/// Write `count` sectors (1..256) from `buf`.
pub fn write(lba: u32, count: u32, buf: [*]const u8) bool {
    if (!present or count == 0 or count > 256 or lba + count > sectors) return false;
    if (!setup(lba, count, 0x30)) return false;
    var i: u32 = 0;

    while (i < count) : (i += 1) {
        if (!waitDrq()) return false;
        x86.outsw(IO, buf + i * 512, 256);
    }

    if (!waitNotBusy()) return false;
    if (x86.inb(IO + 7) & (ST_ERR | ST_DF) != 0) return false;
    sectors_written += count;
    return true;
}

/// Write `count` sectors (1..256) straight from physical memory at `phys`
/// by bus-master DMA, polled. Falls back to PIO (`virt`) without it.
pub fn writeFrom(lba: u32, count: u32, virt: [*]const u8, phys: u32) bool {
    if (bm_base == 0) return write(lba, count, virt);
    if (!present or count == 0 or count > 256 or lba + count > sectors) return false;

    // Describe the buffer, split at 64 KiB boundaries.
    var addr = phys;
    var left: u32 = count * 512;
    var n: usize = 0;

    while (left > 0) : (n += 1) {
        if (n == prdt.len) return false;
        const room = 0x10000 - (addr & 0xFFFF);
        const len = @min(left, room);
        prdt[n] = .{ .addr = addr, .count = @truncate(len), .flags = 0 }; // 0x10000 truncates to 0 = 64 KiB
        addr += len;
        left -= len;
    }

    prdt[n - 1].flags = 0x8000; // end of table
    if (!waitNotBusy()) return false;
    x86.outb(bm_base, 0); // stop; direction: memory -> disk
    x86.outb(bm_base + 2, x86.inb(bm_base + 2) | 0x06); // clear error and interrupt
    x86.outl(bm_base + 4, @intFromPtr(&prdt));
    x86.outb(IO + 6, 0xE0 | @as(u8, @truncate((lba >> 24) & 0x0F)));
    delay400ns();
    x86.outb(IO + 2, @truncate(count));
    x86.outb(IO + 3, @truncate(lba));
    x86.outb(IO + 4, @truncate(lba >> 8));
    x86.outb(IO + 5, @truncate(lba >> 16));
    x86.outb(IO + 7, 0xCA); // WRITE DMA
    x86.outb(bm_base, 0x01); // go
    var ok = false;
    var i: u32 = 0;

    while (i < SPIN_LIMIT) : (i += 1) {
        const bst = x86.inb(bm_base + 2);
        if (bst & 0x02 != 0) break; // DMA error

        if (bst & 0x01 == 0 or bst & 0x04 != 0) {
            // Transfer finished: the drive must agree.
            const st = x86.inb(IO + 7);

            if (st & ST_BSY != 0) {
                relax();
                continue;
            }

            ok = st & (ST_ERR | ST_DF | ST_DRQ) == 0;
            break;
        }

        relax();
    }

    x86.outb(bm_base, 0);
    x86.outb(bm_base + 2, x86.inb(bm_base + 2) | 0x06);
    if (ok) sectors_written += count;
    return ok;
}

/// Issue CACHE FLUSH: ask the drive to put everything it has accepted
/// onto stable storage. Does not wait; poll flushCacheDone().
pub fn flushCacheStart() bool {
    if (!present) return false;
    if (!waitNotBusy()) return false;
    x86.outb(IO + 6, 0xE0);
    delay400ns();
    x86.outb(IO + 7, 0xE7);
    delay400ns();
    return true;
}

/// null while the drive is still busy with the cache flush; afterwards
/// whether it succeeded.
pub fn flushCacheDone() ?bool {
    const st = x86.inb(IO + 7);
    if (st & ST_BSY != 0) return null;
    if (st & (ST_ERR | ST_DF) != 0) return false;
    cache_flushes += 1;
    return true;
}

/// CACHE FLUSH, waiting for it to complete.
pub fn flushCache() bool {
    if (!flushCacheStart()) return false;
    var i: u32 = 0;

    while (i < SPIN_LIMIT) : (i += 1) {
        if (flushCacheDone()) |ok| return ok;
    }

    return false;
}
