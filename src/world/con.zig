//! The console: the world's virtual screen. Row 0 is the tray (one fixed
//! slot per background program), rows 1..23 belong to the foreground
//! program. Row 24 is the kernel's status bar and is not in the world.

const std = @import("std");
const x86 = @import("../x86.zig");
const svc = @import("../svc.zig");
const root = @import("root.zig");
pub const COLS = root.COLS;
pub const FIRST = 1;
pub const LAST = root.ROWS - 1;
pub const ATTR: u8 = 0x07;
pub const TRAY_ATTR: u8 = 0x1F;
const BLANK: u16 = (@as(u16, ATTR) << 8) | ' ';

inline fn cells() *[root.ROWS * COLS]u16 {
    return &root.screen().cells;
}

/// Called once for a fresh world.
pub fn init() void {
    const s = root.screen();
    for (&s.cells, 0..) |*c, i| c.* = if (i < COLS) (@as(u16, TRAY_ATTR) << 8) | ' ' else BLANK;
    s.row = FIRST;
    s.col = 0;
    s.cursor_on = true;
}

fn scroll() void {
    const c = cells();
    std.mem.copyForwards(u16, c[FIRST * COLS .. LAST * COLS], c[(FIRST + 1) * COLS .. (LAST + 1) * COLS]);
    for (c[LAST * COLS ..]) |*x| x.* = BLANK;
}

fn putRaw(ch: u8) void {
    const s = root.screen();

    switch (ch) {
        '\n' => {
            s.col = 0;
            s.row += 1;
        },

        0x08 => {
            if (s.col > 0) {
                s.col -= 1;
            } else if (s.row > FIRST) {
                s.row -= 1;
                s.col = COLS - 1;
            } else return;

            s.cells[@as(usize, s.row) * COLS + s.col] = BLANK;
        },

        else => {
            s.cells[@as(usize, s.row) * COLS + s.col] = (@as(u16, ATTR) << 8) | ch;
            s.col += 1;

            if (s.col == COLS) {
                s.col = 0;
                s.row += 1;
            }
        },
    }

    if (s.row > LAST) {
        scroll();
        s.row = LAST;
    }
}

/// Write text at the cursor (scrolling rows 1..23) and mirror it to COM1.
pub fn write(text: []const u8) void {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    for (text) |ch| putRaw(ch);
    svc.serialWrite(text);
}

pub fn print(comptime f: []const u8, args: anytype) void {
    var b: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    w.print(f, args) catch {};
    write(w.buffered());
}

/// Clear rows 1..23 and home the cursor.
pub fn clear() void {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    const s = root.screen();
    for (s.cells[FIRST * COLS ..]) |*x| x.* = BLANK;
    s.row = FIRST;
    s.col = 0;
}

pub fn showCursor(on: bool) void {
    root.screen().cursor_on = on;
}

pub fn moveCursor(row: usize, col: usize) void {
    const s = root.screen();
    s.row = @intCast(@min(@max(row, FIRST), LAST));
    s.col = @intCast(@min(col, COLS - 1));
}

/// Put one character at a position in rows 1..23 (no serial mirror).
pub fn putAt(row: usize, col: usize, ch: u8, attr: u8) void {
    if (row < FIRST or row > LAST or col >= COLS) return;
    cells()[row * COLS + col] = (@as(u16, attr) << 8) | ch;
}

/// Write a string at a position, clipped to the row, padded to `width`.
pub fn textAt(row: usize, col: usize, text: []const u8, attr: u8, width: usize) void {
    var i: usize = 0;

    while (i < width or i < text.len) : (i += 1) {
        putAt(row, col + i, if (i < text.len) text[i] else ' ', attr);
    }
}

pub fn printAt(row: usize, col: usize, attr: u8, width: usize, comptime f: []const u8, args: anytype) void {
    var b: [160]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    w.print(f, args) catch {};
    textAt(row, col, w.buffered(), attr, width);
}

/// Draw text in a tray slot (row 0). Background programs draw only here.
pub fn tray(slot: u8, text: []const u8) void {
    if (slot >= root.TRAY_SLOTS) return;
    const c = cells();
    const base = @as(usize, slot) * root.TRAY_WIDTH;

    for (0..root.TRAY_WIDTH) |i| {
        const ch: u8 = if (i == 0) ' ' else if (i - 1 < text.len and i < root.TRAY_WIDTH - 1) text[i - 1] else ' ';
        c[base + i] = (@as(u16, TRAY_ATTR) << 8) | ch;
    }
}

pub fn trayPrint(slot: u8, comptime f: []const u8, args: anytype) void {
    var b: [40]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    w.print(f, args) catch {};
    tray(slot, w.buffered());
}
