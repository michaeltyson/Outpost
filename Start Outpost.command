#!/bin/zsh
set -eu
cd "${0:A:h}"
export PATH="/opt/homebrew/bin:$PATH"
umask 077
# Keep both pairing records apart from the installed Mac companion.
export OUTPOST_DEVICE_STATE_DIR="$HOME/.outpost-local"
export OUTPOST_DEVICE_STATE_KEYCHAIN_MOCK_FILE="$OUTPOST_DEVICE_STATE_DIR/device-mirror.json"
mkdir -p "$OUTPOST_DEVICE_STATE_DIR"
if [[ ! -t 1 ]]; then
  export OUTPOST_SAVE_PAIRING_SESSION=1
  mkdir -p "$OUTPOST_DEVICE_STATE_DIR/logs"
  exec > >(node ./local-service-log.js "$OUTPOST_DEVICE_STATE_DIR/logs/service.log") 2>&1
  echo "[local] starting"
fi
settings=$(node ./relay/connection-settings.js) || {
  echo "[local] invalid connection settings"
  echo "Run Configure Outpost.command to repair the settings."
  exit 1
}
read -r address peer interface port <<< "$settings"
if [[ -n "$peer" ]]; then
  exec ./run-local-outpost.sh --private-route "$address" "$peer" "$interface" --port "$port"
fi
exec ./run-local-outpost.sh --bind-host "$address" --hostname "$address"
