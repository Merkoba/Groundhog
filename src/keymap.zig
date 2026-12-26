//! The keyboard layout: scancode set 1 -> character. US layout.
//! To use another layout, replace the two tables below; nothing else in the
//! kernel knows about layouts.

/// Key codes the world receives: ASCII characters plus a few named keys.
/// The world only ever sees presses.
pub const Key = struct {
    pub const enter: u8 = '\n';
    pub const backspace: u8 = 0x08;
    pub const tab: u8 = '\t';
    pub const esc: u8 = 0x1B;
    pub const up: u8 = 0x80;
    pub const down: u8 = 0x81;
    pub const left: u8 = 0x82;
    pub const right: u8 = 0x83;
};

/// Scancodes that are not characters (same in every layout).
pub const Scan = struct {
    pub const lshift = 0x2A;
    pub const rshift = 0x36;
    pub const ctrl = 0x1D;
    pub const alt = 0x38;
    pub const caps = 0x3A;
    pub const f9 = 0x43;
    pub const f10 = 0x44;
    pub const f11 = 0x57;
    pub const f12 = 0x58;

    // After an 0xE0 prefix:
    pub const e0_up = 0x48;
    pub const e0_down = 0x50;
    pub const e0_left = 0x4B;
    pub const e0_right = 0x4D;
};

fn table(comptime rows: []const struct { u8, []const u8 }) [128]u8 {
    var t: [128]u8 = @splat(0);

    for (rows) |r| {
        for (r[1], 0..) |c, i| t[r[0] + i] = c;
    }

    return t;
}

/// Unshifted characters, indexed by make code. 0 means "no character".
pub const plain: [128]u8 = table(&.{
    .{ 0x01, "\x1B1234567890-=\x08\tqwertyuiop[]\n" },
    .{ 0x1E, "asdfghjkl;'`" },
    .{ 0x2B, "\\zxcvbnm,./" },
    .{ 0x39, " " },
});

/// Characters with Shift held.
pub const shifted: [128]u8 = table(&.{
    .{ 0x01, "\x1B!@#$%^&*()_+\x08\tQWERTYUIOP{}\n" },
    .{ 0x1E, "ASDFGHJKL:\"~" },
    .{ 0x2B, "|ZXCVBNM<>?" },
    .{ 0x39, " " },
});
