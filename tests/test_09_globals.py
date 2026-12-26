"""Test 9: no stray state. Every mutable symbol in the kernel image must be
on a short reviewed allowlist of genuine kernel state. A file-scope `var` in
a program would land in .data/.bss, outside the world, and silently fail to
rewind or persist; this is the mechanical check against that."""

import os
import subprocess
import unittest
import harness
ALLOWLIST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "globals_allowlist.txt")


def mutable_symbols(elf):
    out = subprocess.run(["nm", "-S", elf], check=True, capture_output=True, text=True).stdout
    syms = {}

    for line in out.splitlines():
        parts = line.split()

        if len(parts) == 4:
            _addr, size, kind, name = parts
        elif len(parts) == 3:
            _addr, kind, name = parts
            size = "0"
        else:
            continue

        if kind in "dDbB" and not name.startswith("__"):
            syms[name] = int(size, 16)

    return syms


def allowlist():
    names = set()

    with open(ALLOWLIST) as f:
        for line in f:
            line = line.split("#", 1)[0].strip()

            if line:
                names.add(line)

    return names


class Globals(unittest.TestCase):
    def test_only_allowlisted_mutable_globals(self):
        syms = mutable_symbols(harness.KERNEL)
        self.assertGreater(len(syms), 10, "nm found suspiciously few symbols")
        allowed = allowlist()
        stray = sorted(n for n in syms if n not in allowed)
        self.assertEqual(stray, [], "mutable globals not on the allowlist: %s" % stray)

    def test_no_world_code_globals(self):
        """Nothing under src/world/ may own a mutable global, allowlist or not."""
        syms = mutable_symbols(harness.KERNEL)
        bad = sorted(n for n in syms if n.startswith("world."))
        self.assertEqual(bad, [])
        self.assertFalse(any(n.startswith("world.") for n in allowlist()))

    def test_sections_are_what_we_think(self):
        """Every writable allocated section is .data or .bss, so nm's d/b
        classes really cover all mutable state."""

        out = subprocess.run(["readelf", "-SW", harness.KERNEL], check=True, capture_output=True, text=True).stdout
        writable = []

        for line in out.splitlines():
            line = line.strip()

            if not line.startswith("["):
                continue

            body = line.split("]", 1)[1].split()

            if len(body) >= 7 and "W" in body[6] and "A" in body[6]:
                writable.append(body[0])

        self.assertEqual(sorted(writable), [".bss", ".data"])


if __name__ == "__main__":
    unittest.main()
