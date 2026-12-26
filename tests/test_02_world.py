"""Milestone 2: the world exists. Threads, heap, tray, shell built-ins."""

import time
import unittest
import harness


class World(unittest.TestCase):
    def test_builtins(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            out = vm.cmd("ps")
            self.assertRegex(out, r"0\s+running\s+-\s+shell\s+\(focus\)")
            out = vm.cmd("mem")
            self.assertIn("heap:", out)
            self.assertRegex(out, r"4080 pages mapped, 16 guard holes")
            out = vm.cmd("uptime")
            self.assertIn("world time:", out)
            self.assertRegex(out, r"wall clock: 20\d\d-\d\d-\d\d")
            vm.cmd("clear")
            rows = vm.screen()
            self.assertEqual(len(rows), 25)
            self.assertEqual(rows[1].strip(), ">")
            self.assertTrue(all(r.strip() == "" for r in rows[2:24]))
            self.assertIn("| history ", rows[24])

    def test_count_and_tray(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("count")
            time.sleep(0.5 * harness.slow())
            a = vm.count()
            time.sleep(0.5 * harness.slow())
            b = vm.count()
            self.assertGreater(a, 5)
            self.assertGreater(b, a)
            rows = vm.screen()
            self.assertRegex(rows[0], r"^ count: \d+")
            out = vm.cmd("ps")
            self.assertRegex(out, r"1\s+sleeping\s+0\s+count")
            out = vm.cmd("count")
            self.assertIn("already running", out)
            vm.cmd("stop count")
            rows = vm.screen()
            self.assertEqual(rows[0].strip(), "")
            c1 = vm.count()
            time.sleep(0.3)
            self.assertEqual(vm.count(), c1)

    def test_preemption(self):
        """`spin` never yields; the shell must stay responsive anyway, and
        several background programs run at once."""

        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("spin")
            vm.cmd("count")
            vm.cmd("churn 8")
            time.sleep(0.5 * harness.slow())
            c = vm.counters()
            self.assertGreater(c["spin"], 1000)
            self.assertGreater(c["value"], 5)
            self.assertGreater(c["churn"], 5)
            out = vm.cmd("echo still here")
            self.assertIn("still here", out)
            rows = vm.screen()
            self.assertRegex(rows[0], r"spin: \d+k\s+count: \d+\s+churn: 8x\d+")
            out = vm.cmd("mem")
            self.assertRegex(out, r"heap:\s+\d+ bytes used in [2-9] blocks")
            vm.cmd("stop churn")
            vm.cmd("stop spin")
            rows = vm.screen()
            self.assertRegex(rows[0], r"^\s+count: \d+\s*$")

    def test_line_editing(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            vm.send("echo abcX\x7fd\r")
            vm.wait_for(r"\nabcd\r?\n", 10)

            # Up arrow recalls history (ANSI sequence over serial).
            vm.send("\x1b[A\r")
            vm.wait_for(r"\nabcd\r?\n", 10)

            # An over-long line wraps inside rows 1..23 and is truncated.
            vm.cmd("clear")
            vm.send("echo " + "z" * 300)
            time.sleep(0.5 * harness.slow())
            rows = vm.screen()
            self.assertEqual(rows[0].strip(), "")
            self.assertEqual(rows[1], "> echo " + "z" * 73)
            self.assertEqual(rows[2], "z" * 80)
            self.assertEqual(rows[3], "z" * (200 - 5 - 73 - 80))
            self.assertIn("| history ", rows[24])

    def test_keyboard_arrows_and_shift(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            vm.type_keys("echo Hi\n")
            vm.wait_for(r"\nHi\r?\n", 10)
            vm.sendkey("up")
            time.sleep(0.2 * harness.slow())
            vm.sendkey("ret")
            vm.wait_for(r"\nHi\r?\n", 10)


if __name__ == "__main__":
    unittest.main()
