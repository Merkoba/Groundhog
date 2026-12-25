# Groundhog progress

Spec: `prompt.txt` (re-read the relevant section at the start of each milestone).

## Status
- **M1 done** (tag `m1`): boots via Multiboot in QEMU, serial + VGA console,
  PS/2 keyboard and COM1 input, PIT/PIC, exception register dump, test harness.
- **M2 done** (tag `m2`): paging, world region, heap, preemptive threads,
  virtual screen + tray, shell built-ins, count/spin/churn, basic control
  channel (status, screen dump, counters), mutable-globals allowlist test.
- **M3 done** (tag `m3`): shadows at 10 Hz from PTE Dirty bits, journal ring
  with swap-based back/forward, per-page CRC32 + folded world checksum,
  time stop/scrub hotkeys with kernel key repeat, `undo`, `history`,
  control channel (s e r b B f F p c v d n), status bar.
- Next: **M4** (persistence: two-slot crash-consistent flush, resume, build ID, forget).

## Architecture notes (decisions already made)
- Memory: kernel identity-mapped at 1 MiB (text/rodata RO, page 0 absent);
  world at virt 0x4000_0000 (16 MiB, 4 KiB pages, mapped once), shadow at
  0x5000_0000, journal at 0x6000_0000 (4 MiB PSE pages). Physical: carved
  from RAM after the kernel, 4 MiB aligned (world phys 0x0040_0000 today;
  the control channel reports it).
- World pages: 0 root (hot), 1 screen, 2..15 cold, 16..271 stack slots
  (16 slots x 16 pages, first page of each is an unmapped guard), 272.. heap.
- Interrupt stub (`idt.zig` irq_common): pushal on interrupted stack, then
  kernel stack, `irqEntry(vec, frame, from_world)` which never returns;
  kernel leaves only via `sched.exit()` (resume thread from world, or idle).
  `sched.in_world` tells the stub whether a thread or the idle loop was hit.
- Syscalls: `int 0x80`, eax = number (world/sys.zig), ebx = arg, result in
  saved frame eax. Blocking waits are completed by `sched.pick()`.
- Service functions (svc.zig): direct calls with IF=0, never block.
- Input: single world queue of u32 events (kind in top byte) + `focus` tid.
- Control channel: escape byte 0x02 then a command letter; replies `@@word k=v`.
- Hotkeys (decoded in kbd.zig): F9 back, Shift+F9 back 1 s, F10 forward,
  Shift+F10 forward 1 s, F11 stop, F12 resume.
- Build: ReleaseSafe (`.safe`), `-Dsalt=`, `-Djournal-mb=`.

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

## History internals (history.zig / timeline.zig)
- Journal region = epoch records (16 B each, ring by epoch % SLOTS) + u16
  slot->page table + page slots. `epoch`/`base`/`top`/`gen`; record n holds
  pre-images of pages changed between n-1 and n plus checksum of epoch n.
  Stepping swaps slot <-> shadow and copies to world, so the same code goes
  back and forward. `truncateFuture()` on resume/undo bumps `gen`.
- Checksum: zlib CRC32 per page; world sum = sum of mix(crc, page) (see
  `mix` in history.zig and harness.py, they must match).
- `history.stale[slot][page]` is marked on every shadow copy and restore (for M4).
- `history.critical` is set around shadow/journal mutation (for M5).
- Tests: `harness.build_variant("small", "-Djournal-mb=32")` builds into
  `.tmp/build-small`; use `vm.wait_epochs(n)` not wall sleeps for world time.
- QEMU `sendkey K ms` queues press, delay, release, delay: the harness
  blocks 2x hold. Monitor file paths must be quoted (`pmemsave a n "path"`).

## Measured facts
- Idle shell dirties 1.1 pages/epoch; with `count` 3.0 pages/epoch
  (root, screen, count's stack) => 131072 slots / 30 pages/s = ~72 min.
- QEMU passes the kernel path as the first word of the Multiboot cmdline.
- QEMU reports 1022 MiB usable above 1 MiB with `-m 1024`.

## Known broken
- nothing yet
