//! The controls of time: stopping, scrubbing, resuming, undo. These belong
//! to the kernel because a program cannot be trusted to offer its own undo,
//! and after a rewind the shell is back in whatever state it was in.

const history = @import("history.zig");
const kbd = @import("kbd.zig");
const sched = @import("sched.zig");
const fmt = @import("fmt.zig");
const root = @import("world/root.zig");

/// While true: no scheduling, no world ticks, no new shadows, and nothing
/// at all writes to the world.
pub var stopped: bool = false;

/// Epochs per second (shadows are taken every SHADOW_TICKS timer ticks).
pub const SHADOW_TICKS = 10;

pub const FAST_STEP = 10;
var note_buf: [56]u8 = undefined;
var note_len: usize = 0;
var note_until: u32 = 0;

/// Say something in the status bar for a few seconds.
pub fn setNote(comptime f: []const u8, args: anytype) void {
    note_len = fmt.buf(&note_buf, f, args).len;
    note_until = sched.kticks +% 500;
}

pub fn note() []const u8 {
    if (note_len == 0 or sched.kticks -% note_until < 0x8000_0000) return "";
    return note_buf[0..note_len];
}

/// Stop time at the present: one last shadow, then freeze.
pub fn stop() void {
    if (stopped) return;
    history.snapshot();
    stopped = true;
    sched.onStop();
}

/// Move by `delta` epochs while time is stopped (clamped to what exists).
pub fn step(delta: i32) void {
    if (!stopped) return;
    history.assertClean();
    var target: i64 = @as(i64, history.epoch) + delta;
    if (target < history.base) target = history.base;
    if (target > history.top) target = history.top;
    history.moveTo(@intCast(target));
    sched.refresh();
}

/// Let time run on from the epoch being looked at. Only now is the future
/// that was rewound past discarded.
pub fn @"resume"() void {
    if (!stopped) return;
    history.assertClean();

    if (history.epoch < history.top) {
        const lost = history.tickOf(history.top) -% history.tickOf(history.epoch);
        history.truncateFuture();
        setNote("resumed {d}.{d} s in the past", .{ lost / 100, (lost / 10) % 10 });
    }

    stopped = false;
    sched.onResume();
}

pub fn hotkey(h: kbd.Hotkey) void {
    switch (h) {
        .back => {
            stop();
            step(-1);
        },

        .back_fast => {
            stop();
            step(-FAST_STEP);
        },

        .forward => step(1),
        .forward_fast => step(FAST_STEP),
        .stop => stop(),
        .@"resume" => @"resume"(),
    }
}

/// Rewind by tenths of a second without stopping time. The future is gone
/// at once; there is no redo.
pub fn undo(deciseconds: u32) void {
    if (stopped) return;
    history.discardDirty();
    const from_tick = root.root().ticks;
    const avail = history.epoch - history.base;
    const clamped = deciseconds > avail;
    const n = if (clamped) avail else deciseconds;
    history.moveTo(history.epoch - n);
    history.truncateFuture();
    const back = from_tick -% root.root().ticks;

    if (clamped) {
        setNote("rewound {d}.{d} s (clamped: all the history there is)", .{ back / 100, (back / 10) % 10 });
    } else {
        setNote("rewound {d}.{d} s", .{ back / 100, (back / 10) % 10 });
    }

    sched.refresh();
}
