"""Tests 3 and 4: a running computation rewinds, and the hotkeys scrub.
Also `undo`, the stopped-time rules, and the `history` command."""

import os
import re
import time
import unittest
import harness


class MidComputation(unittest.TestCase):
    def test_count_rewinds_and_resumes(self):
        """Test 3: count reaches a value, rewind, the value is lower and then
        counts upward again from there."""

        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("count")
            time.sleep(1.0 * harness.slow())
            early = vm.epoch()
            c_early = vm.count()
            time.sleep(2.0 * harness.slow())
            c_late = vm.count()
            self.assertGreater(c_late, c_early + 50)
            r = vm.rewind(early[0])
            self.assertEqual(r["ok"], 1)
            c_back = vm.count()
            self.assertLess(c_back, c_late)
            self.assertLessEqual(abs(c_back - c_early), 12)

            # Time is stopped: the counter stays put.
            time.sleep(0.5)
            self.assertEqual(vm.count(), c_back)
            self.assertRegex(vm.screen()[0], r"count: %d\b" % c_back)
            vm.ctl("c", reply="resumed")
            time.sleep(0.6 * harness.slow())
            c_after = vm.count()
            self.assertGreater(c_after, c_back)
            self.assertLess(c_after, c_late, "it must count up from the rewound value, not jump to the old future")

    def test_tight_loop_rewinds(self):
        """`spin` never yields: a rewind puts it back mid-loop."""

        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("spin")
            time.sleep(0.6 * harness.slow())
            pair = vm.epoch()
            time.sleep(1.0 * harness.slow())
            late = vm.counters()["spin"]
            self.assertEqual(vm.rewind(pair[0])["ok"], 1)
            back = vm.counters()["spin"]
            self.assertLess(back, late)
            vm.ctl("c", reply="resumed")
            time.sleep(0.3 * harness.slow())
            again = vm.counters()["spin"]
            self.assertGreater(again, back)

    def test_undo_command(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("count")
            vm.wait_epochs(30)
            g0 = vm.status()["gen"]
            before = vm.count()
            vm.send("undo 2\r")
            st = vm.wait_gen(g0 + 1)
            after = vm.count()
            self.assertEqual(st["stopped"], 0)
            self.assertEqual(st["gen"], g0 + 1)
            self.assertLess(after, before - 100)
            self.assertGreater(after, before - 200 - 80)
            rows = vm.screen()
            self.assertIn("rewound 2.0 s", rows[24])

            # The shell has no memory of the command: its line is empty.
            self.assertNotIn("undo", "\n".join(rows[1:24]).split("count started")[-1])
            out = vm.cmd("echo back")
            self.assertIn("back", out)

            # Asking for more than there is clamps, and says so.
            vm.send("undo 9999\r")
            st = vm.wait_gen(g0 + 2)
            self.assertLess(st["epoch"] - st["oldest"], 8)
            self.assertIn("clamped", vm.screen()[24])
            self.assertIn("alive", vm.cmd("echo alive"))

    def test_history_command(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("count")
            time.sleep(1.0 * harness.slow())
            out = vm.cmd("history 5")
            self.assertRegex(out, r"epoch \d+ \(timeline 0\); oldest 0: \d+\.\d s of history")
            lines = [l for l in out.splitlines() if re.match(r"\s+\d+\s+\d+\.\d\d\s+\d+", l)]
            self.assertEqual(len(lines), 5)
            pages = [int(l.split()[2]) for l in lines]
            self.assertTrue(all(1 <= p <= 12 for p in pages), pages)


class Hotkeys(unittest.TestCase):
    def test_hold_back_key(self):
        """Test 4: with count running, hold the back key; the epoch goes
        down by several, time is stopped, the counter stays put; resume and
        it counts up again from the lower value."""

        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("count")
            time.sleep(3.0 * harness.slow())
            st0 = vm.status()
            c0 = vm.count()
            vm.sendkey("f9", 1500)
            st1 = vm.status()
            self.assertEqual(st1["stopped"], 1)
            self.assertGreater(st0["epoch"] - st1["epoch"], 5, "holding F9 must repeat")
            c1 = vm.count()
            self.assertLess(c1, c0)
            time.sleep(0.5)
            self.assertEqual(vm.count(), c1)
            self.assertEqual(vm.status()["epoch"], st1["epoch"])
            rows = vm.screen()
            self.assertIn("TIME STOPPED", rows[24])
            png = vm.screendump(os.path.join(harness.TMP_ROOT, "stopped.png"))
            self.assertTrue(os.path.getsize(png) > 0)

            # One tap forward, one tap back, shifted steps.
            vm.sendkey("f10")
            time.sleep(0.3)
            self.assertEqual(vm.status()["epoch"], st1["epoch"] + 1)
            vm.sendkey("f9")
            time.sleep(0.3)
            self.assertEqual(vm.status()["epoch"], st1["epoch"])
            vm.sendkey("shift-f10")
            time.sleep(0.3)
            self.assertEqual(vm.status()["epoch"], st1["epoch"] + 10)
            vm.sendkey("shift-f9")
            time.sleep(0.3)
            self.assertEqual(vm.status()["epoch"], st1["epoch"])
            v = vm.ctl("v", reply="verify")
            self.assertEqual((v["sum"], v["shadow_equal"], v["dirty"]), (v["recorded"], 1, 0))

            # Serial bytes that are not control commands are dropped while
            # time is stopped: they neither reach the world nor resume it.
            vm.send("echo should-not-appear\r")
            time.sleep(0.5)
            self.assertEqual(vm.status()["stopped"], 1)
            self.assertEqual(vm.ctl("v", reply="verify")["dirty"], 0)

            # An ordinary key resumes, and is swallowed.
            vm.sendkey("x")
            time.sleep(0.6 * harness.slow())
            st2 = vm.status()
            self.assertEqual(st2["stopped"], 0)
            self.assertEqual(st2["gen"], st0["gen"] + 1)
            c2 = vm.count()
            self.assertGreater(c2, c1)
            self.assertLess(c2, c0 + 30)
            rows = vm.screen()
            text = "\n".join(rows[1:24])
            self.assertNotIn("should-not-appear", text)
            last_prompt = [r for r in rows[1:24] if r.startswith(">")][-1]
            self.assertEqual(last_prompt.strip(), ">", "the resuming key must not be typed into the shell")

    def test_f11_f12_and_forward_to_present(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("count")
            time.sleep(1.5 * harness.slow())
            vm.sendkey("f11")
            time.sleep(0.4)
            st = vm.status()
            self.assertEqual(st["stopped"], 1)
            self.assertEqual(st["epoch"], st["top"])
            c_present = vm.count()
            vm.sendkey("shift-f9")
            time.sleep(0.4)
            self.assertLess(vm.count(), c_present)

            # Forward all the way to the moment we stopped.
            vm.sendkey("f10", 1500)
            st2 = vm.status()
            self.assertEqual(st2["epoch"], st2["top"])
            self.assertEqual(vm.count(), c_present)
            vm.sendkey("f12")
            time.sleep(0.5 * harness.slow())
            st3 = vm.status()
            self.assertEqual(st3["stopped"], 0)
            self.assertEqual(st3["gen"], st["gen"], "resuming at the present discards nothing")
            self.assertGreater(vm.count(), c_present)

    def test_typing_while_holding_does_not_double(self):
        """Kernel key repeat: a held ordinary key repeats, and typematic
        make codes from the device are ignored."""

        with harness.VM() as vm:
            vm.wait_prompt()
            vm.sendkey("a", 1200)
            vm.send("\r")
            m = vm.wait_for(r"unknown command: (a+) ", 10)
            n = len(m.group(1))
            self.assertGreater(n, 5)
            self.assertLess(n, 30)


if __name__ == "__main__":
    unittest.main()
