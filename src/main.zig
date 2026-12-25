//! Groundhog: a toy operating system with a whole-machine undo button.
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
const rtc = @import("rtc.zig");
const multiboot = @import("multiboot.zig");
const paging = @import("paging.zig");
const layout = @import("layout.zig");
const sched = @import("sched.zig");
const history = @import("history.zig");
const disk = @import("disk.zig");
const timeline = @import("timeline.zig");
const root = @import("world/root.zig");
const statusbar = @import("statusbar.zig");
const kpanic = @import("panic.zig");
const fmt = @import("fmt.zig");
const genesis = @import("world/genesis.zig");

comptime {
    _ = multiboot;
}

pub const panic = @import("zigpanic.zig").Panic(kpanic.call);

/// Kept in the image so that `-Dsalt=...` changes the build ID without
/// changing behaviour.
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

/// Kernel boot messages go to serial only (and the status bar); the
/// world's screen is the world's.
pub fn klog(comptime f: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    serial.freshLine();
    serial.write("[kernel] ");
    serial.write(fmt.buf(&b, f, args));
    serial.write("\n");
}

/// Zero every mapped world page and write a newborn world into it.
pub fn freshWorld() void {
    for (0..layout.WORLD_PAGES) |p| {
        if (paging.isMapped(p)) @memset(paging.worldPage(p), 0);
    }
    genesis.create(rtc.now());
    history.reset();
}

export fn kmain(magic: u32, info: *const multiboot.Info) callconv(.c) noreturn {
    serial.init();
    vga.init();
    klog("Groundhog booting", .{});
    if (!multiboot.parse(magic, info)) @panic("not loaded by a Multiboot loader");
    gdt.init(@intFromPtr(&kpanic.doubleFaultEntry));
    idt.init();
    pic.init();
    pit.init();
    kbd.init();
    paging.init(history.REGION_BYTES);
    klog("paging on: world {x:0>8} (phys {x:0>8}), shadow phys {x:0>8}, journal phys {x:0>8} ({d} MiB)", .{
        layout.WORLD_BASE, paging.world_phys, paging.shadow_phys, paging.journal_phys, paging.journal_bytes >> 20,
    });
    const b = disk.boot();
    const id = disk.buildId();
    klog("build id {x:0>2}{x:0>2}{x:0>2}{x:0>2}..., layout {d}, journal {d} MiB, disk {s}", .{
        id[0], id[1], id[2], id[3], layout.LAYOUT_VERSION, layout.JOURNAL_MB, if (b.kind != .fresh or disk.hold() != .nodisk) "present" else "absent",
    });
    switch (b.kind) {
        .resumed => {
            // The world's screen is exactly as it was left; anything said
            // inside it must happen as an event in the world.
            root.pushInput(root.Event.AWAY | @min(b.away, 0x00FF_FFFF));
            klog("boot: resumed world from slot {d} (flush #{d}); it was away for {d} s", .{ b.slot, b.seq, b.away });
            timeline.setNote("resumed flush #{d}, away {d}s", .{ b.seq, b.away });
        },
        .fresh => {
            freshWorld();
            klog("boot: fresh world (no saved world on disk)", .{});
            timeline.setNote("fresh world", .{});
        },
        .set_aside => {
            freshWorld();
            if (b.mismatch) {
                klog("boot: set aside an incompatible world (build ID or layout mismatch). Fresh world, NOT persisted; the old world stays on disk until 'forget'", .{});
            } else {
                klog("boot: set aside the saved world as asked (fresh). Fresh world, NOT persisted; the saved world stays on disk until 'forget'", .{});
            }
        },
    }
    sched.refresh();
    kpanic.ready = true;
    sched.exit();
}
