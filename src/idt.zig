//! Interrupt descriptor table and the assembly entry stubs.

const std = @import("std");
const gdt = @import("gdt.zig");

const Entry = extern struct {
    off_lo: u16 = 0,
    sel: u16 = 0,
    zero: u8 = 0,
    flags: u8 = 0,
    off_hi: u16 = 0,
};

var idt: [256]Entry align(8) = @splat(.{});
const Pseudo = extern struct { limit: u16 align(1), base: u32 align(1) };

/// Registers at the moment of a CPU exception, stored without touching the
/// (possibly broken) stack that was current.
pub const ExcRegs = extern struct {
    eax: u32 = 0,
    ecx: u32 = 0,
    edx: u32 = 0,
    ebx: u32 = 0,
    ebp: u32 = 0,
    esi: u32 = 0,
    edi: u32 = 0,
    frame: u32 = 0, // address of [vector, error, eip, cs, eflags]
};

pub export var exc_regs: ExcRegs = .{};
pub const PANIC_STACK_SIZE = 16384;
pub export var panic_stack: [PANIC_STACK_SIZE]u8 align(16) = undefined;
pub const KSTACK_SIZE = 32768;
pub export var kstack: [KSTACK_SIZE]u8 align(16) = undefined;
pub const VEC_SYSCALL = 0x80;

fn hasErrorCode(v: usize) bool {
    return switch (v) {
        8, 10, 11, 12, 13, 14, 17, 21 => true,
        else => false,
    };
}

fn stubs() []const u8 {
    @setEvalBranchQuota(100000);
    var s: []const u8 = ".section .text\n";

    // CPU exceptions: save the registers into kernel memory, move to the
    // panic stack, and only then call into Zig.
    for (0..32) |v| {
        s = s ++ std.fmt.comptimePrint("exc_stub_{d}:\n", .{v});
        if (!hasErrorCode(v)) s = s ++ "  pushl $0\n";
        s = s ++ std.fmt.comptimePrint("  pushl ${d}\n  jmp exc_common\n", .{v});
    }

    s = s ++
        \\exc_common:
        \\  movl %eax, exc_regs+0
        \\  movl %ecx, exc_regs+4
        \\  movl %edx, exc_regs+8
        \\  movl %ebx, exc_regs+12
        \\  movl %ebp, exc_regs+16
        \\  movl %esi, exc_regs+20
        \\  movl %edi, exc_regs+24
        \\  movl %esp, %eax
        \\  movl %eax, exc_regs+28
        \\
    ++ std.fmt.comptimePrint("  movl $panic_stack+{d}, %esp\n", .{PANIC_STACK_SIZE - 16}) ++
        \\  cld
        \\  xorl %ebp, %ebp
        \\  call exceptionEntry
        \\1: hlt
        \\  jmp 1b
        \\
    ;

    // Hardware interrupts and the software interrupt share one stub.
    for (irq_vectors) |v| {
        s = s ++ std.fmt.comptimePrint("irq_stub_{d}:\n  pushl $0\n  pushl ${d}\n  jmp irq_common\n", .{ v, v });
    }

    s = s ++ irq_common_asm;

    // Address tables for the IDT.
    s = s ++ ".section .rodata\n.balign 4\nexc_stub_table:\n";
    for (0..32) |v| s = s ++ std.fmt.comptimePrint("  .long exc_stub_{d}\n", .{v});
    s = s ++ "irq_stub_table:\n";
    for (irq_vectors) |v| s = s ++ std.fmt.comptimePrint("  .long irq_stub_{d}\n", .{v});
    s = s ++ ".section .text\n";
    return s;
}

const irq_vectors = [_]u8{ 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, VEC_SYSCALL };

/// One stub for the timer, the keyboard, COM1 and the software interrupt.
/// The registers are pushed on the interrupted stack, which for a thread is
/// inside the world, so the thread's context is saved in the world before
/// anything else happens. Then the kernel stack takes over. `in_world`
/// says whether a thread was interrupted or the kernel's own idle loop; in
/// the second case the frame is simply abandoned.
const irq_common_asm =
    \\irq_common:
    \\  pushal
    \\  cld
    \\  movl %esp, %eax
    \\  movl 32(%esp), %edx
    \\  movzbl in_world, %ecx
    \\  movb $0, in_world
    \\
++ std.fmt.comptimePrint("  movl $kstack+{d}, %esp\n", .{KSTACK_SIZE - 16}) ++
    \\  xorl %ebp, %ebp
    \\  subl $4, %esp
    \\  pushl %ecx
    \\  pushl %eax
    \\  pushl %edx
    \\  call irqEntry
    \\1: hlt
    \\  jmp 1b
    \\
;

comptime {
    asm (stubs());
}

extern const exc_stub_table: [32]u32;
extern const irq_stub_table: [irq_vectors.len]u32;

fn setGate(v: usize, handler: u32) void {
    idt[v] = .{
        .off_lo = @truncate(handler),
        .sel = gdt.KCODE,
        .flags = 0x8E, // present, ring 0, 32-bit interrupt gate
        .off_hi = @truncate(handler >> 16),
    };
}

pub fn init() void {
    for (0..32) |v| setGate(v, exc_stub_table[v]);
    for (irq_vectors, 0..) |v, i| setGate(v, irq_stub_table[i]);

    // Double fault: a task gate, so it works even with no usable stack.
    idt[8] = .{ .sel = gdt.TSS_DF, .flags = 0x85 };

    const p: Pseudo = .{ .limit = @sizeOf(@TypeOf(idt)) - 1, .base = @intFromPtr(&idt) };

    asm volatile ("lidtl (%[p])"
        :
        : [p] "r" (&p),
    );
}

pub const exception_names = [_][]const u8{
    "divide error",         "debug",                   "NMI",                 "breakpoint",
    "overflow",             "bound range",             "invalid opcode",      "device not available",
    "double fault",         "coprocessor overrun",     "invalid TSS",         "segment not present",
    "stack-segment fault",  "general protection fault", "page fault",          "reserved",
    "x87 error",            "alignment check",         "machine check",       "SIMD error",
};

pub fn exceptionName(v: u32) []const u8 {
    return if (v < exception_names.len) exception_names[v] else "unknown exception";
}
