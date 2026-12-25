//! How world threads ask the kernel for anything that blocks, yields,
//! snapshots, rewinds or flushes: a software interrupt, so the thread
//! enters the kernel through the same stub as the timer, with its context
//! saved in the world and the kernel on its own stack.

pub const YIELD = 0;
pub const SLEEP = 1;
pub const GETKEY = 2;
pub const EXIT = 3;
pub const WAIT_FOCUS = 4;
pub const UNDO = 5;
pub const SYNC = 6;
pub const FORGET = 7;

pub inline fn call(n: u32, a: u32) u32 {
    return asm volatile ("int $0x80"
        : [ret] "={eax}" (-> u32),
        : [n] "{eax}" (n),
          [a] "{ebx}" (a),
        : .{ .memory = true });
}

pub fn yield() void {
    _ = call(YIELD, 0);
}

/// Sleep for a number of world ticks (10 ms each).
pub fn sleep(ticks: u32) void {
    _ = call(SLEEP, ticks);
}

/// Wait for the next input event addressed to this thread. With a timeout
/// (in ticks, nonzero) returns 0 if nothing arrived.
pub fn getEvent(timeout: u32) u32 {
    return call(GETKEY, timeout);
}

pub fn exit() noreturn {
    _ = call(EXIT, 0);
    unreachable;
}

/// Block until this thread has keyboard focus again.
pub fn waitFocus() void {
    _ = call(WAIT_FOCUS, 0);
}

/// Rewind the whole machine by this many tenths of a second. Does not
/// return in any meaningful sense: the caller ceases to have called it.
pub fn undo(deciseconds: u32) void {
    _ = call(UNDO, deciseconds);
}

pub fn sync() u32 {
    return call(SYNC, 0);
}

pub fn forget() void {
    _ = call(FORGET, 0);
}
