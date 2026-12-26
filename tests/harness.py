"""Test harness for Groundhog: boots the kernel headless in QEMU and talks to
it over the serial socket (shell input, kernel control channel) and the QEMU
monitor socket (sendkey, screendump, pmemsave).

Standard library only (Pillow is used just to convert screendumps).
Every VM has a hard timeout and is killed by PID, never by name.
"""

import os
import re
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KERNEL = os.path.join(ROOT, "zig-out", "bin", "kernel.elf")
TMP_ROOT = os.path.join(ROOT, ".tmp")
DISK_SIZE = 64 * 1024 * 1024
CTL = b"\x02"  # the control-channel escape byte


def accel():
    a = os.environ.get("GROUNDHOG_ACCEL", "")

    if a:
        return a

    return "kvm" if os.access("/dev/kvm", os.W_OK) else "tcg"


def slow():
    """Timing multiplier: TCG is much slower than KVM."""
    return 4 if accel() == "tcg" else 1


def make_tmpdir():
    os.makedirs(TMP_ROOT, exist_ok=True)
    return tempfile.mkdtemp(prefix="t", dir=TMP_ROOT)


def new_disk(directory, name="disk.img"):
    path = os.path.join(directory, name)

    with open(path, "wb") as f:
        f.truncate(DISK_SIZE)

    return path


def build_variant(name, *zig_args):
    """Build a kernel with extra `zig build` options into .tmp/build-<name>
    and return the path of its kernel.elf."""

    os.makedirs(TMP_ROOT, exist_ok=True)
    prefix = os.path.join(TMP_ROOT, "build-" + name)
    subprocess.run(["zig", "build", "-p", prefix] + list(zig_args), cwd=ROOT, check=True)
    return os.path.join(prefix, "bin", "kernel.elf")


# ---- the kernel's checksums, recomputed independently ----

PAGE = 4096
WORLD_PAGES = 4096
PAGE_STACKS = 16
MAX_THREADS = 16
STACK_SLOT_PAGES = 16


def is_hole(page):
    lo, hi = PAGE_STACKS, PAGE_STACKS + MAX_THREADS * STACK_SLOT_PAGES
    return lo <= page < hi and (page - PAGE_STACKS) % STACK_SLOT_PAGES == 0


def mix(crc, page):
    h = crc ^ ((page * 0x9E3779B1 + 0x7F4A7C15) & 0xFFFFFFFF)
    h ^= h >> 16
    h = (h * 0x85EBCA6B) & 0xFFFFFFFF
    h ^= h >> 13
    h = (h * 0xC2B2AE35) & 0xFFFFFFFF
    h ^= h >> 16
    return h


def world_sum(data):
    """Whole-world checksum of a raw dump of the world region."""
    import zlib
    assert len(data) == PAGE * WORLD_PAGES
    total = 0

    for p in range(WORLD_PAGES):
        if is_hole(p):
            continue

        total = (total + mix(zlib.crc32(data[p * PAGE:(p + 1) * PAGE]), p)) & 0xFFFFFFFF

    return total


# ---- the disk format, parsed independently of the kernel ----

DISK_SLOTS = 2
HEADER_SECTORS = 48
SLOT_SECTORS = HEADER_SECTORS + WORLD_PAGES * 8
HEADER_SIZE = 56 + WORLD_PAGES * 4 + WORLD_PAGES
FLAG_HOLE, FLAG_ZERO, FLAG_DATA = 0, 1, 2


def parse_slot(image, slot):
    """Check one slot of a raw disk image. Returns a dict with: intact
    (header magic and checksum good), valid (intact and every page matches
    its checksum), seq, rtc, ticks, build_id, bad_pages."""

    import struct
    import zlib
    base = slot * SLOT_SECTORS * 512
    raw = image[base:base + HEADER_SIZE]
    info = {"slot": slot, "intact": False, "valid": False, "seq": 0, "bad_pages": []}

    if len(raw) < HEADER_SIZE or raw[:8] != b"GROUNDHG":
        return info

    fmt_version, layout_version = struct.unpack_from("<II", raw, 8)
    build_id = raw[16:36]
    seq, rtc, ticks, pages, hcrc = struct.unpack_from("<IIIII", raw, 36)
    zeroed = raw[:52] + b"\0\0\0\0" + raw[56:]

    if zlib.crc32(zeroed) != hcrc:
        return info

    info.update(intact=True, seq=seq, rtc=rtc, ticks=ticks, build_id=build_id.hex(),
                format=fmt_version, layout=layout_version, pages=pages)

    if pages != WORLD_PAGES:
        return info

    crcs = struct.unpack_from("<%dI" % WORLD_PAGES, raw, 56)
    flags = raw[56 + WORLD_PAGES * 4:56 + WORLD_PAGES * 5]
    data_base = base + HEADER_SECTORS * 512
    bad = []
    counts = {FLAG_HOLE: 0, FLAG_ZERO: 0, FLAG_DATA: 0}

    for p in range(WORLD_PAGES):
        f = flags[p]

        if f not in counts:
            bad.append(p)
            continue

        counts[f] += 1

        if (f == FLAG_HOLE) != is_hole(p):
            bad.append(p)
        elif f == FLAG_DATA:
            page = image[data_base + p * PAGE:data_base + (p + 1) * PAGE]

            if len(page) != PAGE or zlib.crc32(page) != crcs[p]:
                bad.append(p)

    info.update(bad_pages=bad, valid=not bad, data_pages=counts[FLAG_DATA], zero_pages=counts[FLAG_ZERO])
    return info


def parse_image(path):
    """Verify a raw disk image without booting anything. Returns the two
    slot dicts plus 'newest': the newest fully valid slot, or None."""

    with open(path, "rb") as f:
        image = f.read()

    slots = [parse_slot(image, s) for s in range(DISK_SLOTS)]
    valid = [s for s in slots if s["valid"]]
    newest = max(valid, key=lambda s: s["seq"]) if valid else None

    return {"slots": slots, "newest": newest,
            "max_seq": max([s["seq"] for s in slots if s["intact"]] or [0])}


def file_hash(path):
    import hashlib
    h = hashlib.sha256()

    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)

    return h.hexdigest()


class TempDir:
    """A directory under .tmp/ for disk images shared by several boots."""

    def __enter__(self):
        self.path = make_tmpdir()
        return self.path

    def __exit__(self, *exc):
        shutil.rmtree(self.path, ignore_errors=True)


class Timeout(Exception):
    pass


class VM:
    """One QEMU process. Use as a context manager so it is always killed."""

    def __init__(self, disk=None, append="", kernel=KERNEL, timeout=180, tmpdir=None, mem=1024):
        self.own_tmp = tmpdir is None
        self.dir = tmpdir or make_tmpdir()
        self.disk = disk
        self.append = append
        self.kernel = kernel
        self.timeout = timeout * slow()
        self.mem = mem
        self.proc = None
        self.ser = None
        self.mon = None
        self.buf = bytearray()
        self.pos = 0
        self.lock = threading.Condition()
        self.reader = None
        self.watchdog = None
        self.timed_out = False

    # ---- lifecycle ----

    def start(self):
        tag = "%d-%d" % (os.getpid(), id(self) & 0xFFFF)
        self.ser_path = os.path.join(self.dir, "s%s" % tag)
        self.mon_path = os.path.join(self.dir, "m%s" % tag)

        cmd = [
            "qemu-system-i386", "-machine", "pc", "-accel", accel(), "-m", str(self.mem),
            "-kernel", self.kernel,
            "-display", "none", "-no-reboot", "-S",
            "-serial", "unix:%s,server=on,wait=off" % self.ser_path,
            "-monitor", "unix:%s,server=on,wait=off" % self.mon_path,
        ]

        if self.disk:
            cmd += ["-drive", "file=%s,format=raw,if=ide,index=0,media=disk" % self.disk]

        if self.append:
            cmd += ["-append", self.append]

        self.proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.PIPE)

        self.watchdog = threading.Timer(self.timeout, self._on_timeout)
        self.watchdog.daemon = True
        self.watchdog.start()
        self.ser = self._connect(self.ser_path)
        self.mon = self._connect(self.mon_path)
        self.mon.settimeout(20 * slow())
        self._mon_read_prompt()
        self.reader = threading.Thread(target=self._read_serial, daemon=True)
        self.reader.start()
        self.monitor("cont")
        return self

    def _connect(self, path):
        deadline = time.time() + 20

        while True:
            if self.proc.poll() is not None:
                raise RuntimeError("qemu exited early: %s" % self.proc.stderr.read().decode(errors="replace"))

            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(path)
                return s
            except OSError:
                s.close()

                if time.time() > deadline:
                    raise

                time.sleep(0.02)

    def _on_timeout(self):
        self.timed_out = True
        self.kill()

    def _read_serial(self):
        while True:
            try:
                data = self.ser.recv(65536)
            except OSError:
                data = b""

            with self.lock:
                if not data:
                    self.lock.notify_all()
                    return

                self.buf += data
                self.lock.notify_all()

    def alive(self):
        return self.proc is not None and self.proc.poll() is None

    def kill(self):
        """SIGKILL our own QEMU (by PID) and reap it."""

        if self.proc is not None and self.proc.poll() is None:
            try:
                os.kill(self.proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

        if self.proc is not None:
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass

        with self.lock:
            self.lock.notify_all()

    def close(self):
        self.kill()

        if self.watchdog:
            self.watchdog.cancel()

        for s in (self.ser, self.mon):
            if s:
                try:
                    s.close()
                except OSError:
                    pass

        if self.proc and self.proc.stderr:
            self.proc.stderr.close()

        if self.own_tmp:
            shutil.rmtree(self.dir, ignore_errors=True)
        else:
            for p in (self.ser_path, self.mon_path):
                try:
                    os.unlink(p)
                except OSError:
                    pass

    def __enter__(self):
        return self.start()

    def __exit__(self, *exc):
        self.close()

    # ---- serial ----

    def send(self, data):
        if isinstance(data, str):
            data = data.encode()

        self.ser.sendall(data)

    def text(self, start=0):
        with self.lock:
            return self.buf[start:].decode(errors="replace")

    def mark(self):
        """Position in the serial stream; later waits can start from here."""

        with self.lock:
            return len(self.buf)

    def wait_for(self, pattern, timeout=10, start=None):
        """Wait until regex `pattern` appears in serial output after `start`
        (default: after the last match). Returns the match object."""

        if isinstance(pattern, str):
            pattern = pattern.encode()

        rx = re.compile(pattern, re.S)

        if start is None:
            start = self.pos

        deadline = time.time() + timeout * slow()

        with self.lock:
            while True:
                m = rx.search(bytes(self.buf), start)

                if m:
                    self.pos = m.end()
                    return m

                if self.timed_out:
                    raise Timeout("VM hard timeout while waiting for %r" % pattern)

                if not self.alive():
                    raise Timeout("QEMU died while waiting for %r; tail: %r" % (pattern, bytes(self.buf[-400:])))

                left = deadline - time.time()

                if left <= 0:
                    raise Timeout("timed out waiting for %r; tail: %r" % (pattern, bytes(self.buf[-600:])))

                self.lock.wait(min(left, 0.25))

    def cmd(self, line, timeout=10):
        """Type a shell command and wait for the next prompt. Returns the
        output in between."""

        start = self.mark()
        self.pos = start
        self.send(line + "\r")
        self.wait_for(re.escape(line.encode()) + rb"\r?\n", timeout)
        body_start = self.pos
        m = self.wait_for(rb"\n> $", timeout, start=body_start - 1)
        return self.text(body_start)[: max(0, m.start() + 1 - body_start)]

    # ---- kernel control channel ----

    def ctl(self, command, timeout=20, reply=None):
        """Send ESC + command; wait for the '@@<word> ...' reply line and
        return it parsed as a dict (word under key '_')."""

        if isinstance(command, str):
            command = command.encode()

        start = self.mark()
        self.send(CTL + command)
        want = rb"@@(%s)\b([^\r\n]*)\r?\n" % (reply.encode() if reply else rb"\w+")

        while True:
            m = self.wait_for(want, timeout, start=start)
            return parse_reply(m.group(1).decode(), m.group(2).decode())

    def status(self):
        """Kernel status: the '@@status' and '@@disk' lines merged."""
        start = self.mark()
        self.send(CTL + b"s")
        m = self.wait_for(rb"@@status\b([^\r\n]*)\r?\n@@panic\b([^\r\n]*)\r?\n@@disk\b([^\r\n]*)\r?\n", 20, start=start)
        d = parse_reply("status", m.group(1).decode())

        for k, v in parse_reply("status", m.group(2).decode()).items():
            if k not in ("_", "raw"):
                d["panic_" + k] = v

        d.update(parse_reply("status", m.group(3).decode()))
        return d

    def wait_boot(self, timeout=60):
        """Wait for the kernel's boot line. Returns ('fresh'|'resumed'|
        'set aside', line). A resumed world prints no prompt, so this (and
        the status command) is how readiness is detected."""

        m = self.wait_for(rb"\[kernel\] boot: (fresh|resumed|set aside)([^\r\n]*)\r?\n", timeout, start=0)
        kind = m.group(1).decode()
        line = m.group(0).decode()
        self.boot_seq = None
        self.boot_away = None
        mm = re.search(r"flush #(\d+)\); it was away for (\d+) s", line)

        if mm:
            self.boot_seq = int(mm.group(1))
            self.boot_away = int(mm.group(2))

        self.status()
        return kind, line

    def flush(self):
        return self.ctl("w", reply="flush|error", timeout=60)

    def assert_no_panic(self):
        t = self.text()

        if "PANIC" in t or "EXCEPTION" in t or "Something went wrong" in t:
            raise AssertionError("kernel panicked: %r" % t[-800:])

    def screen(self):
        """The screen as the kernel sees it: 25 strings."""
        start = self.mark()
        self.send(CTL + b"d")
        m = self.wait_for(rb"@@screen begin\r?\n(.*?)@@screen end[^\n]*\n", 20, start=start)
        rows = []

        for line in m.group(1).decode(errors="replace").splitlines():
            if line.startswith("@@|"):
                rows.append(line[3:])

        return rows

    def epoch(self):
        """(epoch, gen, sum) of the newest shadow, in one reply."""
        r = self.ctl("e", reply="epoch")
        return r["epoch"], r["gen"], r["sum"]

    def rewind(self, n):
        return self.ctl("r%d\n" % n, reply="rewind|error", timeout=60)

    def dump_world(self):
        """The world's bytes as QEMU sees them (time should be stopped)."""
        st = self.status()
        path = os.path.join(self.dir, "world-%d.bin" % time.time_ns())

        try:
            self.pmemsave(st["world_phys"], PAGE * st["world_pages"], path)

            with open(path, "rb") as f:
                return f.read()
        finally:
            try:
                os.unlink(path)
            except OSError:
                pass

    def wait_epochs(self, n, timeout=60):
        """Wait until the world has lived through n more epochs (0.1 s of
        world time each), however fast or slow the emulation is."""

        start = self.status()["epoch"]
        deadline = time.time() + timeout * slow()

        while True:
            st = self.status()

            if st["epoch"] >= start + n:
                return st

            if time.time() > deadline:
                raise Timeout("world did not advance %d epochs" % n)

            time.sleep(0.03)

    def wait_gen(self, gen, timeout=20):
        """Wait until the timeline generation is at least `gen`."""
        deadline = time.time() + timeout * slow()

        while True:
            st = self.status()

            if st["gen"] >= gen:
                return st

            if time.time() > deadline:
                raise Timeout("timeline generation never reached %d" % gen)

            time.sleep(0.03)

    def wait_screen(self, predicate, timeout=10):
        """Poll the screen until predicate(rows) is true; returns the rows."""
        deadline = time.time() + timeout * slow()

        while True:
            rows = self.screen()

            if predicate(rows):
                return rows

            if time.time() > deadline:
                raise Timeout("screen never matched; rows: %r" % [r for r in rows if r.strip()])

            time.sleep(0.1)

    def last_line(self):
        rows = self.screen()
        lines = [r for r in rows[1:24] if r.strip()]
        return lines[-1] if lines else ""

    def counters(self):
        return self.ctl("n", reply="count")

    def count(self):
        return self.counters()["value"]

    def wait_prompt(self, timeout=20):
        """Wait for a fresh world's first prompt."""
        self.wait_for(rb"F9 rewinds time\..*?\n> ", timeout, start=0)

    # ---- monitor ----

    def _mon_read_prompt(self):
        data = b""

        while not data.endswith(b"(qemu) "):
            chunk = self.mon.recv(65536)

            if not chunk:
                raise RuntimeError("monitor closed")

            data += chunk

        return data

    def monitor(self, command):
        self.mon.sendall(command.encode() + b"\n")
        out = self._mon_read_prompt().decode(errors="replace")
        return re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", out)

    def sendkey(self, key, hold_ms=None):
        """Press a key on the emulated PS/2 keyboard. With hold_ms the key
        is held that long; this call then blocks until QEMU's input queue
        is free again.

        QEMU queues press, delay(hold), release, delay(hold): any key sent
        during the trailing delay is not lost but delivered late, so wait
        out both delays before returning."""

        if hold_ms is None:
            self.monitor("sendkey %s" % key)
            time.sleep(0.22)
        else:
            self.monitor("sendkey %s %d" % (key, hold_ms))
            time.sleep(2 * hold_ms / 1000.0 + 0.2)

    def type_keys(self, text):
        """Type text through the emulated PS/2 keyboard."""

        names = {" ": "spc", "\n": "ret", "-": "minus", ".": "dot", "/": "slash", "=": "equal",
                 ",": "comma", ";": "semicolon", "'": "apostrophe"}

        for ch in text:
            if ch in names:
                k = names[ch]
            elif ch.isupper():
                k = "shift-" + ch.lower()
            else:
                k = ch

            self.sendkey(k)

    def screendump(self, png_path):
        """Dump the VGA screen to a PNG (returns the path)."""
        from PIL import Image
        ppm = png_path + ".ppm"
        self.monitor('screendump "%s"' % ppm)
        deadline = time.time() + 10

        while not (os.path.exists(ppm) and os.path.getsize(ppm) > 0) and time.time() < deadline:
            time.sleep(0.05)

        Image.open(ppm).save(png_path)
        os.unlink(ppm)
        return png_path

    def pmemsave(self, addr, size, path):
        out = self.monitor('pmemsave 0x%x %d "%s"' % (addr, size, path))

        if "invalid" in out or "rror" in out:
            raise RuntimeError("pmemsave failed: " + out[-200:])

        deadline = time.time() + 20

        while not (os.path.exists(path) and os.path.getsize(path) >= size) and time.time() < deadline:
            time.sleep(0.05)

        return path


def parse_reply(word, rest):
    d = {"_": word, "raw": rest.strip()}

    for m in re.finditer(r"(\w+)=(\S+)", rest):
        k, v = m.group(1), m.group(2)

        if re.fullmatch(r"-?\d+", v):
            d[k] = int(v)
        elif re.fullmatch(r"0x[0-9a-fA-F]+", v):
            d[k] = int(v, 16)
        else:
            d[k] = v

    return d
