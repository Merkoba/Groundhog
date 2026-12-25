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
- **M4 done** (tag `m4`): two-slot crash-consistent disk image, async
  periodic flush, probation, resume at boot with "away" notice, build-ID /
  layout check with no-overwrite rule, `sync`, `forget`, `-append fresh|oldslot`,
  kill-torture and build-ID tests, Python image verifier.
- **M5 done** (tag `m5`): recoverable panics (exceptions, double fault via
  task gate, kernel assertions), escalating rewind offer with stop-thread /
  older-slot / fresh-world answers, `crash` flavours, panic tests.
- **M6 done** (tag `m6`): notepad, snake, greetings, README, app tests,
  `tools/horizon.py`. Optional stretches (third slot, persistent history,
  ISO, `diff`, visual timeline) NOT built; README says so.
- Stopped at the M6 boundary with everything tested under KVM and TCG.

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

## Persistence internals (disk.zig / ata.zig)
- Disk: slot s at LBA s*32816 (48 header sectors + 4096 pages * 8). Header:
  magic "GROUNDHG", format, layout, build_id[20], seq, rtc, world_ticks,
  world_pages, header_crc (offset 52, CRC32 with field zeroed), page_crc[4096]
  at 56, page_flag[4096] (0 hole, 1 zero, 2 data). Parsed by harness.parse_image.
- Flush = begin() [paused: DMA-write stale non-zero pages from shadow, build
  header, issue CACHE FLUSH] -> advance() per tick [when drive ready: write
  header, issue CACHE FLUSH] -> commit. `disk.flush()` runs it synchronously.
  `disk.abandon()` drops a pending one (for the panic path).
- stale[slot][page]=false means that slot's data area holds the page as it
  is in the shadow. Cleared as pages are written, set by history.refresh().
- `cur_slot` = slot loaded from / last written; target = the other.
- Writes use bus-master DMA (PIIX3 BAR4 via PCI config); PIO `rep outsw` is
  one VM exit per word under KVM (~2 ms/sector measured), reads stay PIO.
- Harness: after boot use `vm.wait_boot()` (boot line + status), not a prompt.
  Torture bounds use (tick, count) samples vs `flush_ticks`; samples newer
  than the resumed image are dropped each boot (abandoned future).

## Panic internals (panic.zig)
- Entries: `exceptionEntry` (stub saved regs in idt.exc_regs, panic stack),
  `doubleFaultMain` (task gate; calls gdt.leaveDoubleFaultTask first),
  `call` (Zig panics; copies msg, switches to panic stack). All -> `handle()`.
- Halts if `history.critical` / `disk.critical` / nested / before `ready`.
- Offer rules: y if hist>0 or level==0; s from level>=1 when a thread
  faulted; o if (hist==0 or already rewound to base) and older slot usable;
  f if level>0 or hist==0; n always. Distance = 2*5^level epochs, clamped.
  Level resets after max(10 s, 2*last distance) of world-run time.
- Serial markers for tests: `@@panic begin`, `@@panic offer level= options=
  history= distance=`, `@@panic ready` (after a 300 ms drain), `@@panic
  resumed`, `@@panic halted`.
- After a rewind the shell may still have the fatal command typed on its
  line (not yet entered): tests rub it out with backspaces, never "\r".

## Apps (src/world/notepad.zig, snake.zig)
- Foreground programs: `thread.spawn` gives them focus; they set
  `root.focus = SHELL_TID` and return on Esc; the shell sits in
  `sys.waitFocus()` meanwhile, then clears rows 1..23.
- Notepad text is a heap buffer owned by `cold.notepad` (survives Esc).
  Snake's whole game state is on its thread stack.

## Measured facts
- World pause per flush under KVM: 1-3 ms (incremental and full, young
  world, 56 pages); begin->durable ~20-40 ms (two host fsyncs, world runs).
  Before DMA it was ~190 ms.
- Idle shell dirties 1.1 pages/epoch; with `count` 3.0 pages/epoch
  (root, screen, count's stack) => 131072 slots / 30 pages/s = ~72 min.
- QEMU passes the kernel path as the first word of the Multiboot cmdline.
- QEMU reports 1022 MiB usable above 1 MiB with `-m 1024`.

## Known broken
- nothing known. Not built: optional stretches (see README limitations).

## Final results (2026-12-25)
- 44 tests pass under KVM and under TCG. Horizon: 32.0 min measured live
  (oldest still epoch 0), 72.8 min projected, wrap verified on 32 MiB build
  (273.0 s). Flush pause 1-3 ms.
