//! Tiny formatting helpers that need no allocator and no globals.

const std = @import("std");

/// Format into a caller-supplied buffer, truncating instead of failing.
pub fn buf(b: []u8, comptime f: []const u8, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(b);
    w.print(f, args) catch {};
    return w.buffered();
}
