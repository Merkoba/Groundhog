//! Snake. With the kernel's rewind key it gains a free "take that back"
//! button: F9 after hitting the wall, and you never did.

const root = @import("root.zig");
const con = @import("con.zig");
const sys = @import("sys.zig");
const keymap = @import("../keymap.zig");
const Key = keymap.Key;
const COLS = con.COLS;

// The field: a border on rows 2 and 23 and columns 0 and 79.
const TOP = 2;
const BOTTOM = 23;
const LEFT = 0;
const RIGHT = COLS - 1;
const W = RIGHT - LEFT - 1; // 78 cells across
const H = BOTTOM - TOP - 1; // 20 cells down
const MAX_LEN = W * H;

const STEP_TICKS = 9; // world ticks per move
const Dir = enum { up, down, left, right };

const Game = struct {
    body: [MAX_LEN]u16, // ring of cell indices (y * W + x)
    head: u32,
    len: u32,
    dir: Dir,
    next_dir: Dir,
    food: u16,
    score: u32,
    seed: u32,
    occupied: [MAX_LEN]bool,
};

fn rand(g: *Game) u32 {
    var x = g.seed;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    g.seed = x;
    return x;
}

fn cell(idx: u16, ch: u8, attr: u8) void {
    con.putAt(TOP + 1 + idx / W, LEFT + 1 + idx % W, ch, attr);
}

fn placeFood(g: *Game) void {
    var tries: u32 = 0;

    while (tries < 10000) : (tries += 1) {
        const idx: u16 = @intCast(rand(g) % MAX_LEN);

        if (!g.occupied[idx]) {
            g.food = idx;
            cell(idx, '*', 0x0C);
            return;
        }
    }
}

fn header(g: *Game, extra: []const u8) void {
    con.printAt(1, 0, 0x70, COLS, " snake | {s}score {d} | best {d} | arrows steer  p pauses  Esc: shell  F9: take it back", .{
        extra, g.score, root.cold().snake.best,
    });
}

fn newGame(g: *Game) void {
    con.clear();

    for (LEFT..RIGHT + 1) |x| {
        con.putAt(TOP, x, '#', 0x08);
        con.putAt(BOTTOM, x, '#', 0x08);
    }

    for (TOP..BOTTOM + 1) |y| {
        con.putAt(y, LEFT, '#', 0x08);
        con.putAt(y, RIGHT, '#', 0x08);
    }

    g.occupied = @splat(false);
    g.len = 4;
    g.head = 3;
    g.dir = .right;
    g.next_dir = .right;
    g.score = 0;
    const y = H / 2;

    for (0..4) |i| {
        const idx: u16 = @intCast(y * W + 10 + i);
        g.body[i] = idx;
        g.occupied[idx] = true;
        cell(idx, if (i == 3) '@' else 'o', 0x0A);
    }

    placeFood(g);
    header(g, "");
    root.cold().snake.games += 1;
}

/// Advance one cell. Returns false when the snake has hit something.
fn step(g: *Game) bool {
    g.dir = g.next_dir;
    const cur = g.body[g.head];
    var x: i32 = cur % W;
    var y: i32 = cur / W;

    switch (g.dir) {
        .up => y -= 1,
        .down => y += 1,
        .left => x -= 1,
        .right => x += 1,
    }

    if (x < 0 or y < 0 or x >= W or y >= H) return false;
    const next: u16 = @intCast(y * W + x);
    const eating = next == g.food;

    if (!eating) {
        // The tail moves on (before the collision test: chasing your own
        // tail is allowed).
        const tail_pos = (g.head + MAX_LEN + 1 - g.len) % MAX_LEN;
        const tail = g.body[tail_pos];
        g.occupied[tail] = false;
        cell(tail, ' ', con.ATTR);
    }

    if (g.occupied[next]) return false;
    cell(cur, 'o', 0x0A);
    g.head = (g.head + 1) % MAX_LEN;
    g.body[g.head] = next;
    g.occupied[next] = true;
    cell(next, '@', 0x0A);

    if (eating) {
        g.len += 1;
        g.score += 1;
        if (g.score > root.cold().snake.best) root.cold().snake.best = g.score;
        placeFood(g);
        header(g, "");
    }

    return true;
}

/// Wait for a key (ignoring everything else). Returns the key code.
fn waitKey() u8 {
    while (true) {
        const ev = sys.getEvent(0);
        if (root.Event.kind(ev) == root.Event.KEY) return @truncate(ev);
    }
}

pub fn run() void {
    // The whole game lives on this thread's stack, which is in the world:
    // it rewinds and persists like everything else.
    var g: Game = undefined;
    g.seed = root.root().ticks *% 2654435761 +% 12345;
    if (g.seed == 0) g.seed = 1;
    con.showCursor(false);
    newGame(&g);
    var next_step = root.root().ticks +% STEP_TICKS;

    outer: while (true) {
        const now = root.root().ticks;
        const wait = next_step -% now;
        const ev = if (wait == 0 or wait > 0x8000_0000) 0 else sys.getEvent(wait);

        if (ev == 0) {
            next_step = root.root().ticks +% STEP_TICKS;

            if (!step(&g)) {
                header(&g, "OUCH | ");
                con.textAt(12, 16, "  Game over. F9 takes it back; any key plays again.  ", 0x4F, 0);
                if (waitKey() == Key.esc) break :outer;
                newGame(&g);
                next_step = root.root().ticks +% STEP_TICKS;
            }

            continue;
        }

        var pause = false;

        switch (root.Event.kind(ev)) {
            root.Event.KEY => switch (@as(u8, @truncate(ev))) {
                Key.esc => break :outer,

                Key.up, 'w' => if (g.dir != .down) {
                    g.next_dir = .up;
                },

                Key.down, 's' => if (g.dir != .up) {
                    g.next_dir = .down;
                },

                Key.left, 'a' => if (g.dir != .right) {
                    g.next_dir = .left;
                },

                Key.right, 'd' => if (g.dir != .left) {
                    g.next_dir = .right;
                },

                'p', ' ' => pause = true,
                else => {},
            },

            // The power went out mid-game: do not let the snake run into a
            // wall while the player is still finding the keyboard.
            root.Event.AWAY => pause = true,

            else => {},
        }

        if (pause) {
            header(&g, "PAUSED | ");
            if (waitKey() == Key.esc) break :outer;
            header(&g, "");
            next_step = root.root().ticks +% STEP_TICKS;
        }
    }

    con.showCursor(true);
    root.root().focus = root.SHELL_TID;
}
