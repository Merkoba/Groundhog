//! What happens when something goes wrong: CPU exceptions and kernel
//! assertion failures end up here.
const x86 = @import("x86.zig");
const serial = @import("serial.zig");
const vga = @import("vga.zig");
const gdt = @import("gdt.zig");
const idt = @import("idt.zig");
const fmt = @import("fmt.zig");
const sched = @import("sched.zig");

fn line(row: *usize, comptime f: []const u8, args: anytype) void {
    var b: [160]u8 = undefined;
    const s = fmt.buf(&b, f, args);
    serial.freshLine();
    serial.write(s);
    serial.write("\n");
    vga.rowText(row.*, s, 0x4F);
    row.* += 1;
}

export fn exceptionEntry() callconv(.c) noreturn {
    sched.in_world = 0;
    const r = idt.exc_regs;
    const f: *const [5]u32 = @ptrFromInt(r.frame);
    var row: usize = 8;
    line(&row, "*** CPU EXCEPTION {d}: {s} (error code {x})", .{ f[0], idt.exceptionName(f[0]), f[1] });
    line(&row, "  eip={x:0>8} cs={x:0>4} eflags={x:0>8} cr2={x:0>8}", .{ f[2], f[3], f[4], x86.readCr2() });
    line(&row, "  eax={x:0>8} ebx={x:0>8} ecx={x:0>8} edx={x:0>8}", .{ r.eax, r.ebx, r.ecx, r.edx });
    line(&row, "  esi={x:0>8} edi={x:0>8} ebp={x:0>8} esp={x:0>8}", .{ r.esi, r.edi, r.ebp, r.frame + 20 });
    line(&row, "halted.", .{});
    x86.halt();
}

pub fn doubleFaultEntry() callconv(.naked) noreturn {
    asm volatile (
        \\ cld
        \\ call doubleFaultMain
        \\1: hlt
        \\ jmp 1b
    );
}

export fn doubleFaultMain() callconv(.c) noreturn {
    sched.in_world = 0;
    const t = &gdt.tss_main;
    var row: usize = 8;
    line(&row, "*** CPU EXCEPTION 8: double fault", .{});
    line(&row, "  eip={x:0>8} cs={x:0>4} eflags={x:0>8} cr2={x:0>8}", .{ t.eip, t.cs, t.eflags, x86.readCr2() });
    line(&row, "  eax={x:0>8} ebx={x:0>8} ecx={x:0>8} edx={x:0>8}", .{ t.eax, t.ebx, t.ecx, t.edx });
    line(&row, "  esi={x:0>8} edi={x:0>8} ebp={x:0>8} esp={x:0>8}", .{ t.esi, t.edi, t.ebp, t.esp });
    line(&row, "halted.", .{});
    x86.halt();
}

pub fn call(msg: []const u8, ra: ?usize) noreturn {
    x86.cli();
    sched.in_world = 0;
    var row: usize = 8;
    line(&row, "*** KERNEL PANIC: {s} (from {x:0>8})", .{ msg, ra orelse 0 });
    line(&row, "halted.", .{});
    x86.halt();
}
