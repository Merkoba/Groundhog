//! Raw CPU access: port I/O, control registers, flags.

pub inline fn outb(port: u16, val: u8) void {
    asm volatile ("outb %[val], %[port]"
        :
        : [val] "{al}" (val),
          [port] "{dx}" (port),
    );
}

pub inline fn inb(port: u16) u8 {
    return asm volatile ("inb %[port], %[ret]"
        : [ret] "={al}" (-> u8),
        : [port] "{dx}" (port),
    );
}

pub inline fn outw(port: u16, val: u16) void {
    asm volatile ("outw %[val], %[port]"
        :
        : [val] "{ax}" (val),
          [port] "{dx}" (port),
    );
}

pub inline fn inw(port: u16) u16 {
    return asm volatile ("inw %[port], %[ret]"
        : [ret] "={ax}" (-> u16),
        : [port] "{dx}" (port),
    );
}

pub inline fn outl(port: u16, val: u32) void {
    asm volatile ("outl %[val], %[port]"
        :
        : [val] "{eax}" (val),
          [port] "{dx}" (port),
    );
}

pub inline fn inl(port: u16) u32 {
    return asm volatile ("inl %[port], %[ret]"
        : [ret] "={eax}" (-> u32),
        : [port] "{dx}" (port),
    );
}

/// Read `count` 16-bit words from a port into `buf`.
pub inline fn insw(port: u16, buf: [*]u8, count: usize) void {
    asm volatile ("pushl %%edi; pushl %%ecx; cld; rep insw; popl %%ecx; popl %%edi"
        :
        : [port] "{dx}" (port),
          [buf] "{edi}" (buf),
          [count] "{ecx}" (count),
        : .{ .memory = true, .cc = true });
}

/// Write `count` 16-bit words from `buf` to a port.
pub inline fn outsw(port: u16, buf: [*]const u8, count: usize) void {
    asm volatile ("pushl %%esi; pushl %%ecx; cld; rep outsw; popl %%ecx; popl %%esi"
        :
        : [port] "{dx}" (port),
          [buf] "{esi}" (buf),
          [count] "{ecx}" (count),
        : .{ .memory = true, .cc = true });
}

pub inline fn cli() void {
    asm volatile ("cli");
}

pub inline fn sti() void {
    asm volatile ("sti");
}

pub inline fn hlt() void {
    asm volatile ("hlt");
}

pub inline fn eflags() u32 {
    return asm volatile ("pushfl; popl %[ret]"
        : [ret] "=r" (-> u32),
    );
}

pub const IF: u32 = 1 << 9;

/// Disable interrupts and return whether they were enabled.
pub inline fn irqSave() bool {
    const f = eflags();
    cli();
    return f & IF != 0;
}

pub inline fn irqRestore(was_on: bool) void {
    if (was_on) sti();
}

pub inline fn readCr0() u32 {
    return asm volatile ("movl %%cr0, %[ret]"
        : [ret] "=r" (-> u32),
    );
}

pub inline fn writeCr0(v: u32) void {
    asm volatile ("movl %[v], %%cr0"
        :
        : [v] "r" (v),
    );
}

pub inline fn readCr2() u32 {
    return asm volatile ("movl %%cr2, %[ret]"
        : [ret] "=r" (-> u32),
    );
}

pub inline fn readCr3() u32 {
    return asm volatile ("movl %%cr3, %[ret]"
        : [ret] "=r" (-> u32),
    );
}

pub inline fn writeCr3(v: u32) void {
    asm volatile ("movl %[v], %%cr3"
        :
        : [v] "r" (v),
        : .{ .memory = true });
}

pub inline fn readCr4() u32 {
    return asm volatile ("movl %%cr4, %[ret]"
        : [ret] "=r" (-> u32),
    );
}

pub inline fn writeCr4(v: u32) void {
    asm volatile ("movl %[v], %%cr4"
        :
        : [v] "r" (v),
    );
}

pub inline fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;

    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );

    return (@as(u64, hi) << 32) | lo;
}

/// A short delay for slow legacy devices.
pub inline fn ioWait() void {
    outb(0x80, 0);
}

pub fn halt() noreturn {
    while (true) {
        cli();
        hlt();
    }
}
