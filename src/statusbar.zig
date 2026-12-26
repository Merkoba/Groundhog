//! The status bar: row 24 of the hardware screen. It belongs to the kernel,
//! is not part of the world, and does not rewind.

const vga = @import("vga.zig");
const fmt = @import("fmt.zig");
const history = @import("history.zig");
const timeline = @import("timeline.zig");
const disk = @import("disk.zig");
const NORMAL: u8 = 0x70; // black on grey
const STOPPED: u8 = 0x4F; // white on red: unmistakable

pub fn draw() void {
    var b: [160]u8 = undefined;

    if (timeline.stopped) {
        const behind = history.tickOf(history.top) -% history.tickOf(history.epoch);

        const s = fmt.buf(&b, " ## TIME STOPPED ## epoch {d} of {d} (-{d}.{d}s) | F9 back  F10 fwd  Shift=1s  F12 go", .{
            history.epoch, history.top, behind / 100, (behind / 10) % 10,
        });

        vga.rowText(vga.STATUS_ROW, s, STOPPED);
        return;
    }

    const back = history.ticksBack();
    const n = timeline.note();
    var db: [64]u8 = undefined;

    const d: []const u8 = switch (disk.hold()) {
        .nodisk => "no disk",
        .incompatible => "KEEPING OLD WORLD ('forget' replaces it)",
        .probation => fmt.buf(&db, "disk held: probation {d}s", .{(disk.probation + 99) / 100}),

        .none => if (disk.last_seq == 0)
            "disk: not yet"
        else if (disk.last_ok)
            fmt.buf(&db, "disk #{d} ok {d}ms", .{ disk.last_seq, disk.last_ms })
        else
            fmt.buf(&db, "disk FAILED after #{d}", .{disk.last_seq}),
    };

    const s = fmt.buf(&b, " E{d}.{d} | history {d}.{d}s | dirty {d} | {s}{s}{s}", .{
        history.epoch,            history.gen,
        back / 100,               (back / 10) % 10,
        history.last_dirty,       d,
        if (n.len > 0) " | " else "", n,
    });

    vga.rowText(vga.STATUS_ROW, s, NORMAL);
}
