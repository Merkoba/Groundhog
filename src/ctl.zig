//! The control channel: the kernel's own controls, reachable over COM1 so
//! tests need no keyboard. One escape byte (0x02) is reserved and never
//! passed to the world; the byte after it selects a command. Commands that
//! take a number read decimal digits up to the next non-digit. Replies go
//! only to serial, never into the world, each on its own line starting
//! with "@@".

const serial = @import("serial.zig");
const vga = @import("vga.zig");
const fmt = @import("fmt.zig");
const sched = @import("sched.zig");
const history = @import("history.zig");
const timeline = @import("timeline.zig");
const paging = @import("paging.zig");
const layout = @import("layout.zig");
const kbd = @import("kbd.zig");
const disk = @import("disk.zig");
const ata = @import("ata.zig");
const kpanic = @import("panic.zig");
const root = @import("world/root.zig");
pub const ESCAPE: u8 = 0x02;
const State = enum { idle, command, number };
var state: State = .idle;
var pending: u8 = 0;
var number: u32 = 0;

/// Forget a half-received command.
pub fn reset() void {
    state = .idle;
}

pub fn reply(comptime f: []const u8, args: anytype) void {
    var b: [720]u8 = undefined;
    serial.freshLine();
    serial.write("@@");
    serial.write(fmt.buf(&b, f, args));
    serial.write("\n");
}

/// Offer a byte from COM1 to the control channel. Returns true if it was
/// consumed (and so must not reach the world).
pub fn feed(b: u8) bool {
    switch (state) {
        .idle => {
            if (b != ESCAPE) return false;
            state = .command;
            return true;
        },

        .command => {
            if (takesNumber(b)) {
                pending = b;
                number = 0;
                state = .number;
            } else {
                state = .idle;
                run(b, 0);
            }

            return true;
        },

        .number => {
            if (b >= '0' and b <= '9') {
                number = number *% 10 +% (b - '0');
                return true;
            }

            state = .idle;
            run(pending, number);
            return true; // the terminator is swallowed
        },
    }
}

fn takesNumber(c: u8) bool {
    return c == 'r';
}

fn run(c: u8, n: u32) void {
    switch (c) {
        's' => status(),
        'e' => reply("epoch epoch={d} gen={d} sum=0x{x:0>8}", .{ history.epoch, history.gen, history.recordedSum(history.epoch) }),
        'r' => rewindTo(n),
        'b' => stepCmd(.back),
        'B' => stepCmd(.back_fast),
        'f' => stepCmd(.forward),
        'F' => stepCmd(.forward_fast),
        'p' => stepCmd(.stop),

        'c' => {
            if (!timeline.stopped) return reply("error not stopped", .{});
            timeline.@"resume"();
            reply("resumed epoch={d} gen={d}", .{ history.epoch, history.gen });
        },

        'v' => verify(),
        'w' => flushNow(),
        'd' => dumpScreen(),
        'n' => counters(),
        else => reply("error unknown command '{c}'", .{c}),
    }
}

/// The same steps as the hotkeys, through the same code path.
fn stepCmd(h: kbd.Hotkey) void {
    if (!timeline.stopped and (h == .forward or h == .forward_fast)) return reply("error not stopped", .{});
    timeline.hotkey(h);

    reply("step epoch={d} gen={d} top={d} oldest={d} stopped={d} sum=0x{x:0>8}", .{
        history.epoch, history.gen, history.top, history.base, @intFromBool(timeline.stopped), history.world_sum,
    });
}

/// Rewind (or go forward) to epoch n and leave time stopped there. Uses
/// the full scan: every mapped byte of the live world is read again.
fn rewindTo(n: u32) void {
    timeline.stop();

    if (n < history.base or n > history.top) {
        return reply("error epoch {d} out of range oldest={d} top={d} stopped=1", .{ n, history.base, history.top });
    }

    history.moveTo(n);
    sched.refresh();
    const scan = history.fullScan();
    const ok = scan.sum == scan.recorded and scan.shadow_equal;

    reply("rewind epoch={d} gen={d} sum=0x{x:0>8} recorded=0x{x:0>8} shadow_equal={d} ok={d}", .{
        history.epoch, history.gen, scan.sum, scan.recorded, @intFromBool(scan.shadow_equal), @intFromBool(ok),
    });

    if (!ok) @panic("full-scan checksum mismatch after rewind");
}

/// Full scan on demand: live world against the recorded checksum, and
/// against the shadow byte for byte. Only meaningful while time is stopped.
fn verify() void {
    if (!timeline.stopped) return reply("error verify needs time stopped", .{});
    const scan = history.fullScan();

    reply("verify epoch={d} gen={d} sum=0x{x:0>8} recorded=0x{x:0>8} cached=0x{x:0>8} shadow_equal={d} dirty={d}", .{
        history.epoch, history.gen, scan.sum, scan.recorded, scan.cached, @intFromBool(scan.shadow_equal), paging.countDirty(),
    });
}

/// Flush to disk now. Refused while time is stopped anywhere but the
/// present: that would make the scrubbed-to moment permanent.
fn flushNow() void {
    if (timeline.stopped and history.epoch != history.top) {
        return reply("error flush refused: time is stopped in the past", .{});
    }

    if (!timeline.stopped) history.snapshot();
    const res = disk.sync();

    reply("flush ok={d} result={s} seq={d} slot={d} pages={d} ms={d} epoch={d} flush_ticks={d}", .{
        @intFromBool(res == .ok), @tagName(res), disk.last_seq, disk.cur_slot, disk.last_pages, disk.last_ms, history.epoch, disk.last_ticks,
    });

    sched.refresh();
}

fn status() void {
    reply("status epoch={d} gen={d} oldest={d} top={d} stopped={d} ticks={d} kticks={d} dirty={d} hist_ticks={d} slots_used={d} slots={d} world_phys=0x{x} world_pages={d}", .{
        history.epoch,       history.gen,   history.base,        history.top,
        @intFromBool(timeline.stopped), root.root().ticks, sched.kticks,
        history.last_dirty,  history.ticksBack(), history.slotsUsed(), history.SLOTS,
        paging.world_phys,   layout.WORLD_PAGES,
    });

    reply("panic level={d} recovered={d}", .{ kpanic.levelNow(), kpanic.recovered });

    reply("disk flush_seq={d} flush_ticks={d} hold={s} slot={d} next_seq={d} probation={d} boot={s} away={d} flushes={d} cache_flushes={d} last_ok={d} pending={d} flush_ms={d} total_ms={d} flush_pages={d} full_ms={d} full_pages={d} incr_ms={d} incr_max_ms={d}", .{
        disk.last_seq,       disk.last_ticks,
        @tagName(disk.hold()), disk.cur_slot,       disk.next_seq,
        disk.probation,      @tagName(disk.boot_kind), disk.away_secs,  disk.flushes,
        ata.cache_flushes,   @intFromBool(disk.last_ok), @intFromBool(disk.pending()),
        disk.last_ms,        disk.last_total_ms,    disk.last_pages,
        disk.last_full_ms,   disk.last_full_pages,  disk.last_incr_ms,  disk.max_incr_ms,
    });
}

/// Named values from the world, so tests need not scrape the screen.
fn counters() void {
    const r = root.root();
    reply("count value={d} spin={d} churn={d} ticks={d}", .{ r.count, r.spin, r.churn_rounds, r.ticks });
}

/// The virtual screen (rows 0..23, straight from the world) and the status
/// bar (row 24, from the kernel's copy of the glass), as text.
fn dumpScreen() void {
    const s = root.screen();
    serial.freshLine();
    serial.write("@@screen begin\n");
    var row: usize = 0;

    while (row < vga.ROWS) : (row += 1) {
        var line: [vga.COLS]u8 = undefined;

        for (&line, 0..) |*ch, col| {
            const c: u8 = if (row < root.ROWS) @truncate(s.cells[row * vga.COLS + col]) else vga.charAt(row, col);
            ch.* = if (c >= 0x20 and c < 0x7F) c else ' ';
        }

        var end: usize = vga.COLS;
        while (end > 0 and line[end - 1] == ' ') end -= 1;
        serial.write("@@|");
        serial.write(line[0..end]);
        serial.write("\n");
    }

    reply("screen end cursor={d},{d}", .{ s.row, s.col });
}
