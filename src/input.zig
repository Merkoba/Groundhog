//! Input routing: everything typed, on the PS/2 keyboard or on COM1, comes
//! through here in interrupt context before any of it reaches the world.

const kbd = @import("kbd.zig");
const keymap = @import("keymap.zig");
const root = @import("world/root.zig");
const ctl = @import("ctl.zig");
const timeline = @import("timeline.zig");
const EscState = enum { none, esc, csi };
var esc_state: EscState = .none;
var esc_age: u32 = 0;
var last_cr: bool = false;
const ESC_TIMEOUT = 5; // ticks to wait for the rest of an escape sequence

/// Hand a key press to the world, the way it would get a keystroke.
fn deliver(key: u8) void {
    root.pushInput(root.Event.KEY | key);
}

pub fn keyboard(ev: kbd.Event) void {
    switch (ev) {
        .hotkey => |h| timeline.hotkey(h),

        .key => |k| {
            if (timeline.stopped) {
                // Any ordinary key lets time run on. The key itself is
                // swallowed: resuming never types a stray character.
                timeline.@"resume"();
                kbd.cancelRepeat();
                return;
            }

            deliver(k);
        },
    }
}

/// One byte from COM1.
pub fn serialByte(b: u8) void {
    if (ctl.feed(b)) return;

    if (timeline.stopped) {
        // While time is stopped, serial bytes that are not control-channel
        // commands are dropped: they neither reach the world nor resume.
        reset();
        return;
    }

    const was_cr = last_cr;
    last_cr = b == '\r';

    switch (esc_state) {
        .esc => {
            if (b == '[') {
                esc_state = .csi;
                return;
            }

            esc_state = .none;
            deliver(keymap.Key.esc);
        },

        .csi => {
            esc_state = .none;

            switch (b) {
                'A' => deliver(keymap.Key.up),
                'B' => deliver(keymap.Key.down),
                'C' => deliver(keymap.Key.right),
                'D' => deliver(keymap.Key.left),
                else => {},
            }

            return;
        },

        .none => {},
    }

    switch (b) {
        0x1B => {
            esc_state = .esc;
            esc_age = 0;
        },

        '\r' => deliver(keymap.Key.enter),
        '\n' => if (!was_cr) deliver(keymap.Key.enter),
        0x7F, 0x08 => deliver(keymap.Key.backspace),
        '\t' => deliver(keymap.Key.tab),
        else => if (b >= 0x20 and b < 0x7F) deliver(b),
    }
}

/// Timer tick: a lone ESC byte with nothing after it is the Esc key.
pub fn tick() void {
    if (esc_state == .esc) {
        esc_age += 1;

        if (esc_age >= ESC_TIMEOUT) {
            esc_state = .none;
            if (!timeline.stopped) deliver(keymap.Key.esc);
        }
    }
}

pub fn reset() void {
    esc_state = .none;
    last_cr = false;
}
