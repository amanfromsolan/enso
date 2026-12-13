#!/usr/bin/env bash
set -euo pipefail

# Puts Enso Server inside an Enso app bundle, at
# Contents/Helpers/Enso Server.app. Enso installs it from there on launch
# (see EnsoServer.swift); it never runs from inside the app.
#
#   script/embed_server.sh <Enso.app> [signing identity]
#
# The server is built from the enso-server repo: ENSO_SERVER_REPO, or a
# folder named enso-server beside this repo. ENSO_SERVER_BINARY names a
# built enso-server outright (tests).
#
# With an identity (a release) the repo must be clean and at the commit in
# script/enso-server.lock, so a release always carries a known server, and
# the server is signed with that identity. Without one (a dev build) it is
# signed ad hoc and the app is sealed again around it.

APP="${1:?usage: script/embed_server.sh <Enso.app> [signing identity]}"
IDENTITY="${2:-}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# In a worktree the main checkout, not the worktree, sits beside enso-server.
MAIN_DIR="$(cd "$(git -C "$ROOT_DIR" rev-parse --path-format=absolute --git-common-dir)/.." && pwd)"
REPO="${ENSO_SERVER_REPO:-$MAIN_DIR/../enso-server}"
[[ -d "$REPO/scripts" ]] || { echo "error: no enso-server repo at $REPO (set ENSO_SERVER_REPO)" >&2; exit 1; }
REPO="$(cd "$REPO" && pwd)"
PIN="$(tr -d '[:space:]' < "$ROOT_DIR/script/enso-server.lock")"
HEAD="$(git -C "$REPO" rev-parse HEAD)"

if [[ -n "$IDENTITY" ]]; then
    [[ "$HEAD" == "$PIN" ]] || { echo "error: enso-server is at $HEAD, script/enso-server.lock says $PIN" >&2; exit 1; }
    [[ -z "$(git -C "$REPO" status --porcelain)" ]] || { echo "error: enso-server has uncommitted changes" >&2; exit 1; }
elif [[ "$HEAD" != "$PIN" ]]; then
    echo "warning: enso-server is at ${HEAD:0:7}, script/enso-server.lock says ${PIN:0:7}" >&2
fi

BIN="${ENSO_SERVER_BINARY:-}"
if [[ -z "$BIN" ]]; then
    echo "==> Building Enso Server (${HEAD:0:7})"
    RUN=()
    command -v mise >/dev/null 2>&1 && RUN=(mise exec --)
    (cd "$REPO" && "${RUN[@]}" cargo build --release --quiet)
    TARGET="$(cd "$REPO" && "${RUN[@]}" cargo metadata --no-deps --format-version 1 \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
    BIN="$TARGET/release/enso-server"
fi
[[ -x "$BIN" ]] || { echo "error: no enso-server binary at $BIN" >&2; exit 1; }

SERVER_APP="$APP/Contents/Helpers/Enso Server.app"
rm -rf "$SERVER_APP"
mkdir -p "$APP/Contents/Helpers"
sh "$REPO/scripts/mac-bundle" "$BIN" "$SERVER_APP"

# The sidebar belongs to the Mac app. Its CLI delegates terminal commands
# to the independently updatable server.
CLI="$APP/Contents/Helpers/enso"
xcrun swiftc -O -target arm64-apple-macosx15.0 "$ROOT_DIR/macos/CLI/main.swift" -o "$CLI"

if [[ -n "$IDENTITY" ]]; then
    # The server's own identifier and entitlements, so macOS keeps its
    # privacy grants across Enso updates. The caller signs the app after.
    for TARGET in "$SERVER_APP/Contents/MacOS/enso-server" "$SERVER_APP"; do
        codesign --force --options runtime --timestamp \
            --entitlements "$REPO/distribution/macos-entitlements.plist" \
            --identifier com.amanchaudhary.enso.server --sign "$IDENTITY" "$TARGET"
    done
    codesign --force --options runtime --timestamp --identifier com.amanchaudhary.enso.cli --sign "$IDENTITY" "$CLI"
else
    env -u APPLE_CERTIFICATE_P12 -u APPLE_CERTIFICATE_PASSWORD bash "$REPO/scripts/mac-sign" "$SERVER_APP" 2>/dev/null
    codesign --force --sign - --preserve-metadata=identifier,entitlements "$APP" 2>/dev/null
fi
codesign --verify --strict "$SERVER_APP"
echo "==> Embedded $("$SERVER_APP/Contents/MacOS/enso-server" --version) in $(basename "$APP")"
