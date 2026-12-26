"""Milestone 6: things worth undoing. The notepad (no save, ever) and
snake (with a free "take that back" button), and the focus model."""

import os
import time
import unittest
import harness
ESC = "\x1b"
UP, DOWN, RIGHT, LEFT = "\x1b[A", "\x1b[B", "\x1b[C", "\x1b[D"


def text_rows(vm):
    return [r.rstrip() for r in vm.screen()]


class Notepad(unittest.TestCase):
    def test_text_is_simply_still_there(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.send("notepad\r")
                vm.wait_screen(lambda rows: "notepad" in rows[1])
                vm.send("Dear diary,\rtoday was the same as yesterday.")
                rows = vm.wait_screen(lambda rows: "yesterday." in rows[3])
                self.assertEqual(rows[2].rstrip(), "Dear diary,")
                self.assertEqual(rows[3].rstrip(), "today was the same as yesterday.")
                self.assertRegex(rows[0], r"count: \d+")  # background programs keep running
                self.assertIn("line 2, column 33", rows[23])

                # Line editing: arrows and backspace.
                vm.send(UP)
                vm.send(LEFT * 3)
                vm.send("\x7f" * 5 + "DIARY")
                rows = vm.wait_screen(lambda rows: "DIARY" in rows[2])

                # Up from column 33 lands at the end of the shorter line; three
                # left; five backspaces eat "r dia".
                self.assertEqual(rows[2].rstrip(), "DeaDIARYry,")

                # Esc gives the screen back to the shell; the shell did not
                # see any of the typing.
                vm.send(ESC)
                rows = vm.wait_screen(lambda rows: rows[1].startswith(">"))
                self.assertTrue(all(r.strip() == "" for r in rows[2:24]))
                self.assertIn("ok", vm.cmd("echo ok"))

                # Leaving is not quitting.
                vm.send("notepad\r")
                rows = vm.wait_screen(lambda rows: "notepad" in rows[1] and "yesterday." in rows[3])
                self.assertIn("DIARY", rows[2])

                # Input goes to the notepad and nobody else.
                # (The cursor is where it was left too: go to the very end.)
                vm.send(DOWN + RIGHT * 40 + " And today.")
                vm.wait_screen(lambda rows: "yesterday. And today." in rows[3])

                # No save. Pull the plug mid-sentence.
                self.assertEqual(vm.flush()["ok"], 1)
                vm.kill()

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                rows = vm.wait_screen(lambda rows: "You were away" in rows[23])
                self.assertIn("notepad", rows[1])
                self.assertIn("DIARY", rows[2])
                self.assertEqual(rows[3].rstrip(), "today was the same as yesterday. And today.")
                vm.send(" Again.")
                vm.wait_screen(lambda rows: "And today. Again." in rows[3])
                vm.send(ESC)
                vm.wait_screen(lambda rows: rows[1].startswith(">"))
                self.assertRegex(vm.cmd("ps"), r"count")
                self.assertNotIn("notepad", vm.cmd("ps"))
                vm.assert_no_panic()

    def test_notepad_rewinds(self):
        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.send("notepad\r")
            vm.wait_screen(lambda rows: "notepad" in rows[1])
            vm.send("keep this.")
            vm.wait_screen(lambda rows: "keep this." in rows[2])
            vm.wait_epochs(3)
            pair = vm.epoch()
            vm.wait_epochs(2)
            vm.send(" REGRET THIS")
            vm.wait_screen(lambda rows: "REGRET" in rows[2])
            vm.wait_epochs(3)
            r = vm.rewind(pair[0])
            self.assertEqual(r["ok"], 1)
            self.assertEqual(vm.screen()[2].rstrip(), "keep this.")
            vm.ctl("c", reply="resumed")
            vm.send(" fine.")
            vm.wait_screen(lambda rows: rows[2].rstrip() == "keep this. fine.")

    def test_wrapping_and_scrolling(self):
        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.send("notepad\r")
            vm.wait_screen(lambda rows: "notepad" in rows[1])
            vm.send("x" * 100 + "\r")
            rows = vm.wait_screen(lambda rows: rows[3].rstrip() == "x" * 20)
            self.assertEqual(rows[2], "x" * 80)

            for i in range(30):
                vm.send("line %d\r" % i)

            rows = vm.wait_screen(lambda rows: any("line 29" in r for r in rows))
            self.assertIn("notepad", rows[1])  # the title is not scrolled away
            self.assertNotIn("xxxx", "".join(rows[2:23]))  # the top has scrolled out
            self.assertIn("characters", rows[23])
            vm.send(UP * 40)
            vm.wait_screen(lambda rows: rows[2] == "x" * 80)
            vm.send(ESC)
            vm.wait_screen(lambda rows: rows[1].startswith(">"))


class Snake(unittest.TestCase):
    def test_take_that_back(self):
        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.cmd("count")
            vm.send("snake\r")
            rows = vm.wait_screen(lambda rows: "snake" in rows[1] and any("@" in r for r in rows[3:23]))
            self.assertTrue(rows[2].startswith("####"))
            self.assertIn("*", "".join(rows[3:23]))
            self.assertRegex(rows[0], r"count: \d+")
            head0 = [r.index("@") for r in rows[3:23] if "@" in r][0]

            # It moves on its own.
            vm.wait_epochs(10)
            rows = vm.screen()
            head1 = [r.index("@") for r in rows[3:23] if "@" in r][0]
            self.assertGreater(head1, head0)

            # Let it run into the right-hand wall.
            vm.wait_screen(lambda rows: "Game over" in rows[12], timeout=20)
            self.assertIn("OUCH", vm.screen()[1])

            # Take that back: two seconds, by the kernel, not the game.
            vm.ctl("B", reply="step")
            r = vm.ctl("B", reply="step")
            self.assertEqual(r["stopped"], 1)
            rows = vm.screen()
            self.assertNotIn("Game over", rows[12])
            self.assertIn("@", "".join(rows[3:23]))

            # Steer away before time runs on (the key is delivered after
            # the resume; the resuming command itself is not a key).
            vm.ctl("c", reply="resumed")
            vm.send(DOWN)
            vm.wait_epochs(3)
            vm.send(LEFT)  # down a little, then back the way it came
            vm.wait_epochs(12)
            rows = vm.screen()
            self.assertNotIn("Game over", rows[12], "the snake was steered away from the wall it had hit")
            self.assertNotIn("OUCH", rows[1])

            # Pause, then leave.
            vm.send("p")
            vm.wait_screen(lambda rows: "PAUSED" in rows[1])
            vm.send(ESC)
            rows = vm.wait_screen(lambda rows: rows[1].startswith(">"))
            self.assertTrue(all(r.strip() == "" for r in rows[2:24]))
            self.assertNotIn("snake", vm.cmd("ps"))
            self.assertIn("count", vm.cmd("ps"))

    def test_real_keys_and_rewind_hotkey(self):
        """Arrow keys from the PS/2 keyboard steer; F9 un-happens the crash;
        the key that resumes time is swallowed, not used to steer."""

        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.type_keys("snake\n")
            vm.wait_screen(lambda rows: "snake" in rows[1] and any("@" in r for r in rows[3:23]))
            vm.sendkey("up")
            vm.wait_screen(lambda rows: "Game over" in rows[12], timeout=20)  # the top wall is close
            png = vm.screendump(os.path.join(harness.TMP_ROOT, "snake.png"))
            self.assertTrue(os.path.getsize(png) > 0)
            vm.sendkey("shift-f9")
            st = vm.status()
            self.assertEqual(st["stopped"], 1)
            self.assertNotIn("Game over", vm.screen()[12])
            vm.sendkey("spc")  # resumes time; must not pause the game
            self.assertEqual(vm.status()["stopped"], 0)
            self.assertNotIn("PAUSED", vm.screen()[1])
            vm.sendkey("left")
            vm.wait_epochs(8)
            self.assertNotIn("Game over", vm.screen()[12])
            vm.sendkey("esc")
            vm.wait_screen(lambda rows: rows[1].startswith(">"))


if __name__ == "__main__":
    unittest.main()
