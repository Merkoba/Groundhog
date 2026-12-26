//! The notepad. There is no save command and never will be: the text lives
//! in the world, so it is simply still there, after Esc, after a rewind,
//! after the power goes out.

const std = @import("std");
const root = @import("root.zig");
const con = @import("con.zig");
const sys = @import("sys.zig");
const heap = @import("heap.zig");
const keymap = @import("../keymap.zig");
const Key = keymap.Key;
const CAP = 8192;
const TEXT_TOP = 2; // first text row
const TEXT_ROWS = 21; // rows 2..22
const STATUS_ROW = 23;
const TITLE: u8 = 0x70;
const COLS = con.COLS;

fn np() *root.Notepad {
    return &root.cold().notepad;
}

/// Visual position of a buffer offset: lines break at '\n' and wrap at 80.
const Pos = struct { row: u32, col: u32 };

fn posOf(buf: []const u8, offset: usize) Pos {
    var row: u32 = 0;
    var col: u32 = 0;

    for (buf[0..offset]) |c| {
        if (c == '\n') {
            row += 1;
            col = 0;
        } else {
            col += 1;

            if (col == COLS) {
                row += 1;
                col = 0;
            }
        }
    }

    return .{ .row = row, .col = col };
}

/// Buffer offset closest to a visual position.
fn offsetAt(buf: []const u8, want_row: u32, want_col: u32) usize {
    var row: u32 = 0;
    var col: u32 = 0;

    for (buf, 0..) |c, i| {
        if (row == want_row and col >= want_col) return i;

        if (c == '\n') {
            if (row == want_row) return i;
            row += 1;
            col = 0;
        } else {
            col += 1;

            if (col == COLS) {
                if (row == want_row) return i;
                row += 1;
                col = 0;
            }
        }
    }

    return buf.len;
}

fn draw() void {
    const n = np();
    const buf = n.buf.?[0..n.len];
    const cur = posOf(buf, n.cursor);
    if (cur.row < n.top_line) n.top_line = cur.row;
    if (cur.row >= n.top_line + TEXT_ROWS) n.top_line = cur.row - TEXT_ROWS + 1;
    con.textAt(1, 0, " notepad - there is no save; it is simply still here            Esc: shell", TITLE, COLS);
    var row: u32 = 0;
    var col: u32 = 0;
    var screen_row: usize = TEXT_TOP;

    // Clear the text area, then lay the visible part out.
    while (screen_row < TEXT_TOP + TEXT_ROWS) : (screen_row += 1) con.textAt(screen_row, 0, "", con.ATTR, COLS);

    for (buf) |c| {
        if (row >= n.top_line + TEXT_ROWS) break;

        if (c == '\n') {
            row += 1;
            col = 0;
            continue;
        }

        if (row >= n.top_line) con.putAt(TEXT_TOP + row - n.top_line, col, c, con.ATTR);
        col += 1;

        if (col == COLS) {
            row += 1;
            col = 0;
        }
    }

    const ticks = root.root().ticks;

    if (n.notice_secs != 0 and ticks -% n.notice_until > 0x8000_0000) {
        con.printAt(STATUS_ROW, 0, TITLE, COLS, " You were away for {d} s. Nothing was lost; nothing ever is.", .{n.notice_secs});
    } else {
        n.notice_secs = 0;
        con.printAt(STATUS_ROW, 0, TITLE, COLS, " {d} of {d} characters | line {d}, column {d}", .{ n.len, n.cap, cur.row + 1, cur.col + 1 });
    }

    con.moveCursor(TEXT_TOP + cur.row - n.top_line, cur.col);
}

fn insert(c: u8) void {
    const n = np();
    if (n.len >= n.cap) return;
    const buf = n.buf.?;
    std.mem.copyBackwards(u8, buf[n.cursor + 1 .. n.len + 1], buf[n.cursor..n.len]);
    buf[n.cursor] = c;
    n.len += 1;
    n.cursor += 1;
}

fn backspace() void {
    const n = np();
    if (n.cursor == 0) return;
    const buf = n.buf.?;
    std.mem.copyForwards(u8, buf[n.cursor - 1 .. n.len - 1], buf[n.cursor..n.len]);
    n.len -= 1;
    n.cursor -= 1;
}

pub fn run() void {
    const n = np();

    if (n.buf == null) {
        n.buf = heap.alloc(CAP) orelse {
            root.root().focus = root.SHELL_TID;
            return;
        };

        n.cap = CAP;
        n.len = 0;
        n.cursor = 0;
        n.top_line = 0;
    }

    con.clear();
    con.showCursor(true);
    draw();

    while (true) {
        // Wake now and then so a notice can fade.
        const ev = sys.getEvent(if (n.notice_secs != 0) 50 else 0);

        if (ev == 0) {
            draw();
            continue;
        }

        if (root.Event.kind(ev) == root.Event.AWAY) {
            n.notice_secs = root.Event.payload(ev);
            n.notice_until = root.root().ticks +% 800;
            draw();
            continue;
        }

        if (root.Event.kind(ev) != root.Event.KEY) continue;
        const k: u8 = @truncate(ev);
        const buf = n.buf.?[0..n.len];

        switch (k) {
            Key.esc => break,
            Key.enter => insert('\n'),
            Key.backspace => backspace(),

            Key.tab => {
                insert(' ');
                insert(' ');
            },

            Key.left => {
                if (n.cursor > 0) n.cursor -= 1;
            },

            Key.right => {
                if (n.cursor < n.len) n.cursor += 1;
            },

            Key.up => {
                const p = posOf(buf, n.cursor);
                if (p.row > 0) n.cursor = @intCast(offsetAt(buf, p.row - 1, p.col));
            },

            Key.down => {
                const p = posOf(buf, n.cursor);
                n.cursor = @intCast(offsetAt(buf, p.row + 1, p.col));
            },

            else => if (k >= 0x20 and k < 0x7F) insert(k),
        }

        draw();
    }

    // Leaving is not quitting: the text stays where it is.
    root.root().focus = root.SHELL_TID;
}
