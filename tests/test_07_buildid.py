"""Test 7: a world is only valid for the exact kernel that wrote it. A
different build must say so, start fresh, and leave the disk alone until
`forget`. Also the boot-time ways out: `-append fresh` and `oldslot`."""

import time
import unittest
import harness


class BuildId(unittest.TestCase):
    def test_mismatch_keeps_then_forget_replaces(self):
        other = harness.build_variant("salted", "-Dsalt=pepper")

        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            # The original build writes a world.
            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.cmd("echo original world")
                vm.wait_epochs(10)
                c_orig = vm.count()
                r = vm.flush()
                self.assertEqual(r["ok"], 1)
                seq_orig = r["seq"]
                vm.kill()

            before = harness.file_hash(disk)
            img_orig = harness.parse_image(disk)

            # A different build: mismatch reported, fresh world, disk untouched.
            with harness.VM(disk=disk, kernel=other) as vm:
                kind, line = vm.wait_boot()
                self.assertEqual(kind, "set aside", line)
                self.assertIn("incompatible", line)
                vm.wait_prompt()
                st = vm.status()
                self.assertEqual(st["hold"], "incompatible")
                self.assertEqual(st["boot"], "set_aside")
                self.assertIn("KEEPING OLD WORLD", vm.screen()[24])
                vm.cmd("count")
                self.assertIn("Not written", vm.cmd("sync"))
                self.assertEqual(vm.flush()["ok"], 0)

                # Stop and resume time: still nothing written.
                vm.ctl("p", reply="step")
                vm.ctl("c", reply="resumed")
                time.sleep(5)
                st = vm.status()
                self.assertEqual(st["flush_seq"], 0)
                self.assertEqual(st["flushes"], 0)
                vm.assert_no_panic()
                vm.kill()

            self.assertEqual(harness.file_hash(disk), before, "a mismatched kernel must not write to the disk")

            # The original build still finds its world intact.
            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertEqual(vm.boot_seq, seq_orig)
                self.assertGreaterEqual(vm.count(), c_orig)
                self.assertIn("original world", "\n".join(vm.screen()))
                vm.kill()

            self.assertEqual(harness.file_hash(disk), before)

            # `forget` under the mismatched build replaces it.
            with harness.VM(disk=disk, kernel=other) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "set aside")
                vm.wait_prompt()
                vm.cmd("echo doomed")
                vm.send("forget\r")
                vm.wait_for(r"Type 'yes': $", 10)
                vm.send("no\r")
                vm.wait_for(r"Nothing was forgotten", 10)
                self.assertEqual(vm.status()["hold"], "incompatible")
                gen = vm.status()["gen"]
                mark = vm.mark()
                vm.send("forget\r")
                vm.wait_for(r"Type 'yes': $", 10, start=mark)
                vm.send("yes\r")

                # A fresh world greets us again.
                vm.wait_for(r"A brand new world.*?\n> ", 20, start=mark)
                st = vm.status()
                self.assertEqual(st["hold"], "none")
                self.assertGreater(st["flush_seq"], seq_orig, "sequence numbers only go up")
                self.assertEqual(st["gen"], gen + 1)
                self.assertNotIn("doomed", "\n".join(vm.screen()))
                vm.cmd("count")
                vm.cmd("echo second world")
                vm.wait_epochs(10)
                c_new = vm.count()
                self.assertEqual(vm.flush()["ok"], 1)
                vm.kill()

            img = harness.parse_image(disk)
            self.assertIsNotNone(img["newest"])
            self.assertNotEqual(img["newest"]["build_id"], img_orig["newest"]["build_id"])
            ids = {s["build_id"] for s in img["slots"] if s["intact"]}
            self.assertEqual(len(ids), 1, "the old world's slot must have been invalidated or overwritten")

            with harness.VM(disk=disk, kernel=other) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertGreaterEqual(vm.count(), c_new)
                text = "\n".join(vm.screen())
                self.assertIn("second world", text)
                self.assertNotIn("original world", text)
                vm.kill()

            # And now the original build is the mismatched one.
            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "set aside")

    def test_append_fresh_and_oldslot(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.wait_epochs(5)
                r1 = vm.flush()
                c1 = vm.count()
                vm.wait_epochs(20)
                c2 = vm.count()
                r2 = vm.flush()
                self.assertEqual((r1["ok"], r2["ok"]), (1, 1))
                vm.kill()

            before = harness.file_hash(disk)
            img = harness.parse_image(disk)
            self.assertTrue(all(s["valid"] for s in img["slots"]))
            old = min(img["slots"], key=lambda s: s["seq"])
            self.assertEqual(img["newest"]["seq"], r2["seq"])
            self.assertEqual(old["seq"], r2["seq"] - 1)

            # `fresh`: skip the saved world, but do not overwrite it.
            with harness.VM(disk=disk, append="fresh") as vm:
                kind, line = vm.wait_boot()
                self.assertEqual(kind, "set aside", line)
                self.assertIn("as asked", line)
                vm.wait_prompt()
                self.assertEqual(vm.status()["hold"], "incompatible")
                vm.cmd("count")
                time.sleep(4)
                self.assertEqual(vm.status()["flushes"], 0)
                vm.kill()

            self.assertEqual(harness.file_hash(disk), before)

            # `oldslot`: load the older valid slot.
            with harness.VM(disk=disk, append="oldslot") as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertEqual(vm.boot_seq, old["seq"])
                self.assertLessEqual(old["ticks"], img["newest"]["ticks"])
                self.assertGreaterEqual(vm.count(), c1 - 20)
                vm.kill()

            self.assertEqual(harness.file_hash(disk), before)

            # A normal boot still gets the newest.
            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertEqual(vm.boot_seq, r2["seq"])
                self.assertGreaterEqual(vm.count(), c2)

                # After falling back the newer slot is the one overwritten
                # first; here we loaded the newest, so the older goes first.
                r = vm.flush()
                self.assertEqual(r["slot"], old["slot"])
                self.assertGreater(r["seq"], r2["seq"])

    def test_fallback_overwrites_rejected_slot_first(self):
        """Corrupt the newest slot: boot falls back to the older one, and the
        next flush lands on the corrupt (rejected) slot, not the good one."""

        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.wait_epochs(5)
                r1 = vm.flush()
                vm.wait_epochs(10)
                r2 = vm.flush()
                vm.kill()

            img = harness.parse_image(disk)
            newest = img["newest"]
            self.assertEqual(newest["seq"], r2["seq"])

            # Flip a byte in a data page of the newest slot (a torn write).
            with open(disk, "r+b") as f:
                off = newest["slot"] * harness.SLOT_SECTORS * 512 + harness.HEADER_SECTORS * 512 + 100
                f.seek(off)
                b = f.read(1)
                f.seek(off)
                f.write(bytes([b[0] ^ 0xFF]))

            img = harness.parse_image(disk)
            self.assertEqual(img["newest"]["seq"], r1["seq"])
            self.assertEqual(img["max_seq"], r2["seq"])

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertEqual(vm.boot_seq, r1["seq"])
                r = vm.flush()
                self.assertEqual(r["ok"], 1)
                self.assertEqual(r["slot"], r2["slot"], "the rejected slot is the one to overwrite first")
                self.assertGreater(r["seq"], r2["seq"], "sequence continues from the highest intact header")
                vm.kill()

            img = harness.parse_image(disk)
            self.assertTrue(all(s["valid"] for s in img["slots"]))


if __name__ == "__main__":
    unittest.main()
