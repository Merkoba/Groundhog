//! `crash`: ways to go wrong on purpose, to show that panics are
//! recoverable. Most of these raise real CPU exceptions; none of them may
//! trip one of Zig's own safety checks first.

const std = @import("std");
const layout = @import("../layout.zig");
const root = @import("root.zig");
const con = @import("con.zig");
const sys = @import("sys.zig");
const heap = @import("heap.zig");
const thread = @import("thread.zig");
const programs = @import("programs.zig");

pub const usage =
    \\usage: crash FLAVOUR
    \\  null      write through a null pointer            (page fault)
    \\  div       divide by zero                          (divide error)
    \\  smash     overwrite a return address              (page fault at a wild eip)
    \\  overflow  recurse until the stack hits its guard  (double fault)
    \\  heap      scribble past a heap block, then allocate (assertion)
    \\  assert    fail a kernel assertion
    \\  world     damage the root structure, then yield   (the kernel trips over it)
    \\  bomb      start a thread that faults 3 s later, every time
    \\
;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn run(flavour: []const u8) void {
    if (eql(flavour, "null")) {
        nullDeref();
    } else if (eql(flavour, "div")) {
        divide();
    } else if (eql(flavour, "smash")) {
        smash();
        con.write("(the return address was overwritten, yet here we are?)\n");
    } else if (eql(flavour, "overflow")) {
        _ = overflow(1);
    } else if (eql(flavour, "heap")) {
        heapScribble();
    } else if (eql(flavour, "assert")) {
        @panic("crash assert: you asked for it");
    } else if (eql(flavour, "world")) {
        // The scheduler will index the thread table with this.
        root.root().current = 0x00BA_D1D0;
        sys.yield();
    } else if (eql(flavour, "bomb")) {
        if (thread.spawn(programs.BOMB)) |tid| {
            con.print("bomb armed (thread {d}): it faults in 3.0 s of world time, however often you rewind\n", .{tid});
        } else |_| {
            con.write("the bomb could not be started (already ticking, or no free slot)\n");
        }
    } else {
        con.write(usage);
    }
}

/// A write through a (nearly) null pointer. Page 0 is never mapped.
noinline fn nullDeref() void {
    const p: *volatile u32 = @ptrFromInt(0x10);
    p.* = 0xDEAD;
}

/// A real `div` by zero, not Zig's checked division.
noinline fn divide() void {
    asm volatile (
        \\ movl $1, %%eax
        \\ xorl %%edx, %%edx
        \\ xorl %%ecx, %%ecx
        \\ divl %%ecx
        ::: .{ .eax = true, .ecx = true, .edx = true, .cc = true });
}

/// Overwrite this function's own return address with a fixed address that
/// is guaranteed unmapped, so the `ret` faults on the first instruction
/// fetch. (A jump to an arbitrary mapped address could run real bytes as
/// code in ring 0 and scribble on the shadow or the journal first.)
noinline fn smash() void {
    const frame: [*]volatile usize = @ptrFromInt(@frameAddress());
    frame[1] = layout.UNMAPPED_ADDR;
}

/// Unbounded recursion with small frames (about 250 bytes, far under a
/// page), so the stack pointer walks into the guard page below the stack
/// slot rather than stepping over it. The page fault cannot be delivered
/// (there is no stack to push its frame on): a double fault.
noinline fn overflow(depth: u32) u32 {
    var pad: [200]u8 = undefined;
    const vp: *volatile [200]u8 = &pad;
    vp[depth % 200] = @truncate(depth);
    const below = overflow(depth + 1);
    return below +% vp[(depth + 1) % 200];
}

/// Write well past the end of a heap block, then allocate again so the
/// allocator's check words catch it promptly.
noinline fn heapScribble() void {
    const a = heap.alloc(64) orelse return;
    const b = heap.alloc(64) orelse return;
    _ = b;
    const p: [*]volatile u8 = a;
    var i: usize = 0;
    while (i < 128) : (i += 1) p[i] = 0xAA;
    con.write("scribbled 64 bytes past the end of a heap block; allocating again...\n");
    _ = heap.alloc(32);
    con.write("(the allocator did not notice?)\n");
}

pub const BOMB_FUSE = 300; // world ticks

/// The time bomb: a background thread that faults a fixed number of world
/// ticks after it starts. The world is deterministic, so rewinding alone
/// replays to the same fault; only stopping the thread ends it.
pub fn bomb() void {
    const r = root.root();
    const slot = thread.myTray();
    r.bomb_at = r.ticks +% BOMB_FUSE;

    while (true) {
        const left = r.bomb_at -% r.ticks;

        if (left == 0 or left > 0x8000_0000) {
            con.tray(slot, "bomb: BOOM");
            nullDeref();
        }

        con.trayPrint(slot, "bomb: {d}.{d}s", .{ left / 100, (left / 10) % 10 });
        sys.sleep(5);
    }
}
