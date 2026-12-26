//! The kernel's side of threads: the single entry point for every interrupt
//! and the single exit back into the world.
//!
//! The kernel is not preemptible. Interrupts are enabled only while a world
//! thread is running world code or the CPU is idling. Every interrupt
//! (timer, keyboard, serial, the software interrupt) arrives on whatever
//! stack was current; the stub saves the registers there (inside the world,
//! when a thread was interrupted), switches to the kernel stack, and calls
//! irqEntry. Nothing ever returns through an interrupted frame: the kernel
//! always leaves by loading some thread's saved context afresh, or by
//! idling. That is what lets a snapshot or a rewind replace the whole world
//! underneath a running system.

const std = @import("std");
const x86 = @import("x86.zig");
const idt = @import("idt.zig");
const pic = @import("pic.zig");
const kbd = @import("kbd.zig");
const serial = @import("serial.zig");
const vga = @import("vga.zig");
const input = @import("input.zig");
const statusbar = @import("statusbar.zig");
const history = @import("history.zig");
const timeline = @import("timeline.zig");
const disk = @import("disk.zig");
const main = @import("main.zig");
const root = @import("world/root.zig");
const thread = @import("world/thread.zig");
const sys = @import("world/sys.zig");

/// 1 while a world thread is running (set just before the iret into it,
/// cleared by the stub). Tells the stub whether the registers it saved
/// belong to a thread or to the kernel's own idle loop.
pub export var in_world: u8 = 0;

/// Timer interrupts since boot. Kernel time: never rewinds.
pub var kticks: u32 = 0;

/// The kernel's own note of which thread it resumed last, so the panic
/// path can name the culprit without reading the world.
pub var last_resumed: u32 = root.NONE;
pub var last_resumed_prog: u8 = 0;

/// Ticks for which the world has actually run since boot. Kernel time:
/// never rewinds, and does not advance while time is stopped.
pub var run_ticks: u32 = 0;

const FRAME_EAX = 7;
const FRAME_EBX = 4;

inline fn frameOf(t: *root.Thread) *[13]u32 {
    return @ptrFromInt(t.esp);
}

export fn irqEntry(vec: u32, frame: u32, from_world: u32) callconv(.c) noreturn {
    const r = root.root();

    if (from_world != 0) {
        // The registers are on the thread's stack; note where.
        if (r.current >= root.MAX_THREADS) @panic("world damage: bad current thread");
        r.threads[r.current].esp = frame;
    }

    switch (vec) {
        0x20 => {
            onTimer();
            pic.eoi(0);
        },

        0x21 => {
            if (kbd.readPort()) |sc| {
                if (kbd.scancode(sc)) |ev| input.keyboard(ev);
            }

            pic.eoi(1);
        },

        0x24 => {
            while (serial.poll()) |b| input.serialByte(b);
            pic.eoi(4);
        },

        0x27 => if (pic.inService(7)) pic.eoi(7),
        0x2F => if (pic.inService(15)) pic.eoi(15),
        idt.VEC_SYSCALL => if (from_world != 0) syscall(),
        else => if (vec >= 0x20 and vec < 0x30) pic.eoi(@intCast(vec - 0x20)),
    }

    exit();
}

fn onTimer() void {
    kticks +%= 1;
    if (kbd.tick()) |ev| input.keyboard(ev);
    input.tick();

    if (!timeline.stopped) {
        const r = root.root();
        r.ticks +%= 1;
        run_ticks +%= 1;

        // Every thread's context is saved in the world at this point, and
        // we are on the kernel stack with interrupts off: a moment that
        // can become an epoch.
        disk.tick();

        if (r.ticks % timeline.SHADOW_TICKS == 0) {
            history.snapshot();
            disk.afterSnapshot();
        }
    }

    if (kticks % 2 == 0) repaint();
    if (kticks % 10 == 0) statusbar.draw();
}

/// Bring the hardware screen and the status bar up to date right now.
pub fn refresh() void {
    repaint();
    statusbar.draw();
}

/// Time has just been stopped at the present.
pub fn onStop() void {
    // Flushed once on stopping, so the disk holds the present, and not
    // again until time runs on: killing the VM while scrubbing must not
    // make the scrubbed-to moment permanent.
    disk.onStop();
    refresh();
}

/// Time is running again.
pub fn onResume() void {
    refresh();
}

/// Project the world's virtual screen onto the hardware.
pub fn repaint() void {
    const s = root.screen();
    vga.blit(&s.cells);
    vga.setCursor(if (s.cursor_on) @as(u32, s.row) * vga.COLS + s.col else 0xFFFF);
}

fn syscall() void {
    const r = root.root();
    const t = &r.threads[r.current];
    const f = frameOf(t);
    const arg = f[FRAME_EBX];

    switch (f[FRAME_EAX]) {
        sys.YIELD => {},

        sys.SLEEP => {
            t.wake = r.ticks +% @max(arg, 1);
            t.state = .sleeping;
        },

        sys.GETKEY => {
            t.wake = if (arg != 0) r.ticks +% arg else 0;
            t.state = .wait_key;
        },

        sys.EXIT => thread.kill(r.current),
        sys.WAIT_FOCUS => t.state = .wait_focus,

        // The world is replaced underneath us: nothing of `t` or `f` may
        // be touched afterwards.
        sys.UNDO => timeline.undo(arg),

        sys.SYNC => {
            // A world resumed from this very flush wakes up inside this
            // call: the saved frame must already hold "it worked".
            f[FRAME_EAX] = 0;
            history.snapshot();
            const res = disk.sync();
            if (res != .ok) f[FRAME_EAX] = @backingInt(res);
        },

        sys.FORGET => {
            main.freshWorld();
            history.gen += 1;

            if (disk.forget()) {
                timeline.setNote("forgotten: a fresh world is on disk", .{});
            } else {
                timeline.setNote("forgotten (but not written to disk)", .{});
            }

            refresh();
        },

        else => f[FRAME_EAX] = 0xFFFF_FFFF,
    }
}

/// Round-robin: the next thread after the current one that can run.
/// Completes pending waits (delivers the key, times out the sleep).
fn pick() ?u32 {
    const r = root.root();
    const start = if (r.current < root.MAX_THREADS) r.current else 0;
    var i: u32 = 1;

    while (i <= root.MAX_THREADS) : (i += 1) {
        const tid = (start + i) % root.MAX_THREADS;
        const t = &r.threads[tid];

        switch (t.state) {
            .free => continue,
            .ready => return tid,

            .sleeping => if (r.ticks -% t.wake < 0x8000_0000) {
                t.state = .ready;
                return tid;
            },

            .wait_key => {
                if (r.focus == tid) {
                    if (root.popInput()) |ev| {
                        frameOf(t)[FRAME_EAX] = ev;
                        t.state = .ready;
                        return tid;
                    }
                }

                if (t.wake != 0 and r.ticks -% t.wake < 0x8000_0000) {
                    frameOf(t)[FRAME_EAX] = 0;
                    t.state = .ready;
                    return tid;
                }
            },

            .wait_focus => if (r.focus == tid) {
                t.state = .ready;
                return tid;
            },
        }
    }

    return null;
}

/// Leave the kernel: resume a thread from its saved context in the world,
/// or idle until the next interrupt. Never returns, and never returns
/// through any frame of the caller.
pub fn exit() noreturn {
    // While time is stopped nothing is scheduled and the world is not
    // touched at all, not even to look for a runnable thread (looking
    // completes pending waits, which writes).
    if (timeline.stopped) idle();

    if (pick()) |tid| {
        const r = root.root();
        if (r.current != tid) r.current = tid;
        last_resumed = tid;
        last_resumed_prog = r.threads[tid].prog;
        const esp = r.threads[tid].esp;
        in_world = 1;

        asm volatile (
            \\ movl %[esp], %%esp
            \\ popal
            \\ addl $8, %%esp
            \\ iretl
            :
            : [esp] "{eax}" (esp),
        );

        unreachable;
    }

    idle();
}

/// Wait for an interrupt on the kernel's own stack. The stub sees
/// in_world == 0 and saves nothing into the world.
pub fn idle() noreturn {
    in_world = 0;

    asm volatile (std.fmt.comptimePrint(
            \\ movl $kstack+{d}, %esp
            \\1: sti
            \\ hlt
            \\ cli
            \\ jmp 1b
        , .{idt.KSTACK_SIZE - 16}));

    unreachable;
}
