#!/bin/sh
#
# zigcc_filter.sh: linker wrapper for cargo-zigbuild cross builds.
#
# Recent Rust compilers (1.100 does, 1.94 does not) pass
# -Wl,--fix-cortex-a53-843419 when they link for aarch64 Linux, and zig's
# linker refuses it: "unsupported linker arg". cargo-zigbuild drops the
# argument itself from 0.23 on. This script does the same in front of older
# versions, so a build does not depend on which cargo-zigbuild is installed.
#
# It is not run by hand: build_native.sh names it as the linker of the
# aarch64 Linux target, and it hands everything else over to the linker
# cargo-zigbuild set up, which it finds in the environment cargo-zigbuild
# leaves for cargo.
#
set -eu

real="${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER:-}"
if [ -z "$real" ]; then
  echo "zigcc_filter.sh: CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER is not set; this script only runs under cargo-zigbuild" >&2
  exit 1
fi

# Rebuild the argument list without the one argument, keeping every other
# one intact, spaces included.
count=$#
while [ "$count" -gt 0 ]; do
  arg="$1"
  shift
  if [ "$arg" != "-Wl,--fix-cortex-a53-843419" ]; then
    set -- "$@" "$arg"
  fi
  count=$((count - 1))
done

exec "$real" "$@"
