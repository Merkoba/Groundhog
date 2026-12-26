//! Background programs: they never take focus, never read input, and draw
//! only in their tray slot.

const root = @import("root.zig");
const con = @import("con.zig");
const sys = @import("sys.zig");
const heap = @import("heap.zig");
const thread = @import("thread.zig");
const layout = @import("../layout.zig");

/// Increments a number on screen forever, a hundred times a second. The
/// simplest proof that a running computation rewinds and survives power
/// loss.
pub fn count() void {
    const r = root.root();
    const slot = thread.myTray();
    r.count = 0;

    while (true) {
        r.count +%= 1;
        con.trayPrint(slot, "count: {d}", .{r.count});
        sys.sleep(1);
    }
}

/// A tight loop that never yields: it only stops when the timer preempts
/// it, and a rewind puts it back in the middle of an earlier iteration.
pub fn spin() void {
    const r = root.root();
    const slot = thread.myTray();
    r.spin = 0;

    while (true) {
        r.spin +%= 1;
        if (r.spin & 0xFFFF == 0) con.trayPrint(slot, "spin: {d}k", .{r.spin >> 10});
    }
}

/// Rewrites `churn_pages` heap pages with pseudo-random data every tick, to
/// fill the history journal quickly.
pub fn churn() void {
    const r = root.root();
    const slot = thread.myTray();
    const pages = r.churn_pages;

    const mem = heap.alloc((pages + 1) * layout.PAGE) orelse {
        con.tray(slot, "churn: no memory");
        sys.sleep(200);
        return;
    };

    r.churn_buf = @intFromPtr(mem);
    r.churn_rounds = 0;

    // Start on a page boundary so exactly `pages` pages are touched.
    const base = (@intFromPtr(mem) + layout.PAGE - 1) & ~@as(usize, layout.PAGE - 1);
    const words: [*]u32 = @ptrFromInt(base);

    while (true) {
        var x = r.churn_seed;
        var p: usize = 0;

        while (p < pages) : (p += 1) {
            var w: usize = 0;

            while (w < 1024) : (w += 16) {
                x ^= x << 13;
                x ^= x >> 17;
                x ^= x << 5;
                words[p * 1024 + w] = x;
            }
        }

        r.churn_seed = x;
        r.churn_rounds +%= 1;
        con.trayPrint(slot, "churn: {d}x{d}", .{ pages, r.churn_rounds });
        sys.sleep(1);
    }
}

pub fn churnCleanup() void {
    const r = root.root();

    if (r.churn_buf != 0) {
        heap.free(@ptrFromInt(r.churn_buf));
        r.churn_buf = 0;
    }
}
