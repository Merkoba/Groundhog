//! The status bar: row 24 of the hardware screen. It belongs to the kernel,
//! is not part of the world, and does not rewind.
const vga = @import("vga.zig");
const fmt = @import("fmt.zig");
const root = @import("world/root.zig");

pub fn draw() void {
    var b: [96]u8 = undefined;
    const t = root.root().ticks;
    const s = fmt.buf(&b, " GROUNDHOG | world {d}:{d:0>2}:{d:0>2}", .{ t / 360000, (t / 6000) % 60, (t / 100) % 60 });
    vga.rowText(vga.STATUS_ROW, s, 0x70);
}
