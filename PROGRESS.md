# Groundhog progress

Spec: `prompt.txt` (re-read the relevant section at the start of each milestone).

## Status
- **M1 done** (tag `m1`): boots via Multiboot in QEMU, serial + VGA console,
  PS/2 keyboard and COM1 input, PIT/PIC, exception register dump, test harness.
- Next: **M2** (paging, the world, threads, virtual screen, shell built-ins, count).

## How to build / run / test
- `nix-shell --run ./run.sh` (window), extra args pass to QEMU.
- `nix-shell --run ./test.sh` (all tests), `./test.sh test_01_boot` (one module),
  `GROUNDHOG_ACCEL=tcg` for TCG.
- Tests put sockets and disk images under `.tmp/` (gitignored), never `/tmp`.

## Zig 0.17.1 spellings that work
- Optimize modes are `.debug/.safe/.fast/.small` (`std.lang.Optimize`).
- `@backingInt(enum)` (not `@intFromEnum`), `@splat(x)` for arrays (`**` is gone).
- Inline asm: `asm volatile ("..." : [out] "={eax}" (-> u32), : [in] "{ebx}" (x), : .{ .memory = true });`
  at most one output; clobbers are a struct literal.
- `callconv(.naked)`, `callconv(.c)`; global asm via `comptime { asm(str); }`.
- Panic namespace: `pub const panic = struct { call, outOfBounds, ... }` in root
  (see `src/zigpanic.zig`; needs every function simple_panic.zig has).
- Formatting: `var w: std.Io.Writer = .fixed(buf); w.print(...); w.buffered()`.
- build.zig: `b.addExecutable(.{ .root_module = b.createModule(...), .use_llvm = true, .use_lld = true })`,
  `exe.setLinkerScript`, `exe.build_id = .sha1`, target features via
  `query.cpu_features_sub.addFeature(@backingInt(F.sse))`.
- Function parameters may not shadow file-scope declarations.

## Measured facts
- QEMU passes the kernel path as the first word of the Multiboot cmdline.
- QEMU reports 1022 MiB usable above 1 MiB with `-m 1024`.

## Known broken
- nothing yet
