//! CMOS real-time clock. Wall time does not rewind; that is the point.

const x86 = @import("x86.zig");

fn reg(r: u8) u8 {
    x86.outb(0x70, r | 0x80); // keep NMI off while we talk to CMOS
    return x86.inb(0x71);
}

fn bcd(v: u8) u32 {
    return (v >> 4) * 10 + (v & 0x0F);
}

const Raw = struct { s: u8, m: u8, h: u8, d: u8, mo: u8, y: u8 };

fn readRaw() Raw {
    var spins: u32 = 0;
    while (reg(0x0A) & 0x80 != 0 and spins < 100000) : (spins += 1) {}
    return .{ .s = reg(0), .m = reg(2), .h = reg(4), .d = reg(7), .mo = reg(8), .y = reg(9) };
}

/// Seconds since 1970-01-01 (UTC, as far as the CMOS clock knows).
pub fn now() u32 {
    var a = readRaw();
    var tries: u32 = 0;

    while (tries < 5) : (tries += 1) {
        const b = readRaw();
        if (a.s == b.s and a.m == b.m and a.h == b.h and a.d == b.d and a.mo == b.mo and a.y == b.y) break;
        a = b;
    }

    const status_b = reg(0x0B);
    const binary = status_b & 0x04 != 0;
    var s: u32 = a.s;
    var m: u32 = a.m;
    var h: u32 = a.h & 0x7F;
    var d: u32 = a.d;
    var mo: u32 = a.mo;
    var y: u32 = a.y;

    if (!binary) {
        s = bcd(a.s);
        m = bcd(a.m);
        h = bcd(a.h & 0x7F);
        d = bcd(a.d);
        mo = bcd(a.mo);
        y = bcd(a.y);
    }

    if (status_b & 0x02 == 0 and a.h & 0x80 != 0) h = (h % 12) + 12; // 12-hour PM
    y += 2000;
    if (mo < 1 or mo > 12) mo = 1;
    if (d < 1) d = 1;
    return daysFromCivil(y, mo, d) * 86400 + h * 3600 + m * 60 + s;
}

fn daysFromCivil(y_in: u32, m: u32, d: u32) u32 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = y / 400;
    const yoe = y - era * 400;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = (153 * mp + 2) / 5 + d - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct { year: u32, month: u32, day: u32, hour: u32, min: u32, sec: u32 };

pub fn civil(t: u32) Civil {
    const days = t / 86400;
    const rem = t % 86400;
    const z = days + 719468;
    const era = z / 146097;
    const doe = z - era * 146097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + (if (m <= 2) @as(u32, 1) else 0);
    return .{ .year = y, .month = m, .day = d, .hour = rem / 3600, .min = (rem % 3600) / 60, .sec = rem % 60 };
}
