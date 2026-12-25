//! Groundhog: a toy operating system with a whole-machine undo button.
//! Milestone 1: boot, interrupts, a console and a prompt.
const std = @import("std");
const build_options = @import("build_options");
const x86 = @import("x86.zig");
const serial = @import("serial.zig");
const vga = @import("vga.zig");
const gdt = @import("gdt.zig");
const idt = @import("idt.zig");
const pic = @import("pic.zig");
const pit = @import("pit.zig");
const kbd = @import("kbd.zig");
const keymap = @import("keymap.zig");
const multiboot = @import("multiboot.zig");
const fmt = @import("fmt.zig");

comptime {
    _ = multiboot;
}

/// Kept in the image so that `-Dsalt=...` changes the build ID.
export const build_salt: [32]u8 = blk: {
    var s: [32]u8 = @splat(0);
    for (build_options.salt, 0..) |c, i| {
        if (i < 32) s[i] = c;
    }
    break :blk s;
};

export fn _start() callconv(.naked) noreturn {
    asm volatile (std.fmt.comptimePrint(
            \\ cli
            \\ cld
            \\ movl $kstack+{d}, %esp
            \\ xorl %ebp, %ebp
            \\ subl $8, %esp
            \\ pushl %ebx
            \\ pushl %eax
            \\ call kmain
            \\1: hlt
            \\ jmp 1b
        , .{idt.KSTACK_SIZE - 16}));
}

// ---- console (kernel-side for this milestone) ----

var screen: [vga.WORLD_ROWS * vga.COLS]u16 = @splat(0x0720);
var cur_row: usize = 0;
var cur_col: usize = 0;

fn scroll() void {
    std.mem.copyForwards(u16, screen[0 .. (vga.WORLD_ROWS - 1) * vga.COLS], screen[vga.COLS..]);
    for (screen[(vga.WORLD_ROWS - 1) * vga.COLS ..]) |*c| c.* = 0x0720;
}

fn putc(c: u8) void {
    switch (c) {
        '\n' => {
            cur_col = 0;
            cur_row += 1;
        },
        0x08 => {
            if (cur_col > 0) {
                cur_col -= 1;
                screen[cur_row * vga.COLS + cur_col] = 0x0720;
            }
        },
        else => {
            screen[cur_row * vga.COLS + cur_col] = 0x0700 | @as(u16, c);
            cur_col += 1;
            if (cur_col == vga.COLS) {
                cur_col = 0;
                cur_row += 1;
            }
        },
    }
    if (cur_row == vga.WORLD_ROWS) {
        scroll();
        cur_row = vga.WORLD_ROWS - 1;
    }
}

fn print(s: []const u8) void {
    for (s) |c| {
        putc(c);
        if (c == 0x08) serial.write("\x08 \x08") else serial.write(&.{c});
    }
    vga.blit(&screen);
    vga.setCursor(@intCast(cur_row * vga.COLS + cur_col));
}

fn printf(comptime f: []const u8, args: anytype) void {
    var b: [256]u8 = undefined;
    print(fmt.buf(&b, f, args));
}

// ---- input queue filled by interrupt handlers ----

var inq: [64]u8 = undefined;
var inq_head: usize = 0;
var inq_tail: usize = 0;
var ticks: u32 = 0;
var last_serial_cr: bool = false;

fn pushKey(c: u8) void {
    const next = (inq_head + 1) % inq.len;
    if (next == inq_tail) return;
    inq[inq_head] = c;
    inq_head = next;
}

fn popKey() ?u8 {
    if (inq_head == inq_tail) return null;
    const c = inq[inq_tail];
    inq_tail = (inq_tail + 1) % inq.len;
    return c;
}

export fn irqEntry(frame: *[13]u32) callconv(.c) void {
    const vec = frame[8];
    switch (vec) {
        0x20 => {
            ticks += 1;
            if (kbd.tick()) |ev| switch (ev) {
                .key => |k| pushKey(k),
                .hotkey => {},
            };
            pic.eoi(0);
        },
        0x21 => {
            if (kbd.readPort()) |sc| {
                if (kbd.scancode(sc)) |ev| switch (ev) {
                    .key => |k| pushKey(k),
                    .hotkey => {},
                };
            }
            pic.eoi(1);
        },
        0x24 => {
            while (serial.poll()) |b| {
                const was_cr = last_serial_cr;
                last_serial_cr = b == '\r';
                switch (b) {
                    '\r' => pushKey('\n'),
                    '\n' => if (!was_cr) pushKey('\n'),
                    0x7F => pushKey(0x08),
                    else => pushKey(b),
                }
            }
            pic.eoi(4);
        },
        0x27 => if (pic.inService(7)) pic.eoi(7),
        0x2F => if (pic.inService(15)) pic.eoi(15),
        else => if (vec >= 0x20 and vec < 0x30) pic.eoi(@intCast(vec - 0x20)),
    }
}

// ---- exceptions ----

fn dumpLine(row: *usize, comptime f: []const u8, args: anytype) void {
    var b: [160]u8 = undefined;
    const s = fmt.buf(&b, f, args);
    serial.freshLine();
    serial.write(s);
    serial.write("\n");
    vga.rowText(row.*, s, 0x4F);
    row.* += 1;
}

export fn exceptionEntry() callconv(.c) noreturn {
    const r = idt.exc_regs;
    const f: *const [5]u32 = @ptrFromInt(r.frame);
    var row: usize = 8;
    dumpLine(&row, "*** CPU EXCEPTION {d}: {s} (error code {x})", .{ f[0], idt.exceptionName(f[0]), f[1] });
    dumpLine(&row, "  eip={x:0>8} cs={x:0>4} eflags={x:0>8} cr2={x:0>8}", .{ f[2], f[3], f[4], x86.readCr2() });
    dumpLine(&row, "  eax={x:0>8} ebx={x:0>8} ecx={x:0>8} edx={x:0>8}", .{ r.eax, r.ebx, r.ecx, r.edx });
    dumpLine(&row, "  esi={x:0>8} edi={x:0>8} ebp={x:0>8} esp={x:0>8}", .{ r.esi, r.edi, r.ebp, r.frame + 20 });
    dumpLine(&row, "halted.", .{});
    x86.halt();
}

fn doubleFaultEntry() callconv(.naked) noreturn {
    asm volatile (
        \\ cld
        \\ call doubleFaultMain
        \\1: hlt
        \\ jmp 1b
    );
}

export fn doubleFaultMain() callconv(.c) noreturn {
    const t = &gdt.tss_main;
    var row: usize = 8;
    dumpLine(&row, "*** CPU EXCEPTION 8: double fault", .{});
    dumpLine(&row, "  eip={x:0>8} cs={x:0>4} eflags={x:0>8} cr2={x:0>8}", .{ t.eip, t.cs, t.eflags, x86.readCr2() });
    dumpLine(&row, "  eax={x:0>8} ebx={x:0>8} ecx={x:0>8} edx={x:0>8}", .{ t.eax, t.ebx, t.ecx, t.edx });
    dumpLine(&row, "  esi={x:0>8} edi={x:0>8} ebp={x:0>8} esp={x:0>8}", .{ t.esi, t.edi, t.ebp, t.esp });
    dumpLine(&row, "halted.", .{});
    x86.halt();
}

fn panicCall(msg: []const u8, ra: ?usize) noreturn {
    x86.cli();
    var row: usize = 8;
    dumpLine(&row, "*** KERNEL PANIC: {s} (from {x:0>8})", .{ msg, ra orelse @returnAddress() });
    dumpLine(&row, "halted.", .{});
    x86.halt();
}

pub const panic = @import("zigpanic.zig").Panic(panicCall);

// ---- shell ----

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn runCommand(line: []const u8) void {
    const cmd = std.mem.trim(u8, line, " ");
    if (cmd.len == 0) return;
    if (eql(cmd, "help")) {
        print("commands: help, uptime, clear, crash\n");
    } else if (eql(cmd, "uptime")) {
        printf("up {d}.{d:0>2} s\n", .{ ticks / pit.HZ, ticks % pit.HZ });
    } else if (eql(cmd, "clear")) {
        for (&screen) |*c| c.* = 0x0720;
        cur_row = 0;
        cur_col = 0;
    } else if (eql(cmd, "crash")) {
        asm volatile ("ud2");
    } else {
        printf("unknown command: {s} (try 'help')\n", .{cmd});
    }
}

export fn kmain(magic: u32, info: *const multiboot.Info) callconv(.c) noreturn {
    serial.init();
    serial.write("\nGroundhog booting\n");
    vga.init();
    if (!multiboot.parse(magic, info)) @panic("not loaded by a Multiboot loader");
    gdt.init(@intFromPtr(&doubleFaultEntry));
    idt.init();
    pic.init();
    pit.init();
    kbd.init();

    print("Groundhog 0.1 - it keeps waking up in the same day\n");
    printf("RAM {d} MiB, cmdline \"{s}\"\n", .{ (multiboot.ram_end - multiboot.ram_base) >> 20, multiboot.cmdline() });
    vga.rowText(vga.STATUS_ROW, " groundhog | milestone 1", 0x70);
    print("> ");
    x86.sti();

    var line: [128]u8 = undefined;
    var len: usize = 0;
    while (true) {
        x86.cli();
        const k = popKey();
        if (k == null) {
            asm volatile ("sti; hlt");
            continue;
        }
        x86.sti();
        const c = k.?;
        if (c == '\n') {
            print("\n");
            runCommand(line[0..len]);
            len = 0;
            print("> ");
        } else if (c == 0x08) {
            if (len > 0) {
                len -= 1;
                print("\x08");
            }
        } else if (c >= 0x20 and c < 0x7F and len < line.len) {
            line[len] = c;
            len += 1;
            print(&.{c});
        }
    }
}
