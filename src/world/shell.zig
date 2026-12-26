//! The shell: thread 0, keeper of rows 1..23 when nothing else is in the
//! foreground. All of its state is in the world (root.Cold.shell, its own
//! stack, the heap), so a rewind puts it back mid-keystroke.

const std = @import("std");
const root = @import("root.zig");
const con = @import("con.zig");
const sys = @import("sys.zig");
const heap = @import("heap.zig");
const thread = @import("thread.zig");
const programs = @import("programs.zig");
const keymap = @import("../keymap.zig");
const layout = @import("../layout.zig");
const svc = @import("../svc.zig");
const crash = @import("crash.zig");
const Key = keymap.Key;
const Event = root.Event;

fn sh() *root.Shell {
    return &root.cold().shell;
}

fn prompt() void {
    if (sh().confirm_forget) {
        con.write("Forget this whole world, and the one on disk? Type 'yes': ");
    } else {
        con.write("> ");
    }
}

fn banner() void {
    con.write(
        \\Groundhog 1.0 - it keeps waking up in the same day.
        \\A brand new world. Nothing has happened yet; make some mistakes.
        \\Type 'help' for commands. F9 rewinds time.
        \\
    );
}

pub fn run() void {
    const s = sh();

    if (!s.greeted) {
        s.greeted = true;
        banner();
    } else {
        // Restarted on a clean stack (see the panic path): say so.
        con.write("\n[the shell was restarted]\n");
        s.len = 0;
        s.confirm_forget = false;
    }

    if (root.root().focus != thread.self()) {
        sys.waitFocus();
        con.clear();
    }

    prompt();

    while (true) {
        const ev = sys.getEvent(0);

        switch (Event.kind(ev)) {
            Event.KEY => onKey(@truncate(ev)),
            Event.AWAY => onAway(Event.payload(ev)),
            else => {},
        }
    }
}

fn onAway(secs: u32) void {
    const s = sh();
    con.write("\n");

    if (secs < 120) {
        con.print("[...and you're back. The power was out for {d} s; it is still the same day.]\n", .{secs});
    } else if (secs < 7200) {
        con.print("[...and you're back. You were away for {d} min {d} s; it is still the same day.]\n", .{ secs / 60, secs % 60 });
    } else {
        con.print("[...and you're back. You were away for {d} h {d} min. Okay, campers, rise and shine.]\n", .{ secs / 3600, (secs % 3600) / 60 });
    }

    prompt();
    con.write(s.line[0..s.len]);
}

fn eraseLine() void {
    const s = sh();
    while (s.len > 0) : (s.len -= 1) con.write("\x08");
}

fn setLine(text: []const u8) void {
    const s = sh();
    eraseLine();
    const n = @min(text.len, root.LINE_MAX);
    @memcpy(s.line[0..n], text[0..n]);
    s.len = @intCast(n);
    con.write(s.line[0..n]);
}

fn onKey(k: u8) void {
    const s = sh();

    switch (k) {
        Key.enter => {
            con.write("\n");

            // Run from a copy: the command may never return (undo), and the
            // line must already be clean in the world when it runs.
            var copy: [root.LINE_MAX]u8 = undefined;
            const n = s.len;
            @memcpy(copy[0..n], s.line[0..n]);
            s.len = 0;
            s.hist_pos = 0;
            execute(copy[0..n]);
            prompt();
        },

        Key.backspace => {
            if (s.len > 0) {
                s.len -= 1;
                con.write("\x08");
            }
        },

        Key.up => {
            if (s.hist_pos < s.hist_count) {
                s.hist_pos += 1;
                const i = s.hist_count - s.hist_pos;
                setLine(s.hist[i].?[0..s.hist_len[i]]);
            }
        },

        Key.down => {
            if (s.hist_pos > 1) {
                s.hist_pos -= 1;
                const i = s.hist_count - s.hist_pos;
                setLine(s.hist[i].?[0..s.hist_len[i]]);
            } else if (s.hist_pos == 1) {
                s.hist_pos = 0;
                setLine("");
            }
        },

        else => {
            // Over-long lines are truncated; wrapped lines stay in rows 1..23.
            if (k >= 0x20 and k < 0x7F and s.len < root.LINE_MAX) {
                s.line[s.len] = k;
                s.len += 1;
                con.write(&.{k});
            }
        },
    }
}

fn remember(line: []const u8) void {
    const s = sh();
    if (line.len == 0) return;

    if (s.hist_count > 0) {
        const last = s.hist_count - 1;
        if (std.mem.eql(u8, s.hist[last].?[0..s.hist_len[last]], line)) return;
    }

    const copy = heap.alloc(line.len) orelse return;
    @memcpy(copy[0..line.len], line);

    if (s.hist_count == root.HIST_LEN) {
        heap.free(s.hist[0].?);

        for (1..root.HIST_LEN) |i| {
            s.hist[i - 1] = s.hist[i];
            s.hist_len[i - 1] = s.hist_len[i];
        }

        s.hist_count -= 1;
    }

    s.hist[s.hist_count] = copy;
    s.hist_len[s.hist_count] = @intCast(line.len);
    s.hist_count += 1;
}

const Args = struct {
    rest: []const u8,

    fn next(self: *Args) ?[]const u8 {
        var i: usize = 0;
        while (i < self.rest.len and self.rest[i] == ' ') i += 1;

        if (i == self.rest.len) {
            self.rest = self.rest[i..];
            return null;
        }

        const start = i;
        while (i < self.rest.len and self.rest[i] != ' ') i += 1;
        const word = self.rest[start..i];
        self.rest = self.rest[i..];
        return word;
    }

    fn number(self: *Args) ?u32 {
        const w = self.next() orelse return null;
        return std.fmt.parseInt(u32, w, 10) catch null;
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn execute(line: []const u8) void {
    var args: Args = .{ .rest = line };

    if (sh().confirm_forget) {
        sh().confirm_forget = false;

        if (eql(std.mem.trim(u8, line, " "), "yes")) {
            sys.forget(); // this world, shell included, ends here
        }

        con.write("Nothing was forgotten.\n");
        return;
    }

    const cmd = args.next() orelse return;
    remember(std.mem.trim(u8, line, " "));

    if (eql(cmd, "help")) {
        help();
    } else if (eql(cmd, "ps")) {
        ps();
    } else if (eql(cmd, "mem")) {
        mem();
    } else if (eql(cmd, "clear")) {
        con.clear();
    } else if (eql(cmd, "uptime")) {
        uptime();
    } else if (eql(cmd, "echo")) {
        con.print("{s}\n", .{std.mem.trim(u8, args.rest, " ")});
    } else if (eql(cmd, "count") or eql(cmd, "spin")) {
        startBackground(programs.byName(cmd).?);
    } else if (eql(cmd, "notepad") or eql(cmd, "snake")) {
        startForeground(programs.byName(cmd).?);
    } else if (eql(cmd, "churn")) {
        const n = args.number() orelse 64;

        if (n < 1 or n > 2048) {
            con.write("churn: pages must be 1..2048\n");
            return;
        }

        if (thread.find(programs.CHURN) == null) {
            root.root().churn_pages = n;
            root.root().churn_seed = 0x9E3779B9;
        }

        startBackground(programs.CHURN);
    } else if (eql(cmd, "stop")) {
        stop(args.next() orelse "");
    } else if (eql(cmd, "undo")) {
        const ds = parseSeconds(args.next() orelse "5") orelse {
            con.write("usage: undo [SECONDS]   (for example: undo 2.5)\n");
            return;
        };

        if (ds == 0) return;

        // If this works, the shell that typed it never did.
        sys.undo(ds);
        con.write("undo: there is no history to go back to yet\n");
    } else if (eql(cmd, "sync")) {
        switch (sys.sync()) {
            0 => con.write("The world is on disk.\n"),
            2 => con.write("Not written: another world is being kept on disk. 'forget' replaces it.\n"),
            3 => con.write("Not written: there is no disk.\n"),
            else => con.write("Not written: the disk reported an error.\n"),
        }
    } else if (eql(cmd, "forget")) {
        sh().confirm_forget = true;
    } else if (eql(cmd, "history")) {
        historyCmd(args.number() orelse 10);
    } else if (eql(cmd, "crash")) {
        crash.run(args.next() orelse "");
    } else {
        con.print("unknown command: {s} (try 'help')\n", .{cmd});
    }
}

fn help() void {
    con.write(
        \\Commands:
        \\  help              this text
        \\  ps                threads in the world
        \\  mem               memory use
        \\  uptime            world time and wall-clock time
        \\  clear             clear the screen
        \\  echo TEXT         say TEXT
        \\  notepad           a notepad with no save command: the text is just still there
        \\  snake             the game; F9 is a free "take that back" button
        \\  count             start the counter (tray, top row)
        \\  spin              start a tight loop that never yields
        \\  churn [PAGES]     rewrite PAGES heap pages every tick (default 64)
        \\  stop NAME         stop count, spin or churn
        \\  history [N]       the last N epochs: age and pages changed
        \\  undo [SECONDS]    rewind the whole machine (default 5 s); no redo
        \\  sync              write the world to disk now (it is saved every 2 s anyway)
        \\  forget            start a fresh world and make it the one on disk
        \\  crash [FLAVOUR]   go wrong on purpose ('crash' lists the ways), then rewind
        \\Time travel (kernel hotkeys; they work whatever the world is doing):
        \\  F9 / F10          stop time and step back / step forward one shadow
        \\  Shift+F9 / F10    the same, a second at a time; hold a key to scrub
        \\  F11               stop time here; F12 or any other key lets it run on
        \\  Use the hotkeys, not 'undo', when you might want to come back.
        \\
    );
}

/// "12" or "2.5" seconds -> tenths of a second.
fn parseSeconds(text: []const u8) ?u32 {
    var whole: u32 = 0;
    var tenths: u32 = 0;
    var seen_dot = false;
    var digits: u32 = 0;

    for (text) |c| {
        if (c == '.' and !seen_dot) {
            seen_dot = true;
        } else if (c >= '0' and c <= '9') {
            if (!seen_dot) {
                if (whole > 1_000_000) return null;
                whole = whole * 10 + (c - '0');
            } else if (digits == 0) {
                tenths = c - '0';
                digits = 1;
            }
        } else return null;
    }

    return whole * 10 + tenths;
}

fn historyCmd(n: u32) void {
    const st = svc.historyStats();
    const now = root.root().ticks;

    con.print("epoch {d} (timeline {d}); oldest {d}: {d}.{d} s of history\n", .{
        st.epoch, st.gen, st.base, st.ticks_back / 100, (st.ticks_back / 10) % 10,
    });

    con.print("journal: {d} of {d} pages in use\n", .{ st.slots_used, st.slots });
    var entries: [20]svc.HistEntry = undefined;
    const got = svc.historyList(entries[0..@min(n, entries.len)]);
    con.write("   EPOCH    AGE(s)  PAGES\n");

    for (entries[0..got]) |e| {
        const age = now -% e.tick;
        con.print("{d: >8} {d: >6}.{d:0>2} {d: >6}\n", .{ e.epoch, age / 100, age % 100, e.pages });
    }
}

/// Hand rows 1..23 and the keyboard to a foreground program, and wait
/// until it gives them back (Esc). One foreground program at a time.
fn startForeground(prog: u8) void {
    if (thread.spawn(prog)) |_| {
        sys.waitFocus();
        con.showCursor(true);
        con.clear();
    } else |err| switch (err) {
        error.AlreadyRunning => con.print("{s} is already running\n", .{programs.table[prog].name}),
        else => con.write("no free thread slot\n"),
    }
}

fn startBackground(prog: u8) void {
    const name = programs.table[prog].name;

    if (thread.spawn(prog)) |tid| {
        con.print("{s} started (thread {d}); 'stop {s}' ends it\n", .{ name, tid, name });
    } else |err| switch (err) {
        error.AlreadyRunning => con.print("{s} is already running\n", .{name}),
        error.NoThreadSlot => con.write("no free thread slot\n"),
        error.NoTraySlot => con.write("the tray is full\n"),
    }
}

fn stop(name: []const u8) void {
    const prog = programs.byName(name) orelse {
        con.write("usage: stop count|spin|churn|bomb\n");
        return;
    };

    if (programs.table[prog].kind != .background) {
        con.write("only background programs can be stopped\n");
        return;
    }

    const tid = thread.find(prog) orelse {
        con.print("{s} is not running\n", .{name});
        return;
    };

    thread.kill(tid);
    con.print("{s} stopped\n", .{name});
}

fn ps() void {
    const r = root.root();
    con.write(" ID  STATE       TRAY  PROGRAM\n");

    for (&r.threads, 0..) |*t, i| {
        if (t.state == .free) continue;

        const state: []const u8 = if (i == r.current) "running" else switch (t.state) {
            .ready => "ready",
            .sleeping => "sleeping",
            .wait_key => "wait key",
            .wait_focus => "wait focus",
            .free => "free",
        };

        var tb: [4]u8 = undefined;
        const tray: []const u8 = if (t.tray == root.NO_TRAY) "-" else std.fmt.bufPrint(&tb, "{d}", .{t.tray}) catch "?";
        con.print(" {d: >2}  {s: <10}  {s: <4}  {s}{s}\n", .{ i, state, tray, programs.table[t.prog].name, if (i == r.focus) "  (focus)" else "" });
    }
}

fn mem() void {
    const st = heap.stats();
    const info = svc.memInfo();

    con.print("world:   {d} KiB at {x:0>8} ({d} pages mapped, {d} guard holes)\n", .{
        layout.WORLD_SIZE / 1024, layout.WORLD_BASE, info.mapped_pages, layout.WORLD_PAGES - info.mapped_pages,
    });

    con.print("heap:    {d} bytes used in {d} blocks; {d} free in {d} (largest {d})\n", .{
        st.used_bytes, st.used_blocks, st.free_bytes, st.free_blocks, st.largest_free,
    });

    con.print("stacks:  {d} slots of {d} KiB, each above an unmapped guard page\n", .{
        layout.MAX_THREADS, (layout.STACK_SLOT_PAGES - 1) * 4,
    });

    con.print("history: journal {d} MiB, shadow {d} MiB (kernel memory, outside the world)\n", .{
        layout.JOURNAL_MB, layout.WORLD_SIZE >> 20,
    });
}

fn uptime() void {
    const r = root.root();
    const t = r.ticks;
    const now = svc.rtcNow();
    const c = svc.civil(now);
    const born = root.cold().born_rtc;

    con.print("world time: {d}:{d:0>2}:{d:0>2}.{d:0>2}  ({d} ticks lived; this is the clock that rewinds)\n", .{
        t / 360000, (t / 6000) % 60, (t / 100) % 60, t % 100, t,
    });

    con.print("wall clock: {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC  (this one never does)\n", .{
        c.year, c.month, c.day, c.hour, c.min, c.sec,
    });

    const age = now -| born;
    con.print("this world was born {d} s of wall time ago and has been awake for {d} s of it\n", .{ age, t / 100 });
}
