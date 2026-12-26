#!/usr/bin/env bash
# Boot Groundhog in a QEMU window. Run inside nix-shell:
#     nix-shell --run ./run.sh
# Extra arguments go straight to QEMU, e.g.
#     nix-shell --run "./run.sh -append fresh"      # ignore the saved world
#     nix-shell --run "./run.sh -append oldslot"    # load the older disk slot
#     nix-shell --run "./run.sh -display none"      # headless, serial on stdio
# Environment: GROUNDHOG_DISK (default disk.img), GROUNDHOG_ACCEL (kvm|tcg),
# GROUNDHOG_BUILD_ARGS (extra `zig build` arguments).

set -euo pipefail
cd "$(dirname "$0")"

# shellcheck disable=SC2086
zig build ${GROUNDHOG_BUILD_ARGS:-}

DISK="${GROUNDHOG_DISK:-disk.img}"

# The disk is the world. Create it only if it does not exist; never
# truncate or recreate an existing image.
if [ ! -e "$DISK" ]; then
    truncate -s 64M "$DISK"
    echo "run.sh: created empty disk image $DISK" >&2
fi

ACCEL="${GROUNDHOG_ACCEL:-}"

if [ -z "$ACCEL" ]; then
    if [ -w /dev/kvm ]; then ACCEL=kvm; else ACCEL=tcg; fi
fi

# The VM has exactly 1 GiB of RAM: the kernel needs very little of it, the
# history journal (512 MiB by default) takes most of the rest.
exec qemu-system-i386 \
    -machine pc -accel "$ACCEL" -m 1024 \
    -kernel zig-out/bin/kernel.elf \
    -drive "file=$DISK,format=raw,if=ide,index=0,media=disk" \
    -serial stdio \
    -no-reboot \
    "$@"
