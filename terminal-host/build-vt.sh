#!/bin/bash
# Build the macOS VT core independently of the iOS GhosttyKit framework.
set -euo pipefail
zig=$(command -v "${ZIG:-zig}") || { echo "Install Zig 0.17.0 or set ZIG" >&2; exit 1; }
[[ "$zig" = /* ]] || zig="$PWD/$zig"
cd "$(dirname "$0")"
extension="$PWD/primary.zig"
root="${OUTPOST_VT_BUILD_DIR:-$PWD/.build}"
mkdir -p "$root"
root=$(cd "$root" && pwd)
revision=83fb95624b0439ee660c2679b43b38c8b63769cd
if [[ "$("$zig" version)" != 0.17.0 ]]; then
    echo "Ghostty 1.4.0 requires Zig 0.17.0" >&2
    exit 1
fi
if [[ ! -d "$root/ghostty" ]]; then
    git clone --depth 1 --branch v1.4.0 https://github.com/ghostty-org/ghostty.git "$root/ghostty"
fi
cd "$root/ghostty"
if [[ "$(git rev-parse HEAD)" != "$revision" || -n "$(git status --porcelain)" ]]; then
    echo "Expected a clean Ghostty 1.4.0 checkout at $revision" >&2
    exit 1
fi
# Build the C API extension from a clean export, leaving the dependency intact.
prefix="$PWD/zig-out"
source=$(mktemp -d "$root/vt-source.XXXXXXXX")
trap 'rm -rf "$source"' EXIT
git archive "$revision" | tar -xf - -C "$source"
mkdir -p "$PWD/zig-pkg"
cp -R "$PWD/zig-pkg" "$source/zig-pkg"
cd "$source"
cat "$extension" >> src/terminal/c/terminal.zig
"$zig" build --prefix "$prefix" -Demit-lib-vt -Demit-xcframework=false -Doptimize=ReleaseFast
cd "$root/ghostty"
test -f zig-out/lib/libghostty-vt.a
test -f zig-out/include/ghostty/vt.h
cp LICENSE zig-out/LICENSE.ghostty
