#!/usr/bin/env bash
# Run the test suite. Inside nix-shell:
#     nix-shell --run ./test.sh                 # everything, under KVM
#     nix-shell --run "./test.sh test_01_boot"  # one test module
#     GROUNDHOG_ACCEL=tcg nix-shell --run ./test.sh

set -euo pipefail
cd "$(dirname "$0")"
zig build

if [ $# -eq 0 ]; then
    exec python3 -m unittest discover -s tests -p 'test_*.py' -v
else
    cd tests
    exec python3 -m unittest -v "$@"
fi
