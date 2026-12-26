"""Test 5: persistence. Kill the VM mid-keystroke, boot again, and you are
back where you were."""

import time
import unittest
import harness


class Persistence(unittest.TestCase):
    def test_kill_and_resume(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "fresh")
                vm.wait_prompt()
                vm.cmd("count")
                vm.cmd("uptime")
                vm.send("echo half-fini")

                # A fresh world flushes straight away, periodically.
                deadline = time.time() + 30 * harness.slow()

                while vm.status()["flush_seq"] < 2:
                    self.assertLess(time.time(), deadline, "no periodic flush happened")
                    time.sleep(0.2)

                st = vm.status()
                self.assertEqual(st["hold"], "none")
                self.assertGreaterEqual(st["cache_flushes"], 2 * st["flushes"], "each flush must issue two CACHE FLUSH commands")
                c_before = vm.count()
                r = vm.flush()
                self.assertEqual(r["ok"], 1)
                seq = r["seq"]
                rows_before = vm.screen()
                vm.kill()

            img = harness.parse_image(disk)
            self.assertIsNotNone(img["newest"])
            self.assertGreaterEqual(img["newest"]["seq"], seq)

            with harness.VM(disk=disk) as vm:
                kind, line = vm.wait_boot()
                self.assertEqual(kind, "resumed", line)
                self.assertGreaterEqual(vm.boot_seq, seq)
                st = vm.status()
                self.assertEqual(st["hold"], "probation")
                self.assertEqual(st["boot"], "resumed")
                c_after = vm.count()
                self.assertGreaterEqual(c_after, c_before)
                self.assertLess(c_after, c_before + 400 * harness.slow())
                time.sleep(0.5 * harness.slow())
                self.assertGreater(vm.count(), c_after, "the counter must keep counting after a resume")
                rows = vm.wait_screen(lambda rows: [r for r in rows[1:24] if r.strip()][-1] == "> echo half-fini")
                text = "\n".join(rows[1:24])
                self.assertIn("you're back", text)
                self.assertEqual([r for r in rows[1:24] if r.strip()][-1], "> echo half-fini")
                self.assertIn("probation", rows[24])

                # Everything printed before the kill is still on the screen.
                self.assertIn("count started", text)
                self.assertIn("world time:", text)
                self.assertRegex(rows[0], r"count: \d+")

                # Finish the half-typed command.
                vm.send("shed\r")
                vm.wait_for(r"\nhalf-finished\r?\n", 10)

                # Still on probation: no flush has happened, and killing now
                # resumes the same image again.
                self.assertEqual(vm.status()["flush_seq"], 0)
                vm.assert_no_panic()
                vm.kill()

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertEqual(vm.boot_seq, img["newest"]["seq"])
                vm.wait_screen(lambda rows: [r for r in rows[1:24] if r.strip()][-1] == "> echo half-fini")

                # An explicit sync ends probation at once.
                vm.send("\x7f" * 20 + "sync\r")
                vm.wait_for(r"The world is on disk", 20)
                st = vm.status()
                self.assertEqual(st["hold"], "none")
                self.assertGreater(st["flush_seq"], img["newest"]["seq"])
                vm.assert_no_panic()

    def test_probation_runs_out(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                self.assertEqual(vm.flush()["ok"], 1)
                vm.kill()

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                st = vm.status()
                self.assertEqual((st["hold"], st["flush_seq"]), ("probation", 0))

                # Stopping time during probation does not flush either.
                vm.ctl("p", reply="step")
                self.assertEqual(vm.status()["flush_seq"], 0)
                vm.ctl("c", reply="resumed")
                deadline = time.time() + 40 * harness.slow()

                while True:
                    st = vm.status()

                    if st["hold"] == "none" and st["flush_seq"] > 0:
                        break

                    self.assertLess(time.time(), deadline, "probation never ended: %r" % st["raw"])
                    time.sleep(0.3)

                self.assertGreaterEqual(st["ticks"], 1000)
                self.assertRegex(vm.screen()[24], r"disk #\d+ ok")
                vm.kill()

            self.assertIsNotNone(harness.parse_image(disk)["newest"])

    def test_flush_rules_while_stopped(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.wait_epochs(15)
                before = vm.status()["flush_seq"]

                # Stopping time flushes once, so the disk holds the present.
                vm.ctl("p", reply="step")
                st = vm.status()
                self.assertEqual(st["flush_seq"], before + 1)
                c_present = vm.count()

                # A flush at the present is allowed...
                self.assertEqual(vm.flush()["ok"], 1)

                # ...but not while standing in the past.
                vm.ctl("B", reply="step")
                r = vm.flush()
                self.assertEqual(r["_"], "error")
                self.assertIn("refused", r["raw"])
                time.sleep(2.5)
                st2 = vm.status()
                self.assertEqual(st2["flush_seq"], before + 2, "no flush may happen while time is stopped")

                # Killing while scrubbing must not make the scrubbed-to
                # moment permanent.
                self.assertLess(vm.count(), c_present)
                vm.kill()

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertGreaterEqual(vm.count(), c_present)

    def test_no_disk(self):
        with harness.VM() as vm:
            kind, _ = vm.wait_boot()
            self.assertEqual(kind, "fresh")
            vm.wait_prompt()
            self.assertEqual(vm.status()["hold"], "nodisk")
            self.assertIn("no disk", vm.cmd("sync"))


if __name__ == "__main__":
    unittest.main()
