//! The root of the world. Everything that should rewind and persist hangs
//! off these three fixed structures (or lives on a thread stack or in the
//! heap). World code has NO mutable globals: a file-scope `var` would land
//! in the kernel image, outside the world, and silently fail to rewind.

const layout = @import("../layout.zig");
const heap = @import("heap.zig");
pub const NONE: u32 = 0xFFFF_FFFF;
pub const MAGIC: u32 = 0x474F_4847;
pub const MAX_THREADS = layout.MAX_THREADS;
pub const SHELL_TID = 0;
pub const NO_TRAY: u8 = 0xFF;
pub const TRAY_SLOTS = 4;
pub const TRAY_WIDTH = 20;
pub const ROWS = 24; // rows 0..23 are the world's; row 24 is the kernel's
pub const COLS = 80;
pub const ThreadState = enum(u8) { free = 0, ready, sleeping, wait_key, wait_focus };

pub const Thread = struct {
    /// Saved stack pointer: points at the register frame the interrupt stub
    /// pushed on this thread's own stack.
    esp: u32 = 0,

    /// Tick at which a sleep or a key wait times out (0 = no timeout).
    wake: u32 = 0,

    state: ThreadState = .free,
    prog: u8 = 0,
    tray: u8 = NO_TRAY,
};

/// Page 0: the hot page. Everything that changes on every tick is packed
/// here, because every extra page dirtied per shadow costs history.
pub const Root = struct {
    magic: u32,

    /// The world's own clock, in timer ticks. Rewinds with the world.
    ticks: u32,

    /// Thread that is running, or ran last.
    current: u32,

    /// Thread that receives input.
    focus: u32,

    threads: [MAX_THREADS]Thread,

    // Hot per-program state:
    count: u32,
    spin: u32,
    churn_pages: u32,
    churn_seed: u32,
    churn_rounds: u32,
    churn_buf: u32,
    bomb_at: u32,
};

/// Page 1: the virtual text screen. Programs write here and only here; the
/// kernel projects it onto the VGA hardware.
pub const Screen = struct {
    cells: [ROWS * COLS]u16,
    row: u8,
    col: u8,
    cursor_on: bool,
};

pub const INQ_LEN = 512; // a burst longer than this is dropped

/// Input events: the top byte is the kind, the rest is the payload.
pub const Event = struct {
    pub const KEY: u32 = 0x0100_0000; // low byte: key code (see keymap.Key)
    pub const AWAY: u32 = 0x0200_0000; // low 24 bits: seconds the world was away

    pub inline fn kind(ev: u32) u32 {
        return ev & 0xFF00_0000;
    }

    pub inline fn payload(ev: u32) u32 {
        return ev & 0x00FF_FFFF;
    }
};

pub const HIST_LEN = 8;
pub const LINE_MAX = 200;

pub const Shell = struct {
    greeted: bool,

    /// The shell is waiting for an answer to "really forget?".
    confirm_forget: bool,

    line: [LINE_MAX]u8,
    len: u32,
    hist: [HIST_LEN]?[*]u8,
    hist_len: [HIST_LEN]u32,
    hist_count: u32,
    hist_pos: u32,
};

pub const Notepad = struct {
    buf: ?[*]u8,
    cap: u32,
    len: u32,
    cursor: u32,
    top_line: u32,
    notice_secs: u32,
    notice_until: u32,
};

pub const Snake = struct {
    best: u32,
    games: u32,
};

/// Pages 2..15: state that changes only when something happens.
pub const Cold = struct {
    inq: [INQ_LEN]u32,
    inq_head: u32,
    inq_tail: u32,
    heap: heap.Meta,

    /// Wall-clock time (RTC) at which this world was created.
    born_rtc: u32,

    shell: Shell,
    notepad: Notepad,
    snake: Snake,
};

comptime {
    if (@sizeOf(Root) > layout.PAGE) @compileError("Root must fit in one page");
    if (@sizeOf(Screen) > layout.PAGE) @compileError("Screen must fit in one page");
    if (@sizeOf(Cold) > layout.COLD_PAGES * layout.PAGE) @compileError("Cold area too large");
}

pub inline fn root() *Root {
    return @ptrFromInt(layout.WORLD_BASE + layout.PAGE_ROOT * layout.PAGE);
}

pub inline fn screen() *Screen {
    return @ptrFromInt(layout.WORLD_BASE + layout.PAGE_SCREEN * layout.PAGE);
}

pub inline fn cold() *Cold {
    return @ptrFromInt(layout.WORLD_BASE + layout.PAGE_COLD * layout.PAGE);
}

/// Append an input event (kernel interrupt path; interrupts are off).
pub fn pushInput(ev: u32) void {
    const c = cold();
    const next = (c.inq_head + 1) % INQ_LEN;
    if (next == c.inq_tail) return; // full: drop
    c.inq[c.inq_head % INQ_LEN] = ev;
    c.inq_head = next;
}

pub fn popInput() ?u32 {
    const c = cold();
    if (c.inq_head == c.inq_tail) return null;
    const ev = c.inq[c.inq_tail % INQ_LEN];
    c.inq_tail = (c.inq_tail + 1) % INQ_LEN;
    return ev;
}

pub fn inputPending() bool {
    const c = cold();
    return c.inq_head != c.inq_tail;
}
