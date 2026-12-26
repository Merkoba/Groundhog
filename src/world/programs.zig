//! The programs built into the image. A "program" is a function that runs
//! as a kernel thread inside the world.

const shell = @import("shell.zig");
const bg = @import("bg.zig");
const crash = @import("crash.zig");
const notepad = @import("notepad.zig");
const snake = @import("snake.zig");
pub const Kind = enum { shell, background, foreground };

pub const Program = struct {
    name: []const u8,
    kind: Kind,
    run: *const fn () void,

    /// Called (with interrupts off) when the thread is removed by someone
    /// else, to release what it owned.
    on_kill: ?*const fn () void = null,
};

pub const SHELL = 0;
pub const COUNT = 1;
pub const SPIN = 2;
pub const CHURN = 3;
pub const BOMB = 4;
pub const NOTEPAD = 5;
pub const SNAKE = 6;

pub const table = [_]Program{
    .{ .name = "shell", .kind = .shell, .run = shell.run },
    .{ .name = "count", .kind = .background, .run = bg.count },
    .{ .name = "spin", .kind = .background, .run = bg.spin },
    .{ .name = "churn", .kind = .background, .run = bg.churn, .on_kill = bg.churnCleanup },
    .{ .name = "bomb", .kind = .background, .run = crash.bomb },
    .{ .name = "notepad", .kind = .foreground, .run = notepad.run },
    .{ .name = "snake", .kind = .foreground, .run = snake.run },
};

pub fn byName(name: []const u8) ?u8 {
    for (table, 0..) |p, i| {
        if (p.name.len == name.len) {
            var same = true;

            for (p.name, name) |a, b| {
                if (a != b) same = false;
            }

            if (same) return @intCast(i);
        }
    }

    return null;
}
