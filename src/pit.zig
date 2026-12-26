//! Programmable interval timer: the heartbeat, HZ interrupts a second.

const x86 = @import("x86.zig");
pub const HZ = 100;
const BASE_HZ = 1193182;

pub fn init() void {
    const div: u16 = @intCast(BASE_HZ / HZ);
    x86.outb(0x43, 0x34); // channel 0, lo/hi, rate generator
    x86.outb(0x40, @truncate(div));
    x86.outb(0x40, @truncate(div >> 8));
}

/// Measure the TSC frequency against PIT channel 2 (about 30 ms).
pub fn calibrateTscPerMs() u64 {
    const ms = 30;
    const count: u16 = @intCast(BASE_HZ * ms / 1000);
    x86.outb(0x61, (x86.inb(0x61) & 0xFD) | 0x01); // gate on, speaker off
    x86.outb(0x43, 0xB0); // channel 2, lo/hi, one-shot
    x86.outb(0x42, @truncate(count));
    x86.outb(0x42, @truncate(count >> 8));

    // Retrigger the one-shot by pulsing the gate.
    const g = x86.inb(0x61) & 0xFE;
    x86.outb(0x61, g);
    x86.outb(0x61, g | 1);

    const t0 = x86.rdtsc();
    var spins: u32 = 0;

    while (x86.inb(0x61) & 0x20 == 0) : (spins += 1) {
        if (spins > 50_000_000) break;
    }

    const t1 = x86.rdtsc();
    const per_ms = (t1 - t0) / ms;
    return if (per_ms == 0) 1 else per_ms;
}
