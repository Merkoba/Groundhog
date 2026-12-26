#!/usr/bin/env python3
"""Measure how far back the journal reaches with `count` running at an
otherwise idle shell.

    nix-shell --run "python3 tools/horizon.py [minutes] [zig build args...]"

With the default 512 MiB journal, runs for the given number of minutes
(default 32), reports pages journalled per second and the projected
horizon, then rewinds to the oldest epoch to prove the history is usable.
With a small journal (e.g. -Djournal-mb=32) it runs until the ring wraps
and reports the horizon actually reached.
"""

import os
import sys
import time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
import harness  # noqa: E402


def main():
    minutes = float(sys.argv[1]) if len(sys.argv) > 1 else 32
    build_args = sys.argv[2:]
    kernel = harness.build_variant("horizon", *build_args) if build_args else harness.KERNEL

    with harness.TempDir() as d:
        disk = harness.new_disk(d)

        with harness.VM(disk=disk, kernel=kernel, timeout=minutes * 60 + 600) as vm:
            vm.wait_boot()
            vm.wait_prompt()
            vm.cmd("count")
            t0 = time.time()
            wrapped_at = None
            st = vm.status()

            while time.time() - t0 < minutes * 60:
                time.sleep(20)
                st = vm.status()
                secs = st["hist_ticks"] / 100.0
                rate = st["slots_used"] / secs if secs else 0

                print("t=%5.0fs  history %7.1fs  oldest %6d  journal %6d/%d pages  %.2f pages/s  incr flush pause max %d ms"
                      % (time.time() - t0, secs, st["oldest"], st["slots_used"], st["slots"], rate, st["incr_max_ms"]), flush=True)

                if st["oldest"] > 0 and wrapped_at is None:
                    wrapped_at = secs
                    print("ring wrapped: horizon reached = %.1f s (%.1f min)" % (secs, secs / 60), flush=True)

                    if build_args:
                        time.sleep(40)
                        st = vm.status()
                        print("steady state after wrap: history %.1f s" % (st["hist_ticks"] / 100.0), flush=True)
                        break

            secs = st["hist_ticks"] / 100.0
            rate = st["slots_used"] / secs

            print("RESULT: %.1f min of history available now; %.2f pages/s; projected horizon of the %d-page journal: %.1f min"
                  % (secs / 60, rate, st["slots"], st["slots"] / rate / 60), flush=True)

            # Prove it: go all the way back, with the full-scan checksum.
            # (Stop time first: while it runs, a wrapped ring keeps dropping
            # its oldest epoch.)
            c_now = vm.count()
            vm.ctl("p", reply="step")
            st = vm.status()
            r = vm.rewind(st["oldest"])
            c_then = vm.count()

            print("rewind to oldest epoch %d: ok=%s sum=%s recorded=%s; count %d -> %d"
                  % (st["oldest"], r.get("ok"), hex(r.get("sum", 0)), hex(r.get("recorded", 0)), c_now, c_then), flush=True)

            r2 = vm.rewind(st["epoch"])
            print("forward to the present again: ok=%s; count %d" % (r2.get("ok"), vm.count()), flush=True)
            vm.ctl("c", reply="resumed")


if __name__ == "__main__":
    main()
