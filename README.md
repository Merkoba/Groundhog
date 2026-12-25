# Groundhog

A toy operating system with a whole-machine undo button.

Every operating system treats time as one-way. Groundhog does not. There is
no filesystem and no "save": all state lives in one persistent *world*, the
kernel records how that world changes ten times a second, and you can step
the entire machine back in time: every running program, mid-computation,
not just one app. Losing power is just another thing you wake up from: kill
the VM mid-keystroke, boot again, and you are back where you were. The name
is from Groundhog Day: it keeps waking up in the same day.

It is an experiment and a toy: a real kernel of its own (Zig, 32-bit x86,
no Linux or anything else underneath), but not fast, secure, portable or
general. Everything runs in ring 0, on one CPU, in QEMU.

## Run it

    nix-shell --run ./run.sh

That builds the kernel and opens a QEMU window (1 GiB of RAM, KVM if
available). The world is stored in `disk.img`, created on first run and
never truncated or recreated after that. Extra arguments go to QEMU:

    nix-shell --run "./run.sh -append fresh"     # ignore the saved world (it is kept)
    nix-shell --run "./run.sh -append oldslot"   # boot the older of the two saved images
    nix-shell --run "./run.sh -display none"     # headless; the console is on stdio

`shell.nix` provides QEMU and gdb; Zig 0.17, Python and binutils come from
the host (the shell is deliberately not pure). The first `nix-shell` run
downloads QEMU and can take a few minutes.

Tests:

    nix-shell --run ./test.sh                          # everything, KVM
    GROUNDHOG_ACCEL=tcg nix-shell --run ./test.sh      # everything, plain TCG
    nix-shell --run "./test.sh test_08_panic"          # one module

## Keys

These are kernel hotkeys. They work whatever the world is doing, and they
are never delivered to programs.

| Key | What it does |
| --- | --- |
| F9 | Stop time and step back one shadow (0.1 s). Hold it to scrub backwards. |
| F10 | Step forward again, up to the moment you stopped. Hold to scrub. |
| Shift+F9 / Shift+F10 | The same, a second at a time. |
| F11 | Stop time here, without stepping. |
| F12, or any ordinary key | Let time run on from what you are looking at. The key is swallowed. |

While time is stopped the status bar turns red and nothing at all happens
in the world. Only when you resume is the future you rewound past
discarded.

## Commands

| Command | |
| --- | --- |
| `help` | the list |
| `ps`, `mem`, `uptime`, `clear`, `echo TEXT` | the usual; `uptime` shows world time (rewinds) next to wall-clock time (does not) |
| `count` | a counter in the tray (top row), +1 every tick, forever |
| `spin` | a tight loop that never yields (it uses a whole host core) |
| `churn [PAGES]` | rewrite that many heap pages every tick, to eat history quickly |
| `stop NAME` | stop `count`, `spin`, `churn` or `bomb` |
| `notepad` | a notepad with no save command; Esc returns to the shell |
| `snake` | the game; arrows steer, `p` pauses, Esc leaves, F9 takes that back |
| `history [N]` | the last N epochs: age and pages changed |
| `undo [SECONDS]` | rewind the whole machine without stopping time (default 5 s). There is no redo: use the hotkeys when you might want to come back |
| `sync` | write the world to disk now (it is written every 2 s anyway) |
| `forget` | start a fresh world and make it the one on disk (asks first) |
| `crash [FLAVOUR]` | go wrong on purpose: `null`, `div`, `smash`, `overflow`, `heap`, `assert`, `world`, `bomb` |

The screen has three owners. Row 0 is the *tray*: one slot per background
program. Rows 1 to 23 belong to the foreground program (the shell, the
notepad or the game). Row 24 is the kernel's status bar, which is not part
of the world and does not rewind:

     E1234.2 | history 123.4s | dirty 3 | disk #57 ok 1ms | rewound 10.0 s

epoch and timeline generation, how far back you can go, pages copied by
the last shadow, the last disk flush (or why flushing is held), and a note
about what just happened.

## A five-minute tour

1. `count`. A number starts climbing in the top row.
2. `snake`. Play until you hit a wall. Press **F9** a few times (or hold
   it): the crash un-happens, and so does the counter. **F10** walks forward
   again, all the way to the crash if you like. Press an arrow key... which
   only resumes time (it is swallowed); press it again to steer away.
3. Esc, then `notepad`. Type something. There is no save. Esc.
4. Kill the VM: close the window, or `kill -9` the QEMU process. No
   shutdown, mid-keystroke if you like.
5. `nix-shell --run ./run.sh` again. The counter carries on from where it
   was, the shell tells you how long you were away, `notepad` still has
   your text.
6. `crash null`. The kernel prints what happened and asks "Something went
   wrong. Rewind to before it happened? [y/n]". Answer `y`: you are back at
   the prompt a fraction of a second earlier.
7. `crash bomb`. A thread that faults three seconds later, every time.
   `y` rewinds, and three seconds later it faults again; the second offer
   has `s`, "rewind and stop the thread that faulted". That ends it, and
   everything else carries on.
8. `undo 30`. The last half minute did not happen.

## How it works

### Two kinds of state

**The world** is one fixed region of memory: 16 MiB at virtual address
`0x40000000`, mapped exactly once with 4 KiB pages. Everything that should
rewind and persist lives there:

| Pages | Contents |
| --- | --- |
| 0 | the *root*: world clock (ticks), thread table with saved contexts, focus, the hot counters |
| 1 | the virtual text screen (rows 0..23) and its cursor |
| 2..15 | input queue, shell state, heap metadata, notepad and game records |
| 16..271 | 16 thread stack slots of 64 KiB; the first page of each is a guard page that is never mapped |
| 272..4095 | the heap |

**The kernel** is everything else: code, drivers, page tables, the history
of the world, disk bookkeeping, the status bar, which keys are held down.
None of that rewinds.

The invariant is that the world is self-contained. After its bytes are
replaced wholesale (a rewind, a load from disk) the kernel carries on using
only what is in the world plus its own state. Things that follow from it:

- **Programs have no mutable globals.** A file-scope `var` would land in
  the kernel image, outside the world. `tests/test_09_globals.py` lists
  every mutable symbol in the image with `nm` and compares against a
  reviewed allowlist; nothing under `src/world/` may appear at all.
- **The kernel is not preemptible.** Interrupts are enabled only while a
  thread runs world code or the CPU idles. World threads reach hardware
  and kernel state only through service functions (`src/svc.zig`) that run
  with interrupts off and never block. Anything that blocks, yields,
  snapshots, rewinds or flushes is a software interrupt (`int 0x80`), so
  the thread enters the kernel through the same stub as the timer.
- **One entry, one exit.** Every interrupt pushes the registers on the
  interrupted stack (for a thread, that is inside the world: its context is
  now saved *in the world*), switches to the kernel stack, and never
  returns through that frame. The kernel leaves only by loading some
  thread's saved context afresh, or by idling. That is what lets a rewind
  replace every byte of the world, including the stack of the thread that
  was interrupted.
- **The world's page mappings never change after boot.** Only Accessed and
  Dirty bits do. The screen you see is a projection: programs write the
  virtual screen, and the kernel repaints VGA from it fifty times a second
  and after every rewind.

### Shadows and the journal

The **shadow** is a second copy of the world that always holds the world
as it was at the last *epoch*. Ten times a second (every 10 timer ticks),
in the timer interrupt, on the kernel stack, with every thread's context
saved in the world, the kernel takes a snapshot: for every world page
whose hardware Dirty bit is set it appends the shadow's copy (the
pre-image) to the **journal**, copies the live page into the shadow,
clears the Dirty bit, and at the end flushes the TLB (a stale TLB entry
that still says "dirty" would hide later writes).

The journal is a ring of 131072 page slots (512 MiB by default, a build
option) carved out of free RAM at boot together with the shadow; neither
is in the kernel image. Each epoch has a record: its slots, the world tick,
and the checksum of the whole world at that epoch. When the ring is full
the oldest epochs fall off.

To step **back** one epoch the kernel swaps each of that epoch's journal
pages with the shadow page and copies it into the live world. The journal
now holds what the step replaced, so stepping **forward** is the same swap
again. That is why time has to be *stopped* while scrubbing: if the world
ran on after each step, the next shadow would overwrite the future.
Resuming from the past truncates the journal there and increments the
*timeline generation*, which is reported wherever an epoch number is, so
you can tell that "epoch 500" no longer names the same moment.

**Checksums.** Each page has a CRC32, updated whenever it is copied into
the shadow or restored. The whole-world checksum is the sum of
`mix(crc, page_number)` over all mapped pages, so it can be kept current
cheaply and two swapped pages do not cancel. After every step the kernel
compares it with the value recorded when that epoch was made; a mismatch
is a kernel assertion. That cheap check trusts cached per-page values, so
the control channel's "rewind to epoch N" and "verify" re-read every
mapped byte of the live world instead (and compare it with the shadow byte
for byte). The tests go further and have QEMU dump the world's physical
memory, checksum it in Python, and compare two visits to the same epoch.

**How far back?** An idle shell dirties about one page per shadow (the
root page: the clock ticks); `count` makes it three (root, screen, its own
stack). Measured with `count` running: 30.0 pages/s. See "Measured" below.

### Persistence

The disk is two **slots**. Each is a header followed by room for all 4096
world pages at fixed positions:

    slot s starts at sector s * 32816
      header (48 sectors): "GROUNDHG", format, layout version, build ID (20 bytes),
          sequence number, RTC time, world ticks, page count, header CRC32,
          then a CRC32 and a flag (hole / all-zero / data) per page
      data: 8 sectors per page

A flush writes from the shadow, which is a point-in-time image, to the
slot the running world was **not** most recently loaded from or written
to, in this order: changed pages, ATA CACHE FLUSH, header, CACHE FLUSH. So
one complete image of this world exists at every instant; a slot caught
mid-write fails its header or page checksums at the next boot and the
other one is used. Only pages changed since *that slot* was last written
are written (a per-slot bitmap fed by snapshots and by rewinds alike), and
all-zero pages are only flagged in the header, never written or read.

The page and header writes happen with the world paused (1 to 3 ms). The
two cache flushes are host `fsync`s and take tens of milliseconds, so the
periodic flush issues each one and lets the world run, checking the drive
at every tick; the header for the epoch that was written is built before
the world moves on.

At boot the kernel reads both headers, loads the newest slot that is
intact *and* was written by this exact kernel binary (the linker's build
ID) and layout version, verifies every page against its checksum, fills
the shadow, and resumes every thread mid-flight. It says which of three
things happened: fresh world, resumed world (and for how long it was away
by the real-time clock, which the world is then told as an input event,
the same way it gets a keystroke), or an incompatible world set aside.

- **Sequence numbers only go up**, continuing from the highest intact
  header even if that image was not usable.
- **Probation.** A resumed world does not flush for its first ten seconds
  (shown in the status bar), so the other slot stays as an older fallback
  in case the resumed world panics at once. `sync` ends probation.
- **Forgetting is not destroying.** A kernel that finds a world it cannot
  use (different build, or you booted with `-append fresh`) runs a fresh
  world *unpersisted* and writes nothing until you type `forget`. Booting
  the matching kernel again finds the old world intact. `forget` writes
  the fresh world first and only then invalidates the other slot.

**Every rebuild of the kernel forgets the world.** Saved thread stacks
contain return addresses into kernel code, so a world is only valid for
the binary that wrote it. This is an accepted limitation.

### Panics

CPU exceptions and kernel assertion failures (including Zig's safety
checks and the heap's check words) do not stop the machine. The handler
moves to its own stack, prints what happened to serial and straight to
VGA, and asks. `y` rewinds a couple of shadows. If the panic comes back,
each offer rewinds further (0.2 s, 1 s, 5 s, 25 s, ...); the level drops
back after ten quiet seconds, or twice the last distance if that is
longer. From the second offer in a row there is also `s`, rewind and stop
the thread that faulted (or restart the shell on a clean stack), because
a bug inside a running program replays from any earlier moment; and `f`,
a fresh world, behind its own confirmation and subject to the
no-overwrite rule above. When rewinding has run out, `o` loads the older
disk slot. `n` halts with nothing further written.

A stack overflow lands on the guard page below the stack; the page fault
cannot be delivered (no stack to push on), so it becomes a double fault,
which arrives through a task gate with its own TSS and stack. Before
anything is resumed the handler puts the task register and Busy bits back
and clears NT, so the next double fault works too.

Whether a panic is recoverable is decided by what the kernel was doing: a
fault while the shadow, the journal or a disk slot were part-way through a
change (a flag is set around exactly those sections) halts instead. A
fault in kernel code that was merely *reading* a damaged world is world
damage, and a rewind fixes it (`crash world` shows this).

### The control channel

On COM1, byte `0x02` is reserved and never reaches the world; the byte
after it is a kernel command. Replies are lines starting with `@@`.

| | |
| --- | --- |
| `s` | status: epoch, generation, oldest epoch, stopped, flush sequence, why flushing is held, timings |
| `e` | epoch and checksum of the newest shadow, in one reply |
| `r N` | rewind (or go forward) to epoch N, leave time stopped, full-scan checksum |
| `b` `B` `f` `F` `p` `c` | back, back 1 s, forward, forward 1 s, stop, resume: the hotkeys' own code path |
| `v` | full scan now: live world against the recorded checksum and against the shadow |
| `d` | dump the screen as text (25 rows) |
| `n` | named counters from the world |
| `w` | flush to disk now (refused while time is stopped in the past) |

## Design decisions

- **i386, Multiboot 1, Zig, everything in ring 0**, as suggested. The
  kernel is built with x87/MMX/SSE off and soft float, so a thread context
  is the integer registers and EFLAGS. Built in `ReleaseSafe`: Zig's safety
  checks stay on and become kernel assertions.
- **Dirty bits plus a shadow copy**, not write-protection faults: a
  read-only stack page cannot take its own fault frame.
- **Saved contexts live on the thread's own stack**; the thread table
  holds only the stack pointer. The interrupt stub never looks anything up
  in the world: Zig code on the kernel stack records the stack pointer.
- **No idle thread.** With nothing runnable the kernel idles on its own
  stack, so an idle world dirties one page per shadow.
- **One input queue plus a focus field**, rather than a queue per thread.
  Only the focused thread can take events from it.
- **Blocking is lazy**: a waiting thread is completed (key delivered, sleep
  expired) by the scheduler when it next looks, so there are no wait queues
  to keep consistent.
- **Forward stepping is kept.** The swap-based journal made it the same
  code as stepping back.
- **`undo` uses the hotkeys' machinery but never stops time**, so its
  future is gone at once.
- **Bus-master DMA for disk writes** (reads stay PIO). The suggestion was
  PIO only, but under KVM every word of a PIO write is its own trip into
  the emulator: I measured about 2 ms per sector, a 190 ms pause for a
  three-page flush. With polled DMA on the same legacy IDE controller the
  pause is 1 to 3 ms. PIO writes remain as the fallback.
- **Asynchronous periodic flush** across the two cache-flush waits (see
  above). Explicit flushes (`sync`, stopping time, the control channel)
  run to completion with the world paused.
- **CRC32 (zlib's) per page**, so the Python harness can verify disk images
  and memory dumps with nothing but the standard library.
- **The first panic offer always includes a rewind**, even with no epochs
  to go back to: discarding the unfinished moment since the last shadow
  cures a fault that a keystroke just caused. Only if it comes back does
  the offer become the older slot or a fresh world.
- **After a panic rewind the shell's line may still hold the fatal
  command**, typed but not entered. That is what "before it happened"
  means; rub it out.
- **Humour**: kept to the greetings. Diagnostics are plain.

## Measured

On the development machine (AMD, KVM, NixOS, QEMU 11.1, disk image on
btrfs):

- **Tests**: 44 tests pass under KVM (about 6 minutes) and under plain TCG
  (about 7 minutes). The kill-torture test does 32 rounds of boot / activity
  / SIGKILL per run with a random seed; every boot in every run resumed a
  valid world, and in each run a handful of boots (2 to 7) found one slot
  torn by the kill and correctly used the other.
- **World pause per flush**: 1 to 3 ms, both for the typical incremental
  flush (3 pages with `count` running) and for the full flush of a young
  world (56 non-zero pages with `count` and `churn 48`; the other ~4000
  pages are all-zero and are only flagged). From first write to durable
  header takes 20 to 40 ms, during which the world runs. A full flush of a
  world with a lot of non-zero data will be longer; that was not measured.
- **History**: with `count` running at an otherwise idle shell the journal
  takes exactly 30.0 pages per second. A 32-minute run (`tools/horizon.py`)
  ended with 32.0 minutes of history available and the oldest epoch still
  epoch 0, having used 57645 of 131072 journal pages; rewinding those 32
  minutes to epoch 0 passed the full-scan checksum (the counter went from
  192132 to 0) and so did stepping forward to the present again. Projected
  horizon of the 512 MiB journal: 72.8 minutes. The projection was checked
  on a 32 MiB build, where the ring really wraps: predicted 273 s, measured
  273.0 s. An idle shell alone uses 1.1 pages per shadow, about 3 hours.

## Limitations, honestly

- **Ring 0 means no protection.** Kernel data, the shadow and the journal
  are writable by any thread. A wild write there is not caught and cannot
  be rewound. Kernel code and constants are read-only (CR0.WP), page 0 is
  unmapped, and each stack has a guard page; that is all.
- **Power loss is only simulated.** The tests SIGKILL QEMU. That loses
  nothing QEMU has already handed to the host, so the *ordering* of data,
  cache flush and header is not exercised by any test: a kernel that
  skipped the cache flush would pass. The order is right by construction,
  and the status reply counts completed CACHE FLUSH commands (a test
  checks there are two per flush), but it is untested against real power
  loss.
- **History does not survive a reboot.** After a power loss you resume the
  last flush (at most about two seconds old once probation is over, or the
  image you resumed from if you were killed again inside probation) and
  history starts again from there.
- **Every rebuild forgets the world** (see Persistence). `-Dsalt=...`
  changes the build ID without changing behaviour, for testing that.
- **Two slots is two.** A fault that takes longer than probation to show
  up can be flushed into both. Then the panic offer ends at "fresh world".
  The third "last known good" slot from the wish list is not built.
- **The world's clock is not wall time.** Timer ticks that arrive while
  interrupts are off for longer than 10 ms (a long flush, a panic prompt)
  are lost, so world time can fall behind. `count` is also not an exact
  function of the tick: re-running the same ticks after a rewind can leave
  it a few counts different.
- **Serial output does not rewind**, and neither does anything else that
  already left the machine. Foreground programs (notepad, snake) are not
  mirrored to serial at all; use the screen dump.
- **Input bursts longer than 512 events are dropped.**
- **A thread that disables interrupts and loops hangs the machine.** There
  is no watchdog. `spin` is preemptible; it just burns a host core.
- **The exception path reads five words from the faulting stack** (what
  the CPU pushed) even though it otherwise never reads the world before a
  rewind. They were just written, so they are readable.
- **The panic prompt busy-waits** for its answer.
- **QEMU only.** `pc` machine, PIIX3 IDE, 8259/8254, VGA text. Never run on
  real hardware, and SMP, ACPI, USB, graphics are all out of scope. The RTC
  is assumed to be in this century.
- **Not built** from the optional list: a third disk slot, persistent undo
  history, a bootable ISO, `diff` between epochs, a visual timeline.
- A QEMU quirk worth knowing when scripting: `sendkey KEY MS` queues a
  delay after the release as well, so a key sent right after a held one is
  delivered late (the harness waits it out).

## Layout of the source

    build.zig, linker.ld     freestanding i386 build, Multiboot image at 1 MiB
    src/main.zig             boot sequence
    src/idt.zig, gdt.zig     entry stubs, IDT, GDT, TSSes, double-fault task gate
    src/sched.zig            the one interrupt entry and the one exit
    src/paging.zig           page tables; the world's Dirty bits
    src/history.zig          shadow, journal, checksums, stepping
    src/timeline.zig         stop / scrub / resume / undo
    src/disk.zig, ata.zig    the two-slot image, flush state machine, IDE driver
    src/panic.zig            the rewind offer
    src/ctl.zig              control channel on COM1
    src/input.zig, kbd.zig, keymap.zig   input routing; the US layout is one table in keymap.zig
    src/statusbar.zig, vga.zig, serial.zig, pic.zig, pit.zig, rtc.zig, svc.zig
    src/world/               everything that lives in the world: root structures, heap,
                             console, threads, shell, programs
    tests/                   harness.py and the test suite; globals_allowlist.txt
    tools/horizon.py         measures how far back the journal reaches
