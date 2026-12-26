//! 8259 interrupt controllers, remapped to vectors 0x20..0x2F.

const x86 = @import("x86.zig");
pub const VEC_BASE = 0x20;

pub fn init() void {
    x86.outb(0x20, 0x11);
    x86.ioWait();
    x86.outb(0xA0, 0x11);
    x86.ioWait();
    x86.outb(0x21, VEC_BASE);
    x86.ioWait();
    x86.outb(0xA1, VEC_BASE + 8);
    x86.ioWait();
    x86.outb(0x21, 0x04);
    x86.ioWait();
    x86.outb(0xA1, 0x02);
    x86.ioWait();
    x86.outb(0x21, 0x01);
    x86.ioWait();
    x86.outb(0xA1, 0x01);
    x86.ioWait();

    // Unmask timer (0), keyboard (1), cascade (2), COM1 (4).
    x86.outb(0x21, 0xE8);
    x86.outb(0xA1, 0xFF);
}

pub fn eoi(irq: u8) void {
    if (irq >= 8) x86.outb(0xA0, 0x20);
    x86.outb(0x20, 0x20);
}

/// True if the given IRQ line is really in service (not a spurious 7/15).
pub fn inService(irq: u8) bool {
    if (irq < 8) {
        x86.outb(0x20, 0x0B);
        return x86.inb(0x20) & (@as(u8, 1) << @intCast(irq)) != 0;
    }

    x86.outb(0xA0, 0x0B);
    return x86.inb(0xA0) & (@as(u8, 1) << @intCast(irq - 8)) != 0;
}
