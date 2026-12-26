//! PS/2 keyboard. The physical state of the keys (what is held down right
//! now) is a fact about the hardware and lives here in the kernel, never in
//! the world. Key repeat is done here from make/break codes plus the timer;
//! the emulated keyboard's own typematic repeat is ignored.

const x86 = @import("x86.zig");
const keymap = @import("keymap.zig");

/// What a key press means once decoded.
pub const Event = union(enum) {
    /// A character or named key for the world (see keymap.Key).
    key: u8,

    /// A kernel hotkey; never reaches the world.
    hotkey: Hotkey,
};

pub const Hotkey = enum { back, back_fast, forward, forward_fast, stop, @"resume" };
const REPEAT_DELAY = 35; // timer ticks before a held key starts repeating
const REPEAT_PERIOD = 5; // ticks between repeats
var down: [256]bool = @splat(false); // index: scancode | (e0 ? 0x80 : 0)
var e0_pending: bool = false;
var caps_lock: bool = false;
var repeat_code: u16 = 0; // 0 = nothing repeating
var repeat_timer: u32 = 0;

pub fn init() void {
    // Drain anything the firmware left in the controller.
    var n: u32 = 0;
    while (x86.inb(0x64) & 1 != 0 and n < 64) : (n += 1) _ = x86.inb(0x60);
    reset();
}

/// Forget which keys are held (after polling has swallowed break codes).
pub fn reset() void {
    down = @splat(false);
    e0_pending = false;
    repeat_code = 0;
    repeat_timer = 0;
}

fn shiftHeld() bool {
    return down[keymap.Scan.lshift] or down[keymap.Scan.rshift];
}

/// Turn a held key index into what it means right now (modifiers are
/// sampled at the time of the press or the repeat).
fn decode(idx: u16) ?Event {
    const S = keymap.Scan;

    if (idx & 0x80 != 0) {
        return switch (idx & 0x7F) {
            S.e0_up => .{ .key = keymap.Key.up },
            S.e0_down => .{ .key = keymap.Key.down },
            S.e0_left => .{ .key = keymap.Key.left },
            S.e0_right => .{ .key = keymap.Key.right },
            0x1C => .{ .key = keymap.Key.enter }, // keypad Enter
            0x35 => .{ .key = '/' }, // keypad slash
            else => null,
        };
    }

    switch (idx) {
        S.f9 => return .{ .hotkey = if (shiftHeld()) .back_fast else .back },
        S.f10 => return .{ .hotkey = if (shiftHeld()) .forward_fast else .forward },
        S.f11 => return .{ .hotkey = .stop },
        S.f12 => return .{ .hotkey = .@"resume" },
        else => {},
    }

    var c = if (shiftHeld()) keymap.shifted[idx] else keymap.plain[idx];
    if (c == 0) return null;

    if (caps_lock) {
        if (c >= 'a' and c <= 'z') c -= 32 else if (c >= 'A' and c <= 'Z') c += 32;
    }

    if (down[keymap.Scan.ctrl] and c >= 'a' and c <= 'z') c = c - 'a' + 1;
    return .{ .key = c };
}

/// Feed one byte from port 0x60. Returns an event for a fresh key press.
pub fn scancode(sc: u8) ?Event {
    if (sc == 0xE0) {
        e0_pending = true;
        return null;
    }

    if (sc == 0xE1) return null; // Pause prefix: ignore
    const e0 = e0_pending;
    e0_pending = false;
    const idx: u16 = (sc & 0x7F) | (if (e0) @as(u16, 0x80) else 0);

    if (sc & 0x80 != 0) {
        down[idx] = false;
        if (repeat_code == idx) repeat_code = 0;
        return null;
    }

    if (e0 and (sc == 0x2A or sc == 0x36)) return null; // fake shifts
    if (down[idx]) return null; // typematic repeat from the device: ignored
    down[idx] = true;
    if (idx == keymap.Scan.caps) caps_lock = !caps_lock;
    const ev = decode(idx) orelse return null;
    repeat_code = idx;
    repeat_timer = REPEAT_DELAY;
    return ev;
}

/// Stop repeating the key that is held (it has just been swallowed).
pub fn cancelRepeat() void {
    repeat_code = 0;
}

/// Called on every timer interrupt; returns a repeat of the held key.
pub fn tick() ?Event {
    if (repeat_code == 0) return null;

    if (repeat_timer > 1) {
        repeat_timer -= 1;
        return null;
    }

    repeat_timer = REPEAT_PERIOD;
    return decode(repeat_code);
}

/// Read the pending byte in the interrupt handler.
pub fn readPort() ?u8 {
    const st = x86.inb(0x64);
    if (st & 1 == 0) return null;
    const b = x86.inb(0x60);
    if (st & 0x20 != 0) return null; // mouse byte
    return b;
}
