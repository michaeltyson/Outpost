#!/bin/bash
# Build a self-contained Apple silicon companion into a new output directory.
set -euo pipefail
cd "$(dirname "$0")/../.."
output=${1:?Usage: build-menubar-release.sh NEW_OUTPUT_DIRECTORY}
# A stable signing identity lets macOS recognize the app and helpers across updates.
identity=${OUTPOST_SIGN_IDENTITY:-}
if [[ -z "$identity" ]]; then
  identities=$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ { print $2 }' | sort -u)
  if [[ ! "$identities" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "No unique Developer ID Application certificate. Set OUTPOST_SIGN_IDENTITY to a certificate fingerprint, or - for a temporary ad hoc build." >&2
    exit 1
  fi
  identity=$identities
fi
mkdir "$output"
output=$(cd "$output" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
node=node-v24.24.0-darwin-arm64
archive=${OUTPOST_NODE_ARCHIVE:-"$work/$node.tar.gz"}
if [[ -z ${OUTPOST_NODE_ARCHIVE:-} ]]; then
  curl -fsSL "https://nodejs.org/dist/v24.24.0/$node.tar.gz" -o "$archive"
fi
echo "a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14  $archive" | shasum -a 256 -c -
tar -xzf "$archive" -C "$work" "$node/bin/node" "$node/LICENSE"

xcodebuild -project Outpost/Outpost.xcodeproj -scheme OutpostMenuBar \
  -configuration Release -destination 'platform=macOS,arch=arm64' ARCHS=arm64 \
  -derivedDataPath "${OUTPOST_DERIVED_DATA:-$work/build}" CODE_SIGNING_ALLOWED=NO \
  CONFIGURATION_BUILD_DIR="$work/products" build
app="$output/OutpostMenuBar.app"
ditto "$work/products/OutpostMenuBar.app" "$app"
runtime="$app/Contents/Resources/runtime"
mkdir -p "$runtime"
install -m 755 "$work/$node/bin/node" "$app/Contents/MacOS/node"
cp "$work/$node/LICENSE" "$runtime/NODE-LICENSE"
cp LICENSE NOTICE "$runtime/"
# Only tracked sources belong in the package. Never include generated private defaults.
git ls-files -z -- bridge/src bridge/bin 'relay/*.js' \
  ':!relay/*.test.js' ':!bridge/src/private-defaults.json' |
  tar -cf - --null -T - | tar -xf - -C "$runtime"
for package in bridge relay; do
  cp "$package"/package{,-lock}.json "$runtime/$package/"
  (cd "$runtime/$package" && npm ci --ignore-scripts --omit=dev --no-audit --no-fund --no-bin-links)
done

sign=(--force --sign "$identity")
if [[ "$identity" != - ]]; then
  sign+=(--timestamp --options runtime)
fi
# Opt in while the terminal UI and protocol are under development.
if [[ ${OUTPOST_INCLUDE_TERMINAL:-0} == 1 ]]; then
  export OUTPOST_VT_BUILD_DIR="${OUTPOST_VT_BUILD_DIR:-$PWD/terminal-host/.build}"
  [[ "$OUTPOST_VT_BUILD_DIR" = /* ]] || { echo "Use an absolute VT build path." >&2; exit 1; }
  terminal-host/build-vt.sh
  terminal-host/build-host.sh
  helper="$app/Contents/MacOS/OutpostTerminalHost"
  install -m 755 "$OUTPOST_VT_BUILD_DIR/OutpostTerminalHost" "$helper"
  lipo -verify_arch arm64 "$helper"
  cp "$OUTPOST_VT_BUILD_DIR/ghostty/zig-out/LICENSE.ghostty" "$runtime/"
  codesign "${sign[@]}" "$helper"
  codesign --verify --strict "$helper"
fi
codesign "${sign[@]}" --entitlements Outpost/scripts/node.entitlements "$app/Contents/MacOS/node"
codesign "${sign[@]}" "$app"
codesign --verify --deep --strict "$app"
(cd "$runtime" && env -i HOME="$work" PATH=/usr/bin:/bin "$app/Contents/MacOS/node" \
  -e 'require("./bridge/src"); require("./relay/local-listeners")')
echo "$app"
