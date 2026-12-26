//! COM1: polled output, interrupt-driven input.

const x86 = @import("x86.zig");
const COM1 = 0x3F8;

/// Column tracking so kernel replies can always start on a fresh line.
var column: u32 = 0;

pub fn init() void {
    x86.outb(COM1 + 1, 0x00); // no interrupts while configuring
    x86.outb(COM1 + 3, 0x80); // DLAB
    x86.outb(COM1 + 0, 0x01); // 115200 baud
    x86.outb(COM1 + 1, 0x00);
    x86.outb(COM1 + 3, 0x03); // 8N1
    x86.outb(COM1 + 2, 0x07); // FIFO on, cleared, 1-byte trigger
    x86.outb(COM1 + 4, 0x0B); // DTR, RTS, OUT2 (gates the IRQ)
    x86.outb(COM1 + 1, 0x01); // interrupt on received data
    _ = x86.inb(COM1);
    _ = x86.inb(COM1 + 2);
    column = 0;
}

pub fn putByte(c: u8) void {
    var spins: u32 = 0;

    while (x86.inb(COM1 + 5) & 0x20 == 0) : (spins += 1) {
        if (spins > 1_000_000) break; // never hang the kernel on a dead UART
    }

    x86.outb(COM1, c);
    if (c == '\n') column = 0 else if (c != '\r') column += 1;
}

pub fn write(s: []const u8) void {
    for (s) |c| {
        if (c == '\n') putByte('\r');
        putByte(c);
    }
}

/// Make sure the next thing written starts at the beginning of a line.
pub fn freshLine() void {
    if (column != 0) write("\n");
}

/// Non-blocking read of one received byte.
pub fn poll() ?u8 {
    if (x86.inb(COM1 + 5) & 0x01 == 0) return null;
    return x86.inb(COM1);
}
