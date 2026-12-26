//! When something goes wrong: CPU exceptions and kernel assertion failures
//! end up here, and are offered a rewind instead of a reboot.
//!
//! Rules this file lives by:
//!  - It runs on its own stack (the panic stack, or the double-fault task's
//!    stack), with interrupts off, never on a thread's stack: the world is
//!    about to be rewound underneath.
//!  - Until the rewind is done it does not read the world at all: no
//!    current-thread lookup, no world screen buffer, no world heap. A
//!    scribbled root structure must not turn one fault into a recursive
//!    one. What it reports comes from the CPU and from kernel state.
//!  - Whether a panic is recoverable is decided by what the kernel was
//!    doing: a fault while the shadow, the journal or the disk bookkeeping
//!    were part-way through a change cannot be rewound, and halts.

const std = @import("std");
const x86 = @import("x86.zig");
const serial = @import("serial.zig");
const vga = @import("vga.zig");
const gdt = @import("gdt.zig");
const idt = @import("idt.zig");
const kbd = @import("kbd.zig");
const keymap = @import("keymap.zig");
const input = @import("input.zig");
const ctl = @import("ctl.zig");
const fmt = @import("fmt.zig");
const sched = @import("sched.zig");
const history = @import("history.zig");
const timeline = @import("timeline.zig");
const disk = @import("disk.zig");
const ata = @import("ata.zig");
const pit = @import("pit.zig");
const main = @import("main.zig");
const root = @import("world/root.zig");
const thread = @import("world/thread.zig");
const programs = @import("world/programs.zig");
const Kind = enum { exception, double_fault, assertion };

/// What happened, captured without touching the world.
const Report = struct {
    kind: Kind = .assertion,
    vector: u32 = 0,
    code: u32 = 0,
    eip: u32 = 0,
    cs: u32 = 0,
    eflags: u32 = 0,
    cr2: u32 = 0,
    eax: u32 = 0,
    ebx: u32 = 0,
    ecx: u32 = 0,
    edx: u32 = 0,
    esi: u32 = 0,
    edi: u32 = 0,
    ebp: u32 = 0,
    esp: u32 = 0,
    msg: [120]u8 = undefined,
    msg_len: usize = 0,

    /// Was a world thread running (and which), or the kernel itself?
    in_thread: bool = false,

    tid: u32 = root.NONE,
    prog: u8 = 0,
};

var report: Report = .{};

/// Set once the kernel is fully up; before that a panic just halts.
pub var ready: bool = false;

/// A panic while handling a panic halts.
var in_panic: bool = false;

/// Escalation: how many offers in a row (kernel state; never rewinds).
var level: u32 = 0;

/// World-run time (sched.run_ticks) when the last recovery resumed.
var last_resume: u32 = 0;

/// How far the last recovery rewound, in ticks.
var last_distance: u32 = 0;

/// The last recovery already went back to the oldest epoch there is.
var hit_bottom: bool = false;

/// Total panics recovered from since boot (for the status reply).
pub var recovered: u32 = 0;

const CALM_TICKS = 10 * pit.HZ;

// ---- output: serial and straight to VGA, never the world's screen ----

var out_row: usize = 0;
const BOX_TOP = 5;
const BOX_ATTR: u8 = 0x4F; // white on red

fn line(comptime f: []const u8, args: anytype) void {
    var b: [160]u8 = undefined;
    const s = fmt.buf(&b, f, args);
    serial.freshLine();
    serial.write(s);
    serial.write("\n");

    if (out_row < vga.STATUS_ROW) {
        var padded: [vga.COLS]u8 = @splat(' ');
        const n = @min(s.len, vga.COLS - 2);
        @memcpy(padded[1 .. 1 + n], s[0..n]);
        vga.rowText(out_row, &padded, BOX_ATTR);
        out_row += 1;
    }
}

fn printReport() void {
    out_row = BOX_TOP;
    line("", .{});

    switch (report.kind) {
        .assertion => line("*** KERNEL ASSERTION: {s} (from {x:0>8})", .{ report.msg[0..report.msg_len], report.eip }),
        .double_fault => line("*** CPU EXCEPTION 8: double fault (the stack itself was unusable)", .{}),
        .exception => line("*** CPU EXCEPTION {d}: {s} (error code {x})", .{ report.vector, idt.exceptionName(report.vector), report.code }),
    }

    if (report.kind != .assertion) {
        line("  eip={x:0>8} cs={x:0>4} eflags={x:0>8} cr2={x:0>8}", .{ report.eip, report.cs, report.eflags, report.cr2 });
        line("  eax={x:0>8} ebx={x:0>8} ecx={x:0>8} edx={x:0>8}", .{ report.eax, report.ebx, report.ecx, report.edx });
        line("  esi={x:0>8} edi={x:0>8} ebp={x:0>8} esp={x:0>8}", .{ report.esi, report.edi, report.ebp, report.esp });
    }

    if (report.in_thread) {
        line("  in thread {d} ({s})", .{ report.tid, progName(report.prog) });
    } else {
        line("  in the kernel (most likely while reading a damaged world)", .{});
    }
}

fn progName(prog: u8) []const u8 {
    return if (prog < programs.table.len) programs.table[prog].name else "?";
}

fn die(comptime why: []const u8) noreturn {
    line(why, .{});
    line("Halted. Nothing further was written to disk.", .{});
    serial.freshLine();
    serial.write("@@panic halted\n");
    x86.halt();
}

// ---- input: polled, with interrupts off ----

var poll_e0: bool = false;

fn pollKey() ?u8 {
    const st = x86.inb(0x64);

    if (st & 1 != 0) {
        const b = x86.inb(0x60);

        if (st & 0x20 == 0) {
            if (b == 0xE0) {
                poll_e0 = true;
            } else {
                const e0 = poll_e0;
                poll_e0 = false;

                // Break codes and extended keys mean nothing here.
                if (b & 0x80 == 0 and !e0) {
                    const c = keymap.plain[b];
                    if (c != 0) return c;
                }
            }
        }
    }

    return serial.poll();
}

fn relax() void {
    var i: u32 = 0;
    while (i < 2000) : (i += 1) asm volatile ("pause");
}

/// Throw away everything that arrives for a while. At the moment of a
/// panic the Enter that launched the command is usually still on its way
/// (its release, a repeat, the "\n" of a "\r\n"): the prompt must not
/// answer itself.
fn drain() void {
    const per_ms = disk.tscPerMs();
    const until = x86.rdtsc() + 300 * per_ms;

    while (x86.rdtsc() < until) {
        _ = pollKey();
        relax();
    }
}

/// Wait for one of the letters in `allowed`. Enter alone means nothing.
fn ask(allowed: []const u8) u8 {
    drain();
    serial.freshLine();
    serial.write("@@panic ready\n");

    while (true) {
        if (pollKey()) |raw| {
            const c = if (raw >= 'A' and raw <= 'Z') raw + 32 else raw;

            for (allowed) |a| {
                if (a == c) {
                    line("  > {c}", .{c});
                    return c;
                }
            }
        }

        relax();
    }
}

// ---- entry points ----

/// CPU exceptions (all but the double fault): the stub has saved the
/// registers into idt.exc_regs and moved to the panic stack.
export fn exceptionEntry() callconv(.c) noreturn {
    const r = idt.exc_regs;

    // The five words the CPU pushed: the one thing read from the faulting
    // stack. The CPU has just written them, so they are readable.
    const f: *const [5]u32 = @ptrFromInt(r.frame);

    report = .{
        .kind = .exception,
        .vector = f[0],
        .code = f[1],
        .eip = f[2],
        .cs = f[3],
        .eflags = f[4],
        .cr2 = x86.readCr2(),
        .eax = r.eax,
        .ebx = r.ebx,
        .ecx = r.ecx,
        .edx = r.edx,
        .esi = r.esi,
        .edi = r.edi,
        .ebp = r.ebp,
        .esp = r.frame + 20,
    };

    handle();
}

/// The double fault arrives by task gate: a fresh stack and register set,
/// whatever state the faulting context was in.
pub fn doubleFaultEntry() callconv(.naked) noreturn {
    asm volatile (
        \\ cld
        \\ call doubleFaultMain
        \\1: hlt
        \\ jmp 1b
    );
}

export fn doubleFaultMain() callconv(.c) noreturn {
    // The CPU saved the faulting context into the main TSS.
    const t = gdt.tss_main;

    report = .{
        .kind = .double_fault,
        .vector = 8,
        .eip = t.eip,
        .cs = t.cs,
        .eflags = t.eflags,
        .cr2 = x86.readCr2(),
        .eax = t.eax,
        .ebx = t.ebx,
        .ecx = t.ecx,
        .edx = t.edx,
        .esi = t.esi,
        .edi = t.edi,
        .ebp = t.ebp,
        .esp = t.esp,
    };

    // We are inside the double-fault task. Before anything is resumed: the
    // task register back on the main TSS, Busy bits as they were, NT clear,
    // and the double-fault TSS re-armed. Otherwise the next iret would
    // switch tasks and the next double fault could not be delivered.
    gdt.leaveDoubleFaultTask();

    handle();
}

/// Zig safety checks and @panic: kernel assertion failures. May be called
/// on a thread's stack, so copy the message and get off it first.
pub fn call(msg: []const u8, ra: ?usize) noreturn {
    x86.cli();
    report = .{ .kind = .assertion, .eip = ra orelse 0 };
    const n = @min(msg.len, report.msg.len);
    @memcpy(report.msg[0..n], msg[0..n]);
    report.msg_len = n;

    asm volatile (std.fmt.comptimePrint(
            \\ movl $panic_stack+{d}, %esp
            \\ xorl %ebp, %ebp
            \\ call panicOnOwnStack
        , .{idt.PANIC_STACK_SIZE - 16}));

    unreachable;
}

export fn panicOnOwnStack() callconv(.c) noreturn {
    handle();
}

// ---- the offer ----

fn distanceEpochs(lvl: u32) u32 {
    // 0.2 s, 1 s, 5 s, 25 s, 2 min, 10 min, 52 min, everything.
    var d: u32 = 2;
    var i: u32 = 0;
    while (i < lvl and d < 1_000_000) : (i += 1) d *= 5;
    return d;
}

fn handle() noreturn {
    const was_thread = sched.in_world != 0;
    sched.in_world = 0;
    report.in_thread = was_thread;
    report.tid = if (was_thread) sched.last_resumed else root.NONE;
    report.prog = sched.last_resumed_prog;
    printReport();
    serial.write("@@panic begin\n");
    if (in_panic) die("A second failure while handling the first.");
    in_panic = true;
    if (!ready) die("This happened before the kernel was up.");

    // What cannot be rewound: a failure while the kernel was part-way
    // through changing the shadow, the journal or the disk bookkeeping.
    if (history.critical) die("The history itself was being changed: this cannot be rewound.");
    if (disk.critical) die("The disk image was being written: this cannot be rewound.");

    // A panic is never flushed as the current world: nothing snapshots or
    // flushes from here on (interrupts are off), and a flush in progress
    // is dropped.
    disk.abandon();

    // An unrelated crash long after the last one starts small again; one
    // that comes round again within the window escalates.
    const since = sched.run_ticks -% last_resume;

    if (level > 0 and since > @max(CALM_TICKS, 2 * last_distance)) {
        level = 0;
        hit_bottom = false;
    }

    const offer_row = out_row;

    while (true) {
        // (Re)draw the offer below the report.
        var row = offer_row;
        while (row < out_row) : (row += 1) vga.rowText(row, "", BOX_ATTR);
        out_row = offer_row;
        const hist = history.epoch - history.base;

        // Already rewound to the oldest epoch in this run of panics, and
        // it came back anyway.
        const bottomed = level > 0 and hit_bottom;

        const want = distanceEpochs(level);
        const dist = @min(want, hist);

        // With no epochs to go back to, the first offer can still discard
        // the unfinished moment since the last shadow; after that a plain
        // rewind has nothing left to offer.
        const can_rewind = hist > 0 or level == 0;
        const can_older = (hist == 0 or bottomed) and disk.olderAvailable();
        const can_stop = level > 0 and report.in_thread and report.tid < root.MAX_THREADS;
        const can_fresh = level > 0 or hist == 0;

        var opts: [6]u8 = undefined;
        var n: usize = 0;
        line("", .{});

        if (level == 0) {
            line("Something went wrong. Rewind to before it happened? [y/n]", .{});
        } else if (can_rewind) {
            line("Something went wrong again (offer {d}). Rewind further, {d}.{d} s? [y/n]", .{ level + 1, dist / 10, dist % 10 });
        } else {
            line("Something went wrong again, and there is no history left to rewind to.", .{});
        }

        if (can_rewind) {
            opts[n] = 'y';
            n += 1;
        }

        if (can_stop) {
            opts[n] = 's';
            n += 1;

            if (report.tid == root.SHELL_TID) {
                line("  [s] rewind, and restart the shell on a clean stack", .{});
            } else {
                line("  [s] rewind, and stop the thread that faulted: {d} ({s})", .{ report.tid, progName(report.prog) });
            }
        }

        if (can_older) {
            opts[n] = 'o';
            n += 1;
            line("  [o] load the older world from the other disk slot", .{});
        }

        if (can_fresh) {
            opts[n] = 'f';
            n += 1;
            line("  [f] start a fresh world (asks again first)", .{});
        }

        opts[n] = 'n';
        n += 1;
        if (level > 0 or can_older or can_fresh) line("  [n] halt; the disk keeps the last good flush", .{});
        var ob: [96]u8 = undefined;
        serial.freshLine();
        serial.write(fmt.buf(&ob, "@@panic offer level={d} options={s} history={d} distance={d}\n", .{ level, opts[0..n], hist, dist }));

        switch (ask(opts[0..n])) {
            'y' => recover(dist, false),
            's' => recover(dist, true),
            'o' => loadOlder(),

            'f' => {
                line("Really throw this world away and start a fresh one? [y/n]", .{});
                if (ask("yn") == 'y') startFresh();

                // Otherwise: offer again.
            },

            else => die("As you wish."),
        }
    }
}

/// Things to put right whatever the answer was.
fn leave(distance_ticks: u32, bottom: bool) noreturn {
    level += 1;
    last_distance = distance_ticks;
    last_resume = sched.run_ticks;
    hit_bottom = bottom;
    recovered += 1;

    // Polling swallowed break codes the interrupt handler would have seen:
    // forget which keys are held, or a hotkey is stuck down afterwards.
    // The same goes for any half-read escape sequence or control command,
    // and for a drive that was in the middle of a command.
    kbd.reset();
    input.reset();
    ctl.reset();
    ata.settle();
    timeline.stopped = false;
    in_panic = false;
    serial.freshLine();
    serial.write("@@panic resumed\n");
    sched.refresh();
    sched.exit();
}

/// Rewind `epochs` shadows (after discarding the unfinished moment), and
/// optionally remove the thread that faulted.
fn recover(epochs: u32, stop_thread: bool) noreturn {
    const before = history.tickOf(history.epoch);
    history.discardDirty();
    const target = history.epoch - epochs;
    history.moveTo(target);
    history.truncateFuture();
    const back = before -% history.tickOf(history.epoch);
    const bottom = history.epoch == history.base;

    // A resumed world that panics starts its probation again.
    disk.restartProbation();

    if (stop_thread) {
        timeline.setNote("rewound {d}.{d} s, stopped {s}", .{ back / 100, (back / 10) % 10, progName(report.prog) });
    } else {
        timeline.setNote("panic: rewound {d}.{d} s", .{ back / 100, (back / 10) % 10 });
    }

    if (stop_thread) {
        // From here the world is trusted again; if removing the thread
        // itself fails, that is a new panic with its own offer.
        const tid = report.tid;
        in_panic = false;
        if (tid == root.SHELL_TID) thread.restartShell() else thread.kill(tid);
        in_panic = true;
    }

    leave(back, bottom);
}

/// No history: fall back to the older image on disk. A new timeline.
fn loadOlder() noreturn {
    disk.rejectCurrent();

    if (!disk.loadOlder()) {
        line("The older slot could not be loaded either.", .{});
        startFresh();
    }

    root.pushInput(root.Event.AWAY | @min(disk.away_secs, 0x00FF_FFFF));
    timeline.setNote("loaded the older world from disk", .{});
    level = 0;
    leave(0, false);
}

/// The last resort. Subject to the no-overwrite rule: if the disk holds a
/// world, the fresh one runs unpersisted until `forget`.
fn startFresh() noreturn {
    main.freshWorld();
    history.gen += 1;
    disk.blockForFresh();
    timeline.setNote("fresh world after a panic", .{});
    level = 0;
    leave(0, false);
}

pub fn levelNow() u32 {
    return level;
}
