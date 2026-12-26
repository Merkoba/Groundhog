"""Test 2: rewind exactness. A rewind must reproduce the world of an epoch
bit for bit: checked against the checksum the test recorded, the one the
kernel stored, a full scan of the live world, and a memory dump taken by
QEMU and checksummed here, without the kernel's help."""

import time
import unittest
import harness


def busy(vm, seconds):
    """Let the system run with some shell activity."""
    end = time.time() + seconds * harness.slow()
    i = 0

    while time.time() < end:
        vm.cmd("echo tick %d" % i)
        i += 1
        time.sleep(0.15)


class RewindExactness(unittest.TestCase):
    def check_at(self, vm, pair, dump=False):
        """Rewind to a recorded (epoch, gen, sum) and verify everything."""
        epoch, gen, total = pair
        r = vm.rewind(epoch)
        self.assertEqual(r["_"], "rewind", r)
        self.assertEqual(r["epoch"], epoch)
        self.assertEqual(r["gen"], gen, "timeline changed: the pair no longer names the same moment")
        self.assertEqual(r["ok"], 1)
        self.assertEqual(r["shadow_equal"], 1)
        self.assertEqual(r["sum"], total, "full-scan checksum differs from what the test recorded")
        self.assertEqual(r["recorded"], total, "kernel's stored checksum differs from what the test recorded")
        st = vm.status()
        self.assertEqual(st["stopped"], 1)
        self.assertEqual(st["epoch"], epoch)

        if dump:
            data = vm.dump_world()
            self.assertEqual(harness.world_sum(data), total, "memory dump checksum differs")
            return data

        return None

    def test_rewind_distances_and_forward(self):
        with harness.VM() as vm:
            vm.wait_prompt()
            vm.cmd("count")
            vm.cmd("churn 16")
            pairs = []

            for _ in range(4):
                busy(vm, 0.8)
                pairs.append(vm.epoch())

            busy(vm, 0.5)
            self.assertEqual(len({p[0] for p in pairs}), 4)

            # Nearest first, then further back, with an independent dump.
            dump3 = self.check_at(vm, pairs[3], dump=True)
            dump0 = self.check_at(vm, pairs[0], dump=True)
            self.assertNotEqual(dump0, dump3)

            # Forward again (the journal kept what the rewind replaced).
            self.check_at(vm, pairs[2])
            again3 = self.check_at(vm, pairs[3], dump=True)
            self.assertEqual(again3, dump3, "two visits to the same epoch differ byte for byte")
            again0 = self.check_at(vm, pairs[0], dump=True)
            self.assertEqual(again0, dump0)

            # Step back several epochs and forward again: every epoch visited
            # has the same checksum both times.
            self.check_at(vm, pairs[3])
            seen = {}

            for _ in range(6):
                r = vm.ctl("b", reply="step")
                v = vm.ctl("v", reply="verify")
                self.assertEqual(v["sum"], v["recorded"])
                self.assertEqual(v["sum"], v["cached"])
                self.assertEqual(v["shadow_equal"], 1)
                self.assertEqual(v["dirty"], 0)
                seen[r["epoch"]] = v["sum"]

            self.assertEqual(len(seen), 6)

            for _ in range(6):
                r = vm.ctl("f", reply="step")
                v = vm.ctl("v", reply="verify")
                self.assertEqual(v["sum"], v["recorded"])

                if r["epoch"] in seen:
                    self.assertEqual(seen[r["epoch"]], v["sum"])

            self.assertEqual(r["epoch"], pairs[3][0])
            self.assertEqual(v["sum"], pairs[3][2])

            # Fast steps move a second at a time and clamp at the ends.
            r1 = vm.ctl("B", reply="step")
            self.assertEqual(r1["epoch"], pairs[3][0] - 10)
            r2 = vm.ctl("F", reply="step")
            self.assertEqual(r2["epoch"], pairs[3][0])
            top = r2["top"]

            for _ in range(200):
                r = vm.ctl("F", reply="step")

                if r["epoch"] == top:
                    break

            self.assertEqual(r["epoch"], top)
            self.assertEqual(vm.ctl("F", reply="step")["epoch"], top)

            # The oldest epoch still in the ring: only the kernel's own
            # stored checksum is available for it.
            st = vm.status()
            r = vm.rewind(st["oldest"])
            self.assertEqual(r["ok"], 1)
            self.assertEqual(r["sum"], r["recorded"])
            self.assertEqual(harness.world_sum(vm.dump_world()), r["sum"])
            self.assertEqual(vm.ctl("b", reply="step")["epoch"], st["oldest"])

            # Out of range is refused.
            self.assertEqual(vm.rewind(top + 5)["_"], "error")

            # Resume from the middle: the future is discarded, the timeline
            # generation goes up, and old pairs no longer name a moment.
            self.check_at(vm, pairs[1])
            r = vm.ctl("c", reply="resumed")
            self.assertEqual(r["gen"], pairs[1][1] + 1)
            busy(vm, 0.6)
            e, g, _s = vm.epoch()
            self.assertEqual(g, pairs[1][1] + 1)
            self.assertGreater(e, pairs[1][0])
            new_pair = vm.epoch()
            busy(vm, 0.4)
            self.check_at(vm, new_pair, dump=True)

            # pairs[0] is before the fork: still the same moment.
            r = vm.rewind(pairs[0][0])
            self.assertEqual(r["sum"], pairs[0][2])
            vm.ctl("c", reply="resumed")
            out = vm.cmd("echo alive")
            self.assertIn("alive", out)

    def test_after_ring_wrap(self):
        """With a small journal and heavy churn the ring wraps in seconds."""
        kernel = harness.build_variant("small", "-Djournal-mb=32")

        with harness.VM(kernel=kernel) as vm:
            vm.wait_prompt()
            vm.cmd("count")
            vm.cmd("churn 400")
            deadline = time.time() + 60 * harness.slow()

            while True:
                st = vm.status()

                if st["oldest"] > 5:
                    break

                self.assertLess(time.time(), deadline, "journal never wrapped: %r" % st)
                time.sleep(0.3)

            self.assertLessEqual(st["slots_used"], st["slots"])
            pair = vm.epoch()
            vm.wait_epochs(6)
            later = vm.epoch()
            vm.wait_epochs(3)
            st = vm.status()
            self.assertGreaterEqual(pair[0], st["oldest"], "test too slow: pair fell off the ring")
            r = vm.rewind(later[0])
            self.assertEqual((r["ok"], r["sum"], r["recorded"]), (1, later[2], later[2]))
            self.assertEqual(harness.world_sum(vm.dump_world()), later[2])
            r = vm.rewind(pair[0])
            self.assertEqual((r["ok"], r["sum"], r["recorded"]), (1, pair[2], pair[2]))
            st = vm.status()
            r = vm.rewind(st["oldest"])
            self.assertEqual(r["ok"], 1)
            self.assertEqual(r["sum"], r["recorded"])
            self.assertEqual(harness.world_sum(vm.dump_world()), r["sum"])

            # Forward all the way to the moment we stopped, and resume.
            r = vm.rewind(st["top"])
            self.assertEqual(r["ok"], 1)
            vm.ctl("c", reply="resumed")

            # Keep running past another wrap: still consistent.
            st2 = vm.wait_epochs(30)
            self.assertGreater(st2["oldest"], st["oldest"])
            r = vm.rewind(st2["oldest"] + 1)
            self.assertEqual(r["ok"], 1)
            vm.ctl("c", reply="resumed")
            self.assertIn("ok", vm.cmd("echo ok"))


if __name__ == "__main__":
    unittest.main()
