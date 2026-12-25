//! The control channel: the kernel's own controls, reachable over COM1 so
//! tests need no keyboard. One escape byte (0x02) is reserved and never
//! passed to the world; the byte after it selects a command. Commands that
//! take a number read decimal digits up to the next non-digit. Replies go
//! only to serial, never into the world, each on its own line starting
//! with "@@".
const serial = @import("serial.zig");
const vga = @import("vga.zig");
const fmt = @import("fmt.zig");
const sched = @import("sched.zig");
const root = @import("world/root.zig");

pub const ESCAPE: u8 = 0x02;

const State = enum { idle, command, number };
var state: State = .idle;
var pending: u8 = 0;
var number: u32 = 0;

pub fn reply(comptime f: []const u8, args: anytype) void {
    var b: [320]u8 = undefined;
    serial.freshLine();
    serial.write("@@");
    serial.write(fmt.buf(&b, f, args));
    serial.write("\n");
}

/// Offer a byte from COM1 to the control channel. Returns true if it was
/// consumed (and so must not reach the world).
pub fn feed(b: u8) bool {
    switch (state) {
        .idle => {
            if (b != ESCAPE) return false;
            state = .command;
            return true;
        },
        .command => {
            if (takesNumber(b)) {
                pending = b;
                number = 0;
                state = .number;
            } else {
                state = .idle;
                run(b, 0);
            }
            return true;
        },
        .number => {
            if (b >= '0' and b <= '9') {
                number = number *% 10 +% (b - '0');
                return true;
            }
            state = .idle;
            run(pending, number);
            return true; // the terminator is swallowed
        },
    }
}

fn takesNumber(c: u8) bool {
    return c == 'r';
}

fn run(c: u8, n: u32) void {
    _ = n;
    switch (c) {
        's' => status(),
        'd' => dumpScreen(),
        'n' => counters(),
        else => reply("error unknown command '{c}'", .{c}),
    }
}

fn status() void {
    const r = root.root();
    var threads: u32 = 0;
    for (&r.threads) |*t| {
        if (t.state != .free) threads += 1;
    }
    reply("status ticks={d} kticks={d} threads={d} focus={d}", .{ r.ticks, sched.kticks, threads, r.focus });
}

/// Named values from the world, so tests need not scrape the screen.
fn counters() void {
    const r = root.root();
    reply("count value={d} spin={d} churn={d} ticks={d}", .{ r.count, r.spin, r.churn_rounds, r.ticks });
}

/// The virtual screen (rows 0..23, straight from the world) and the status
/// bar (row 24, from the kernel's copy of the glass), as text.
fn dumpScreen() void {
    const s = root.screen();
    serial.freshLine();
    serial.write("@@screen begin\n");
    var row: usize = 0;
    while (row < vga.ROWS) : (row += 1) {
        var line: [vga.COLS]u8 = undefined;
        for (&line, 0..) |*ch, col| {
            const c: u8 = if (row < root.ROWS) @truncate(s.cells[row * vga.COLS + col]) else vga.charAt(row, col);
            ch.* = if (c >= 0x20 and c < 0x7F) c else ' ';
        }
        var end: usize = vga.COLS;
        while (end > 0 and line[end - 1] == ' ') end -= 1;
        serial.write("@@|");
        serial.write(line[0..end]);
        serial.write("\n");
    }
    reply("screen end cursor={d},{d}", .{ s.row, s.col });
}
