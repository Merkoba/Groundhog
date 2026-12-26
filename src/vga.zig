//! The hardware text screen (80x25). Nothing in the world writes here: the
//! kernel projects the world's virtual screen onto rows 0..23 and owns row
//! 24 (the status bar) outright. A shadow copy of what is on the glass lets
//! the repaint touch only cells that changed.

const x86 = @import("x86.zig");
pub const COLS = 80;
pub const ROWS = 25;
pub const WORLD_ROWS = 24;
pub const STATUS_ROW = 24;
const mem: *volatile [ROWS * COLS]u16 = @ptrFromInt(0xB8000);
var glass: [ROWS * COLS]u16 = @splat(0);
var cursor_shown: u32 = 0xFFFF_FFFF;

pub fn init() void {
    for (&glass, 0..) |*c, i| {
        c.* = 0x0720;
        mem[i] = 0x0720;
    }

    // Cursor shape: underline, enabled.
    x86.outb(0x3D4, 0x0A);
    x86.outb(0x3D5, 13);
    x86.outb(0x3D4, 0x0B);
    x86.outb(0x3D5, 14);
    cursor_shown = 0xFFFF_FFFF;
}

inline fn put(i: usize, v: u16) void {
    if (glass[i] != v) {
        glass[i] = v;
        mem[i] = v;
    }
}

/// Repaint rows 0..23 from a virtual screen buffer.
pub fn blit(src: *const [WORLD_ROWS * COLS]u16) void {
    for (src, 0..) |v, i| put(i, v);
}

/// Move the hardware cursor (pos = row * 80 + col; >= 2000 hides it).
pub fn setCursor(pos: u32) void {
    if (pos == cursor_shown) return;
    cursor_shown = pos;
    const p: u16 = if (pos >= ROWS * COLS) 0x07D0 else @intCast(pos);
    x86.outb(0x3D4, 0x0F);
    x86.outb(0x3D5, @truncate(p));
    x86.outb(0x3D4, 0x0E);
    x86.outb(0x3D5, @truncate(p >> 8));
}

/// Write text on one row, padding with spaces to the end of the row.
pub fn rowText(row: usize, text: []const u8, attr: u8) void {
    var col: usize = 0;

    while (col < COLS) : (col += 1) {
        const ch: u8 = if (col < text.len) text[col] else ' ';
        put(row * COLS + col, (@as(u16, attr) << 8) | ch);
    }
}

/// Write one cell directly (status bar segments, panic screen).
pub fn putAt(row: usize, col: usize, ch: u8, attr: u8) void {
    if (row < ROWS and col < COLS) put(row * COLS + col, (@as(u16, attr) << 8) | ch);
}

/// What is on the glass right now, as a character (for screen dumps).
pub fn charAt(row: usize, col: usize) u8 {
    return @truncate(glass[row * COLS + col]);
}

/// Forget the cache and force every cell to be rewritten on the next blit.
pub fn invalidate() void {
    for (&glass, 0..) |*c, i| {
        c.* = mem[i];
    }

    cursor_shown = 0xFFFF_FFFF;
}
