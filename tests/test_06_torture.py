"""Test 6: kill torture. After one successful sync, many rounds of boot,
activity, SIGKILL at a random moment, boot again. Every boot must resume a
valid world: never a fresh one, never a panic, never a hang. After every
kill the raw image is verified from Python before anything boots it.

What this does NOT test: SIGKILL loses nothing QEMU has already handed to
the host, so the order of data / cache flush / header is not exercised
here. See the README."""

import os
import random
import time
import unittest
import harness
ROUNDS = int(os.environ.get("GROUNDHOG_TORTURE_ROUNDS", "32"))
FLUSH_INTERVAL_COUNTS = 200  # count increments per periodic flush interval


class KillTorture(unittest.TestCase):
    def test_kill_torture(self):
        seed = int(os.environ.get("GROUNDHOG_TORTURE_SEED", str(random.randrange(1 << 30))))
        rng = random.Random(seed)
        print("\n  torture seed %d, %d rounds, accel %s" % (seed, ROUNDS, harness.accel()))
        stats = {"probation": 0, "after": 0, "early": 0, "midflush": 0, "instant": 0, "slots": set()}
        torn = 0  # boots that found one slot cut short by the kill
        timing = {"full_ms": 0, "incr_max_ms": 0, "full_pages": 0}

        with harness.TempDir() as d:
            disk = harness.new_disk(d)

            # (tick, count) samples taken on the timeline that leads to the
            # image on disk: the world at tick T holds a count at least as
            # high as any such sample taken at or before T. The kernel
            # reports the world tick of the image of each completed flush.
            # Samples from a boot that was killed belong to a future that
            # no longer exists once an older image is resumed (the counter
            # is not an exact function of the tick: re-running the same
            # ticks can leave it a few counts different), so every boot
            # drops the samples newer than the image it resumed.
            samples = []
            flushed_ticks = 0  # newest image the harness saw complete
            max_seq = 0

            def sample(vm):
                c = vm.counters()
                samples.append((c["ticks"], c["value"]))
                return c["value"]

            def saw_flush(seq, ticks):
                nonlocal flushed_ticks, max_seq
                flushed_ticks = max(flushed_ticks, ticks)
                max_seq = max(max_seq, seq)

            def floor():
                """The counter may never be seen below this after a boot."""

                # Strictly earlier ticks only: a sample taken during the very
                # tick of the snapshot may be later than the snapshot.
                return max([v for (t, v) in samples if t < flushed_ticks] or [0])

            def check_resumed(vm, rnd):
                c = vm.counters()
                self.assertGreaterEqual(c["ticks"], flushed_ticks, "round %d: world is older than a flush the harness saw complete" % rnd)
                self.assertGreaterEqual(c["value"], floor(), "round %d: counter went back past a flush the harness saw complete" % rnd)
                samples.append((c["ticks"], c["value"]))
                return c["value"]

            # Round zero: a fresh world, some state, one successful sync.
            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "fresh")
                vm.wait_prompt()
                vm.cmd("count")
                vm.cmd("churn 48")
                sample(vm)
                r = vm.flush()
                self.assertEqual(r["ok"], 1)
                saw_flush(r["seq"], r["flush_ticks"])
                vm.kill()

            for rnd in range(ROUNDS):
                # Verify the raw image before booting it.
                img = harness.parse_image(disk)
                newest = img["newest"]
                self.assertIsNotNone(newest, "round %d: no valid image on disk: %r" % (rnd, img["slots"]))
                self.assertGreaterEqual(newest["seq"], max_seq, "round %d: flush sequence went down" % rnd)
                self.assertGreaterEqual(newest["ticks"], flushed_ticks, "round %d: image older than a completed flush" % rnd)
                self.assertGreaterEqual(img["max_seq"], newest["seq"])
                stats["slots"].add(newest["slot"])

                if not all(s["valid"] for s in img["slots"]):
                    torn += 1

                mode = ["probation", "after", "early", "midflush", "instant"][rnd % 5] if rnd < 10 else \
                    rng.choice(["probation", "after", "early", "early", "midflush", "midflush", "instant"])

                stats[mode] += 1
                final_count = None

                with harness.VM(disk=disk, timeout=120) as vm:
                    if mode == "instant":
                        # Killed immediately after (or during) boot.
                        time.sleep(rng.uniform(0.0, 0.4))
                        vm.kill()
                        continue

                    kind, line = vm.wait_boot()
                    self.assertEqual(kind, "resumed", "round %d: %s" % (rnd, line))
                    self.assertEqual(vm.boot_seq, newest["seq"], "round %d: kernel did not load the newest valid slot" % rnd)
                    st = vm.status()
                    self.assertEqual(st["hold"], "probation")
                    samples[:] = [(t, v) for (t, v) in samples if t <= newest["ticks"]]
                    check_resumed(vm, rnd)
                    saw_flush(vm.boot_seq, newest["ticks"])
                    last_count = 0

                    def poll():
                        nonlocal last_count
                        last_count = sample(vm)
                        st2 = vm.status()

                        if st2["flush_seq"] > 0:
                            saw_flush(st2["flush_seq"], st2["flush_ticks"])

                        timing["incr_max_ms"] = max(timing["incr_max_ms"], st2["incr_max_ms"])

                        if st2["full_ms"] >= timing["full_ms"]:
                            timing["full_ms"], timing["full_pages"] = st2["full_ms"], st2["full_pages"]

                        return st2

                    def explicit_flush():
                        sample(vm)
                        r = vm.flush()
                        self.assertEqual(r["ok"], 1)
                        saw_flush(r["seq"], r["flush_ticks"])

                    # Some activity in every round.
                    vm.send("echo round %d\r" % rnd)

                    if mode == "probation":
                        end = time.time() + rng.uniform(0.0, 4.0)

                        while time.time() < end:
                            st2 = poll()
                            self.assertEqual(st2["flush_seq"], 0, "a flush happened during probation")
                            time.sleep(rng.uniform(0.0, 0.3))
                    elif mode == "after":
                        # Let probation run out, then die at a random moment
                        # among the periodic flushes.
                        deadline = time.time() + 60 * harness.slow()

                        while True:
                            st2 = poll()

                            if st2["hold"] == "none" and st2["flush_seq"] > 0:
                                break

                            self.assertLess(time.time(), deadline, "probation never ended")
                            time.sleep(0.2)

                        end = time.time() + rng.uniform(0.0, 5.0)

                        while time.time() < end:
                            poll()
                            time.sleep(rng.uniform(0.0, 0.2))

                        final_count = last_count
                    elif mode == "early":
                        # A flush command ends probation at once.
                        explicit_flush()
                        self.assertEqual(vm.status()["hold"], "none")
                        end = time.time() + rng.uniform(0.0, 3.0)

                        while time.time() < end:
                            poll()
                            time.sleep(rng.uniform(0.0, 0.2))
                    elif mode == "midflush":
                        # Fire a flush command and kill without waiting for
                        # the reply, to land inside the write.
                        explicit_flush()
                        time.sleep(rng.uniform(0.0, 0.5))
                        vm.send(harness.CTL + b"w")
                        time.sleep(rng.uniform(0.0, 0.03))

                    vm.assert_no_panic()
                    vm.kill()

                if final_count is not None:
                    # Once probation is over the disk is never more than a
                    # couple of flush intervals behind.
                    img2 = harness.parse_image(disk)
                    self.assertIsNotNone(img2["newest"])

                    with harness.VM(disk=disk, timeout=120) as vm:
                        kind, line = vm.wait_boot()
                        self.assertEqual(kind, "resumed", line)
                        samples[:] = [(t, v) for (t, v) in samples if t <= img2["newest"]["ticks"]]
                        c = check_resumed(vm, rnd)

                        self.assertGreaterEqual(c, final_count - 3 * FLUSH_INTERVAL_COUNTS,
                                                "resumed world is more than a couple of flush intervals behind")

                        saw_flush(vm.boot_seq, img2["newest"]["ticks"])
                        vm.assert_no_panic()
                        vm.kill()

            # One last boot: still a valid, resumed, working world.
            img = harness.parse_image(disk)
            self.assertIsNotNone(img["newest"])
            self.assertGreaterEqual(img["newest"]["seq"], max_seq)

            with harness.VM(disk=disk) as vm:
                kind, _ = vm.wait_boot()
                self.assertEqual(kind, "resumed")
                samples[:] = [(t, v) for (t, v) in samples if t <= img["newest"]["ticks"]]
                check_resumed(vm, ROUNDS)
                vm.send("\x7f" * 40 + "echo survived\r")
                vm.wait_for(r"\nsurvived\r?\n", 10)
                out_rows = vm.screen()
                self.assertRegex(out_rows[0], r"count: \d+")
                self.assertRegex(out_rows[0], r"churn: 48x\d+")
                vm.assert_no_panic()

        print("  rounds by mode: %r, final flush #%d" % ({k: v for k, v in stats.items() if k != "slots"}, max_seq))

        print("  boots that found a slot torn by the kill: %d; slowest full flush %d ms (%d pages), slowest incremental %d ms"
              % (torn, timing["full_ms"], timing["full_pages"], timing["incr_max_ms"]))

        self.assertEqual(stats["slots"], {0, 1}, "both slots should have been the newest at some point")


if __name__ == "__main__":
    unittest.main()
