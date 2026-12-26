//! Service functions: the only way world threads reach mutable kernel state
//! and hardware without a software interrupt. Each one runs with interrupts
//! disabled from entry to exit and never blocks, so a saved thread context
//! is never in the middle of one.

const x86 = @import("x86.zig");
const serial = @import("serial.zig");
const rtc = @import("rtc.zig");
const paging = @import("paging.zig");
const history = @import("history.zig");

/// Mirror console output to COM1.
pub fn serialWrite(text: []const u8) void {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);

    for (text) |c| {
        if (c == 0x08) serial.write("\x08 \x08") else serial.write(&.{c});
    }
}

/// Wall-clock time in seconds since 1970. Never rewinds.
pub fn rtcNow() u32 {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    return rtc.now();
}

pub const civil = rtc.civil;
pub const MemInfo = struct { mapped_pages: u32 };

pub fn memInfo() MemInfo {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    return .{ .mapped_pages = paging.mappedPages() };
}

pub const HistStats = struct {
    epoch: u32,
    base: u32,
    gen: u32,
    slots_used: u32,
    slots: u32,
    last_dirty: u32,
    ticks_back: u32,
};

pub fn historyStats() HistStats {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);

    return .{
        .epoch = history.epoch,
        .base = history.base,
        .gen = history.gen,
        .slots_used = history.slotsUsed(),
        .slots = history.SLOTS,
        .last_dirty = history.last_dirty,
        .ticks_back = history.ticksBack(),
    };
}

pub const HistEntry = struct { epoch: u32, tick: u32, pages: u32 };

/// The newest epochs, newest first. Returns how many were written.
pub fn historyList(out: []HistEntry) usize {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    var n: usize = 0;
    var e = history.epoch;

    while (n < out.len) : (n += 1) {
        out[n] = .{ .epoch = e, .tick = history.tickOf(e), .pages = history.pagesOf(e) };

        if (e == history.base) {
            n += 1;
            break;
        }

        e -= 1;
    }

    return n;
}
