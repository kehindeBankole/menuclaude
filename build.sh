#!/usr/bin/env bash
#
# Assembles MenuClaude.app from the SwiftPM executable.
#
#   ./build.sh              build for this Mac's architecture
#   ./build.sh --universal  build a universal (arm64 + x86_64) binary
#   ./build.sh --install    build, then copy into /Applications and launch
#
# SwiftPM can't emit an .app bundle, and an .app is non-negotiable here: without
# Info.plist's LSUIElement the app gets a Dock tile and a Cmd-Tab entry, which is
# exactly what this app exists to avoid.

set -euo pipefail

APP_NAME="MenuClaude"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$ROOT/dist/$APP_NAME.app"

BUILD_ARGS=(-c release)
INSTALL=0

for arg in "$@"; do
	case "$arg" in
		--universal) BUILD_ARGS+=(--arch arm64 --arch x86_64) ;;
		--install)   INSTALL=1 ;;
		*) echo "unknown option: $arg" >&2; exit 2 ;;
	esac
done

echo "==> Compiling"
swift build "${BUILD_ARGS[@]}"

BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
BIN="$BIN_DIR/$APP_NAME"
[[ -f "$BIN" ]] || { echo "no binary at $BIN" >&2; exit 1; }

echo "==> Assembling $APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Sign with a real certificate when one exists.
#
# This matters more than it looks. macOS ties Microphone and Screen & System
# Audio Recording permissions to the app's code identity, and an ad-hoc
# signature changes identity on every single build — so every rebuild silently
# revoked every permission and the app "stopped working" for no visible reason.
# A development certificate keeps the identity stable across rebuilds.
#
# Override with MENUCLAUDE_SIGN_IDENTITY=<sha1-or-name>; falls back to ad-hoc.
if [[ -n "${MENUCLAUDE_SIGN_IDENTITY:-}" ]]; then
	IDENTITY="$MENUCLAUDE_SIGN_IDENTITY"
else
	# Match by SHA-1, not by name: several certificates can share a name and
	# codesign refuses an ambiguous match.
	IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
		| awk '/Apple Development/ {print $2; exit}')"
fi

if [[ -n "$IDENTITY" ]]; then
	echo "==> Signing with $IDENTITY"
	# Deliberately NOT --options runtime. The hardened runtime refuses microphone
	# access unless the bundle carries com.apple.security.device.audio-input —
	# and it refuses instantly, with no prompt, which looks exactly like a
	# permission that was silently denied. It is only needed for notarised
	# distribution, which this app doesn't do.
	codesign --force --sign "$IDENTITY" "$APP"
else
	echo "==> Signing (ad-hoc — permissions will reset on every rebuild)"
	codesign --force --sign - "$APP"
fi

echo "==> Built $APP"

if [[ "$INSTALL" == "1" ]]; then
	echo "==> Installing to /Applications"
	pkill -x "$APP_NAME" 2>/dev/null || true
	rm -rf "/Applications/$APP_NAME.app"
	cp -R "$APP" "/Applications/$APP_NAME.app"
	open "/Applications/$APP_NAME.app"
	echo "==> Running. Look for the speech-bubble icon in your menu bar."
fi
