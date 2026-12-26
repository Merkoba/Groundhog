//! Flat segments, the main TSS, and a second TSS reached through a task
//! gate for double faults. In ring 0 the CPU pushes exception frames onto
//! whatever stack is current; when that stack is the problem (overflow into
//! a guard page, a trashed ESP) only a hardware task switch can deliver the
//! fault. The GDT and both TSSes must be writable: the CPU sets Accessed and
//! Busy bits in them.

const x86 = @import("x86.zig");
pub const KCODE = 0x08;
pub const KDATA = 0x10;
pub const TSS_MAIN = 0x18;
pub const TSS_DF = 0x20;

pub const Tss = extern struct {
    link: u32 = 0,
    esp0: u32 = 0,
    ss0: u32 = 0,
    esp1: u32 = 0,
    ss1: u32 = 0,
    esp2: u32 = 0,
    ss2: u32 = 0,
    cr3: u32 = 0,
    eip: u32 = 0,
    eflags: u32 = 0,
    eax: u32 = 0,
    ecx: u32 = 0,
    edx: u32 = 0,
    ebx: u32 = 0,
    esp: u32 = 0,
    ebp: u32 = 0,
    esi: u32 = 0,
    edi: u32 = 0,
    es: u32 = 0,
    cs: u32 = 0,
    ss: u32 = 0,
    ds: u32 = 0,
    fs: u32 = 0,
    gs: u32 = 0,
    ldt: u32 = 0,
    iomap: u32 = 0,
};

var gdt: [5]u64 align(8) = .{
    0,
    0x00CF9A000000FFFF, // ring 0 code, flat 4 GiB
    0x00CF92000000FFFF, // ring 0 data, flat 4 GiB
    0,
    0,
};

pub var tss_main: Tss = .{};
pub var tss_df: Tss = .{};
const DF_STACK_SIZE = 16384;
var df_stack: [DF_STACK_SIZE]u8 align(16) = undefined;
const Pseudo = extern struct { limit: u16 align(1), base: u32 align(1) };

fn tssDescriptor(t: *const Tss) u64 {
    const base: u64 = @intFromPtr(t);
    const limit: u64 = @sizeOf(Tss) - 1;

    return (limit & 0xFFFF) | ((base & 0xFFFFFF) << 16) | (@as(u64, 0x89) << 40) |
        (((limit >> 16) & 0xF) << 48) | (((base >> 24) & 0xFF) << 56);
}

/// (Re)fill the double-fault TSS so the next double fault starts cleanly.
fn armDoubleFault(entry: u32) void {
    tss_df = .{
        .cr3 = x86.readCr3(),
        .eip = entry,
        .eflags = 0x2,
        .esp = @intFromPtr(&df_stack) + DF_STACK_SIZE - 16,
        .ebp = 0,
        .es = KDATA,
        .cs = KCODE,
        .ss = KDATA,
        .ds = KDATA,
        .fs = KDATA,
        .gs = KDATA,
        .ss0 = KDATA,
        .esp0 = @intFromPtr(&df_stack) + DF_STACK_SIZE - 16,
        .iomap = @as(u32, @sizeOf(Tss)) << 16,
    };
}

var df_entry: u32 = 0;

pub fn init(double_fault_entry: u32) void {
    df_entry = double_fault_entry;
    tss_main = .{ .ss0 = KDATA, .cr3 = x86.readCr3(), .iomap = @as(u32, @sizeOf(Tss)) << 16 };
    armDoubleFault(df_entry);
    gdt[3] = tssDescriptor(&tss_main);
    gdt[4] = tssDescriptor(&tss_df);
    const p: Pseudo = .{ .limit = @sizeOf(@TypeOf(gdt)) - 1, .base = @intFromPtr(&gdt) };

    asm volatile (
        \\ lgdtl (%[p])
        \\ movw $0x10, %%ax
        \\ movw %%ax, %%ds
        \\ movw %%ax, %%es
        \\ movw %%ax, %%fs
        \\ movw %%ax, %%gs
        \\ movw %%ax, %%ss
        \\ ljmpl $0x08, $1f
        \\1:
        \\ movw $0x18, %%ax
        \\ ltr %%ax
        :
        : [p] "r" (&p),
        : .{ .eax = true, .memory = true });
}

/// Paging has been switched on (or CR3 changed): both TSSes must agree.
pub fn setCr3(cr3: u32) void {
    tss_main.cr3 = cr3;
    tss_df.cr3 = cr3;
}

/// Called from inside the double-fault task before resuming anything: put
/// the task register back on the main TSS, clear both Busy bits' damage and
/// the Nested Task flag, so the next iret is an ordinary iret and the next
/// double fault can be delivered again.
pub fn leaveDoubleFaultTask() void {
    gdt[3] = tssDescriptor(&tss_main); // type 9: available (not busy)

    asm volatile (
        \\ pushfl
        \\ andl $0xFFFFBFFF, (%%esp)
        \\ popfl
        \\ movw $0x18, %%ax
        \\ ltr %%ax
        ::: .{ .eax = true, .memory = true, .cc = true });

    armDoubleFault(df_entry);
    gdt[4] = tssDescriptor(&tss_df);
}
