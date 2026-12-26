"""Test 1: the system boots to a prompt and `help` responds."""

import os
import unittest
import harness


class Boot(unittest.TestCase):
    def test_boot_and_help(self):
        with harness.VM() as vm:
            vm.wait_for(r"Groundhog", 20)
            vm.wait_for(r"\n> $", 20)
            out = vm.cmd("help")
            self.assertIn("help", out)
            out = vm.cmd("nonsense")
            self.assertIn("unknown command", out)

    def test_keyboard_input(self):
        """Real PS/2 input through the monitor's sendkey."""

        with harness.VM() as vm:
            vm.wait_for(r"\n> $", 20)
            vm.type_keys("uptime\n")
            vm.wait_for(r"uptime\r?\n", 10)
            vm.wait_for(r"world time: \d+", 10)

    def test_exception_dump(self):
        """A CPU exception prints a readable register dump."""

        with harness.VM() as vm:
            vm.wait_for(r"\n> $", 20)
            vm.send("crash div\r")
            vm.wait_for(r"CPU EXCEPTION 0: divide error", 10)
            vm.wait_for(r"eip=[0-9a-f]{8}", 10)
            vm.wait_for(r"esp=[0-9a-f]{8}", 10)


if __name__ == "__main__":
    unittest.main()
