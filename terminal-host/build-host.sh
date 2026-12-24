#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="${OUTPOST_VT_BUILD_DIR:-$PWD/.build}"
vt="$root/ghostty/zig-out"
clang -Os -mmacosx-version-min=14.0 -Wall -Wextra -Werror -fobjc-arc -framework Foundation \
    -I"$vt/include" grid.c session.c login.c registry.m screen.m service.m \
    "$vt/lib/libghostty-vt.a" -o "$root/OutpostTerminalHost"
