# Groundhog development shell.
#   nix-shell --run ./run.sh          boot it in a QEMU window
#   nix-shell --run ./test.sh         run the test suite
# Not pure on purpose: zig, python3 and binutils come from the host.
{ pkgs ? import <nixpkgs> { } }:
pkgs.mkShell {
  packages = [ pkgs.qemu pkgs.gdb ];
}
