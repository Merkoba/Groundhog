//! Service functions: the only way world threads reach mutable kernel state
//! and hardware without a software interrupt. Each one runs with interrupts
//! disabled from entry to exit and never blocks, so a saved thread context
//! is never in the middle of one.
const x86 = @import("x86.zig");
const serial = @import("serial.zig");
const rtc = @import("rtc.zig");
const paging = @import("paging.zig");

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
