//! Threads, from the world's side: creating and removing them is nothing
//! but writes to world memory (the thread table and a stack slot), so it
//! rewinds like everything else. Switching between them is the kernel's
//! job (sched.zig).

const x86 = @import("../x86.zig");
const layout = @import("../layout.zig");
const root = @import("root.zig");
const con = @import("con.zig");
const sys = @import("sys.zig");
const programs = @import("programs.zig");

/// First code a new thread runs. Never returns.
fn threadStart(prog: u32) callconv(.c) noreturn {
    programs.table[prog].run();
    sys.exit();
}

/// Build the initial register frame on a stack slot, exactly as if the
/// thread had been interrupted just before its first instruction.
pub fn prepare(tid: u32, prog: u8) void {
    const t = &root.root().threads[tid];
    var sp: [*]u32 = @ptrFromInt(layout.stackTop(tid) - 20);
    sp[0] = 0; // return address of threadStart: none
    sp[1] = prog; // its argument
    sp -= 13;
    for (0..8) |i| sp[i] = 0; // edi esi ebp esp ebx edx ecx eax
    sp[8] = 0; // vector
    sp[9] = 0; // error code
    sp[10] = @intFromPtr(&threadStart); // eip
    sp[11] = 0x08; // cs
    sp[12] = 0x202; // eflags: interrupts on
    t.esp = @intFromPtr(sp);
    t.wake = 0;
    t.prog = prog;
    t.state = .ready;
}

/// Find a running thread by program, if any.
pub fn find(prog: u8) ?u32 {
    const r = root.root();

    for (&r.threads, 0..) |*t, i| {
        if (t.state != .free and t.prog == prog) return @intCast(i);
    }

    return null;
}

pub const SpawnError = error{ NoThreadSlot, NoTraySlot, AlreadyRunning };

pub fn spawn(prog: u8) SpawnError!u32 {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    const r = root.root();
    if (find(prog) != null) return error.AlreadyRunning;
    var tid: u32 = 1; // slot 0 is always the shell
    while (tid < root.MAX_THREADS and r.threads[tid].state != .free) tid += 1;
    if (tid == root.MAX_THREADS) return error.NoThreadSlot;
    var slot: u8 = root.NO_TRAY;

    if (programs.table[prog].kind == .background) {
        var s: u8 = 0;

        search: while (s < root.TRAY_SLOTS) : (s += 1) {
            for (&r.threads) |*t| {
                if (t.state != .free and t.tray == s) continue :search;
            }

            slot = s;
            break;
        }

        if (slot == root.NO_TRAY) return error.NoTraySlot;
    }

    r.threads[tid].tray = slot;
    prepare(tid, prog);
    if (programs.table[prog].kind == .foreground) r.focus = tid;
    return tid;
}

/// Remove a thread from the world: off the run queue, tray slot cleared,
/// focus back to the shell. Safe to call from the kernel after a rewind.
pub fn kill(tid: u32) void {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    const r = root.root();
    if (tid >= root.MAX_THREADS or tid == root.SHELL_TID) return;
    const t = &r.threads[tid];
    if (t.state == .free) return;
    if (t.tray != root.NO_TRAY) con.tray(t.tray, "");
    t.state = .free;
    t.tray = root.NO_TRAY;
    if (r.focus == tid) r.focus = root.SHELL_TID;

    if (t.prog < programs.table.len) {
        if (programs.table[t.prog].on_kill) |cleanup| cleanup();
    }
}

/// Put the shell back at its entry point on a clean stack (after it
/// faulted and a rewind alone would only replay the fault).
pub fn restartShell() void {
    const irq = x86.irqSave();
    defer x86.irqRestore(irq);
    root.root().threads[root.SHELL_TID].tray = root.NO_TRAY;
    prepare(root.SHELL_TID, programs.SHELL);
}

/// The tray slot of the calling thread.
pub fn myTray() u8 {
    const r = root.root();
    return r.threads[r.current].tray;
}

pub fn self() u32 {
    return root.root().current;
}
