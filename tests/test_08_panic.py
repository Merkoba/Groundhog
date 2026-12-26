"""Test 8: panics are recoverable. Each `crash` flavour leads to the rewind
offer; accepting it returns to a working shell. The prompt does not answer
itself, the time bomb needs its thread stopped, a crash is never what gets
persisted, and a world that panics with no history falls back to the older
disk slot or a fresh world."""

import re
import time
import unittest
import harness


def wait_offer(vm, start, timeout=30):
    """Wait for the panic offer and for the prompt to be ready for input.
    Returns the offer as a dict (level, options, history, distance)."""

    m = vm.wait_for(rb"@@panic offer ([^\r\n]*)\r?\n", timeout, start=start)
    offer = harness.parse_reply("offer", m.group(1).decode())
    vm.wait_for(rb"@@panic ready\r?\n", 20, start=m.end())
    return offer


def answer(vm, letter, timeout=30):
    mark = vm.mark()
    vm.send(letter)
    vm.wait_for(rb"@@panic resumed\r?\n", timeout, start=mark)


def shell_works(vm, word="alive"):
    # A rewind puts the shell back at an earlier prompt, possibly with part
    # of the fatal command still typed on the line: rub it out first.
    mark = vm.mark()
    vm.send("\x7f" * 40 + "echo %s\r" % word)
    vm.wait_for(r"\n%s\r?\n" % word, 15, start=mark)


class PanicRewind(unittest.TestCase):
    def crash_and_recover(self, vm, flavour, expect):
        # Let a little history build up first: straight after a rewind to
        # the oldest epoch there is nothing to rewind to, and a second
        # panic in that instant is (rightly) not offered a plain rewind.
        vm.wait_epochs(4)
        mark = vm.mark()
        gen = vm.status()["gen"]
        vm.send("crash %s\r" % flavour)
        offer = wait_offer(vm, mark)
        text = vm.text(mark)
        self.assertRegex(text, expect)
        self.assertIn("y", offer["options"])
        self.assertIn("n", offer["options"])
        answer(vm, "y")
        st = vm.status()
        self.assertEqual(st["stopped"], 0)
        self.assertEqual(st["gen"], gen + 1)
        shell_works(vm)
        return offer, text

    def test_each_flavour(self):
        cases = [
            ("null", r"CPU EXCEPTION 14: page fault.*cr2=00000010"),
            ("div", r"CPU EXCEPTION 0: divide error"),
            ("smash", r"CPU EXCEPTION 14: page fault.*eip=dead0000"),
            ("overflow", r"CPU EXCEPTION 8: double fault"),
            ("heap", r"KERNEL ASSERTION: heap corruption"),
            ("assert", r"KERNEL ASSERTION: crash assert"),
            ("world", r"KERNEL ASSERTION: world damage.*in the kernel"),
        ]

        for flavour, expect in cases:
            with self.subTest(flavour=flavour), harness.VM() as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.wait_epochs(8)
                before = vm.count()
                offer, text = self.crash_and_recover(vm, flavour, re.compile(expect, re.S))
                self.assertEqual(offer["level"], 0)
                self.assertIn("Something went wrong. Rewind to before it happened? [y/n]", text)

                if flavour != "world":
                    self.assertIn("in thread 0 (shell)", text)

                # Everything else in the world is intact and running.
                self.assertGreaterEqual(vm.count(), before - 30)
                c = vm.count()
                vm.wait_epochs(3)
                self.assertGreater(vm.count(), c)
                self.assertIn("panic: rewound", vm.screen()[24])
                self.assertRegex(vm.cmd("ps"), r"count")
                self.assertRegex(vm.cmd("mem"), r"heap:")  # the heap walk verifies every block

    def test_stack_overflow_twice(self):
        """The double-fault path survives being used: twice in one boot."""

        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.cmd("count")
            vm.wait_epochs(5)
            self.crash_and_recover(vm, "overflow", re.compile(r"double fault", re.S))
            offer, _ = self.crash_and_recover(vm, "overflow", re.compile(r"double fault", re.S))
            self.assertEqual(offer["level"], 1, "a second panic straight after the first escalates")

            # And an ordinary exception still works afterwards, as does a third.
            self.crash_and_recover(vm, "null", re.compile(r"page fault", re.S))
            self.crash_and_recover(vm, "overflow", re.compile(r"double fault", re.S))

            # Each offer rewound further than the last; by now that is past
            # the moment `count` was started. Threads still start and run.
            vm.send("\x7f" * 40 + "count\r")
            time.sleep(0.5 * harness.slow())
            c = vm.count()
            vm.wait_epochs(3)
            self.assertGreater(vm.count(), c)

    def test_prompt_does_not_answer_itself(self):
        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            mark = vm.mark()

            # The command, its "\r\n", and stray bytes right behind it.
            vm.send("crash null\r\nyyy\r\n\r\ny\r\n")
            wait_offer(vm, mark)
            time.sleep(1.5)
            self.assertNotIn("@@panic resumed", vm.text(mark))
            self.assertNotIn("@@panic halted", vm.text(mark))

            # Enter alone means nothing; neither does a letter not on offer.
            vm.send("\r\n")
            vm.send("q")
            time.sleep(0.5)
            self.assertNotIn("@@panic resumed", vm.text(mark))
            answer(vm, "y")
            shell_works(vm)

    def test_keyboard_answers_and_keys_not_stuck(self):
        """The prompt polls the real keyboard too, and afterwards no key is
        stuck down: hotkeys and typing still work."""

        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.cmd("count")
            vm.wait_epochs(5)
            mark = vm.mark()
            vm.type_keys("crash div\n")
            wait_offer(vm, mark)
            time.sleep(0.3)
            self.assertNotIn("@@panic resumed", vm.text(mark))
            vm.sendkey("y")
            vm.wait_for(rb"@@panic resumed", 20, start=mark)

            # (The rewind left "crash div" typed but not entered.)
            self.assertTrue(vm.last_line().startswith("> crash d"), vm.last_line())
            mark = vm.mark()

            for _ in range(9):
                vm.sendkey("backspace")

            vm.type_keys("echo ok\n")
            vm.wait_for(r"\nok\r?\n", 10, start=mark)
            st = vm.status()
            vm.sendkey("f9")
            st1 = vm.status()
            self.assertEqual(st1["stopped"], 1)
            time.sleep(0.6)
            self.assertEqual(vm.status()["epoch"], st1["epoch"], "F9 must not be stuck down")
            vm.sendkey("f12")
            self.assertEqual(vm.status()["stopped"], 0)

    def test_time_bomb_needs_its_thread_stopped(self):
        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.cmd("count")
            vm.cmd("echo keep me")
            vm.wait_epochs(10)
            mark = vm.mark()
            vm.send("crash bomb\r")
            vm.wait_for(r"bomb armed", 10, start=mark)
            self.assertRegex(vm.cmd("ps"), r"bomb")
            offer = wait_offer(vm, mark, timeout=40)
            self.assertEqual(offer["level"], 0)
            self.assertNotIn("s", offer["options"])
            self.assertIn("in thread", vm.text(mark))

            # A plain rewind: the bomb comes straight back.
            m2 = vm.mark()
            answer(vm, "y")
            offer = wait_offer(vm, m2, timeout=40)
            self.assertEqual(offer["level"], 1)
            self.assertIn("s", offer["options"], "the second offer includes stopping the thread")
            self.assertIn("f", offer["options"])
            self.assertRegex(vm.text(m2), r"stop the thread that faulted: \d+ \(bomb\)")
            answer(vm, "s")

            # A working shell, and everything else intact.
            shell_works(vm)
            ps = vm.cmd("ps")
            self.assertNotIn("bomb", ps)
            self.assertIn("count", ps)
            rows = vm.screen()
            self.assertNotIn("bomb", rows[0])
            self.assertRegex(rows[0], r"count: \d+")
            self.assertIn("keep me", "\n".join(rows))
            self.assertIn("stopped bomb", rows[24])
            c = vm.count()
            time.sleep(5)  # well past the fuse: no more explosions
            self.assertGreater(vm.count(), c)
            self.assertNotIn("@@panic begin", vm.text(vm.mark() - 200))
            shell_works(vm, "calm")

    def test_escalation_resets_after_quiet_time(self):
        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            offer, _ = self.crash_and_recover(vm, "null", re.compile("page fault"))
            self.assertEqual(offer["level"], 0)
            offer, _ = self.crash_and_recover(vm, "div", re.compile("divide"))
            self.assertEqual(offer["level"], 1)
            self.assertGreater(offer["distance"], 2)
            vm.wait_epochs(110)  # eleven quiet seconds of world time
            offer, _ = self.crash_and_recover(vm, "null", re.compile("page fault"))
            self.assertEqual(offer["level"], 0, "an unrelated crash later starts small again")

    def test_crash_is_not_persisted(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.wait_epochs(10)
                self.assertIn("on disk", vm.cmd("sync"))
                seq = vm.status()["flush_seq"]
                c = vm.count()
                mark = vm.mark()
                vm.send("crash null\r")
                wait_offer(vm, mark)
                time.sleep(3)  # sit at the offer: nothing may be flushed
                vm.kill()

            img = harness.parse_image(disk)
            self.assertIsNotNone(img["newest"])

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")

                # Normally a working shell. If the fatal command was already
                # queued when the last flush happened the offer comes back;
                # accepting it must still reach a working shell.
                time.sleep(1.5)
                text = vm.text()
                guard = 0

                while "@@panic begin" in text and "@@panic resumed" not in text.split("@@panic begin")[-1]:
                    offer = wait_offer(vm, 0)
                    pick = "y" if "y" in offer["options"] else ("o" if "o" in offer["options"] else "f")
                    mark = vm.mark()
                    vm.send(pick)

                    if pick == "f":
                        vm.wait_for(rb"@@panic ready", 20, start=mark)
                        vm.send("y")

                    vm.wait_for(rb"@@panic resumed", 30, start=mark)
                    time.sleep(1.5)
                    text = vm.text(mark)
                    guard += 1
                    self.assertLess(guard, 8)

                shell_works(vm)
                self.assertGreaterEqual(vm.count(), c - 300)

    def test_answering_no_halts_and_next_boot_resumes(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            with harness.VM(disk=disk) as vm:
                vm.wait_boot()
                vm.wait_prompt()
                vm.cmd("count")
                vm.wait_epochs(10)
                self.assertEqual(vm.flush()["ok"], 1)
                vm.wait_epochs(30)
                st = vm.status()
                seq = st["flush_seq"]
                ticks = st["flush_ticks"]
                mark = vm.mark()
                vm.send("crash smash\r")
                wait_offer(vm, mark)
                vm.send("n")
                vm.wait_for(rb"@@panic halted", 10, start=mark)
                time.sleep(1.0)
                vm.kill()

            img = harness.parse_image(disk)
            self.assertIsNotNone(img["newest"])
            self.assertGreaterEqual(img["newest"]["seq"], seq)
            self.assertLessEqual(img["newest"]["seq"], seq + 1)

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertGreaterEqual(vm.counters()["ticks"], ticks)
                time.sleep(1.0)
                vm.assert_no_panic()
                shell_works(vm)

    def test_crash_with_no_history_at_all(self):
        """A fatal command typed the instant the world is born: there is no
        epoch to go back to, only the unfinished moment to discard."""

        with harness.VM() as vm:
            vm.wait_boot()
            vm.wait_prompt()
            mark = vm.mark()
            vm.send("crash null\r")
            offer = wait_offer(vm, mark)
            self.assertEqual(offer["level"], 0)
            self.assertIn("y", offer["options"])
            answer(vm, "y")
            shell_works(vm)

    def bomb_on_disk(self, disk):
        """Leave a disk whose newest slot holds a ticking bomb and whose
        older slot holds the same world before the bomb was armed."""

        with harness.VM(disk=disk) as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.cmd("count")
            vm.cmd("echo before the bomb")
            vm.wait_epochs(5)
            good = vm.flush()
            self.assertEqual(good["ok"], 1)
            mark = vm.mark()
            vm.send("crash bomb\r")
            vm.wait_for(r"bomb armed", 10, start=mark)
            bad = vm.flush()
            self.assertEqual(bad["ok"], 1)
            self.assertNotEqual(good["slot"], bad["slot"])
            vm.kill()

        img = harness.parse_image(disk)
        self.assertEqual(img["newest"]["seq"], bad["seq"])
        self.assertTrue(all(s["valid"] for s in img["slots"]))
        return good, bad

    def walk_until(self, vm, letter):
        """Keep accepting plain rewinds (each goes further back and the
        fault replays) until `letter` is among the answers offered.
        Returns that offer."""

        start = 0

        for _ in range(8):
            offer = wait_offer(vm, start, timeout=60)

            if letter in offer["options"]:
                return offer

            self.assertIn("y", offer["options"])
            start = vm.mark()
            vm.send("y")
            vm.wait_for(rb"@@panic resumed", 30, start=start)

        self.fail("'%s' was never offered" % letter)

    def test_no_history_falls_back_to_older_slot(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)
            good, bad = self.bomb_on_disk(disk)

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                self.assertEqual(vm.boot_seq, bad["seq"])
                offer = self.walk_until(vm, "o")
                self.assertGreaterEqual(offer["level"], 2, "the older slot is offered once rewinding has hit the oldest epoch")
                self.assertIn("f", offer["options"])
                answer(vm, "o", timeout=60)

                # The older world: count running, no bomb, a working shell.
                shell_works(vm)
                ps = vm.cmd("ps")
                self.assertNotIn("bomb", ps)
                self.assertIn("count", ps)
                self.assertIn("before the bomb", "\n".join(vm.screen()))
                st = vm.status()
                self.assertEqual(st["hold"], "probation", "a slot loaded at run time starts a new probation")
                self.assertEqual(st["slot"], good["slot"])
                time.sleep(5)
                self.assertNotIn("@@panic begin", vm.text(vm.mark() - 300))

                # The next flush lands on the slot we rejected, not the good one.
                r = vm.flush()
                self.assertEqual(r["ok"], 1)
                self.assertEqual(r["slot"], bad["slot"])
                self.assertGreater(r["seq"], bad["seq"])
                vm.kill()

            img = harness.parse_image(disk)
            self.assertTrue(all(s["valid"] for s in img["slots"]))

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                time.sleep(5)
                self.assertNotIn("@@panic begin", vm.text())
                shell_works(vm)

    def test_no_history_fresh_world_keeps_the_disk(self):
        with harness.TempDir() as d:
            disk = harness.new_disk(d)
            self.bomb_on_disk(disk)
            before = harness.file_hash(disk)

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                offer = self.walk_until(vm, "f")

                # Fresh world is behind its own confirmation.
                mark = vm.mark()
                vm.send("f")
                vm.wait_for(rb"Really throw this world away", 10, start=mark)
                vm.wait_for(rb"@@panic ready", 20, start=mark)
                m2 = vm.mark()
                vm.send("n")
                wait_offer(vm, m2)
                m3 = vm.mark()
                vm.send("f")
                vm.wait_for(rb"@@panic ready", 20, start=m3)
                vm.send("y")
                vm.wait_for(rb"@@panic resumed", 30, start=m3)
                vm.wait_for(r"A brand new world", 20, start=m3)
                shell_works(vm)
                st = vm.status()
                self.assertEqual(st["hold"], "incompatible", "the no-overwrite rule applies to this fresh world")
                self.assertIn("KEEPING OLD WORLD", vm.screen()[24])
                time.sleep(4)
                self.assertEqual(vm.status()["flushes"], 0)
                vm.kill()

            self.assertEqual(harness.file_hash(disk), before)


if __name__ == "__main__":
    unittest.main()
