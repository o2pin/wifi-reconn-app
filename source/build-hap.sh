#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HVIGOR_BIN="${HVIGOR_BIN:-$(command -v hvigorw || true)}"
OUT_DIR="$ROOT_DIR/harmonyos/entry/build/default/outputs/default"
DIST_DIR="$ROOT_DIR/dist"

# Keep writable build/tool caches inside this project, without changing HOME.
export HVIGOR_USER_HOME="$ROOT_DIR/tmp/hvigor-user-home"
export npm_config_cache="$ROOT_DIR/tmp/npm-cache"
export XDG_CACHE_HOME="$ROOT_DIR/tmp/xdg-cache"
mkdir -p "$HVIGOR_USER_HOME" "$npm_config_cache" "$XDG_CACHE_HOME" "$DIST_DIR"

if [[ ! -x "$HVIGOR_BIN" ]]; then
    echo "Set HVIGOR_BIN to an executable hvigorw, or add hvigorw to PATH." >&2
    exit 2
fi
if [[ "$#" -ne 0 ]]; then
    echo "Usage: [EXTERNAL_SIGNING_CONFIG=/absolute/path/signing.json] ./build-hap.sh" >&2
    exit 2
fi

SIGNING_TOKEN=unsigned
SOURCE_HAP="$OUT_DIR/wifi-reconn-app-unsigned.hap"
if [[ -n "${EXTERNAL_SIGNING_CONFIG:-}" ]]; then
    # Resolve before changing cwd. hvigorfile validates all fields and Profile bundle-name.
    EXTERNAL_SIGNING_CONFIG="$(realpath "$EXTERNAL_SIGNING_CONFIG")"
    export EXTERNAL_SIGNING_CONFIG
    SIGNING_TOKEN=signed
    SOURCE_HAP="$OUT_DIR/wifi-reconn-app.hap"
fi
DIST_HAP="$DIST_DIR/wifi-reconn-app-$SIGNING_TOKEN.hap"

# Never reuse an old artifact after a failed build.
rm -f "$OUT_DIR/wifi-reconn-app.hap" "$OUT_DIR/wifi-reconn-app-unsigned.hap"
rm -f "$DIST_HAP" "$DIST_HAP.sha256"

cd "$ROOT_DIR/harmonyos"
"$HVIGOR_BIN" assembleHap --mode module -p product=default -p module=entry@default -p buildMode=debug --no-daemon

if [[ ! -f "$SOURCE_HAP" ]]; then
    echo "Expected HAP was not produced: $SOURCE_HAP" >&2
    exit 2
fi
cp "$SOURCE_HAP" "$DIST_HAP"
sha256sum "$DIST_HAP" > "$DIST_HAP.sha256"
echo "hap=$DIST_HAP"
cat "$DIST_HAP.sha256"
