//! Creating a fresh world. The kernel zeroes every mapped page first; this
//! then writes the few things a newborn world needs.

const root = @import("root.zig");
const heap = @import("heap.zig");
const con = @import("con.zig");
const thread = @import("thread.zig");
const programs = @import("programs.zig");

pub fn create(rtc_now: u32) void {
    const r = root.root();
    r.magic = root.MAGIC;
    r.ticks = 0;
    r.current = root.SHELL_TID;
    r.focus = root.SHELL_TID;
    for (&r.threads) |*t| t.* = .{};
    root.cold().born_rtc = rtc_now;
    heap.init();
    con.init();
    thread.prepare(root.SHELL_TID, programs.SHELL);
}
